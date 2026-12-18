//! The x86-64 MIR encoder: MIR on physical registers to machine code, relocs and the line
//! table, through the `encode.zig` encoders. It lays blocks out in index order, drops a
//! `jmp` to the next block, turns a conditional branch to the next block followed by a
//! `jmp` into one inverted branch, aims a branch at a block whose code is only a `jmp` at
//! that `jmp`'s target instead, repeats the epilogue for a `jmp` to a block that is only
//! the epilogue, and resolves branches (all rel32) by backpatching.
//!
//! It owns the frame shape: the prologue pushes rbp and points rbp at it, so the frame
//! record (the caller's rbp, then the return address the call pushed) has AArch64's
//! shape, then opens `Frame.size()` bytes that stay fixed until the epilogue, and stores
//! the callee-saved registers the allocator used just below rbp (`Frame.saved`), which
//! every epilogue reloads. It records each safepoint call by its last byte, the return
//! address less 1: an x86 call is 2 to 6 bytes long, so the collector and backtraces step
//! back 1 from a return address to land inside the call (`core/rt/frames.call_site`).
//! r11 and xmm15 are its scratch inside one instruction's expansion.

const std = @import("std");
const X = @import("encode.zig");
const Link = @import("../../../link/Link.zig");
const Ir = @import("../../../ir/Ir.zig");
const Reloc = @import("reloc.zig");
const StdNames = @import("../../../symbols/StdNames.zig");
const Mir = @import("../Mir.zig");
const Inst = @import("Inst.zig");
const abi = @import("abi.zig");

const Reg = Mir.Reg;
const Func = Mir.Function(Inst);

const SCRATCH: u4 = X.R11;
const FSCRATCH: u4 = 15;

const Fixup = struct { site: u32, block: u32 };

pub const Out = struct {
    code: std.ArrayList(u8) = .empty,
    relocs: std.ArrayList(Link.Reloc) = .empty,
    lines: std.ArrayList(Link.LineRow) = .empty,
    /// Each safepoint call's key, its last byte, in code order.
    safepoints: std.ArrayList(u32) = .empty,

    pub fn deinit(o: *Out, gpa: std.mem.Allocator) void {
        o.code.deinit(gpa);
        for (o.relocs.items) |r| if (r.target.name()) |nm| gpa.free(nm);
        o.relocs.deinit(gpa);
        o.lines.deinit(gpa);
        o.safepoints.deinit(gpa);
    }
};

fn hw(r: Reg) u4 {
    return @intCast(r.hw());
}

const E = struct {
    gpa: std.mem.Allocator,
    frame: *const Mir.Frame,
    frame_size: u32,
    out: *Out,
    fixups: std.ArrayList(Fixup) = .empty,
    fwd: []const u32 = &.{},
    rets: []const bool = &.{},

    fn put(e: *E, c: X.Code) error{OutOfMemory}!void {
        try e.out.code.appendSlice(e.gpa, c.bytes());
    }

    fn here(e: *const E) u32 {
        return @intCast(e.out.code.items.len);
    }

    /// Append `c`, whose RIP-relative or rel32 field resolves to `target` through `kind`.
    fn putReloc(e: *E, c: X.Code, target: Link.SymbolId, kind: Reloc.Kind) error{OutOfMemory}!void {
        const field = e.here() + (c.disp_at orelse c.len - 4);
        e.out.relocs.append(e.gpa, .{ .site = field, .target = target, .kind = Reloc.of(kind), .addend = -4 }) catch |err| {
            if (target.name()) |nm| e.gpa.free(nm);
            return err;
        };
        try e.put(c);
    }

    fn funcTarget(e: *E, s: Ir.SymName) error{OutOfMemory}!Link.SymbolId {
        return .{ .func = .{ .kind = s.kind, .name = try e.gpa.dupe(u8, s.name) } };
    }

    fn mem(e: *const E, m: Mir.Mem) X.Rm {
        const base: u4, const off: u64 = switch (m.base) {
            .reg => |r| .{ hw(r), m.off },
            .frame => |f| switch (f) {
                .incoming => .{ X.RBP, @as(u64, abi.saved_area) + m.off },
                else => .{ X.RSP, @as(u64, e.frame.spOffset(f)) + m.off },
            },
        };
        return .{ .mem = .{ .base = base, .disp = @intCast(off) } };
    }

    fn markLine(e: *E, line: u32) error{OutOfMemory}!void {
        return Mir.markLine(e.gpa, &e.out.lines, e.here(), line);
    }

    fn branch(e: *E, c: X.Code, block: u32) error{OutOfMemory}!void {
        try e.fixups.append(e.gpa, .{ .site = e.here() + c.len - 4, .block = e.fwd[block] });
        try e.put(c);
    }

    /// `sub rsp, frame`, a 4 KiB page at a time past one page, touching each page so an
    /// overflow faults on the guard page instead of stepping over it. r11 holds no value
    /// yet in the prologue.
    fn openFrame(e: *E) error{OutOfMemory}!void {
        const frame = e.frame_size;
        if (frame == 0) return;
        if (frame < 4096) return e.put(X.subRspImm(@intCast(frame)));
        try e.put(X.movImm(SCRATCH, frame >> 12));
        const loop = [_]X.Code{
            X.subRspImm(4096),
            X.storeImm32(.{ .mem = .{ .base = X.RSP } }, 0),
            X.aluImm(.sub, SCRATCH, 1),
        };
        var n: i32 = 0;
        for (loop) |c| {
            try e.put(c);
            n += c.len;
        }
        try e.put(X.jccShort(.ne, @intCast(-(n + 2))));
        if (frame & 0xFFF != 0) try e.put(X.subRspImm(@intCast(frame & 0xFFF)));
    }

    /// Store (or, for the epilogue, load) the callee-saved registers in `Frame.saved` at
    /// `[rbp - 8, rbp - 16, ...]`.
    fn calleeSaves(e: *E, load: bool) error{OutOfMemory}!void {
        var off: i32 = 0;
        var set = e.frame.saved;
        while (set != 0) : (set &= set - 1) {
            const r: Reg = @enumFromInt(@ctz(set));
            std.debug.assert(r.physClass() == .gpr);
            off -= 8;
            const m: X.Rm = .{ .mem = .{ .base = X.RBP, .disp = off } };
            try e.put(if (load) X.load(hw(r), m, .b8, false) else X.store(hw(r), m, .b8));
        }
    }

    fn epilogue(e: *E) error{OutOfMemory}!void {
        try e.calleeSaves(true);
        try e.put(X.leave);
        try e.put(X.ret);
    }

    fn copy(e: *E, dst_m: Mir.Mem, src_m: Mir.Mem, size: u32) error{OutOfMemory}!void {
        var o: u32 = 0;
        while (o < size) : (o += 8) {
            try e.put(X.load(SCRATCH, e.mem(at(src_m, o)), .b8, false));
            try e.put(X.store(SCRATCH, e.mem(at(dst_m, o)), .b8));
        }
    }

    fn at(m: Mir.Mem, off: u32) Mir.Mem {
        return .{ .base = m.base, .off = m.off + off };
    }

    fn safepoint(e: *E, is: bool) error{OutOfMemory}!void {
        if (is) try e.out.safepoints.append(e.gpa, e.here() - 1);
    }

    /// The signed divide, with a divisor of -1 taken apart: `idiv` traps on `INT_MIN /
    /// -1`, which toy defines as `INT_MIN` remainder 0 (`Ir.Op.sdiv`).
    fn sdiv(e: *E, rhs: u4) error{OutOfMemory}!void {
        const fast = X.idiv(rhs);
        const fix = [_]X.Code{ X.neg(X.RAX), X.zero32(X.RDX) };
        try e.put(X.aluImm(.cmp, rhs, -1));
        try e.put(X.jccShort(.e, @intCast(fast.len + 2)));
        try e.put(fast);
        try e.put(X.jmpShort(@intCast(fix[0].len + fix[1].len)));
        for (fix) |c| try e.put(c);
    }

    /// Float to int, truncating, with AArch64 FCVTZS's results where `cvtt*2si` gives
    /// `INT_MIN` for anything out of range: NaN is 0, a positive overflow `INT_MAX`.
    fn floatToInt(e: *E, rd: u4, rn: u4, single: bool) error{OutOfMemory}!void {
        try e.put(X.cvtFpToInt(rd, rn, single));
        const nan = [_]X.Code{X.zero32(rd)};
        const pos = [_]X.Code{ X.aluImm(.sub, rd, 1), X.jmpShort(nanLen(&nan)) };
        const sign = [_]X.Code{ X.zeroFp(FSCRATCH), X.ucomi(rn, FSCRATCH, single), X.jccShort(.be, nanLen(&pos) + nanLen(&nan)) };
        const check = [_]X.Code{ X.ucomi(rn, rn, single), X.jccShort(.p, nanLen(&sign) + nanLen(&pos)) };
        // Only INT_MIN overflows `cmp rd, 1`.
        try e.put(X.aluImm(.cmp, rd, 1));
        try e.put(X.jccShort(.no, nanLen(&check) + nanLen(&sign) + nanLen(&pos) + nanLen(&nan)));
        for (check ++ sign ++ pos ++ nan) |c| try e.put(c);
    }

    fn nanLen(cs: []const X.Code) i8 {
        var n: i8 = 0;
        for (cs) |c| n += @intCast(c.len);
        return n;
    }

    fn inst(e: *E, i: Inst, block: u32) error{OutOfMemory}!void {
        switch (i.op) {
            .mov_imm => |o| try e.put(X.movImm(hw(o.rd), o.imm)),
            .mov => |o| {
                const rd = hw(o.rd);
                const rn = hw(o.rn);
                switch (o.rd.physClass()) {
                    .gpr => switch (o.rn.physClass()) {
                        .gpr => if (rd != rn) try e.put(X.movRR(rd, rn)),
                        .fpr => try e.put(X.movFromFp(rd, rn, o.single)),
                    },
                    .fpr => switch (o.rn.physClass()) {
                        .gpr => try e.put(X.movToFp(rd, rn, false)),
                        .fpr => if (o.single) {
                            try e.put(X.movFromFp(SCRATCH, rn, true));
                            try e.put(X.movToFp(rd, SCRATCH, true));
                        } else if (rd != rn) try e.put(X.movFp(rd, rn)),
                    },
                }
            },
            .alu => |o| {
                std.debug.assert(o.rd == o.rn);
                const rd = hw(o.rd);
                const rm = hw(o.rm);
                try e.put(switch (o.op) {
                    .add => X.alu(.add, rd, rm),
                    .sub => X.alu(.sub, rd, rm),
                    .@"and" => X.alu(.@"and", rd, rm),
                    .@"or" => X.alu(.@"or", rd, rm),
                    .xor => X.alu(.xor, rd, rm),
                    .imul => X.imul(rd, rm),
                });
            },
            .shift => |o| {
                std.debug.assert(o.rd == o.rn and hw(o.amt) == X.RCX);
                try e.put(X.shiftCl(o.op, hw(o.rd)));
            },
            .shift_imm => |o| {
                std.debug.assert(o.rd == o.rn);
                try e.put(X.shiftImm(o.op, hw(o.rd), o.amt));
            },
            .unary => |o| {
                std.debug.assert(o.rd == o.rn);
                try e.put(switch (o.op) {
                    .neg => X.neg(hw(o.rd)),
                    .not => X.not(hw(o.rd)),
                });
            },
            .ext => |o| try e.put(X.ext(o.op, hw(o.rd), hw(o.rn))),
            .cmp => |o| try e.put(X.alu(.cmp, hw(o.rn), hw(o.rm))),
            .cmp_imm => |o| try e.put(X.aluImm(.cmp, hw(o.rn), o.imm)),
            .setcc => |o| {
                try e.put(X.setcc(o.cond, hw(o.rd)));
                try e.put(X.ext(.uxtb, hw(o.rd), hw(o.rd)));
            },
            .cmov => |o| {
                std.debug.assert(o.rd == o.rn);
                try e.put(X.cmov(o.cond, hw(o.rd), hw(o.rm)));
            },
            .cqo => |o| {
                std.debug.assert(hw(o.lo) == X.RAX and hw(o.hi) == X.RDX);
                try e.put(X.cqo);
            },
            .div => |o| {
                std.debug.assert(hw(o.lo) == X.RAX and hw(o.hi) == X.RDX and hw(o.q) == X.RAX and hw(o.r) == X.RDX);
                if (o.signed) try e.sdiv(hw(o.rhs)) else try e.put(X.div(hw(o.rhs)));
            },
            .mulw => |o| {
                std.debug.assert(hw(o.lo) == X.RAX and hw(o.hi) == X.RDX);
                try e.put(X.mul(hw(o.rhs)));
            },
            .fp_alu => |o| {
                std.debug.assert(o.rd == o.rn);
                try e.put(X.fpAlu(o.op, o.single, hw(o.rd), hw(o.rm)));
            },
            .ucomi => |o| try e.put(X.ucomi(hw(o.rn), hw(o.rm), o.single)),
            .fset_eq => |o| {
                const rd = hw(o.rd);
                try e.put(X.setcc(if (o.ne) .ne else .e, rd));
                try e.put(X.setcc(if (o.ne) .p else .np, SCRATCH));
                try e.put(if (o.ne) X.orByte(rd, SCRATCH) else X.andByte(rd, SCRATCH));
                try e.put(X.ext(.uxtb, rd, rd));
            },
            .cvt => |o| switch (o.op) {
                .si2f => try e.put(X.cvtIntToFp(hw(o.rd), hw(o.rn), o.single)),
                .f2f => try e.put(X.cvtFp(hw(o.rd), hw(o.rn), o.single)),
                .f2si => try e.floatToInt(hw(o.rd), hw(o.rn), o.single),
            },
            .load => |o| {
                const m = e.mem(o.mem);
                if (o.rt.physClass() == .fpr) return e.put(switch (o.size) {
                    .b8 => X.loadFp(hw(o.rt), m, false),
                    .b4 => X.loadFp(hw(o.rt), m, true),
                    .b1, .b2 => unreachable,
                });
                try e.put(X.load(hw(o.rt), m, o.size, o.signed));
            },
            .store => |o| {
                const m = e.mem(o.mem);
                if (o.rt.physClass() == .fpr) return e.put(switch (o.size) {
                    .b8 => X.storeFp(hw(o.rt), m, false),
                    .b4 => X.storeFp(hw(o.rt), m, true),
                    .b1, .b2 => unreachable,
                });
                try e.put(X.store(hw(o.rt), m, o.size));
            },
            .addr => |o| try e.put(X.lea(hw(o.rd), e.mem(o.mem))),
            .copy => |o| try e.copy(o.dst, o.src, o.size),
            .sym_addr => |o| {
                const t: Link.SymbolId = switch (o.target) {
                    .cstr => |h| .{ .cstr = h },
                    .data => |d| .{ .data = d },
                    .func => |s| try e.funcTarget(s),
                };
                try e.putReloc(X.lea(hw(o.rd), .rip), t, .pc32);
            },
            // RIP-relative to the text's first byte: the field holds minus this
            // instruction's end offset, which the linker bakes in (a site-relative
            // addend, no target).
            .text_base => |r| try e.putReloc(X.lea(hw(r), .rip), .none, .rel32),
            .frame_addr => |r| try e.put(X.movRR(hw(r), X.RBP)),
            .call => |o| {
                switch (o.callee) {
                    .func => |s| try e.putReloc(X.call(0), try e.funcTarget(s), .rel32),
                    .import => |name| try e.putReloc(X.callRip, .{ .import = .{ .kind = .import, .name = try e.gpa.dupe(u8, name) } }, .gotpcrel),
                    .reg => |r| try e.put(X.callReg(hw(r))),
                }
                try e.safepoint(o.safepoint);
            },
            .ud2 => try e.put(X.ud2),
            .safepoint_poll, .keep => {},
            .jmp => |target| if (e.fwd[target] != block + 1) {
                if (e.rets[e.fwd[target]]) return e.epilogue();
                try e.branch(X.jmp(0), target);
            },
            .jnz => |o| {
                try e.put(X.testRR(hw(o.rn), hw(o.rn)));
                try e.branch(X.jcc(.ne, 0), o.target);
            },
            .ret => try e.epilogue(),
        }
    }

    fn resolve(e: *E, block_off: []const u32) void {
        const code = e.out.code.items;
        for (e.fixups.items) |fx| {
            const rel: i64 = @as(i64, block_off[fx.block]) - (@as(i64, fx.site) + 4);
            std.mem.writeInt(i32, code[fx.site..][0..4], @intCast(rel), .little);
        }
    }
};

/// Per block, the block a branch to it reaches through any chain of blocks that hold only
/// a `jmp` and instructions that encode to nothing. A chain that loops on itself is left
/// alone.
fn forwards(gpa: std.mem.Allocator, func: *const Func) error{OutOfMemory}![]u32 {
    const n = func.blocks.len;
    const fwd = try gpa.alloc(u32, n);
    for (fwd, 0..) |*f, b| {
        var t: u32 = @intCast(b);
        var steps: usize = 0;
        while (steps < n) : (steps += 1) {
            const only = onlyCode(func.blocks[t].insts.items) orelse break;
            t = switch (only.op) {
                .jmp => |next| next,
                else => break,
            };
        } else t = @intCast(b);
        f.* = t;
    }
    return fwd;
}

fn onlyCode(insts: []const Inst) ?Inst {
    if (insts.len == 0) return null;
    for (insts[0 .. insts.len - 1]) |i| if (!encodesNothing(i)) return null;
    return insts[insts.len - 1];
}

/// A safepoint poll is a placeholder today. Once it encodes a poll (#83) it must leave this
/// set, so a back edge through a block that holds one still polls.
fn encodesNothing(i: Inst) bool {
    return switch (i.op) {
        .keep, .safepoint_poll => true,
        else => false,
    };
}

pub const Error = error{ OutOfMemory, BranchOutOfRange };

/// Encode `func`, whose registers are all physical, into `out`. `fn_line` is the line the
/// prologue is charged to. `guard_stack` marks a `main` that arms the stack overflow
/// handler.
pub fn encode(gpa: std.mem.Allocator, func: *const Func, frame: *const Mir.Frame, fn_line: u32, guard_stack: bool, out: *Out) Error!void {
    var e: E = .{ .gpa = gpa, .frame = frame, .frame_size = @intCast(frame.size()), .out = out };
    defer e.fixups.deinit(gpa);
    const fwd = try forwards(gpa, func);
    defer gpa.free(fwd);
    e.fwd = fwd;
    const rets = try gpa.alloc(bool, func.blocks.len);
    defer gpa.free(rets);
    for (func.blocks, rets) |*blk, *r| {
        const only = onlyCode(blk.insts.items);
        r.* = only != null and only.?.op == .ret;
    }
    e.rets = rets;
    const block_off = try gpa.alloc(u32, func.blocks.len);
    defer gpa.free(block_off);

    try e.markLine(fn_line);
    try e.put(X.push(X.RBP));
    try e.put(X.movRR(X.RBP, X.RSP));
    // `main` arms the stack overflow handler before it opens its own frame, which may be
    // the one that does not fit. rsp is 16-aligned here, as at any call.
    if (guard_stack) {
        try e.putReloc(X.call(0), try e.funcTarget(.{ .kind = .user_fn, .name = StdNames.RuntimeFn.stack_guard.name() }), .rel32);
    }
    try e.openFrame();
    try e.calleeSaves(false);
    for (func.blocks, 0..) |*blk, bi| {
        block_off[bi] = e.here();
        const insts = blk.insts.items;
        var k: usize = 0;
        while (k < insts.len) : (k += 1) {
            const i = insts[k];
            try e.markLine(i.line);
            if (k + 1 < insts.len and insts[k + 1].op == .jmp) if (zeroTest(i, @intCast(bi), fwd)) |r| {
                try e.put(X.testRR(r, r));
                try e.branch(X.jcc(.e, 0), insts[k + 1].op.jmp);
                k += 1;
                continue;
            };
            try e.inst(i, @intCast(bi));
        }
    }
    e.resolve(block_off);
}

/// `jnz r -> next block; jmp F` as the one branch `r == 0 -> F`: the register to test,
/// or null when the pair is not that shape.
fn zeroTest(i: Inst, block: u32, fwd: []const u32) ?u4 {
    return switch (i.op) {
        .jnz => |c| if (fwd[c.target] == block + 1) hw(c.rn) else null,
        else => null,
    };
}

const testing = std.testing;

fn layoutFrame(frame_bytes: u32, slot_off: []u32) Mir.Frame {
    return .{ .layout = .{ .frame = frame_bytes, .out_base = 0, .stack_align = 16, .sret_save_off = 0, .slot_off = slot_off, .value_off = &.{} } };
}

test "encode: push rbp / mov rbp, rsp, a frame load at an rsp offset, leave / ret; the fallthrough jmp is dropped" {
    const gpa = testing.allocator;
    var f = try Func.init(gpa, 2);
    defer f.deinit(gpa);
    try f.blocks[0].insts.append(gpa, .{ .op = .{ .load = .{ .rt = Reg.gp(X.RAX), .mem = Mir.Mem.frame(.{ .slot = 0 }, 0) } }, .line = 3 });
    try f.blocks[0].insts.append(gpa, .{ .op = .{ .jmp = 1 } });
    try f.blocks[1].insts.append(gpa, .{ .op = .ret, .line = 4 });
    var slot_off = [_]u32{8};
    const frame = layoutFrame(16, &slot_off);
    var out: Out = .{};
    defer out.deinit(gpa);
    try encode(gpa, &f, &frame, 2, false, &out);
    try testing.expectEqualSlices(u8, &.{
        0x55, // push rbp
        0x48, 0x89, 0xE5, // mov rbp, rsp
        0x48, 0x83, 0xEC, 0x10, // sub rsp, 16
        0x48, 0x8B, 0x44, 0x24, 0x08, // mov rax, [rsp + 8]
        0xC9, 0xC3, // leave; ret
    }, out.code.items);
    try testing.expectEqual(@as(usize, 3), out.lines.items.len);
    try testing.expectEqual(@as(u32, 8), out.lines.items[1].off);
}

test "encode: a frame past a page is opened a page at a time, touching each" {
    const gpa = testing.allocator;
    var f = try Func.init(gpa, 1);
    defer f.deinit(gpa);
    try f.blocks[0].insts.append(gpa, .{ .op = .ret });
    var slot_off = [_]u32{};
    const frame = layoutFrame(3 * 4096 + 32, &slot_off);
    var out: Out = .{};
    defer out.deinit(gpa);
    try encode(gpa, &f, &frame, Ir.no_line, false, &out);
    const c = out.code.items;
    // mov r11d, 3; the 19-byte loop; jne back over it and itself; sub rsp, 32.
    try testing.expectEqualSlices(u8, &.{ 0x41, 0xBB, 3, 0, 0, 0 }, c[4..10]);
    try testing.expectEqualSlices(u8, &.{ 0x75, 0xEB }, c[29..31]);
    try testing.expectEqualSlices(u8, &.{ 0x48, 0x83, 0xEC, 0x20 }, c[31..35]);
}

test "encode: a safepoint call is keyed by its last byte; callee saves sit below rbp" {
    const gpa = testing.allocator;
    var f = try Func.init(gpa, 1);
    defer f.deinit(gpa);
    try f.blocks[0].insts.append(gpa, .{ .op = .{ .call = .{ .callee = .{ .func = .{ .kind = .user_fn, .name = "g" } } } } });
    try f.blocks[0].insts.append(gpa, .{ .op = .ret });
    var slot_off = [_]u32{};
    var frame = layoutFrame(0, &slot_off);
    frame.saved = Mir.regBit(Reg.gp(X.RBX)) | Mir.regBit(Reg.gp(12));
    var out: Out = .{};
    defer out.deinit(gpa);
    try encode(gpa, &f, &frame, Ir.no_line, false, &out);
    const c = out.code.items;
    // push rbp; mov rbp, rsp; sub rsp, 16; mov [rbp-8], rbx; mov [rbp-16], r12
    try testing.expectEqualSlices(u8, &.{ 0x48, 0x89, 0x5D, 0xF8, 0x4C, 0x89, 0x65, 0xF0 }, c[8..16]);
    try testing.expectEqual(@as(u8, 0xE8), c[16]);
    try testing.expectEqual(@as(u32, 20), out.safepoints.items[0]);
    try testing.expectEqual(@as(u32, 17), out.relocs.items[0].site);
    try testing.expectEqual(@as(i64, -4), out.relocs.items[0].addend);
}

test "encode: a conditional branch to the next block and a jmp become one inverted branch" {
    const gpa = testing.allocator;
    var f = try Func.init(gpa, 3);
    defer f.deinit(gpa);
    try f.blocks[0].insts.append(gpa, .{ .op = .{ .jnz = .{ .rn = Reg.gp(X.RAX), .target = 1 } } });
    try f.blocks[0].insts.append(gpa, .{ .op = .{ .jmp = 2 } });
    try f.blocks[1].insts.append(gpa, .{ .op = .ud2 });
    try f.blocks[2].insts.append(gpa, .{ .op = .ret });
    var slot_off = [_]u32{};
    const frame = layoutFrame(0, &slot_off);
    var out: Out = .{};
    defer out.deinit(gpa);
    try encode(gpa, &f, &frame, Ir.no_line, false, &out);
    // push, mov, test rax, rax; je +2 (over ud2); ud2; leave; ret
    try testing.expectEqualSlices(u8, &.{ 0x55, 0x48, 0x89, 0xE5, 0x48, 0x85, 0xC0, 0x0F, 0x84, 2, 0, 0, 0, 0x0F, 0x0B, 0xC9, 0xC3 }, out.code.items);
}
