//! x86-64's relocation kinds and how each patches its site, a disp32 or rel32 field. Link
//! carries a kind opaquely and resolves it through `patcher`, so it never names an
//! encoding.

const std = @import("std");
const Link = @import("../../../link/Link.zig");

///   * `.rel32`    — a `call`/`jmp` rel32, or the RIP-relative `lea` of `text_base`: the
///                   field becomes `target + addend - site`, all text offsets, with the
///                   addend -4 for the field's own width (R_X86_64_PC32 within the
///                   text). A `text_base` names no target, so its field is `-(site + 4)`:
///                   the distance back from the next instruction to the text's start.
///   * `.pc32`     — a RIP-relative `lea` of a cstring, bss word or fn address, resolved
///                   once the sections are placed (R_X86_64_PC32).
///   * `.gotpcrel` — a RIP-relative `call`/`mov` through an import's GOT slot
///                   (R_X86_64_GOTPCREL).
pub const Kind = enum(u8) {
    rel32,
    pc32,
    gotpcrel,

    fn phase(k: Kind) Link.RelocPhase {
        return switch (k) {
            .rel32 => .intra,
            .pc32, .gotpcrel => .cross,
        };
    }
};

pub fn of(k: Kind) Link.RelocKind {
    return @enumFromInt(@intFromEnum(k));
}

fn kindOf(k: Link.RelocKind) Kind {
    return @enumFromInt(@intFromEnum(k));
}

const phases = blk: {
    const tags = std.enums.values(Kind);
    var out: [tags.len]Link.RelocPhase = undefined;
    for (tags) |k| out[@intFromEnum(k)] = k.phase();
    break :blk out;
};

pub const patcher: Link.Patcher = .{ .phases = &phases, .patchIntra = patchIntra, .patchCross = patchCross };

fn patchIntra(text: []u8, kind: Link.RelocKind, site_abs: u32, target_off: u32, addend: i64) Link.IntraError!void {
    std.debug.assert(kindOf(kind) == .rel32);
    const delta = @as(i64, target_off) + addend - @as(i64, site_abs);
    std.mem.writeInt(i32, text[site_abs..][0..4], std.math.cast(i32, delta) orelse return error.CallTargetTooFar, .little);
}

fn patchCross(text: []u8, kind: Link.RelocKind, site: u32, site_vmaddr: u64, target_vmaddr: u64, addend: i64) void {
    std.debug.assert(kindOf(kind) != .rel32);
    const delta = @as(i64, @intCast(target_vmaddr)) + addend - @as(i64, @intCast(site_vmaddr));
    std.mem.writeInt(i32, text[site..][0..4], @intCast(delta), .little);
}

const testing = std.testing;

test "rel32 is the distance from the next instruction; a self-locate names the text start" {
    var text = [_]u8{0} ** 16;
    // call at 3 (field at 4) to 0: 0 - 8.
    try patchIntra(&text, of(.rel32), 4, 0, -4);
    try testing.expectEqual(@as(i32, -8), std.mem.readInt(i32, text[4..8], .little));
    // text_base's lea field at 11: -(11 + 4).
    try patchIntra(&text, of(.rel32), 11, 0, -4);
    try testing.expectEqual(@as(i32, -15), std.mem.readInt(i32, text[11..15], .little));
    try testing.expectError(error.CallTargetTooFar, patchIntra(&text, of(.rel32), 0, 0, 1 << 32));
}

test "pc32 and gotpcrel resolve against the placed sections" {
    var text = [_]u8{0} ** 8;
    patchCross(&text, of(.pc32), 2, 0x1002, 0x3000, -4);
    try testing.expectEqual(@as(i32, 0x3000 - 4 - 0x1002), std.mem.readInt(i32, text[2..6], .little));
    try testing.expectEqual(Link.RelocPhase.cross, patcher.phase(of(.gotpcrel)));
    try testing.expectEqual(Link.RelocPhase.intra, patcher.phase(of(.rel32)));
}
