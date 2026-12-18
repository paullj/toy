//! Pure x86-64 instruction encoders: each returns one instruction's bytes (`Code`), with
//! no IO and no allocation. Only the subset the selector and the stubs use is here:
//! REX, ModRM and SIB with disp8/disp32 or RIP-relative operands, imm8/imm32/imm64.
//!
//! Registers are hardware numbers 0-15 in either file. A RIP-relative operand encodes a
//! zero disp32 and reports its offset in `Code.disp_at`, where a relocation patches it.
//!
//! The expected bytes in the tests are `clang -target x86_64-linux-gnu` output, read back
//! with `objdump -d`.

const std = @import("std");

pub const RAX: u4 = 0;
pub const RCX: u4 = 1;
pub const RDX: u4 = 2;
pub const RBX: u4 = 3;
pub const RSP: u4 = 4;
pub const RBP: u4 = 5;
pub const RSI: u4 = 6;
pub const RDI: u4 = 7;
pub const R8: u4 = 8;
pub const R9: u4 = 9;
pub const R10: u4 = 10;
pub const R11: u4 = 11;

/// A condition code, as the low nibble of `jcc`, `setcc` and `cmovcc`. Flipping bit 0
/// inverts it.
pub const Cond = enum(u4) { o, no, b, ae, e, ne, be, a, s, ns, p, np, l, ge, le, g };

pub fn invert(c: Cond) Cond {
    return @enumFromInt(@intFromEnum(c) ^ 1);
}

/// The /digit of a group-1 ALU op (`81 /n`, `83 /n`) and, shifted left by 3, the opcode of
/// its `r/m, reg` form (`01`, `09`, ...).
pub const Alu = enum(u3) { add = 0, @"or" = 1, @"and" = 4, sub = 5, xor = 6, cmp = 7 };

/// The /digit of a group-2 shift.
pub const Shift = enum(u3) { shl = 4, shr = 5, sar = 7 };

/// One instruction, at most 15 bytes.
pub const Code = struct {
    b: [15]u8 = undefined,
    len: u8 = 0,
    /// Where a RIP-relative disp32 sits, for its relocation.
    disp_at: ?u8 = null,

    pub fn bytes(c: *const Code) []const u8 {
        return c.b[0..c.len];
    }

    fn put(c: *Code, x: u8) void {
        c.b[c.len] = x;
        c.len += 1;
    }

    fn putInt(c: *Code, comptime T: type, x: T) void {
        std.mem.writeInt(T, c.b[c.len..][0..@sizeOf(T)], x, .little);
        c.len += @sizeOf(T);
    }
};

/// `[base + disp]`.
pub const Mem = struct { base: u4, disp: i32 = 0 };

/// The r/m operand: a register, memory, or `[rip + disp32]`.
pub const Rm = union(enum) {
    reg: u4,
    mem: Mem,
    rip,

    fn low(rm: Rm) u4 {
        return switch (rm) {
            .reg => |r| r,
            .mem => |m| m.base,
            .rip => 0,
        };
    }
};

const Form = struct {
    /// A legacy prefix (66, F2 or F3), which goes before REX.
    prefix: ?u8 = null,
    w: bool = false,
    /// A byte register is named: spl, bpl, sil and dil need a REX prefix, even an empty
    /// one, where they would otherwise mean ah, ch, dh and bh.
    byte: bool = false,
};

/// `opcode` with ModRM `reg` (a register or a /digit) and `rm`.
fn rmForm(f: Form, opcode: []const u8, reg: u4, rm: Rm) Code {
    var c: Code = .{};
    if (f.prefix) |p| c.put(p);
    var rex: u8 = 0;
    if (f.w) rex |= 8;
    if (reg >= 8) rex |= 4;
    if (rm != .rip and rm.low() >= 8) rex |= 1;
    const byte_low = f.byte and ((reg >= 4 and reg < 8) or (rm == .reg and rm.reg >= 4 and rm.reg < 8));
    if (rex != 0 or byte_low) c.put(0x40 | rex);
    for (opcode) |o| c.put(o);
    const r3: u8 = @as(u8, reg & 7) << 3;
    switch (rm) {
        .reg => |r| c.put(0xC0 | r3 | (r & 7)),
        .rip => {
            c.put(r3 | 5);
            c.disp_at = c.len;
            c.putInt(i32, 0);
        },
        .mem => |m| {
            const b3: u8 = m.base & 7;
            // rbp and r13 as a base with no displacement would mean RIP-relative, so they
            // take a zero disp8.
            const mod: u8 = if (m.disp == 0 and b3 != 5) 0 else if (std.math.cast(i8, m.disp) != null) 1 else 2;
            c.put(mod << 6 | r3 | b3);
            // rsp and r12 as a base need a SIB byte: no index, that base.
            if (b3 == 4) c.put(0x24);
            switch (mod) {
                1 => c.putInt(i8, @intCast(m.disp)),
                2 => c.putInt(i32, m.disp),
                else => {},
            }
        },
    }
    return c;
}

fn withImm(c: Code, comptime T: type, imm: T) Code {
    var out = c;
    out.putInt(T, imm);
    return out;
}

fn plain(bs: []const u8) Code {
    var c: Code = .{};
    for (bs) |x| c.put(x);
    return c;
}

/// `opcode + reg` with an optional REX.W.
fn regInOpcode(w: bool, opcode: u8, r: u4) Code {
    var c: Code = .{};
    const rex: u8 = (if (w) @as(u8, 8) else 0) | (if (r >= 8) @as(u8, 1) else 0);
    if (rex != 0) c.put(0x40 | rex);
    c.put(opcode + (r & 7));
    return c;
}

/// mov dst, src (64-bit).
pub fn movRR(dst: u4, src: u4) Code {
    return rmForm(.{ .w = true }, &.{0x89}, src, .{ .reg = dst });
}

/// mov dst32, src32: the low half, zero-extended.
pub fn movRR32(dst: u4, src: u4) Code {
    return rmForm(.{}, &.{0x89}, src, .{ .reg = dst });
}

/// The shortest move of `imm` into `r`: a zero-extending `mov r32, imm32`, a
/// sign-extending `mov r64, simm32`, or `movabs`. Never `xor`, which would write the flags
/// a following `setcc` or `cmov` reads.
pub fn movImm(r: u4, imm: i64) Code {
    if (imm >= 0 and imm <= std.math.maxInt(u32)) return withImm(regInOpcode(false, 0xB8, r), u32, @intCast(imm));
    if (std.math.cast(i32, imm)) |v| return withImm(rmForm(.{ .w = true }, &.{0xC7}, 0, .{ .reg = r }), i32, v);
    return withImm(regInOpcode(true, 0xB8, r), i64, imm);
}

pub const Width = enum { b1, b2, b4, b8 };

/// A load of `width` bytes into a GPR: zero-extended, or sign-extended when `signed`.
pub fn load(r: u4, m: Rm, width: Width, signed: bool) Code {
    return switch (width) {
        .b8 => rmForm(.{ .w = true }, &.{0x8B}, r, m),
        .b4 => if (signed) rmForm(.{ .w = true }, &.{0x63}, r, m) else rmForm(.{}, &.{0x8B}, r, m),
        .b2 => if (signed) rmForm(.{ .w = true }, &.{ 0x0F, 0xBF }, r, m) else rmForm(.{}, &.{ 0x0F, 0xB7 }, r, m),
        .b1 => if (signed) rmForm(.{ .w = true }, &.{ 0x0F, 0xBE }, r, m) else rmForm(.{}, &.{ 0x0F, 0xB6 }, r, m),
    };
}

/// A store of the low `width` bytes of a GPR.
pub fn store(r: u4, m: Rm, width: Width) Code {
    return switch (width) {
        .b8 => rmForm(.{ .w = true }, &.{0x89}, r, m),
        .b4 => rmForm(.{}, &.{0x89}, r, m),
        .b2 => rmForm(.{ .prefix = 0x66 }, &.{0x89}, r, m),
        .b1 => rmForm(.{ .byte = true }, &.{0x88}, r, m),
    };
}

/// mov qword [m], simm32.
pub fn storeImm32(m: Rm, imm: i32) Code {
    return withImm(rmForm(.{ .w = true }, &.{0xC7}, 0, m), i32, imm);
}

pub fn lea(r: u4, m: Rm) Code {
    return rmForm(.{ .w = true }, &.{0x8D}, r, m);
}

pub const Ext = enum { sxtb, sxth, sxtw, uxtb, uxth, uxtw };

/// Extend the low byte, half or word of `src` into `dst`.
pub fn ext(op: Ext, dst: u4, src: u4) Code {
    const rm: Rm = .{ .reg = src };
    return switch (op) {
        .sxtb => rmForm(.{ .w = true, .byte = true }, &.{ 0x0F, 0xBE }, dst, rm),
        .sxth => rmForm(.{ .w = true }, &.{ 0x0F, 0xBF }, dst, rm),
        .sxtw => rmForm(.{ .w = true }, &.{0x63}, dst, rm),
        .uxtb => rmForm(.{ .byte = true }, &.{ 0x0F, 0xB6 }, dst, rm),
        .uxth => rmForm(.{}, &.{ 0x0F, 0xB7 }, dst, rm),
        .uxtw => movRR32(dst, src),
    };
}

/// op dst, src (64-bit): `dst = dst op src`, or the flags of `dst - src` for `cmp`.
pub fn alu(op: Alu, dst: u4, src: u4) Code {
    return rmForm(.{ .w = true }, &.{@as(u8, @intFromEnum(op)) << 3 | 1}, src, .{ .reg = dst });
}

/// op dst, simm32, with the imm8 form where it fits.
pub fn aluImm(op: Alu, dst: u4, imm: i32) Code {
    if (std.math.cast(i8, imm)) |v| return withImm(rmForm(.{ .w = true }, &.{0x83}, @intFromEnum(op), .{ .reg = dst }), i8, v);
    return withImm(rmForm(.{ .w = true }, &.{0x81}, @intFromEnum(op), .{ .reg = dst }), i32, imm);
}

pub fn subRspImm(imm: i32) Code {
    return aluImm(.sub, RSP, imm);
}

pub fn testRR(a: u4, b: u4) Code {
    return rmForm(.{ .w = true }, &.{0x85}, b, .{ .reg = a });
}

/// imul dst, src (64-bit, truncating); OF and CF say whether the signed product overflowed.
pub fn imul(dst: u4, src: u4) Code {
    return rmForm(.{ .w = true }, &.{ 0x0F, 0xAF }, dst, .{ .reg = src });
}

/// The one-operand group-3 forms on `r`: `not` 2, `neg` 3, `mul` 4, `div` 6, `idiv` 7.
fn group3(digit: u3, r: u4) Code {
    return rmForm(.{ .w = true }, &.{0xF7}, digit, .{ .reg = r });
}

pub fn not(r: u4) Code {
    return group3(2, r);
}
pub fn neg(r: u4) Code {
    return group3(3, r);
}
/// rdx:rax = rax * r, unsigned; CF and OF say whether rdx is not 0.
pub fn mul(r: u4) Code {
    return group3(4, r);
}
pub fn div(r: u4) Code {
    return group3(6, r);
}
pub fn idiv(r: u4) Code {
    return group3(7, r);
}
pub const cqo = plain(&.{ 0x48, 0x99 });

/// shift r by cl.
pub fn shiftCl(op: Shift, r: u4) Code {
    return rmForm(.{ .w = true }, &.{0xD3}, @intFromEnum(op), .{ .reg = r });
}

pub fn shiftImm(op: Shift, r: u4, amt: u6) Code {
    return withImm(rmForm(.{ .w = true }, &.{0xC1}, @intFromEnum(op), .{ .reg = r }), u8, amt);
}

/// setcc on the low byte of `r`.
pub fn setcc(cond: Cond, r: u4) Code {
    return rmForm(.{ .byte = true }, &.{ 0x0F, 0x90 | @as(u8, @intFromEnum(cond)) }, 0, .{ .reg = r });
}

/// and dst8, src8.
pub fn andByte(dst: u4, src: u4) Code {
    return rmForm(.{ .byte = true }, &.{0x20}, src, .{ .reg = dst });
}

/// or dst8, src8.
pub fn orByte(dst: u4, src: u4) Code {
    return rmForm(.{ .byte = true }, &.{0x08}, src, .{ .reg = dst });
}

/// cmovcc dst, src (64-bit).
pub fn cmov(cond: Cond, dst: u4, src: u4) Code {
    return rmForm(.{ .w = true }, &.{ 0x0F, 0x40 | @as(u8, @intFromEnum(cond)) }, dst, .{ .reg = src });
}

/// jmp rel32; the displacement is the last 4 bytes.
pub fn jmp(rel: i32) Code {
    return withImm(plain(&.{0xE9}), i32, rel);
}

/// jcc rel32; the displacement is the last 4 bytes.
pub fn jcc(cond: Cond, rel: i32) Code {
    return withImm(plain(&.{ 0x0F, 0x80 | @as(u8, @intFromEnum(cond)) }), i32, rel);
}

/// jcc rel8, for a skip within one instruction's expansion.
pub fn jccShort(cond: Cond, rel: i8) Code {
    return withImm(plain(&.{0x70 | @as(u8, @intFromEnum(cond))}), i8, rel);
}

/// jmp rel8.
pub fn jmpShort(rel: i8) Code {
    return withImm(plain(&.{0xEB}), i8, rel);
}

/// call rel32; the displacement is the last 4 bytes.
pub fn call(rel: i32) Code {
    return withImm(plain(&.{0xE8}), i32, rel);
}

/// call r.
pub fn callReg(r: u4) Code {
    return rmForm(.{}, &.{0xFF}, 2, .{ .reg = r });
}

/// call qword [rip + disp32]: through a GOT slot.
pub const callRip = rmForm(.{}, &.{0xFF}, 2, .rip);

pub const ret = plain(&.{0xC3});
pub const ud2 = plain(&.{ 0x0F, 0x0B });
pub const hlt = plain(&.{0xF4});
pub const leave = plain(&.{0xC9});

pub fn push(r: u4) Code {
    return regInOpcode(false, 0x50, r);
}

pub fn pop(r: u4) Code {
    return regInOpcode(false, 0x58, r);
}

/// xor r32, r32: zero `r`, writing the flags.
pub fn zero32(r: u4) Code {
    return rmForm(.{}, &.{0x31}, r, .{ .reg = r });
}

/// and r, simm8.
pub fn andImm8(r: u4, imm: i8) Code {
    return withImm(rmForm(.{ .w = true }, &.{0x83}, 4, .{ .reg = r }), i8, imm);
}

pub const FpOp = enum(u8) { add = 0x58, mul = 0x59, sub = 0x5C, div = 0x5E };

fn sse(single: bool) u8 {
    return if (single) 0xF3 else 0xF2;
}

/// addsd/mulsd/subsd/divsd dst, src (or the `ss` forms).
pub fn fpAlu(op: FpOp, single: bool, dst: u4, src: u4) Code {
    return rmForm(.{ .prefix = sse(single) }, &.{ 0x0F, @intFromEnum(op) }, dst, .{ .reg = src });
}

/// movsd/movss xmm, [m].
pub fn loadFp(x: u4, m: Rm, single: bool) Code {
    return rmForm(.{ .prefix = sse(single) }, &.{ 0x0F, 0x10 }, x, m);
}

/// movsd/movss [m], xmm.
pub fn storeFp(x: u4, m: Rm, single: bool) Code {
    return rmForm(.{ .prefix = sse(single) }, &.{ 0x0F, 0x11 }, x, m);
}

/// movaps dst, src: the whole register.
pub fn movFp(dst: u4, src: u4) Code {
    return rmForm(.{}, &.{ 0x0F, 0x28 }, dst, .{ .reg = src });
}

/// movq xmm, r64 (`single`: movd xmm, r32), zeroing the rest of the xmm register.
pub fn movToFp(x: u4, r: u4, single: bool) Code {
    return rmForm(.{ .prefix = 0x66, .w = !single }, &.{ 0x0F, 0x6E }, x, .{ .reg = r });
}

/// movq r64, xmm (`single`: movd r32, xmm, zero-extended).
pub fn movFromFp(r: u4, x: u4, single: bool) Code {
    return rmForm(.{ .prefix = 0x66, .w = !single }, &.{ 0x0F, 0x7E }, x, .{ .reg = r });
}

/// ucomisd a, b (`single`: ucomiss): ZF, PF and CF all set when unordered.
pub fn ucomi(a: u4, b: u4, single: bool) Code {
    return if (single) rmForm(.{}, &.{ 0x0F, 0x2E }, a, .{ .reg = b }) else rmForm(.{ .prefix = 0x66 }, &.{ 0x0F, 0x2E }, a, .{ .reg = b });
}

/// cvtsi2sd x, r64 (`single`: cvtsi2ss).
pub fn cvtIntToFp(x: u4, r: u4, single: bool) Code {
    return rmForm(.{ .prefix = sse(single), .w = true }, &.{ 0x0F, 0x2A }, x, .{ .reg = r });
}

/// cvttsd2si r64, x (`single`: cvttss2si), truncating; 1 << 63 when out of range or NaN.
pub fn cvtFpToInt(r: u4, x: u4, single: bool) Code {
    return rmForm(.{ .prefix = sse(single), .w = true }, &.{ 0x0F, 0x2C }, r, .{ .reg = x });
}

/// cvtsd2ss (`from_single` false) or cvtss2sd.
pub fn cvtFp(dst: u4, src: u4, from_single: bool) Code {
    return rmForm(.{ .prefix = sse(from_single) }, &.{ 0x0F, 0x5A }, dst, .{ .reg = src });
}

/// xorps x, x: zero `x`.
pub fn zeroFp(x: u4) Code {
    return rmForm(.{}, &.{ 0x0F, 0x57 }, x, .{ .reg = x });
}

/// The length of the instruction at the start of `code`, for the subset this file
/// encodes, or null for a byte sequence it does not.
pub fn length(code: []const u8) ?usize {
    var i: usize = 0;
    var opsize16 = false;
    while (i < code.len and (code[i] == 0x66 or code[i] == 0xF2 or code[i] == 0xF3)) : (i += 1) {
        if (code[i] == 0x66) opsize16 = true;
    }
    var w = false;
    if (i < code.len and code[i] & 0xF0 == 0x40) {
        w = code[i] & 8 != 0;
        i += 1;
    }
    if (i >= code.len) return null;
    const op = code[i];
    i += 1;
    var modrm = false;
    var imm: usize = 0;
    switch (op) {
        0x0F => {
            if (i >= code.len) return null;
            const op2 = code[i];
            i += 1;
            switch (op2) {
                0x0B => {},
                0x80...0x8F => imm = 4,
                else => modrm = true,
            }
        },
        0x01, 0x09, 0x21, 0x29, 0x31, 0x39, 0x85, 0x89, 0x8B, 0x8D, 0x63, 0x88, 0x20, 0x08, 0xD3 => modrm = true,
        0x81, 0xC7 => {
            modrm = true;
            imm = if (opsize16) 2 else 4;
        },
        0x83, 0xC1 => {
            modrm = true;
            imm = 1;
        },
        0xF7, 0xFF => modrm = true,
        0xB8...0xBF => imm = if (w) 8 else 4,
        0xE8, 0xE9 => imm = 4,
        0x70...0x7F, 0xEB => imm = 1,
        0x99, 0xC3, 0xC9, 0xF4, 0x50...0x5F => {},
        else => return null,
    }
    if (modrm) {
        if (i >= code.len) return null;
        const m = code[i];
        i += 1;
        const mod = m >> 6;
        const rm = m & 7;
        if (mod != 3 and rm == 4) i += 1;
        if (mod == 0 and rm == 5) i += 4 else if (mod == 1) i += 1 else if (mod == 2) i += 4;
    }
    i += imm;
    return if (i <= code.len) i else null;
}

const testing = std.testing;

fn expectCode(want: []const u8, c: Code) !void {
    try testing.expectEqualSlices(u8, want, c.bytes());
    try testing.expectEqual(@as(?usize, want.len), length(c.bytes()));
}

test "moves, loads and stores: REX, SIB for rsp/r12, disp8 for rbp/r13, the narrow forms" {
    try expectCode(&.{ 0x48, 0x89, 0xD8 }, movRR(RAX, RBX));
    try expectCode(&.{ 0x4D, 0x89, 0xC3 }, movRR(R11, R8));
    try expectCode(&.{ 0x89, 0xC9 }, movRR32(RCX, RCX));
    try expectCode(&.{ 0xB8, 0x2A, 0x00, 0x00, 0x00 }, movImm(RAX, 42));
    try expectCode(&.{ 0x41, 0xB8, 0xFF, 0xFF, 0xFF, 0xFF }, movImm(R8, 0xFFFFFFFF));
    try expectCode(&.{ 0x48, 0xC7, 0xC1, 0xFF, 0xFF, 0xFF, 0xFF }, movImm(RCX, -1));
    try expectCode(&.{ 0x49, 0xBA, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00 }, movImm(R10, 1 << 32));
    try expectCode(&.{ 0x4C, 0x89, 0x64, 0x24, 0x08 }, store(12, .{ .mem = .{ .base = RSP, .disp = 8 } }, .b8));
    try expectCode(&.{ 0x4C, 0x8D, 0x6D, 0xF8 }, lea(13, .{ .mem = .{ .base = RBP, .disp = -8 } }));
    try expectCode(&.{ 0x49, 0x8B, 0x45, 0x00 }, load(RAX, .{ .mem = .{ .base = 13 } }, .b8, false));
    try expectCode(&.{ 0x49, 0x8B, 0x04, 0x24 }, load(RAX, .{ .mem = .{ .base = 12 } }, .b8, false));
    try expectCode(&.{ 0x48, 0x8B, 0x84, 0x24, 0x00, 0x10, 0x00, 0x00 }, load(RAX, .{ .mem = .{ .base = RSP, .disp = 4096 } }, .b8, false));
    try expectCode(&.{ 0x0F, 0xB6, 0x07 }, load(RAX, .{ .mem = .{ .base = RDI } }, .b1, false));
    try expectCode(&.{ 0x48, 0x0F, 0xBE, 0x07 }, load(RAX, .{ .mem = .{ .base = RDI } }, .b1, true));
    try expectCode(&.{ 0x0F, 0xB7, 0x07 }, load(RAX, .{ .mem = .{ .base = RDI } }, .b2, false));
    try expectCode(&.{ 0x48, 0x63, 0x07 }, load(RAX, .{ .mem = .{ .base = RDI } }, .b4, true));
    try expectCode(&.{ 0x8B, 0x07 }, load(RAX, .{ .mem = .{ .base = RDI } }, .b4, false));
    try expectCode(&.{ 0x40, 0x88, 0x37 }, store(RSI, .{ .mem = .{ .base = RDI } }, .b1));
    try expectCode(&.{ 0x66, 0x89, 0x37 }, store(RSI, .{ .mem = .{ .base = RDI } }, .b2));
    try expectCode(&.{ 0x89, 0x37 }, store(RSI, .{ .mem = .{ .base = RDI } }, .b4));
    try expectCode(&.{ 0x48, 0xC7, 0x04, 0x24, 0x00, 0x00, 0x00, 0x00 }, storeImm32(.{ .mem = .{ .base = RSP } }, 0));
    const l = lea(RDI, .rip);
    try expectCode(&.{ 0x48, 0x8D, 0x3D, 0, 0, 0, 0 }, l);
    try testing.expectEqual(@as(?u8, 3), l.disp_at);
}

test "extensions, arithmetic, shifts, setcc and cmov" {
    try expectCode(&.{ 0x48, 0x0F, 0xBE, 0xC6 }, ext(.sxtb, RAX, RSI));
    try expectCode(&.{ 0x48, 0x0F, 0xBF, 0xC1 }, ext(.sxth, RAX, RCX));
    try expectCode(&.{ 0x48, 0x63, 0xC1 }, ext(.sxtw, RAX, RCX));
    try expectCode(&.{ 0x40, 0x0F, 0xB6, 0xC7 }, ext(.uxtb, RAX, RDI));
    try expectCode(&.{ 0x0F, 0xB7, 0xC1 }, ext(.uxth, RAX, RCX));
    try expectCode(&.{ 0x48, 0x01, 0xD8 }, alu(.add, RAX, RBX));
    try expectCode(&.{ 0x4C, 0x29, 0xC7 }, alu(.sub, RDI, R8));
    try expectCode(&.{ 0x48, 0x39, 0xD1 }, alu(.cmp, RCX, RDX));
    try expectCode(&.{ 0x48, 0x83, 0xF9, 0xFF }, aluImm(.cmp, RCX, -1));
    try expectCode(&.{ 0x48, 0x81, 0xEC, 0x00, 0x10, 0x00, 0x00 }, subRspImm(4096));
    try expectCode(&.{ 0x48, 0x85, 0xC0 }, testRR(RAX, RAX));
    try expectCode(&.{ 0x49, 0x0F, 0xAF, 0xC1 }, imul(RAX, R9));
    try expectCode(&.{ 0x48, 0xF7, 0xD8 }, neg(RAX));
    try expectCode(&.{ 0x48, 0xF7, 0xD1 }, not(RCX));
    try expectCode(&.{ 0x48, 0xF7, 0xFB }, idiv(RBX));
    try expectCode(&.{ 0x49, 0xF7, 0xF0 }, div(R8));
    try expectCode(&.{ 0x48, 0xF7, 0xE1 }, mul(RCX));
    try expectCode(&.{ 0x48, 0x99 }, cqo);
    try expectCode(&.{ 0x48, 0xD3, 0xE0 }, shiftCl(.shl, RAX));
    try expectCode(&.{ 0x49, 0xD3, 0xF8 }, shiftCl(.sar, R8));
    try expectCode(&.{ 0x48, 0xC1, 0xE8, 0x3F }, shiftImm(.shr, RAX, 63));
    try expectCode(&.{ 0x40, 0x0F, 0x92, 0xC6 }, setcc(.b, RSI));
    try expectCode(&.{ 0x41, 0x0F, 0x94, 0xC3 }, setcc(.e, R11));
    try expectCode(&.{ 0x0F, 0x9F, 0xC0 }, setcc(.g, RAX));
    try expectCode(&.{ 0x44, 0x20, 0xD8 }, andByte(RAX, R11));
    try expectCode(&.{ 0x44, 0x08, 0xD8 }, orByte(RAX, R11));
    try expectCode(&.{ 0x40, 0x08, 0xFE }, orByte(RSI, RDI));
    try expectCode(&.{ 0x48, 0x0F, 0x43, 0xC1 }, cmov(.ae, RAX, RCX));
    try expectCode(&.{ 0x31, 0xD2 }, zero32(RDX));
}

test "control flow, stack and SSE forms" {
    try expectCode(&.{ 0xE9, 0x10, 0, 0, 0 }, jmp(16));
    try expectCode(&.{ 0x0F, 0x85, 0xF0, 0xFF, 0xFF, 0xFF }, jcc(.ne, -16));
    try expectCode(&.{ 0x75, 0x05 }, jccShort(.ne, 5));
    try expectCode(&.{ 0xE8, 0, 0, 0, 0 }, call(0));
    try expectCode(&.{ 0xFF, 0xD0 }, callReg(RAX));
    try expectCode(&.{ 0x41, 0xFF, 0xD3 }, callReg(R11));
    try expectCode(&.{ 0xFF, 0x15, 0, 0, 0, 0 }, callRip);
    try testing.expectEqual(@as(?u8, 2), callRip.disp_at);
    try expectCode(&.{0x55}, push(RBP));
    try expectCode(&.{ 0x41, 0x54 }, push(12));
    try expectCode(&.{0x5D}, pop(RBP));
    try expectCode(&.{ 0xF2, 0x0F, 0x58, 0xC1 }, fpAlu(.add, false, 0, 1));
    try expectCode(&.{ 0xF3, 0x45, 0x0F, 0x5E, 0xC1 }, fpAlu(.div, true, 8, 9));
    try expectCode(&.{ 0xF2, 0x45, 0x0F, 0x10, 0x8C, 0x24, 0x00, 0x01, 0x00, 0x00 }, loadFp(9, .{ .mem = .{ .base = 12, .disp = 0x100 } }, false));
    try expectCode(&.{ 0xF3, 0x0F, 0x11, 0x07 }, storeFp(0, .{ .mem = .{ .base = RDI } }, true));
    try expectCode(&.{ 0x41, 0x0F, 0x28, 0xC7 }, movFp(0, 15));
    try expectCode(&.{ 0x66, 0x48, 0x0F, 0x6E, 0xC7 }, movToFp(0, RDI, false));
    try expectCode(&.{ 0x66, 0x48, 0x0F, 0x7E, 0xC7 }, movFromFp(RDI, 0, false));
    try expectCode(&.{ 0x66, 0x0F, 0x7E, 0xC7 }, movFromFp(RDI, 0, true));
    try expectCode(&.{ 0x66, 0x0F, 0x2E, 0xC1 }, ucomi(0, 1, false));
    try expectCode(&.{ 0x0F, 0x2E, 0xC1 }, ucomi(0, 1, true));
    try expectCode(&.{ 0xF2, 0x48, 0x0F, 0x2A, 0xC7 }, cvtIntToFp(0, RDI, false));
    try expectCode(&.{ 0xF2, 0x48, 0x0F, 0x2C, 0xF8 }, cvtFpToInt(RDI, 0, false));
    try expectCode(&.{ 0xF3, 0x0F, 0x5A, 0xC1 }, cvtFp(0, 1, true));
    try expectCode(&.{ 0xF2, 0x0F, 0x5A, 0xC1 }, cvtFp(0, 1, false));
    try expectCode(&.{ 0x45, 0x0F, 0x57, 0xFF }, zeroFp(15));
}
