//! x86-64 MIR peepholes, between instruction selection and register allocation. None yet:
//! the selector's code is correct as it stands, and the folds AArch64 does (immediates,
//! memory operands, compare-and-branch) each wait for a measured win on x86.

const std = @import("std");
const Mir = @import("../Mir.zig");
const Inst = @import("Inst.zig");

const Func = Mir.Function(Inst);

pub const Options = struct {
    rooted_slots: []const bool = &.{},
};

pub fn run(gpa: std.mem.Allocator, f: *Func, opts: Options) error{OutOfMemory}!void {
    _ = gpa;
    _ = f;
    _ = opts;
}
