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
//!
//! C3 (#439) adds the eightbyte INTEGER/SSE classes of small C structs; until then the
//! selector refuses an extern struct passed or returned by value.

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
