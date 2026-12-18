//! The x86-64 ISA module (the interface is `codegen/Isa.zig`): the selector, the encoder
//! and the relocation kinds, plus what the target-independent allocator needs: the
//! registers it may hand out, the scratch register its move resolver uses, and the
//! instructions that move a value between registers and stack slots.
//!
//! rsp and rbp hold the frame. r11 and xmm15 are scratch: the move resolver's, and the
//! encoder's inside one instruction's expansion (a copy, a float compare), which never
//! overlaps a resolver move.

const std = @import("std");
const Mir = @import("../Mir.zig");
const Link = @import("../../../link/Link.zig");
const Target = @import("../../../Target.zig");
pub const Inst = @import("Inst.zig");
pub const Isel = @import("Isel.zig");
pub const Emit = @import("Emit.zig");
pub const Peephole = @import("Peephole.zig");
pub const abi = @import("abi.zig");
const reloc = @import("reloc.zig");
const X = @import("encode.zig");

pub const relocs: Link.Patcher = reloc.patcher;

pub const c_abis = [_]Target.CAbi{.sysv64};

pub const operand_constraints = true;

/// Instructions have any length; this walks the code the encoder writes.
pub fn instCount(code: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < code.len) : (n += 1) i += X.length(code[i..]) orelse return n + 1;
    return n;
}

const Reg = Mir.Reg;

pub const gpr_scratch = Reg.gp(X.R11);
pub const fpr_scratch = Reg.fp(15);

pub const reserved: Mir.RegSet = Mir.regBit(Reg.gp(X.RSP)) | Mir.regBit(Reg.gp(X.RBP)) | Mir.regBit(gpr_scratch) | Mir.regBit(fpr_scratch);

/// Caller-saved first, so a value that crosses no call costs no save; among them the
/// argument registers last, and rax, rdx and rcx, which division, wide multiplies and
/// shifts pin, after them.
const gpr_alloc = [_]Reg{
    Reg.gp(X.R10), Reg.gp(X.R9),  Reg.gp(X.R8), Reg.gp(X.RSI), Reg.gp(X.RDI), Reg.gp(X.RCX), Reg.gp(X.RDX),
    Reg.gp(X.RAX), Reg.gp(X.RBX), Reg.gp(12),   Reg.gp(13),    Reg.gp(14),    Reg.gp(15),
};
const fpr_alloc = [_]Reg{
    Reg.fp(8), Reg.fp(9), Reg.fp(10), Reg.fp(11), Reg.fp(12), Reg.fp(13), Reg.fp(14),
    Reg.fp(7), Reg.fp(6), Reg.fp(5),  Reg.fp(4),  Reg.fp(3),  Reg.fp(2),  Reg.fp(1),
    Reg.fp(0),
};

pub fn allocatable(class: Mir.RegClass) []const Reg {
    return switch (class) {
        .gpr => &gpr_alloc,
        .fpr => &fpr_alloc,
    };
}

/// rbx and r12-r15 (rbp holds the frame). System V saves no xmm register.
pub const callee_saved: Mir.RegSet = blk: {
    var s: Mir.RegSet = Mir.regBit(Reg.gp(X.RBX));
    for (12..16) |n| s |= Mir.regBit(Reg.gp(n));
    break :blk s;
};

pub fn moveScratch(class: Mir.RegClass) Reg {
    return switch (class) {
        .gpr => gpr_scratch,
        .fpr => fpr_scratch,
    };
}

pub fn move(dst: Reg, src: Reg, line: u32) Inst {
    return .{ .op = .{ .mov = .{ .rd = dst, .rn = src } }, .line = line };
}

pub fn jump(target: u32, line: u32) Inst {
    return .{ .op = .{ .jmp = target }, .line = line };
}

pub fn spillLoad(r: Reg, ref: Mir.FrameRef, line: u32) Inst {
    return .{ .op = .{ .load = .{ .rt = r, .mem = Mir.Mem.frame(ref, 0) } }, .line = line };
}

pub fn spillStore(r: Reg, ref: Mir.FrameRef, line: u32) Inst {
    return .{ .op = .{ .store = .{ .rt = r, .mem = Mir.Mem.frame(ref, 0) } }, .line = line };
}

fn codeOf(gpa: std.mem.Allocator, parts: []const X.Code) error{OutOfMemory}![]u8 {
    var n: usize = 0;
    for (parts) |p| n += p.len;
    const code = try gpa.alloc(u8, n);
    var at: usize = 0;
    for (parts) |p| {
        @memcpy(code[at..][0..p.len], p.bytes());
        at += p.len;
    }
    return code;
}

/// The offset of each part's RIP-relative or rel32 field within `codeOf(parts)`.
fn fieldAt(parts: []const X.Code, i: usize) u32 {
    var at: u32 = 0;
    for (parts[0..i]) |p| at += p.len;
    return at + (parts[i].disp_at orelse parts[i].len - 4);
}

/// The fn `__libc_start_main` calls in `main`'s place, with argc in edi and argv in rsi:
/// it stores both in the control block words core reads (#60 T10), then jumps to `main`,
/// so `main` returns straight to libc and keeps toy's no-param convention for calls from
/// toy code. argc is a C int, so its upper half is zeroed first. Caller owns the result.
pub fn entryStub(gpa: std.mem.Allocator, main: Link.SymName) error{OutOfMemory}!Link.FnCode {
    comptime std.debug.assert(Link.argv_off == Link.argc_off + 8);
    const parts = [_]X.Code{
        X.movRR32(X.RDI, X.RDI),
        X.lea(X.R11, .rip),
        X.store(X.RDI, .{ .mem = .{ .base = X.R11 } }, .b8),
        X.store(X.RSI, .{ .mem = .{ .base = X.R11, .disp = 8 } }, .b8),
        X.jmp(0),
    };
    const code = try codeOf(gpa, &parts);
    errdefer gpa.free(code);
    const rels = try gpa.alloc(Link.Reloc, 2);
    errdefer gpa.free(rels);
    const target = try gpa.dupe(u8, main.name);
    errdefer gpa.free(target);
    const name = try gpa.dupe(u8, "_toy_entry");
    rels[0] = .{ .site = fieldAt(&parts, 1), .target = .{ .data = Link.argc_off }, .kind = reloc.of(.pc32), .addend = -4 };
    rels[1] = .{ .site = fieldAt(&parts, 4), .target = .{ .func = .{ .kind = main.kind, .name = target } }, .kind = reloc.of(.rel32), .addend = -4 };
    return .{ .sym = .{ .kind = .builtin, .name = name }, .code = code, .relocs = rels, .literals = &.{} };
}

/// The `_start` a glibc process enters at, as glibc's `sysdeps/x86_64/start.S` writes it
/// (#60 T9): `__libc_start_main(entry, argc, argv, init, fini, rtld_fini, stack_end)`,
/// which calls `exit` with what `main` returns. The kernel leaves argc at `[rsp]` with
/// argv above it, and the dynamic linker's finalizer in rdx. rbp is zeroed, the outermost
/// frame's mark. The stack is realigned to 16 and the pushed rax pads it so that pushing
/// `stack_end` leaves it aligned at the call. Caller owns the result.
pub fn startStub(gpa: std.mem.Allocator, entry: Link.SymName) error{OutOfMemory}!Link.FnCode {
    const parts = [_]X.Code{
        X.zero32(X.RBP),
        X.movRR(X.R9, X.RDX),
        X.pop(X.RSI),
        X.movRR(X.RDX, X.RSP),
        X.andImm8(X.RSP, -16),
        X.push(X.RAX),
        X.push(X.RSP),
        X.zero32(X.R8),
        X.zero32(X.RCX),
        X.lea(X.RDI, .rip),
        X.callRip,
        X.hlt,
    };
    const code = try codeOf(gpa, &parts);
    errdefer gpa.free(code);
    const rels = try gpa.alloc(Link.Reloc, 2);
    var named: usize = 0;
    errdefer {
        for (rels[0..named]) |r| gpa.free(r.target.name().?);
        gpa.free(rels);
    }
    rels[0] = .{ .site = fieldAt(&parts, 9), .target = .{ .func = .{ .kind = entry.kind, .name = try gpa.dupe(u8, entry.name) } }, .kind = reloc.of(.pc32), .addend = -4 };
    named += 1;
    rels[1] = .{ .site = fieldAt(&parts, 10), .target = .{ .import = .{ .kind = .import, .name = try gpa.dupe(u8, "__libc_start_main") } }, .kind = reloc.of(.gotpcrel), .addend = -4 };
    named += 1;
    const name = try gpa.dupe(u8, "_start");
    return .{ .sym = .{ .kind = .builtin, .name = name }, .code = code, .relocs = rels, .literals = &.{} };
}

const testing = std.testing;

test {
    _ = X;
    _ = Inst;
    _ = Isel;
    _ = Emit;
    _ = abi;
    _ = reloc;
}

test "the entry stub stores argc and argv, then jumps to main; _start calls libc through the GOT" {
    const gpa = testing.allocator;
    var e = try entryStub(gpa, .{ .kind = .user_fn, .name = "main" });
    defer e.deinit(gpa);
    try testing.expectEqual(@as(usize, 5), instCount(e.code));
    try testing.expectEqual(@as(u8, 0xE9), e.code[e.code.len - 5]);
    try testing.expectEqual(e.code.len - 4, e.relocs[1].site);

    var s = try startStub(gpa, .{ .kind = .builtin, .name = "_toy_entry" });
    defer s.deinit(gpa);
    try testing.expectEqual(@as(usize, 12), instCount(s.code));
    try testing.expectEqual(@as(u8, 0xF4), s.code[s.code.len - 1]);
    // call [rip + GOT]: FF 15 then the field.
    try testing.expectEqualSlices(u8, &.{ 0xFF, 0x15 }, s.code[s.relocs[1].site - 2 ..][0..2]);
    try testing.expectEqualSlices(u8, &.{ 0x48, 0x8D, 0x3D }, s.code[s.relocs[0].site - 3 ..][0..3]);
}

const Ir = @import("../../../ir/Ir.zig");
const Type = @import("../../../types.zig").Type;
const Diagnostic = @import("../../../diagnostics/Diagnostic.zig").Diagnostic;
const lowerMir = @import("../../CodegenMir.zig").CodegenMir(@This()).lowerMir;

fn lowerOk(gpa: std.mem.Allocator, func: *const Ir.Function) !Link.FnCode {
    var diags: std.ArrayList(Diagnostic) = .empty;
    defer diags.deinit(gpa);
    var fc = try lowerMir(gpa, func, &.{}, &.{}, .sysv64, false, false, &diags);
    errdefer fc.deinit(gpa);
    try testing.expectEqual(@as(usize, 0), diags.items.len);
    return fc;
}

fn has(fc: Link.FnCode, bytes: []const u8) bool {
    return std.mem.indexOf(u8, fc.code, bytes) != null;
}

/// `fn f(a: T, b: T) -> T { ret a op b }`, both params in slots; `op` may be any binary
/// op, or `.call` for `g(); ret a`.
fn binFn(gpa: std.mem.Allocator, ty: Type, op: std.meta.Tag(Ir.Op)) !Ir.Function {
    const values = try gpa.alloc(Ir.ValueDef, 5);
    values[0] = .{ .type = Type.int };
    values[1] = .{ .type = ty };
    values[2] = .{ .type = Type.int };
    values[3] = .{ .type = ty };
    values[4] = .{ .type = if (op == .fcvtzs) Type.int else ty };
    const slots = try gpa.alloc(Ir.Slot, 2);
    for (slots) |*sl| sl.* = .{ .type = ty };
    const instrs = try gpa.alloc(Ir.Instr, 5);
    instrs[0] = .{ .result = 0, .op = .{ .slot_addr = 0 }, .line = 1 };
    instrs[1] = .{ .result = 1, .op = .{ .load = .{ .addr = 0, .ty = ty } }, .line = 1 };
    instrs[2] = .{ .result = 2, .op = .{ .slot_addr = 1 }, .line = 1 };
    instrs[3] = .{ .result = 3, .op = .{ .load = .{ .addr = 2, .ty = ty } }, .line = 1 };
    const bin: Ir.Bin = .{ .lhs = 1, .rhs = 3 };
    instrs[4] = .{ .result = 4, .line = 2, .op = switch (op) {
        .sdiv => .{ .sdiv = bin },
        .umod => .{ .umod = bin },
        .shl => .{ .shl = bin },
        .ashr => .{ .ashr = bin },
        .fcvtzs => .{ .fcvtzs = 1 },
        .call => .{ .call = .{ .callee = .{ .kind = .user_fn, .name = "g" }, .args = try gpa.alloc(Ir.Operand, 0), .ret_slot = Ir.none_slot } },
        else => .{ .add = bin },
    } };
    var ret: Ir.ValueId = 4;
    if (op == .call) {
        instrs[4].result = Ir.none_value;
        ret = 1;
    }
    const blocks = try gpa.alloc(Ir.Block, 1);
    blocks[0] = .{ .params = try gpa.alloc(Ir.ValueId, 0), .instrs = instrs, .term = .{ .ret = .{ .value = ret } }, .term_line = 2 };
    const params = try gpa.alloc(Ir.SlotId, 2);
    params[0] = 0;
    params[1] = 1;
    return .{
        .name = .{ .kind = .user_fn, .name = "f" },
        .params = params,
        .ret_type = if (op == .fcvtzs) Type.int else ty,
        .slots = slots,
        .values = values,
        .blocks = blocks,
        .entry = 0,
        .exit = 0,
        .line = 0,
    };
}

test "mir: a fn lowers with the rbp frame record, its params stored from rdi and rsi, its lines kept" {
    const gpa = testing.allocator;
    var func = try binFn(gpa, Type.int, .add);
    defer func.deinit(gpa);
    var fc = try lowerOk(gpa, &func);
    defer fc.deinit(gpa);
    // push rbp; mov rbp, rsp; sub rsp, 16; mov [rsp], rdi; mov [rsp + 8], rsi
    try testing.expectEqualSlices(u8, &.{ 0x55, 0x48, 0x89, 0xE5, 0x48, 0x83, 0xEC, 0x10, 0x48, 0x89, 0x3C, 0x24, 0x48, 0x89, 0x74, 0x24, 0x08 }, fc.code[0..17]);
    try testing.expectEqualSlices(u8, &.{ 0xC9, 0xC3 }, fc.code[fc.code.len - 2 ..]);
    try testing.expectEqual(@as(u32, 0), fc.lines[0].line);
    try testing.expectEqual(@as(u32, 2), fc.lines[fc.lines.len - 1].line);
}

test "mir: a signed divide sign-extends into rdx and takes a divisor of -1 apart instead of trapping" {
    const gpa = testing.allocator;
    var func = try binFn(gpa, Type.int, .sdiv);
    defer func.deinit(gpa);
    var fc = try lowerOk(gpa, &func);
    defer fc.deinit(gpa);
    try testing.expect(has(fc, &.{ 0x48, 0x99 }));
    // je over `idiv r; jmp`, then the -1 path: neg rax; xor edx, edx.
    try testing.expect(has(fc, &.{ 0x74, 0x05 }));
    try testing.expect(has(fc, &.{ 0xEB, 0x05, 0x48, 0xF7, 0xD8, 0x31, 0xD2 }));
}

test "mir: an unsigned remainder zeroes rdx, divides and reads rdx" {
    const gpa = testing.allocator;
    var func = try binFn(gpa, Type.int, .umod);
    defer func.deinit(gpa);
    var fc = try lowerOk(gpa, &func);
    defer fc.deinit(gpa);
    try testing.expect(has(fc, &.{ 0xBA, 0, 0, 0, 0 }));
    try testing.expect(!has(fc, &.{ 0x48, 0x99 }));
}

test "mir: a shift by a register goes through cl and a cmov gives 0 or the sign fill past the width" {
    const gpa = testing.allocator;
    for ([_]std.meta.Tag(Ir.Op){ .shl, .ashr }) |op| {
        var func = try binFn(gpa, Type.int, op);
        defer func.deinit(gpa);
        var fc = try lowerOk(gpa, &func);
        defer fc.deinit(gpa);
        const ext: u8 = if (op == .shl) 4 else 7;
        var found = false;
        for (0..fc.code.len - 2) |i| {
            if (fc.code[i + 1] == 0xD3 and (fc.code[i + 2] >> 3) & 7 == ext and fc.code[i + 2] >> 6 == 3) found = true;
        }
        try testing.expect(found);
        // cmp amt, 64 then cmovb.
        var cmp = false;
        for (0..fc.code.len - 3) |i| {
            if (fc.code[i + 1] == 0x83 and (fc.code[i + 2] >> 3) & 7 == 7 and fc.code[i + 3] == 64) cmp = true;
        }
        try testing.expect(cmp);
        try testing.expect(has(fc, &.{ 0x0F, 0x42 }));
    }
}

test "mir: float to int checks cvttsd2si's INT_MIN for NaN and a positive overflow" {
    const gpa = testing.allocator;
    var func = try binFn(gpa, Type.float, .fcvtzs);
    defer func.deinit(gpa);
    var fc = try lowerOk(gpa, &func);
    defer fc.deinit(gpa);
    try testing.expect(has(fc, &.{ 0xF2, 0x48, 0x0F, 0x2C }) or has(fc, &.{ 0xF2, 0x49, 0x0F, 0x2C }) or has(fc, &.{ 0xF2, 0x4C, 0x0F, 0x2C }) or has(fc, &.{ 0xF2, 0x4D, 0x0F, 0x2C }));
    // jno and jbe (keep INT_MIN) skip the whole fix-up, as the jmp after `sub rd, 1`
    // does; jp lands on the NaN zeroing, the fix-up's last instruction.
    const jno = shortJump(fc.code, 0x71).?;
    const jbe = shortJump(fc.code, 0x76).?;
    const jp = shortJump(fc.code, 0x7A).?;
    const jmp = shortJump(fc.code, 0xEB).?;
    try testing.expectEqual(jno, jbe);
    try testing.expectEqual(jno, jmp);
    try testing.expectEqual(jno, jp + X.length(fc.code[jp..]).?);
    try testing.expect(fc.code[jp] == 0x31 or fc.code[jp + 1] == 0x31);
}

/// The target of the one short jump with `opcode` that starts an instruction in `code`,
/// so an opcode byte inside another instruction's operands never matches.
fn shortJump(code: []const u8, opcode: u8) ?usize {
    var found: ?usize = null;
    var off: usize = 0;
    while (off < code.len) {
        const n = X.length(code[off..]) orelse return null;
        if (n == 2 and code[off] == opcode) {
            if (found != null) return null;
            found = @intCast(@as(isize, @intCast(off + 2)) + @as(i8, @bitCast(code[off + 1])));
        }
        off += n;
    }
    return found;
}

test "mir: a reference live across a safepoint call keys its stack-map row at the call's last byte" {
    const gpa = testing.allocator;
    var func = try binFn(gpa, Type.rawptr, .call);
    defer func.deinit(gpa);
    var fc = try lowerOk(gpa, &func);
    defer fc.deinit(gpa);
    var rows: Link.SafepointRows = .{ .bytes = fc.safepoint_maps };
    const row = rows.next().?;
    try testing.expectEqual(@as(u8, 0xE8), fc.code[row.code_off - 4]);
    try testing.expectEqual(fc.relocs[0].site, row.code_off - 3);
}

test "instCount walks the variable-length code the encoder writes" {
    const gpa = testing.allocator;
    var func = try binFn(gpa, Type.int, .sdiv);
    defer func.deinit(gpa);
    var fc = try lowerOk(gpa, &func);
    defer fc.deinit(gpa);
    var n: usize = 0;
    var i: usize = 0;
    while (i < fc.code.len) : (n += 1) i += X.length(fc.code[i..]).?;
    try testing.expectEqual(fc.code.len, i);
    try testing.expectEqual(n, instCount(fc.code));
}
