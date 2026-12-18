//! MIR: machine IR, the backend between `Ir` and machine code (#199, epic #38). It is the
//! only backend, in every profile: debug differs only in skipping the IR passes.
//!
//! PIPELINE (per fn): `Ir.Function` -> instruction selection (a target's `Isel`) -> MIR on
//! virtual registers -> the target's peepholes (`Peephole`) -> register allocator -> MIR
//! on physical registers -> encoder (a target's `Emit`) -> `Link.FnCode`. Only the
//! selector, the peepholes and the encoder know the target; the data model here and the
//! allocators are written against the small interface below, so a second target (#60)
//! adds a selector, an `Inst` type and an encoder (peepholes are optional), nothing else.
//!
//! DATA MODEL. A `Function(Inst)` is a list of blocks, each a list of target instructions.
//! Block 0 is the prologue block (stack-map clearing, the sret save, incoming params); IR
//! block `i` is MIR block `i + 1`, laid out in that order. An instruction names its
//! registers as `Reg`s: a physical register of either file or a virtual register (`VReg`,
//! with a class and an optional spill home). It reports them through `Inst.operands`, each
//! a use or a def, and a call also reports, through `Inst.callRegs`, the physical registers
//! it reads (arguments), the ones it writes (results) and its clobber set. An operand may
//! also be tied to another or fixed to a physical register (`Operand.Constraint`), which
//! the allocator turns into moves. Every instruction carries the source line
//! of the IR instruction it came from, and the encoder builds the DWARF line table from
//! those lines, so allocator-inserted code takes the line of the instruction it serves.
//! Memory operands are `Mem`: a register or a frame object (`FrameRef`) plus a byte offset.
//! Frame objects are symbolic until encoding: IR slots, the cells of IR values, allocator
//! spill slots, the outgoing and incoming argument areas. `Frame` turns them into offsets.
//!
//! ALLOCATOR INTERFACE. An allocator is `run(gpa, *Function(Inst), *Frame)`: it rewrites
//! every virtual register to a physical one, adding spill code, and takes the stack slots it
//! needs from `Frame.newSpill`. Afterwards no virtual register remains (`allPhysical`). The
//! target supplies its registers per class and the instructions that move a value between
//! registers and slots (`LinearScan` names the exact declarations). The allocator is
//! `LinearScan`: Wimmer-Franz linear scan with live-range splitting.
//!
//! SAFEPOINTS AND STACK MAPS. A call that may reach the collector is a safepoint
//! (`CallRegs.safepoint`); a call to a runtime builtin that never does is not. The
//! collector reads the caller's roots from the frame through a stack map, a list of frame
//! offsets. Under linear scan a reference (`VReg.ref`) live across a safepoint is in its
//! spill slot there, as if the call clobbered every register for references, and the
//! allocator reports, per safepoint, the slots that hold one: with the reference words of
//! the IR slots and aggregate values (memory the map always names) that is the precise
//! map of that call. Virtual registers the selector makes for its own temporaries
//! are never live across a call (`tempsStayLocal`), so none holds a reference there.
//! Every toy frame is precise this way; the collector steps over C frames, never reading
//! one (`core/rt/frames`).
//! A loop back edge carries a `safepoint_poll` placeholder where a concurrent collector's
//! poll goes (#83). It encodes to nothing now.
//!
//! FRAME. A native target keeps the frame-pointer chain in every profile (backtraces, the
//! GC walk and profilers follow it), and `sp` stays fixed after the prologue, so a
//! callee's frame pointer plus its saved-register area is the caller's `sp`, which the
//! collector's frame walk relies on. Its fixed part is `FrameLayout` (outgoing args,
//! slots, aggregate value cells, sret save, C scratch); scalar values get no cell. Spill
//! slots follow it, and the callee-saved registers the allocator used sit at the top, just
//! below the ISA's saved-register area.

const std = @import("std");
const Ir = @import("../../ir/Ir.zig");
const FrameLayout = @import("../frame/FrameLayout.zig");
const Link = @import("../../link/Link.zig");

pub const RegClass = enum(u1) { gpr, fpr };

/// A physical register (32 per file) or a virtual register.
pub const Reg = enum(u32) {
    _,

    const fp_base: u32 = 32;
    const virt_base: u32 = 64;

    pub fn gp(n: u32) Reg {
        std.debug.assert(n < 32);
        return @enumFromInt(n);
    }
    pub fn fp(n: u32) Reg {
        std.debug.assert(n < 32);
        return @enumFromInt(fp_base + n);
    }
    pub fn virt(i: u32) Reg {
        return @enumFromInt(virt_base + i);
    }
    pub fn isVirtual(r: Reg) bool {
        return @intFromEnum(r) >= virt_base;
    }
    /// A virtual register's index into `Function.vregs`.
    pub fn index(r: Reg) u32 {
        std.debug.assert(r.isVirtual());
        return @intFromEnum(r) - virt_base;
    }
    /// A physical register's number within its file.
    pub fn hw(r: Reg) u32 {
        std.debug.assert(!r.isVirtual());
        return @intFromEnum(r) % fp_base;
    }
    pub fn physClass(r: Reg) RegClass {
        std.debug.assert(!r.isVirtual());
        return if (@intFromEnum(r) >= fp_base) .fpr else .gpr;
    }
};

/// A set of physical registers, bit `n` for `Reg` `n`.
pub const RegSet = u64;

pub fn regBit(r: Reg) RegSet {
    return @as(RegSet, 1) << @intCast(@intFromEnum(r));
}

pub const VReg = struct {
    class: RegClass,
    /// Set on an IR value's register, naming that value; a selector temporary has none
    /// and stays within one block with no call in between (`tempsStayLocal`).
    home: ?FrameRef = null,
    /// The register's value is a GC reference. A reference live across a safepoint must be
    /// in a stack slot there, and the slot joins that safepoint's stack map.
    ref: bool = false,
};

/// A frame object, resolved to an offset only by the encoder through `Frame`.
pub const FrameRef = union(enum) {
    slot: Ir.SlotId,
    /// The cell of an IR value: a scalar's spill home, or an aggregate value's bytes.
    value: Ir.ValueId,
    spill: u32,
    sret_save,
    /// Where an extern call or a C callback builds the C images of extern structs.
    c_scratch,
    /// The bottom of the frame, where a call's stack arguments go.
    outgoing,
    /// The caller's stack arguments, above the ISA's saved-register area.
    incoming,
    /// A word at this offset of the fixed layout: a stack-map word the prologue clears.
    layout: u32,
};

pub const Mem = struct {
    base: Base,
    off: u32 = 0,

    pub const Base = union(enum) { reg: Reg, frame: FrameRef };

    pub fn frame(ref: FrameRef, off: u32) Mem {
        return .{ .base = .{ .frame = ref }, .off = off };
    }
    pub fn reg(r: Reg, off: u32) Mem {
        return .{ .base = .{ .reg = r }, .off = off };
    }
};

/// One register an instruction names, for allocators and checks.
pub const Operand = struct {
    reg: *Reg,
    kind: Kind,
    constraint: Constraint = .none,

    /// `keep`: the value stays live through the instruction, in a register or in its
    /// slot, but nothing reads it there. An instruction whose operands are all `keep`
    /// encodes to nothing, and the allocator drops it.
    pub const Kind = enum { use, def, keep };

    /// What the allocator must give a virtual register beyond some register of its class,
    /// for ISAs whose instructions are not all three-address (#437).
    ///
    /// `fixed`: a use reads, or a def writes, this physical register; the allocator moves
    /// the value in just before the instruction or out just after it. A register the
    /// instruction overwrites without a result in it is a def of that physical register,
    /// as a call's result is.
    ///
    /// `tied`: a def that must get the register of the use at this index among the
    /// instruction's operands (two-address code, `add dst, src` with `dst` also read). The
    /// allocator copies the use into the def first; the copy vanishes when the use dies at
    /// the instruction.
    ///
    /// A target opts in with `operand_constraints` (`LinearScan`); every other must leave
    /// this `.none`, which a safe build asserts.
    pub const Constraint = union(enum) { none, fixed: Reg, tied: u8 };
};

pub const max_operands = 6;

/// The fixed physical registers of a call, which its operands do not show: what it reads
/// (arguments), what it writes (results) and what it may overwrite (a superset of `defs`).
/// A safepoint is a call that may reach the collector: no register holds a reference
/// across it.
pub const CallRegs = struct { uses: RegSet, defs: RegSet, clobbers: RegSet, safepoint: bool };

/// A fn in MIR form over a target's `Inst`, which provides `operands(*Inst, *[max_operands]
/// Operand) []Operand` and `callRegs(Inst) ?CallRegs` (null for an instruction that is not
/// a call).
pub fn Function(comptime Inst: type) type {
    return struct {
        const Self = @This();

        blocks: []Block,
        vregs: std.ArrayList(VReg) = .empty,

        pub const Block = struct {
            insts: std.ArrayList(Inst) = .empty,
        };

        pub fn init(gpa: std.mem.Allocator, n_blocks: usize) error{OutOfMemory}!Self {
            const blocks = try gpa.alloc(Block, n_blocks);
            for (blocks) |*b| b.* = .{};
            return .{ .blocks = blocks };
        }

        pub fn deinit(f: *Self, gpa: std.mem.Allocator) void {
            for (f.blocks) |*b| b.insts.deinit(gpa);
            gpa.free(f.blocks);
            f.vregs.deinit(gpa);
            f.* = undefined;
        }

        pub fn newVReg(f: *Self, gpa: std.mem.Allocator, class: RegClass, home: ?FrameRef) error{OutOfMemory}!Reg {
            const i: u32 = @intCast(f.vregs.items.len);
            try f.vregs.append(gpa, .{ .class = class, .home = home });
            return Reg.virt(i);
        }

        pub fn classOf(f: *const Self, r: Reg) RegClass {
            return if (r.isVirtual()) f.vregs.items[r.index()].class else r.physClass();
        }

        /// No virtual register is left: the allocator's postcondition.
        pub fn allPhysical(f: *Self) bool {
            for (f.blocks) |*b| for (b.insts.items) |*inst| {
                var buf: [max_operands]Operand = undefined;
                for (inst.operands(&buf)) |o| if (o.reg.*.isVirtual()) return false;
            };
            return true;
        }

        /// Whether an instruction names a physical register in `set`: the selector must
        /// leave the allocator's and the encoder's scratch registers alone.
        pub fn namesAny(f: *Self, set: RegSet) bool {
            for (f.blocks) |*b| for (b.insts.items) |*inst| {
                var buf: [max_operands]Operand = undefined;
                for (inst.operands(&buf)) |o| {
                    if (!o.reg.*.isVirtual() and regBit(o.reg.*) & set != 0) return true;
                }
            };
            return false;
        }

        /// Physical registers flow as the call constraints say: an instruction reads one only
        /// after something in its block wrote it (a call's `defs` included), every argument
        /// register written before a call is in its `uses`, and a call's clobbers kill what
        /// it does not define. Registers in `block_in` (those no call clobbers) may be read
        /// anywhere, and block 0 may read every register (the incoming arguments).
        pub fn callRegsAgree(f: *Self, block_in: RegSet) bool {
            for (f.blocks, 0..) |*b, bi| {
                var avail: RegSet = if (bi == 0) ~@as(RegSet, 0) else block_in;
                // Written in this block and not yet read.
                var pending: RegSet = 0;
                for (b.insts.items) |*inst| {
                    var buf: [max_operands]Operand = undefined;
                    const ops = inst.operands(&buf);
                    for (ops) |o| {
                        if (o.kind != .use or o.reg.*.isVirtual()) continue;
                        if (avail & regBit(o.reg.*) == 0) return false;
                        pending &= ~regBit(o.reg.*);
                    }
                    if (inst.callRegs()) |c| {
                        if (c.uses & ~avail != 0) return false;
                        if (pending & c.clobbers & ~c.uses != 0) return false;
                        avail = (avail & ~c.clobbers) | c.defs;
                        pending &= ~c.clobbers;
                    }
                    for (ops) |o| {
                        if (o.kind != .def or o.reg.*.isVirtual()) continue;
                        avail |= regBit(o.reg.*);
                        pending |= regBit(o.reg.*);
                    }
                }
            }
            return true;
        }

        /// Every homeless virtual register is defined and used inside one block with no
        /// call in between, so it never holds a reference across a safepoint the stack map
        /// cannot see.
        pub fn tempsStayLocal(f: *Self, gpa: std.mem.Allocator) error{OutOfMemory}!bool {
            // Per vreg: the block it was defined in, and whether a call has passed since.
            const def_block = try gpa.alloc(u32, f.vregs.items.len);
            defer gpa.free(def_block);
            const crossed = try gpa.alloc(bool, f.vregs.items.len);
            defer gpa.free(crossed);
            @memset(def_block, std.math.maxInt(u32));
            @memset(crossed, false);
            var live: std.ArrayList(u32) = .empty;
            defer live.deinit(gpa);
            for (f.blocks, 0..) |*b, bi| {
                live.clearRetainingCapacity();
                for (b.insts.items) |*inst| {
                    var buf: [max_operands]Operand = undefined;
                    const ops = inst.operands(&buf);
                    for (ops) |o| {
                        if (o.kind != .use or !o.reg.*.isVirtual()) continue;
                        const v = o.reg.*.index();
                        if (f.vregs.items[v].home != null) continue;
                        if (def_block[v] != bi or crossed[v]) return false;
                    }
                    if (inst.callRegs() != null) for (live.items) |v| {
                        crossed[v] = true;
                    };
                    for (ops) |o| {
                        if (o.kind != .def or !o.reg.*.isVirtual()) continue;
                        const v = o.reg.*.index();
                        if (f.vregs.items[v].home != null) continue;
                        if (def_block[v] == std.math.maxInt(u32)) try live.append(gpa, v);
                        def_block[v] = @intCast(bi);
                        crossed[v] = false;
                    }
                }
            }
            return true;
        }
    };
}

/// The frame: the fixed `FrameLayout` part, then the allocator's spill slots, 8 bytes each,
/// then, right below the ISA's saved-register area, the callee-saved registers the fn
/// writes.
pub const Frame = struct {
    layout: FrameLayout,
    spills: u32 = 0,
    /// The callee-saved registers the allocator handed out, which the prologue saves and
    /// every epilogue restores.
    saved: RegSet = 0,

    pub fn deinit(f: *Frame, gpa: std.mem.Allocator) void {
        f.layout.deinit(gpa);
        f.* = undefined;
    }

    pub fn newSpill(f: *Frame) FrameRef {
        f.spills += 1;
        return .{ .spill = f.spills - 1 };
    }

    /// The bytes the prologue opens, a multiple of the stack alignment.
    pub fn size(f: *const Frame) u64 {
        return std.mem.alignForward(u64, @as(u64, f.layout.frame) + @as(u64, f.spills) * 8, f.layout.stack_align) + f.savedBytes();
    }

    /// The callee-save area at the top of the frame, just below the saved-register area, a
    /// multiple of the stack alignment.
    pub fn savedBytes(f: *const Frame) u32 {
        return std.mem.alignForward(u32, @as(u32, @popCount(f.saved)) * 8, f.layout.stack_align);
    }

    /// The sp-relative offset of a frame object. `incoming` is relative to the
    /// saved-register area instead: the encoder handles it.
    pub fn spOffset(f: *const Frame, ref: FrameRef) u32 {
        return switch (ref) {
            .slot => |s| f.layout.slot_off[s],
            .value => |v| blk: {
                std.debug.assert(f.layout.value_off[v] != FrameLayout.NO_CELL);
                break :blk f.layout.value_off[v];
            },
            .spill => |i| f.layout.frame + i * 8,
            .sret_save => f.layout.sret_save_off,
            .c_scratch => f.layout.c_scratch_off,
            .outgoing => 0,
            .layout => |off| off,
            .incoming => unreachable,
        };
    }
};

/// Add a copy of `bytes` to `literals` unless it is there.
pub fn addLiteral(gpa: std.mem.Allocator, literals: *std.ArrayList(Link.Literal), hash: u64, bytes: []const u8) error{OutOfMemory}!void {
    for (literals.items) |l| if (l.hash == hash and std.mem.eql(u8, l.bytes, bytes)) return;
    const copy = try gpa.dupe(u8, bytes);
    errdefer gpa.free(copy);
    try literals.append(gpa, .{ .hash = hash, .bytes = copy });
}

/// Tag the code from `off` on with source `line`: a row only where the line changes, and
/// an instruction that encodes to nothing gives its offset to the next one's line.
pub fn markLine(gpa: std.mem.Allocator, lines: *std.ArrayList(Link.LineRow), off: u32, line: u32) error{OutOfMemory}!void {
    if (line == Ir.no_line) return;
    if (lines.items.len > 0) {
        const last = &lines.items[lines.items.len - 1];
        if (last.line == line) return;
        if (last.off == off) {
            last.line = line;
            if (lines.items.len > 1 and lines.items[lines.items.len - 2].line == line) _ = lines.pop();
            return;
        }
    }
    try lines.append(gpa, .{ .off = off, .line = line });
}

const testing = std.testing;

test "Reg: physical and virtual registers keep their file and number" {
    try testing.expectEqual(@as(u32, 9), Reg.gp(9).hw());
    try testing.expectEqual(RegClass.gpr, Reg.gp(9).physClass());
    try testing.expectEqual(@as(u32, 16), Reg.fp(16).hw());
    try testing.expectEqual(RegClass.fpr, Reg.fp(16).physClass());
    try testing.expect(!Reg.fp(31).isVirtual());
    try testing.expect(Reg.virt(0).isVirtual());
    try testing.expectEqual(@as(u32, 7), Reg.virt(7).index());
    try testing.expect(regBit(Reg.gp(0)) != regBit(Reg.fp(0)));
}

test "Frame: the callee-save area holds every saved register, 16-aligned" {
    var frame: Frame = .{ .layout = undefined };
    frame.layout.stack_align = 16;
    for (19..29) |n| frame.saved |= regBit(Reg.gp(@intCast(n)));
    for (8..16) |n| frame.saved |= regBit(Reg.fp(@intCast(n)));
    try testing.expectEqual(@as(u32, 144), frame.savedBytes());
}

test "Frame: an 8-aligned stack rounds spills and the callee-save area to 8" {
    var frame: Frame = .{ .layout = undefined };
    frame.layout.frame = 8;
    frame.layout.stack_align = 8;
    frame.spills = 1;
    for (19..22) |n| frame.saved |= regBit(Reg.gp(@intCast(n)));
    try testing.expectEqual(@as(u32, 24), frame.savedBytes());
    try testing.expectEqual(@as(u64, 40), frame.size());
}
