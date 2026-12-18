//! An x86-64 MIR instruction: one target operation over `Mir.Reg`s, plus its source line.
//! Most ops are one machine instruction. x86 is two-address, so an op that overwrites its
//! first source states that as a tied def (`Mir.Operand.Constraint`), and the operands
//! x86 pins (a shift count in cl, a divide or wide multiply in rdx:rax) as fixed ones;
//! linear scan honours both. The divide reads rdx, which `cqo` writes as its own op, so
//! the divisor stays out of rdx from `cqo` on. `copy`, the signed divide, the float
//! compare and the float-to-int conversion expand into a few instructions, using only
//! r11 and xmm15 (`x86_64.zig`).

const std = @import("std");
const Mir = @import("../Mir.zig");
const Ir = @import("../../../ir/Ir.zig");
const X = @import("encode.zig");

const Reg = Mir.Reg;
const Mem = Mir.Mem;
const Inst = @This();

op: Op,
line: u32 = Ir.no_line,

pub const Cond = X.Cond;

pub const AluOp = enum { add, sub, imul, @"and", @"or", xor };
pub const UnaryOp = enum { neg, not };
pub const Shift = X.Shift;
pub const FpAluOp = X.FpOp;
/// `si2f`: int to float, `f2si`: float to int, saturating with NaN to 0, `f2f`: between
/// the float widths; the float side's width is in `single`.
pub const CvtOp = enum { si2f, f2si, f2f };
pub const Size = X.Width;

pub const SymTarget = union(enum) {
    cstr: u64,
    /// Borrowed from the IR, which outlives the MIR.
    func: Ir.SymName,
    /// A byte offset into the image's zero-fill bss.
    data: u32,
};

pub const Callee = union(enum) {
    func: Ir.SymName,
    /// A dynamic symbol, called through its GOT slot.
    import: []const u8,
    reg: Reg,
};

const rax = Reg.gp(X.RAX);
const rdx = Reg.gp(X.RDX);
const rcx = Reg.gp(X.RCX);

pub const Op = union(enum) {
    mov_imm: struct { rd: Reg, imm: i64 },
    /// A copy between any two registers; across files it moves the raw bits. `single`
    /// moves a float32: FP to FP zeroes the upper bits, FP to GPR zero-extends.
    mov: struct { rd: Reg, rn: Reg, single: bool = false },
    /// rd = rn op rm; rd is tied to rn.
    alu: struct { op: AluOp, rd: Reg, rn: Reg, rm: Reg },
    /// rd = rn shifted by the count in `amt`, which is fixed to rcx; rd is tied to rn.
    shift: struct { op: Shift, rd: Reg, rn: Reg, amt: Reg },
    shift_imm: struct { op: Shift, rd: Reg, rn: Reg, amt: u6 },
    unary: struct { op: UnaryOp, rd: Reg, rn: Reg },
    /// rd = the low bytes of rn, extended.
    ext: struct { op: X.Ext, rd: Reg, rn: Reg },
    cmp: struct { rn: Reg, rm: Reg },
    cmp_imm: struct { rn: Reg, imm: i32 },
    /// rd = cond ? 1 : 0.
    setcc: struct { rd: Reg, cond: Cond },
    /// rd = cond ? rm : rn; rd is tied to rn.
    cmov: struct { cond: Cond, rd: Reg, rn: Reg, rm: Reg },
    /// hi (rdx) = the sign of lo (rax), `cqo`.
    cqo: struct { lo: Reg, hi: Reg },
    /// q (rax), r (rdx) = the quotient and remainder of hi:lo (rdx:rax) by `rhs`. Signed, a
    /// divisor of -1 gives the negated dividend and 0 rather than `idiv`'s trap on
    /// `INT_MIN / -1`.
    div: struct { signed: bool, lo: Reg, hi: Reg, rhs: Reg, q: Reg, r: Reg },
    /// hi (rdx), lo_out (rax) = lo (rax) * rhs, unsigned.
    mulw: struct { lo: Reg, rhs: Reg, hi: Reg, lo_out: Reg },
    /// rd = rn op rm; rd is tied to rn.
    fp_alu: struct { op: FpAluOp, rd: Reg, rn: Reg, rm: Reg, single: bool },
    /// The flags of an unordered compare of rn with rm.
    ucomi: struct { rn: Reg, rm: Reg, single: bool },
    /// rd = whether the last `ucomi` found its operands equal (`ne` false) or not: an
    /// unordered result is unequal.
    fset_eq: struct { rd: Reg, ne: bool },
    cvt: struct { op: CvtOp, rd: Reg, rn: Reg, single: bool },
    load: struct { rt: Reg, mem: Mem, size: Size = .b8, signed: bool = false },
    store: struct { rt: Reg, mem: Mem, size: Size = .b8 },
    /// rd = the address of `mem`.
    addr: struct { rd: Reg, mem: Mem },
    /// `size` bytes, rounded up to whole words, with no branch in between.
    copy: struct { dst: Mem, src: Mem, size: u32 },
    sym_addr: struct { rd: Reg, target: SymTarget },
    /// rd = the runtime address of the first byte of the text (`Ir.Op.text_base`).
    text_base: Reg,
    /// rd = this fn's frame record, rbp (`Ir.Op.frame_addr`).
    frame_addr: Reg,
    /// Reads the physical registers in `uses`, writes those in `defs`, clobbers every
    /// caller-saved register. A safepoint unless the callee is known never to reach the
    /// collector.
    call: struct {
        callee: Callee,
        uses: Mir.RegSet = 0,
        defs: Mir.RegSet = 0,
        safepoint: bool = true,
    },
    /// Holds a value live to here without reading it (`Operand.Kind.keep`). Encodes to
    /// nothing; the allocator drops it.
    keep: Reg,
    ud2,
    /// Where a loop back edge polls for a pending safepoint (#83). Encodes to nothing.
    safepoint_poll,
    jmp: u32,
    /// Jump when `rn` is not 0.
    jnz: struct { rn: Reg, target: u32 },
    /// The epilogue and `ret`.
    ret,
};

/// The registers a call may overwrite under System V: rax, rcx, rdx, rsi, rdi, r8-r11 and
/// every xmm register.
pub const caller_saved: Mir.RegSet = blk: {
    var s: Mir.RegSet = 0;
    for ([_]u32{ 0, 1, 2, 6, 7, 8, 9, 10, 11 }) |n| s |= Mir.regBit(Reg.gp(n));
    for (0..16) |n| s |= Mir.regBit(Reg.fp(n));
    break :blk s;
};

pub fn callRegs(inst: Inst) ?Mir.CallRegs {
    return switch (inst.op) {
        .call => |c| .{ .uses = c.uses, .defs = c.defs, .clobbers = caller_saved, .safepoint = c.safepoint },
        else => null,
    };
}

pub fn branchTarget(inst: Inst) ?u32 {
    return switch (inst.op) {
        .jmp => |t| t,
        .jnz => |c| c.target,
        else => null,
    };
}

pub fn setBranchTarget(inst: *Inst, target: u32) void {
    switch (inst.op) {
        .jmp => |*t| t.* = target,
        .jnz => |*c| c.target = target,
        else => unreachable,
    }
}

pub fn copyRegs(inst: Inst) ?struct { dst: Reg, src: Reg } {
    return switch (inst.op) {
        .mov => |m| if (m.single) null else .{ .dst = m.rd, .src = m.rn },
        else => null,
    };
}

pub fn operands(inst: *Inst, buf: *[Mir.max_operands]Mir.Operand) []Mir.Operand {
    var n: usize = 0;
    const B = struct {
        fn add(b: *[Mir.max_operands]Mir.Operand, len: *usize, r: *Reg, kind: Mir.Operand.Kind) void {
            addC(b, len, r, kind, .none);
        }
        fn addC(b: *[Mir.max_operands]Mir.Operand, len: *usize, r: *Reg, kind: Mir.Operand.Kind, c: Mir.Operand.Constraint) void {
            b[len.*] = .{ .reg = r, .kind = kind, .constraint = c };
            len.* += 1;
        }
        fn mem(b: *[Mir.max_operands]Mir.Operand, len: *usize, m: *Mem) void {
            switch (m.base) {
                .reg => |*r| add(b, len, r, .use),
                .frame => {},
            }
        }
        /// `rd = rn op rm` with rd tied to rn (operand 0).
        fn tied(b: *[Mir.max_operands]Mir.Operand, len: *usize, rd: *Reg, rn: *Reg, rm: ?*Reg) void {
            add(b, len, rn, .use);
            if (rm) |r| add(b, len, r, .use);
            addC(b, len, rd, .def, .{ .tied = 0 });
        }
    };
    switch (inst.op) {
        .mov_imm => |*o| B.add(buf, &n, &o.rd, .def),
        .mov => |*o| {
            B.add(buf, &n, &o.rn, .use);
            B.add(buf, &n, &o.rd, .def);
        },
        .alu => |*o| B.tied(buf, &n, &o.rd, &o.rn, &o.rm),
        .shift => |*o| {
            B.add(buf, &n, &o.rn, .use);
            B.addC(buf, &n, &o.amt, .use, .{ .fixed = rcx });
            B.addC(buf, &n, &o.rd, .def, .{ .tied = 0 });
        },
        .shift_imm => |*o| B.tied(buf, &n, &o.rd, &o.rn, null),
        .unary => |*o| B.tied(buf, &n, &o.rd, &o.rn, null),
        .ext => |*o| {
            B.add(buf, &n, &o.rn, .use);
            B.add(buf, &n, &o.rd, .def);
        },
        .cmp => |*o| {
            B.add(buf, &n, &o.rn, .use);
            B.add(buf, &n, &o.rm, .use);
        },
        .cmp_imm => |*o| B.add(buf, &n, &o.rn, .use),
        .setcc => |*o| B.add(buf, &n, &o.rd, .def),
        .cmov => |*o| B.tied(buf, &n, &o.rd, &o.rn, &o.rm),
        .cqo => |*o| {
            B.addC(buf, &n, &o.lo, .use, .{ .fixed = rax });
            B.addC(buf, &n, &o.hi, .def, .{ .fixed = rdx });
        },
        .div => |*o| {
            B.addC(buf, &n, &o.lo, .use, .{ .fixed = rax });
            B.addC(buf, &n, &o.hi, .use, .{ .fixed = rdx });
            B.add(buf, &n, &o.rhs, .use);
            B.addC(buf, &n, &o.q, .def, .{ .fixed = rax });
            B.addC(buf, &n, &o.r, .def, .{ .fixed = rdx });
        },
        .mulw => |*o| {
            B.addC(buf, &n, &o.lo, .use, .{ .fixed = rax });
            B.add(buf, &n, &o.rhs, .use);
            B.addC(buf, &n, &o.hi, .def, .{ .fixed = rdx });
            B.addC(buf, &n, &o.lo_out, .def, .{ .fixed = rax });
        },
        .fp_alu => |*o| B.tied(buf, &n, &o.rd, &o.rn, &o.rm),
        .ucomi => |*o| {
            B.add(buf, &n, &o.rn, .use);
            B.add(buf, &n, &o.rm, .use);
        },
        .fset_eq => |*o| B.add(buf, &n, &o.rd, .def),
        .cvt => |*o| {
            B.add(buf, &n, &o.rn, .use);
            B.add(buf, &n, &o.rd, .def);
        },
        .load => |*o| {
            B.mem(buf, &n, &o.mem);
            B.add(buf, &n, &o.rt, .def);
        },
        .store => |*o| {
            B.add(buf, &n, &o.rt, .use);
            B.mem(buf, &n, &o.mem);
        },
        .addr => |*o| {
            B.mem(buf, &n, &o.mem);
            B.add(buf, &n, &o.rd, .def);
        },
        .copy => |*o| {
            B.mem(buf, &n, &o.dst);
            B.mem(buf, &n, &o.src);
        },
        .sym_addr => |*o| B.add(buf, &n, &o.rd, .def),
        .text_base => |*r| B.add(buf, &n, r, .def),
        .frame_addr => |*r| B.add(buf, &n, r, .def),
        .call => |*o| switch (o.callee) {
            .reg => |*r| B.add(buf, &n, r, .use),
            .func, .import => {},
        },
        .jnz => |*o| B.add(buf, &n, &o.rn, .use),
        .keep => |*r| B.add(buf, &n, r, .keep),
        .ud2, .safepoint_poll, .jmp, .ret => {},
    }
    return buf[0..n];
}

test "operands: a two-address op ties its def to its first use, a shift fixes its count to rcx" {
    var buf: [Mir.max_operands]Mir.Operand = undefined;
    var add: Inst = .{ .op = .{ .alu = .{ .op = .add, .rd = Reg.virt(2), .rn = Reg.virt(0), .rm = Reg.virt(1) } } };
    const ops = add.operands(&buf);
    try std.testing.expectEqual(@as(usize, 3), ops.len);
    try std.testing.expectEqual(Reg.virt(0), ops[0].reg.*);
    try std.testing.expectEqual(Mir.Operand.Constraint{ .tied = 0 }, ops[2].constraint);

    var sh: Inst = .{ .op = .{ .shift = .{ .op = .shl, .rd = Reg.virt(2), .rn = Reg.virt(0), .amt = Reg.virt(1) } } };
    const sops = sh.operands(&buf);
    try std.testing.expectEqual(Mir.Operand.Constraint{ .fixed = rcx }, sops[1].constraint);
    try std.testing.expectEqual(Mir.Operand.Constraint{ .tied = 0 }, sops[2].constraint);

    var d: Inst = .{ .op = .{ .div = .{ .signed = true, .lo = Reg.virt(0), .hi = Reg.virt(1), .rhs = Reg.virt(3), .q = Reg.virt(4), .r = Reg.virt(5) } } };
    const dops = d.operands(&buf);
    try std.testing.expectEqual(@as(usize, 5), dops.len);
    try std.testing.expectEqual(Mir.Operand.Constraint{ .fixed = rdx }, dops[4].constraint);
    try std.testing.expect(caller_saved & Mir.regBit(Reg.gp(X.RBX)) == 0);
    try std.testing.expect(caller_saved & Mir.regBit(Reg.fp(15)) != 0);
}
