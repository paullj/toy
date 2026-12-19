//! The x86-64 calling-convention and frame facts (the `abi` of `codegen/Isa.zig`): what
//! the target-neutral placement walk (`codegen/abi/Abi.zig`) and frame layout
//! (`codegen/frame/FrameLayout.zig`) read, for toy's convention and `sysv64`, and the
//! registers their argument indices name.
//!
//!   * rdi, rsi, rdx, rcx, r8, r9 and xmm0-xmm7 carry arguments, rax/rdx and xmm0/xmm1
//!     results. An indirect result's buffer pointer takes the first GPR argument, rdi
//!     (`sret_uses_gpr`).
//!   * Toy's convention is System V's for every value it places the same way, so a C
//!     callback with scalar params needs no shuffling: an aggregate that does not fit the
//!     GPRs left goes to the stack without exhausting them, and every stack argument
//!     takes an 8-byte slot.
//!   * The saved-register area between a frame and its caller's stack arguments is the
//!     saved rbp and the return address: 16 bytes, the same frame record shape as
//!     AArch64's. The stack is 16-aligned at a call.
//!   * Every frame and incoming offset is a disp32 from rsp or rbp, so the limits are
//!     far past what a type may take (T0077 caps that at the smallest ISA's frame).
//!   * `sysv64` passes an extern struct of up to 16 bytes by the INTEGER or SSE class of
//!     each eightbyte (psABI 3.2.3), and copies a larger one onto the stack (MEMORY). A
//!     larger result goes through the buffer the caller points rdi at, and the callee
//!     returns that pointer in rax.

const std = @import("std");
const Abi = @import("../../abi/Abi.zig");
const FrameLayout = @import("../../frame/FrameLayout.zig");
const Mir = @import("../Mir.zig");
const Target = @import("../../../Target.zig");
const X = @import("encode.zig");

const Reg = Mir.Reg;

pub const gpr_args = [_]Reg{ Reg.gp(X.RDI), Reg.gp(X.RSI), Reg.gp(X.RDX), Reg.gp(X.RCX), Reg.gp(X.R8), Reg.gp(X.R9) };
pub const fpr_args = [_]Reg{ Reg.fp(0), Reg.fp(1), Reg.fp(2), Reg.fp(3), Reg.fp(4), Reg.fp(5), Reg.fp(6), Reg.fp(7) };
pub const gpr_rets = [_]Reg{ Reg.gp(X.RAX), Reg.gp(X.RDX) };
pub const fpr_rets = [_]Reg{ Reg.fp(0), Reg.fp(1) };
pub const sret_reg = Reg.gp(X.RDI);

pub const toy: Abi.Desc = .{ .gprs = gpr_args.len, .fprs = fpr_args.len, .sret_uses_gpr = true, .spill_exhausts = false };

const sysv64: Abi.Desc = blk: {
    var d = toy;
    d.c_structs = true;
    d.big_c_struct = .memory;
    d.eightbyte_classes = true;
    break :blk d;
};

/// The saved rbp and the return address.
pub const saved_area: u32 = 16;

/// A disp32 reaches 2 GiB; a frame stops well short of it, with room for every offset
/// past its base.
pub const max_frame: u32 = 1 << 30;

pub fn facts(comptime c_abi: Target.CAbi) FrameLayout.Facts {
    return .{
        .toy = toy,
        .c = switch (c_abi) {
            .sysv64 => sysv64,
            .aapcs64_apple, .aapcs64 => @compileError("AAPCS64 is AArch64's C convention"),
        },
        .saved_area = saved_area,
        .stack_align = 16,
        .max_frame = max_frame,
        .max_incoming_off = max_frame,
    };
}

const testing = std.testing;
const Type = @import("../../../types.zig").Type;
const Layout = Abi.Layout;

test "toy's convention: six GPRs then 8-byte stack slots, floats in xmm0-7, sret in rdi" {
    const gpa = testing.allocator;
    const args = [_]Type{Type.int} ** 7 ++ [_]Type{Type.float};
    var plan = try Abi.planCall(gpa, toy, &args, args.len, Type.int, &.{}, &.{});
    defer plan.deinit(gpa);
    for (0..6) |i| try testing.expectEqual(@as(u8, @intCast(i)), plan.locs[i].gpr.first);
    try testing.expectEqual(@as(u32, 0), plan.locs[6].stack.off);
    try testing.expectEqual(@as(u8, 0), plan.locs[7].fpr);
    try testing.expectEqual(@as(u32, 8), plan.stack_bytes);

    const ls = try Abi.mkLayouts(gpa, &.{24});
    defer gpa.free(ls);
    var sret = try Abi.planCall(gpa, toy, &.{Type.int}, 1, Type.structT(0), ls, &.{});
    defer sret.deinit(gpa);
    try testing.expect(sret.sret);
    // rdi holds the buffer, so the int goes in rsi.
    try testing.expectEqual(@as(u8, 1), sret.locs[0].gpr.first);
}

const ParamLoc = Abi.ParamLoc;

fn cStruct(name: []const u8, fields: []const Type) Layout {
    return .{ .name = name, .field_names = &.{}, .field_types = @constCast(fields), .offsets = &.{}, .size = @intCast(fields.len * 8), .@"align" = 8, .is_extern = true };
}

fn eb(class: Abi.EbClass, idx: u8) Abi.EbReg {
    return .{ .class = class, .idx = idx };
}

test "sysv64 places a classed struct in registers of each class, else wholly on the stack" {
    const gpa = testing.allocator;
    const i = Type.int;
    const int_double = [_]Type{ i, Type.float };
    const three_longs = [_]Type{ i, i, i };
    const two_doubles = [_]Type{ Type.float, Type.float };
    const ls = [_]Layout{ cStruct("IntDouble", &int_double), cStruct("ThreeLongs", &three_longs), cStruct("TwoDoubles", &two_doubles) };
    const S = Type.structT;
    // {long, double}, a big struct, five ints: the sixth GPR is left for the second
    // {long, double}'s INTEGER eightbyte; the third has none and goes to the stack.
    const args = [_]Type{ S(0), S(1), i, i, i, i, S(0), S(0), S(2) };
    var plan = try Abi.planCall(gpa, sysv64, &args, args.len, S(0), &ls, &.{});
    defer plan.deinit(gpa);
    try testing.expect(!plan.sret);
    try testing.expectEqual(ParamLoc{ .eightbytes = .{ .count = 2, .regs = .{ eb(.integer, 0), eb(.sse, 0) } } }, plan.locs[0]);
    try testing.expectEqual(ParamLoc{ .stack = .{ .off = 0, .bytes = 24 } }, plan.locs[1]);
    for (2..6) |k| try testing.expectEqual(ParamLoc{ .gpr = .{ .first = @intCast(k - 1), .count = 1 } }, plan.locs[k]);
    try testing.expectEqual(ParamLoc{ .eightbytes = .{ .count = 2, .regs = .{ eb(.integer, 5), eb(.sse, 1) } } }, plan.locs[6]);
    try testing.expectEqual(ParamLoc{ .stack = .{ .off = 24, .bytes = 16 } }, plan.locs[7]);
    // An all-SSE struct still finds FPRs after the GPRs ran out.
    try testing.expectEqual(ParamLoc{ .eightbytes = .{ .count = 2, .regs = .{ eb(.sse, 2), eb(.sse, 3) } } }, plan.locs[8]);
    try testing.expectEqual(@as(u32, 40), plan.stack_bytes);
    try testing.expectEqual(@as(u8, 4), Abi.fprArgs(plan.locs));

    // A struct whose second eightbyte finds no FPR goes wholly to the stack.
    const floats = [_]Type{Type.float} ** 7 ++ [_]Type{S(2)};
    var fp = try Abi.planCall(gpa, sysv64, &floats, floats.len, Type.unit, &ls, &.{});
    defer fp.deinit(gpa);
    try testing.expectEqual(ParamLoc{ .stack = .{ .off = 0, .bytes = 16 } }, fp.locs[7]);
    try testing.expectEqual(@as(u8, 7), Abi.fprArgs(fp.locs));
}

test "sysv64: sret takes rdi, a MEMORY struct is copied onto the stack, no exhaustion" {
    const gpa = testing.allocator;
    const big = [_]Type{ Type.int, Type.int, Type.int };
    const ls = [_]Layout{cStruct("Big", &big)};
    const i = Type.int;
    const args = [_]Type{ i, i, i, i, Type.str, Type.structT(0), i, Type.float };
    var plan = try Abi.planCall(gpa, sysv64, &args, args.len, Type.structT(0), &ls, &.{});
    defer plan.deinit(gpa);
    try testing.expect(plan.sret);
    for (0..4) |k| try testing.expectEqual(ParamLoc{ .gpr = .{ .first = @intCast(k + 1), .count = 1 } }, plan.locs[k]);
    try testing.expectEqual(ParamLoc{ .stack = .{ .off = 0, .bytes = 16 } }, plan.locs[4]);
    try testing.expectEqual(ParamLoc{ .stack = .{ .off = 16, .bytes = 24 } }, plan.locs[5]);
    // The str did not exhaust the GPRs: the int after it takes the last one.
    try testing.expectEqual(ParamLoc{ .gpr = .{ .first = 5, .count = 1 } }, plan.locs[6]);
    try testing.expectEqual(ParamLoc{ .fpr = 0 }, plan.locs[7]);
    try testing.expectEqual(@as(u32, 40), plan.stack_bytes);

    const params = [_]Type{ i, Type.float };
    var pplan = try Abi.planParams(gpa, sysv64, &params, Type.structT(0), &ls, &.{});
    defer pplan.deinit(gpa);
    try testing.expect(pplan.sret);
    try testing.expectEqual(ParamLoc{ .gpr = .{ .first = 1, .count = 1 } }, pplan.locs[0]);
    try testing.expectEqual(ParamLoc{ .fpr = 0 }, pplan.locs[1]);
}
