//! Shared helpers for the integration tests that build a toy program with the `toy` built
//! alongside this test binary and run the result.

const std = @import("std");
const Io = std.Io;

/// The absolute install path of the `toy` this test binary was built with. build.zig
/// installs it before any integration test runs, under `test` and `test-bin` alike, so a
/// test never drives a stale or missing compiler.
pub const toy_exe: []const u8 = @import("test_options").toy_exe;

/// A missing compiler is a failure, never a skip: a skip here once hid every CLI test on a
/// fresh checkout, where nothing had installed `toy` yet.
pub fn requireToy(io: Io) !void {
    Io.Dir.accessAbsolute(io, toy_exe, .{}) catch |e| {
        std.debug.print("no toy at {s} ({t}); run the integration tests through 'zig build test' or 'zig build test-bin'\n", .{ toy_exe, e });
        return error.ToyMissing;
    };
}

pub const runner = @import("runner.zig");

var config_once: ?runner.Config = null;

/// The test target and runner, from `TOY_TEST_TARGET` and `TOY_TEST_RUNNER`. A value
/// that does not parse fails every test that asks, rather than quietly testing the host.
pub fn config() !runner.Config {
    if (config_once) |c| return c;
    const c = runner.Config.fromEnv(std.testing.environ, std.process.Environ.getPosix) catch |e| {
        std.debug.print("TOY_TEST_TARGET / TOY_TEST_RUNNER: {t}\n", .{e});
        return e;
    };
    config_once = c;
    return c;
}

/// A test that builds a binary with toy and runs it. It skips, naming why, when toy
/// cannot emit the test target or the runner cannot run it.
pub fn skipUnlessRunnable(io: Io) !void {
    try requireToy(io);
    try skipFor((try config()).skipReason());
}

/// A test of `toy run`, which runs only what it builds for the host, on the host. Its
/// builds name no target, so it skips when `TOY_TEST_TARGET` names another.
pub fn skipUnlessHostRun(io: Io) !void {
    try requireToy(io);
    const c = try config();
    const host = runner.Target.host orelse return skipFor("this host is not a target toy builds for");
    if (!c.target.eql(host)) return skipFor("a `toy run` test runs on the host's target, and TOY_TEST_TARGET names another");
    try skipFor((runner.Config{ .target = host, .runner = .native, .explicit_target = false }).skipReason());
}

fn skipFor(reason: ?[]const u8) !void {
    return runner.skip(std.testing.io, reason orelse return);
}

var target_args: [2][]const u8 = undefined;

/// `runner.Config.targetArgs` of the test config.
pub fn targetArgs() ![]const []const u8 {
    return (try config()).targetArgs(&target_args);
}

/// `toy_exe` then `args`, plus `targetArgs` for a build that names no target; the
/// caller frees the slice. A `toy run` keeps the host: it runs only what it builds for
/// the host.
pub fn toyArgv(gpa: std.mem.Allocator, args: []const []const u8) ![]const []const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    errdefer argv.deinit(gpa);
    try argv.append(gpa, toy_exe);
    try argv.appendSlice(gpa, args);
    if (verbOf(args) == .build) {
        const names_target = for (args) |a| {
            if (std.mem.startsWith(u8, a, "--target")) break true;
        } else false;
        // Right after the verb, or first with none: at the end they would be the value of
        // a trailing flag that lacks one.
        const at = 1 + for (args, 0..) |a, i| {
            if (std.mem.eql(u8, a, "--")) break 0;
            if (std.mem.eql(u8, a, "build")) break i + 1;
        } else 0;
        if (!names_target) try argv.insertSlice(gpa, at, try targetArgs());
    }
    return argv.toOwnedSlice(gpa);
}

pub const Verb = enum { build, run, check, other };

/// What a `toy` command line does: `build` is also the verb of a bare `toy main.toy`, and
/// `--emit` stops before code.
pub fn verbOf(args: []const []const u8) Verb {
    var bare_word = false;
    for (args) |a| {
        if (std.mem.eql(u8, a, "--")) break;
        if (std.mem.eql(u8, a, "--emit") or std.mem.startsWith(u8, a, "--emit=")) return .other;
        if (std.mem.startsWith(u8, a, "-")) continue;
        if (std.mem.eql(u8, a, "build")) return .build;
        if (std.mem.eql(u8, a, "run")) return .run;
        if (std.mem.eql(u8, a, "check")) return .check;
        if (std.mem.eql(u8, a, "explain") or std.mem.eql(u8, a, "lsp")) return .other;
        bare_word = true;
    }
    // With no subcommand toy builds its words as files, whatever they are named. A word
    // here may also be a flag's value; a line of only flags builds nothing either way.
    return if (bare_word) .build else .other;
}

/// The skip a test of the `toy` command line `args` needs: a build must emit the test
/// target, a run must run on the host, and the rest only need toy.
pub fn skipUnlessToyCan(io: Io, args: []const []const u8) !void {
    switch (verbOf(args)) {
        .build => try skipUnlessRunnable(io),
        .run => try skipUnlessHostRun(io),
        .check, .other => try requireToy(io),
    }
}

/// Run a built binary through the test runner, both streams captured (caller frees).
pub fn run(gpa: std.mem.Allocator, io: Io, o: runner.RunOptions) !std.process.RunResult {
    return runner.run((try config()).runner, gpa, io, o);
}

/// Write `entry_src` to `dir_name/main.toy`, build it to `dir_name/prog`, and return the
/// binary's absolute path (owned by `gpa`). Keeping the `main.toy`/`prog` basenames fixed
/// matters: the binary embeds them, so two builds only compare equal with the same names.
pub fn compile(gpa: std.mem.Allocator, io: Io, dir_name: []const u8, entry_src: []const u8, flags: []const []const u8) ![:0]u8 {
    return compileTo(gpa, io, dir_name, dir_name, entry_src, flags);
}

/// `compile` with the binary in `out_dir`. A debug build embeds its source paths, so two
/// builds compare equal only from the same `src_dir`.
fn compileTo(gpa: std.mem.Allocator, io: Io, src_dir: []const u8, out_dir: []const u8, entry_src: []const u8, flags: []const []const u8) ![:0]u8 {
    try Io.Dir.cwd().createDirPath(io, src_dir);
    try Io.Dir.cwd().createDirPath(io, out_dir);
    const main_path = try std.fmt.allocPrint(gpa, "{s}/main.toy", .{src_dir});
    defer gpa.free(main_path);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = main_path, .data = entry_src });

    const out_bin = try std.fmt.allocPrint(gpa, "{s}/prog", .{out_dir});
    defer gpa.free(out_bin);

    const args = try std.mem.concat(gpa, []const u8, &.{ &.{ "build", main_path, "-o", out_bin }, flags });
    defer gpa.free(args);
    const argv = try toyArgv(gpa, args);
    defer gpa.free(argv);

    var child = try std.process.spawn(io, .{ .argv = argv, .stdout = .pipe, .stderr = .pipe });
    const term = try child.wait(io);
    if (term != .exited or term.exited != 0) return error.CompileFailed;

    return Io.Dir.cwd().realPathFileAlloc(io, out_bin, gpa);
}

/// Build `src` with `flags` at -j1 and at -j8 (each `--no-cache`, from `dir_name` into
/// fresh subdirs of it) and expect the two images to be identical; with `exit` set, also expect the
/// -j1 binary to exit with it. Every byte must match: the code signature has no nonce, only
/// the `-o` basename (which `compile` keeps fixed), so any difference is a -jN leak.
pub fn expectDeterministicBuild(gpa: std.mem.Allocator, io: Io, dir_name: []const u8, src: []const u8, flags: []const []const u8, exit: ?u8) !void {
    try skipUnlessRunnable(io);
    Io.Dir.cwd().deleteTree(io, dir_name) catch {};
    defer Io.Dir.cwd().deleteTree(io, dir_name) catch {};

    const one = try buildImage(gpa, io, dir_name, "-j1", src, flags);
    defer one.deinit(gpa);
    const many = try buildImage(gpa, io, dir_name, "-j8", src, flags);
    defer many.deinit(gpa);
    if (std.mem.indexOfDiff(u8, one.bytes, many.bytes)) |at| {
        std.debug.print("-j1 and -j8 images differ at byte {d} of {d} and {d}\n", .{ at, one.bytes.len, many.bytes.len });
        return error.TestExpectedEqual;
    }
    if (exit) |code| try std.testing.expectEqual(code, try runExit(gpa, io, one.prog));
}

const Image = struct {
    prog: [:0]u8,
    bytes: []u8,

    fn deinit(img: Image, gpa: std.mem.Allocator) void {
        gpa.free(img.prog);
        gpa.free(img.bytes);
    }
};

/// `compile` at `jobs` (`-jN`) from `dir_name` into `dir_name/jN`, with the image read back.
fn buildImage(gpa: std.mem.Allocator, io: Io, dir_name: []const u8, jobs: []const u8, src: []const u8, flags: []const []const u8) !Image {
    const sub = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ dir_name, jobs[1..] });
    defer gpa.free(sub);
    const args = try std.mem.concat(gpa, []const u8, &.{ &.{ "--no-cache", jobs }, flags });
    defer gpa.free(args);
    const prog = try compileTo(gpa, io, dir_name, sub, src, args);
    errdefer gpa.free(prog);
    return .{ .prog = prog, .bytes = try Io.Dir.cwd().readFileAlloc(io, prog, gpa, .unlimited) };
}

/// Run the built `toy` with `args` in the directory `cwd_abs` (absolute), which owns the
/// `.toy/` cache the build reads and writes. Fails unless toy exits 0.
pub fn buildIn(gpa: std.mem.Allocator, io: Io, cwd_abs: []const u8, args: []const []const u8) !void {
    const argv = try toyArgv(gpa, args);
    defer gpa.free(argv);
    var child = try std.process.spawn(io, .{ .argv = argv, .cwd = .{ .path = cwd_abs }, .stdout = .pipe, .stderr = .pipe });
    const term = try child.wait(io);
    if (term != .exited or term.exited != 0) return error.CompileFailed;
}

/// `runExit` of the program at `rel`, a path relative to `cwd_abs`.
pub fn runExitIn(gpa: std.mem.Allocator, io: Io, cwd_abs: []const u8, rel: []const u8) !u8 {
    const prog = try std.fs.path.join(gpa, &.{ cwd_abs, rel });
    defer gpa.free(prog);
    return runExit(gpa, io, prog);
}

pub fn runExit(gpa: std.mem.Allocator, io: Io, prog: []const u8) !u8 {
    const res = try run(gpa, io, .{ .argv = &.{prog} });
    gpa.free(res.stdout);
    gpa.free(res.stderr);
    return switch (res.term) {
        .exited => |c| c,
        else => error.ChildCrashed,
    };
}

/// Whether two Mach-O images are the same program: every section outside `__DWARF` at the
/// same address with the same bytes, the same `__LINKEDIT` up to the code signature (the
/// dyld fixups and imports, the symbol table), the same dylibs and rpaths, and the same
/// entry point. A debug build's line table and source paths live in `__DWARF`, and the
/// signature hashes them, so two sources that are the same program written on other lines
/// differ only there.
pub fn sameCode(a: []const u8, b: []const u8) bool {
    const lc_segment_64 = 0x19;
    const lc_main = 0x80000028;
    const lc_code_signature = 0x1d;
    const lc_load_dylib = 0xc;
    const lc_load_weak_dylib = 0x80000018;
    const lc_rpath = 0x8000001c;
    const s_zerofill = 0x1;
    const rd32 = struct {
        fn f(img: []const u8, off: usize) u32 {
            return std.mem.readInt(u32, img[off..][0..4], .little);
        }
    }.f;
    const rd64 = struct {
        fn f(img: []const u8, off: usize) u64 {
            return std.mem.readInt(u64, img[off..][0..8], .little);
        }
    }.f;
    const sigOff = struct {
        fn f(img: []const u8) usize {
            var o: usize = 32;
            for (0..rd32(img, 16)) |_| {
                if (rd32(img, o) == lc_code_signature) return rd32(img, o + 8);
                o += rd32(img, o + 4);
            }
            return img.len;
        }
    }.f;
    if (a.len < 32 or b.len < 32 or rd32(a, 16) != rd32(b, 16)) return false;
    var oa: usize = 32;
    var ob: usize = 32;
    for (0..rd32(a, 16)) |_| {
        const cmd = rd32(a, oa);
        if (cmd != rd32(b, ob)) return false;
        const size_a = rd32(a, oa + 4);
        switch (cmd) {
            lc_segment_64 => {
                const seg = a[oa + 8 ..][0..16];
                if (!std.mem.eql(u8, seg, b[ob + 8 ..][0..16])) return false;
                const name = std.mem.sliceTo(seg, 0);
                const nsects = rd32(a, oa + 64);
                if (nsects != rd32(b, ob + 64)) return false;
                if (std.mem.eql(u8, name, "__LINKEDIT")) {
                    const la = a[@intCast(rd64(a, oa + 40))..sigOff(a)];
                    const lb = b[@intCast(rd64(b, ob + 40))..sigOff(b)];
                    if (!std.mem.eql(u8, la, lb)) return false;
                }
                if (!std.mem.eql(u8, name, "__DWARF")) for (0..nsects) |i| {
                    const sa = oa + 72 + i * 80;
                    const sb = ob + 72 + i * 80;
                    // name, segment, addr and size
                    if (!std.mem.eql(u8, a[sa..][0..48], b[sb..][0..48])) return false;
                    // A zero-fill section (__bss) has no file bytes: its offset is 0, so a
                    // compare would read the load commands instead.
                    if (rd32(a, sa + 64) & 0xff == s_zerofill) continue;
                    const size = rd64(a, sa + 40);
                    if (!std.mem.eql(u8, a[rd32(a, sa + 48)..][0..size], b[rd32(b, sb + 48)..][0..size])) return false;
                };
            },
            lc_main => if (rd64(a, oa + 8) != rd64(b, ob + 8)) return false,
            lc_load_dylib, lc_load_weak_dylib, lc_rpath => if (!std.mem.eql(u8, a[oa..][0..size_a], b[ob..][0..rd32(b, ob + 4)])) return false,
            else => {},
        }
        oa += size_a;
        ob += rd32(b, ob + 4);
    }
    return true;
}

/// The stdout of `prog`, which must exit 0.
pub fn runStdout(gpa: std.mem.Allocator, io: Io, prog: []const u8) ![]u8 {
    const res = try run(gpa, io, .{ .argv = &.{prog} });
    gpa.free(res.stderr);
    errdefer gpa.free(res.stdout);
    if (res.term != .exited or res.term.exited != 0) return error.ChildFailed;
    return res.stdout;
}

pub const ToolOutput = struct {
    out: []u8,
    err: []u8,
    term: std.process.Child.Term,

    pub fn deinit(o: ToolOutput, gpa: std.mem.Allocator) void {
        gpa.free(o.out);
        gpa.free(o.err);
    }
};

/// `argv` run in `cwd_abs` (the test's cwd when null) with both streams captured, or
/// null when the tool is not installed, so a test can skip on a host without it.
pub fn runTool(gpa: std.mem.Allocator, io: Io, cwd_abs: ?[]const u8, argv: []const []const u8) !?ToolOutput {
    var child = std.process.spawn(io, .{
        .argv = argv,
        .cwd = if (cwd_abs) |c| .{ .path = c } else .inherit,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    }) catch |e| switch (e) {
        error.FileNotFound => return null,
        else => return e,
    };
    errdefer child.kill(io);
    var rdr = child.stdout.?.readerStreaming(io, &.{});
    const out = try rdr.interface.allocRemaining(gpa, .limited(1 << 22));
    errdefer gpa.free(out);
    var erdr = child.stderr.?.readerStreaming(io, &.{});
    const err = try erdr.interface.allocRemaining(gpa, .limited(1 << 22));
    errdefer gpa.free(err);
    return .{ .out = out, .err = err, .term = try child.wait(io) };
}

/// The built `toy` run with `args` (see `toyArgv`) in `cwd_abs` (the test's cwd when
/// null), both streams captured.
pub fn toyIn(gpa: std.mem.Allocator, io: Io, cwd_abs: ?[]const u8, args: []const []const u8) !ToolOutput {
    const argv = try toyArgv(gpa, args);
    defer gpa.free(argv);
    return (try runTool(gpa, io, cwd_abs, argv)) orelse error.ToyMissing;
}

/// What `prog` wrote to stderr, and how it ended.
pub fn runStderr(gpa: std.mem.Allocator, io: Io, prog: []const u8) !struct { err: []u8, term: std.process.Child.Term } {
    const res = try run(gpa, io, .{ .argv = &.{prog} });
    gpa.free(res.stdout);
    return .{ .err = res.stderr, .term = res.term };
}

/// Build `src` at -O0 and at -O1 into separate dirs under `dir`, run each, and expect
/// `want` on stdout from both.
pub fn expectStdoutAtBothLevels(gpa: std.mem.Allocator, io: Io, dir: []const u8, src: []const u8, want: []const u8) !void {
    return expectStdoutAtBothLevelsWith(gpa, io, dir, src, &.{}, want);
}

/// `expectStdoutAtBothLevels` with extra build `flags`.
pub fn expectStdoutAtBothLevelsWith(gpa: std.mem.Allocator, io: Io, dir: []const u8, src: []const u8, flags: []const []const u8, want: []const u8) !void {
    Io.Dir.cwd().deleteTree(io, dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, dir) catch {};
    for ([_][]const u8{ "-O0", "-O1" }) |level| {
        const sub = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ dir, level[1..] });
        defer gpa.free(sub);
        const args = try std.mem.concat(gpa, []const u8, &.{ &.{ "--no-cache", level }, flags });
        defer gpa.free(args);
        const prog = try compile(gpa, io, sub, src, args);
        defer gpa.free(prog);
        const out = try runStdout(gpa, io, prog);
        defer gpa.free(out);
        std.testing.expectEqualStrings(want, out) catch |e| {
            std.debug.print("at {s}\n", .{level});
            return e;
        };
    }
}

/// A syntax feature proven to be pure sugar: each case in `cases_dir` whose name starts
/// with `prefix` must build, at every level in `levels`, to the same binary as its
/// hand-desugared twin at the same path under `twins_dir` (`sameCode`), and every twin must
/// have a case.
pub const Twins = struct {
    cases_dir: []const u8,
    twins_dir: []const u8,
    prefix: []const u8 = "",
    tmp: []const u8,
    /// Optimization flags to build each pair at; empty builds once at the default level.
    levels: []const []const u8 = &.{},
};

pub fn expectTwins(gpa: std.mem.Allocator, io: Io, t: Twins) !void {
    Io.Dir.cwd().deleteTree(io, t.tmp) catch {};
    defer Io.Dir.cwd().deleteTree(io, t.tmp) catch {};

    var root = try Io.Dir.cwd().openDir(io, t.cases_dir, .{ .iterate = true });
    defer root.close(io);
    var walker = try root.walk(gpa);
    defer walker.deinit();

    var compared: usize = 0;
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, ".toy")) continue;
        if (!std.mem.startsWith(u8, entry.basename, t.prefix)) continue;
        const case_path = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ t.cases_dir, entry.path });
        defer gpa.free(case_path);
        const twin_path = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ t.twins_dir, entry.path });
        defer gpa.free(twin_path);
        const case_src = try Io.Dir.cwd().readFileAlloc(io, case_path, gpa, .unlimited);
        defer gpa.free(case_src);
        const twin_src = Io.Dir.cwd().readFileAlloc(io, twin_path, gpa, .unlimited) catch {
            std.debug.print("case {s} has no twin at {s}\n", .{ case_path, twin_path });
            return error.MissingTwin;
        };
        defer gpa.free(twin_src);

        const levels: []const []const u8 = if (t.levels.len == 0) &.{""} else t.levels;
        for (levels) |level| {
            // `--no-cache`: a warm cache could hand the twin the case's cached code, and
            // the comparison would pass without testing anything.
            const a = try buildBytes(gpa, io, t.tmp, entry.path, "case", level, case_src, case_path);
            defer gpa.free(a);
            const b = try buildBytes(gpa, io, t.tmp, entry.path, "twin", level, twin_src, twin_path);
            defer gpa.free(b);
            if (!sameCode(a, b)) {
                std.debug.print("case {s} differs from its twin at {s} ({d} vs {d} bytes)\n", .{ case_path, level, a.len, b.len });
                return error.TestExpectedEqual;
            }
        }
        compared += 1;
    }
    // Every twin must have a case, so a renamed or deleted case cannot leave a stale twin.
    try std.testing.expect(compared > 0);
    try std.testing.expectEqual(try countToy(gpa, io, t.twins_dir), compared);
}

fn buildBytes(gpa: std.mem.Allocator, io: Io, tmp: []const u8, rel: []const u8, side: []const u8, level: []const u8, src: []const u8, src_path: []const u8) ![]u8 {
    const dir = try std.fmt.allocPrint(gpa, "{s}/{s}/{s}{s}", .{ tmp, rel, side, level });
    defer gpa.free(dir);
    const flags: []const []const u8 = if (level.len == 0) &.{"--no-cache"} else &.{ "--no-cache", level };
    const prog = compile(gpa, io, dir, src, flags) catch |e| {
        std.debug.print("failed to build {s} at {s}\n", .{ src_path, level });
        return e;
    };
    defer gpa.free(prog);
    return Io.Dir.cwd().readFileAlloc(io, prog, gpa, .unlimited);
}

fn countToy(gpa: std.mem.Allocator, io: Io, path: []const u8) !usize {
    var dir = try Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(gpa);
    defer walker.deinit();
    var n: usize = 0;
    while (try walker.next(io)) |entry| {
        if (entry.kind == .file and std.mem.endsWith(u8, entry.path, ".toy")) n += 1;
    }
    return n;
}

/// Lets a test program import `core/*`: the raw heap, descriptor and text self-checks
/// have no std surface until the testing epic.
pub const dev_core_imports = "--dev-core-imports";

/// `compile` + `runExit` in a fresh `dir`, removed afterwards.
pub fn buildAndRun(gpa: std.mem.Allocator, io: Io, dir: []const u8, src: []const u8) !u8 {
    Io.Dir.cwd().deleteTree(io, dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, dir) catch {};
    const prog = try compile(gpa, io, dir, src, &.{});
    defer gpa.free(prog);
    return runExit(gpa, io, prog);
}

/// Build `src` at -O0 and at -O1 into separate dirs under `dir` and return both exit codes.
pub fn exitAtBothLevels(gpa: std.mem.Allocator, io: Io, dir: []const u8, src: []const u8) ![2]u8 {
    Io.Dir.cwd().deleteTree(io, dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, dir) catch {};
    var codes: [2]u8 = undefined;
    for ([_][]const u8{ "-O0", "-O1" }, 0..) |level, i| {
        const sub = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ dir, level[1..] });
        defer gpa.free(sub);
        const prog = try compile(gpa, io, sub, src, &.{ "--no-cache", level });
        defer gpa.free(prog);
        codes[i] = try runExit(gpa, io, prog);
    }
    return codes;
}

/// The `--emit ir` text of `path` built with `flags` (owned).
pub fn emitIr(gpa: std.mem.Allocator, io: Io, path: []const u8, flags: []const []const u8) ![]u8 {
    const bin = toy_exe;
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.appendSlice(gpa, &.{ bin, "--emit", "ir" });
    try argv.appendSlice(gpa, flags);
    try argv.append(gpa, path);
    var child = try std.process.spawn(io, .{ .argv = argv.items, .stdout = .pipe });
    var rdr = child.stdout.?.readerStreaming(io, &.{});
    const ir = try rdr.interface.allocRemaining(gpa, .limited(1 << 22));
    errdefer gpa.free(ir);
    const term = try child.wait(io);
    if (term != .exited or term.exited != 0) return error.EmitFailed;
    return ir;
}

/// The body of `fn <name>(` in `ir`, up to its closing brace.
pub fn irBody(ir: []const u8, name: []const u8) ?[]const u8 {
    var buf: [128]u8 = undefined;
    const head = std.fmt.bufPrint(&buf, "fn {s}(", .{name}) catch return null;
    const at = if (std.mem.startsWith(u8, ir, head)) 0 else (std.mem.indexOf(u8, ir, head) orelse return null);
    const end = std.mem.indexOfPos(u8, ir, at, "\n}\n") orelse ir.len;
    return ir[at..end];
}

test "verbOf: a bare file builds, --emit stops before code, and flags are not verbs" {
    const t = std.testing;
    try t.expectEqual(Verb.build, verbOf(&.{ "build", "a.toy" }));
    try t.expectEqual(Verb.build, verbOf(&.{ "-o", "out", "a.toy" }));
    try t.expectEqual(Verb.build, verbOf(&.{ "--color", "never", "build" }));
    try t.expectEqual(Verb.run, verbOf(&.{ "run", "a.toy", "--", "build" }));
    try t.expectEqual(Verb.check, verbOf(&.{ "check", "a.toy" }));
    try t.expectEqual(Verb.other, verbOf(&.{ "--emit", "parse", "a.toy" }));
    try t.expectEqual(Verb.other, verbOf(&.{ "explain", "R0001" }));
    try t.expectEqual(Verb.build, verbOf(&.{ "fun", "-o", "f1" }));
    try t.expectEqual(Verb.check, verbOf(&.{ "--color", "never", "check", "a.toy" }));
    try t.expectEqual(Verb.other, verbOf(&.{"--help"}));
}
