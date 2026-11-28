//! User dylibs through the CLI: `extern "name"` blocks and `-l`/`-L` against the C
//! libraries build.zig builds into zig-out/test-lib (tests/corpora/language-features/
//! ffi/clib). Each library is its own LC_LOAD_DYLIB, the binary runs at -O0 and -O1, a
//! -j1 build equals a -j8 one, and a warm rebuild follows a changed library set.

const std = @import("std");
const Io = std.Io;
const harness = @import("harness.zig");
const ObjRead = @import("toy_compiler").ObjRead;

/// The folder of the C libraries built for the test target.
fn libDir() ![]const u8 {
    return (try harness.config()).libDir();
}

/// The test target's object format: what its binaries name their imports and libraries.
fn format() !@import("toy_compiler").Target.ObjectFormat {
    return (try harness.config()).target.objectFormat();
}

const calls_src =
    \\import std/io
    \\
    \\extern "toyffi" {
    \\    fn toyffi_add(a: int, b: int) -> int
    \\    fn toyffi_neg32(x: int32) -> int32
    \\    fn toyffi_scale(x: float, k: float) -> float
    \\    fn toyffi_mix(n: int, x: float) -> float
    \\    fn toyffi_counter_new(start: int) -> rawptr
    \\    fn toyffi_counter_bump(p: rawptr) -> int
    \\    fn toyffi_counter_free(p: rawptr)
    \\}
    \\
    \\extern "toyffi2" { fn toyffi2_twice(x: int) -> int }
    \\
    \\fn main() -> int {
    \\    a := unsafe { toyffi_add(40, 2) }
    \\    b := unsafe { toyffi_neg32(-5) }
    \\    s := unsafe { toyffi_scale(1.5, 4.0) }
    \\    m := unsafe { toyffi_mix(2, 0.25) }
    \\    c := unsafe { toyffi_counter_new(1) }
    \\    unsafe { toyffi_counter_bump(c) }
    \\    n := unsafe { toyffi_counter_bump(c) }
    \\    unsafe { toyffi_counter_free(c) }
    \\    t := unsafe { toyffi2_twice(n) }
    \\    io.println(if a == 42 && b == 5 && s == 6.0 && m == 2.25 && t == 6 { "ok" } else { "bad" })
    \\    0
    \\}
    \\
;

test "user dylibs: int, float and rawptr calls run at -O0 and -O1" {
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    try harness.skipUnlessRunnable(io);
    try harness.expectStdoutAtBothLevelsWith(gpa, io, ".toy-test-ffi-levels", calls_src, &.{ "-L", try libDir() }, "ok\n");
}

const cstr_src =
    \\import std/io
    \\import std/ffi
    \\import std/gc
    \\
    \\extern "toyffi" {
    \\    fn toyffi_greeting() -> cstr
    \\    fn toyffi_nothing() -> cstr
    \\    fn toyffi_echo(s: cstr) -> cstr
    \\    fn toyffi_shout(s: cstr) -> cstr
    \\}
    \\
    \\extern {
    \\    fn strlen(s: cstr) -> int
    \\    fn free(p: cstr)
    \\}
    \\
    \\fn main() -> int {
    \\    back := unsafe { toyffi_echo("round ".concat("trip").to_cstr()) }
    \\    gc.collect()
    \\    loud := unsafe { toyffi_shout(back) }
    \\    s := loud.to_str()
    \\    unsafe { free(loud) }
    \\    g := unsafe { toyffi_greeting() }
    \\    ok := back.to_str() == "round trip" && s == "ROUND TRIP!" && unsafe { strlen(g) } == 12 && unsafe { toyffi_nothing() }.is_null()
    \\    io.println(if ok { g.to_str() } else { "bad" })
    \\    0
    \\}
    \\
;

test "user dylibs: cstr params and returns run at -O0 and -O1" {
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    try harness.skipUnlessRunnable(io);
    try harness.expectStdoutAtBothLevelsWith(gpa, io, ".toy-test-ffi-cstr", cstr_src, &.{ "-L", try libDir() }, "hello from C\n");
}

const structs_src =
    \\import std/io
    \\import std/ffi
    \\import std/gc
    \\
    \\extern struct Small { a: int32, b: int8, c: int16 }
    \\extern struct Big { a: int, b: int, c: int, d: int8 }
    \\extern struct Vec2f { x: float32, y: float32 }
    \\extern struct Rect { min: Vec2f, max: Vec2f }
    \\extern struct Named { name: cstr, data: rawptr, n: uint16 }
    \\
    \\extern "toyffi" {
    \\    fn toyffi_small_make(a: int32, b: int8, c: int16) -> Small
    \\    fn toyffi_big_make(a: int) -> Big
    \\    fn toyffi_rect_grow(r: Rect, d: float32) -> Rect
    \\    fn toyffi_small_fill(mut s: Small, a: int32)
    \\    fn toyffi_named_echo(n: Named) -> Named
    \\    fn toyffi_scalef(x: float32, k: float32) -> float32
    \\    fn toyffi_counter_new(start: int) -> rawptr
    \\    fn toyffi_counter_bump(p: rawptr) -> int
    \\}
    \\
    \\fn main() -> int {
    \\    s := unsafe { toyffi_small_make(1, -2, 3) }
    \\    unsafe { toyffi_small_fill(s, 4) }
    \\    b := unsafe { toyffi_big_make(2) }
    \\    r := unsafe { toyffi_rect_grow(Rect { min: Vec2f { x: 1.0, y: 1.0 }, max: Vec2f { x: 2.0, y: 3.0 } }, 0.5) }
    \\    n := Named { name: "na".concat("me").to_cstr(), data: unsafe { toyffi_counter_new(s.a.into()) }, n: 1 }
    \\    gc.collect()
    \\    e := unsafe { toyffi_named_echo(n) }
    \\    gc.collect()
    \\    k := unsafe { toyffi_scalef(r.max.y, 2.0) }
    \\    ok := s.a == 5 && s.b == -1 && s.c == 300 && b.c == 6 && b.d == -2 && r.min.x == 0.5 && k == 7.0 && e.n == 2 && unsafe { toyffi_counter_bump(e.data) } == 6
    \\    io.println(if ok { e.name.to_str() } else { "bad" })
    \\    0
    \\}
    \\
;

test "user dylibs: float32 and extern structs by value and by pointer run at -O0 and -O1" {
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    try harness.skipUnlessRunnable(io);
    try harness.expectStdoutAtBothLevelsWith(gpa, io, ".toy-test-ffi-structs", structs_src, &.{ "-L", try libDir() }, "name\n");
}

const callbacks_src =
    \\import std/io
    \\import std/gc
    \\import std/vec
    \\
    \\extern struct Small { a: int32, b: int8, c: int16 }
    \\extern struct Big { a: int, b: int, c: int, d: int8 }
    \\extern struct I64 { v: int }
    \\extern struct Three { a: int, b: int, c: int }
    \\
    \\extern "toyffi" {
    \\    fn toyffi_each(n: int, cb: fn(int) -> int) -> int
    \\    fn toyffi_cb_narrow(cb: fn(int8, uint16, int32, bool, float32) -> int32) -> int
    \\    fn toyffi_cb_small(cb: fn(Small, int32) -> Small) -> int
    \\    fn toyffi_cb_big(cb: fn(Big) -> Big) -> int
    \\}
    \\
    \\extern {
    \\    fn qsort(mut base: Three, n: int, size: int, cmp: fn(rawptr, rawptr) -> int32)
    \\    fn memcpy(mut dst: I64, src: rawptr, n: int) -> rawptr
    \\}
    \\
    \\struct Ops { n: int }
    \\
    \\impl Ops {
    \\    fn tri(i: int) -> int { i * 3 }
    \\}
    \\
    \\struct Wrap[T] { v: T }
    \\
    \\impl Wrap[T] {
    \\    fn quad(i: int) -> int { i * 4 }
    \\}
    \\
    \\fn read(p: rawptr) -> int {
    \\    c := I64 { v: 0 }
    \\    unsafe { memcpy(c, p, 8) }
    \\    c.v
    \\}
    \\
    \\fn desc(a: rawptr, b: rawptr) -> int32 {
    \\    junk: Vec[str] = []
    \\    junk.push("x".concat("y"))
    \\    gc.collect()
    \\    if read(a) < read(b) { 1 } else if read(a) > read(b) { -1 } else { 0 }
    \\}
    \\
    \\fn main() -> int {
    \\    keep: Vec[str] = []
    \\    keep.push("o".concat("k"))
    \\    fn twice(i: int) -> int { i * 2 }
    \\    a := unsafe { toyffi_each(5, twice) }
    \\    b := unsafe { toyffi_each(3, fn(i) { i + 1 }) }
    \\    n := unsafe { toyffi_cb_narrow(fn(x, y, z, t, f) { if x == -3 && y == 65535 && z == -100000 && t && f == 1.5 { 7 } else { 0 } }) }
    \\    s := unsafe { toyffi_cb_small(fn(sm, k) { Small { a: sm.a + k, b: sm.b, c: sm.c } }) }
    \\    g := unsafe { toyffi_cb_big(fn(bg) { bg }) }
    \\    c := unsafe { toyffi_each(4, Ops.tri) } + unsafe { toyffi_each(3, Wrap[int].quad) }
    \\    t := Three { a: 1, b: 3, c: 2 }
    \\    unsafe { qsort(t, 3, 8, desc) }
    \\    ok := a == 20 && b == 6 && c == 30 && n == 7 && s == 29998017 && g == -3679 && t.a == 3 && t.b == 2 && t.c == 1
    \\    io.println(if ok { keep[0] } else { "bad" })
    \\    0
    \\}
    \\
;

test "user dylibs: capture-free toy fns as C callbacks run at -O0 and -O1" {
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    try harness.skipUnlessRunnable(io);
    try harness.expectStdoutAtBothLevelsWith(gpa, io, ".toy-test-ffi-callbacks", callbacks_src, &.{ "-L", try libDir() }, "ok\n");
}

test "a wild pointer in C still dies of SIGSEGV, not as a stack overflow, at -O0 and -O1" {
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    try harness.skipUnlessRunnable(io);
    const dir = ".toy-test-ffi-wild-pointer";
    Io.Dir.cwd().deleteTree(io, dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, dir) catch {};
    const src =
        \\import std/ffi
        \\extern fn strlen(s: int) -> int
        \\fn main() -> int { return unsafe { strlen(16) } }
        \\
    ;
    for ([_][]const u8{ "-O0", "-O1" }) |level| {
        const sub = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ dir, level[1..] });
        defer gpa.free(sub);
        const prog = try harness.compile(gpa, io, sub, src, &.{ "--no-cache", level });
        defer gpa.free(prog);
        const run = try harness.runStderr(gpa, io, prog);
        defer gpa.free(run.err);
        std.testing.expect(run.term == .signal and run.term.signal == .SEGV and run.err.len == 0) catch |e| {
            std.debug.print("{s}: {any}, stderr: {s}\n", .{ level, run.term, run.err });
            return e;
        };
    }
}

const varargs_src =
    \\import std/io
    \\import std/ffi
    \\
    \\extern struct Pair {
    \\    x: int,
    \\    y: int32,
    \\    z: bool,
    \\}
    \\
    \\extern "toyffi" {
    \\    fn toyffi_va_sum(scale: float, kinds: cstr, ...) -> float
    \\    fn toyffi_va_pair(p: Pair, n: int32, ...) -> int
    \\    fn toyffi_va_spill(a: int, b: int, c: int, d: int, e: int, f: int, g: int, h: int, i: int32, ...) -> int
    \\    fn toyffi_va_map(cb: fn(int) -> int, n: int, ...) -> int
    \\}
    \\
    \\extern {
    \\    fn snprintf(buf: cstr, n: int, f: cstr, ...) -> int32
    \\    fn malloc(n: int) -> cstr
    \\    fn free(p: cstr)
    \\}
    \\
    \\fn sq(x: int) -> int { x * x }
    \\
    \\fn main() -> int {
    \\    q := unsafe { toyffi_va_map(sq, 3, 1, 2, 3) }
    \\    r := unsafe { toyffi_va_map(fn(x) { x + 1 }, 2, 10, 20) }
    \\    s := unsafe { toyffi_va_sum(2.0, "ifif".to_cstr(), 1, 0.5, 3, 0.25) }
    \\    none := unsafe { toyffi_va_sum(1.0, "".to_cstr()) }
    \\    p := unsafe { toyffi_va_pair(Pair { x: 100, y: 20, z: true }, 3, 1, 2, 3) }
    \\    m := unsafe { toyffi_va_spill(1, 2, 3, 4, 5, 6, 7, 8, 9, 1000, 2.5, "A".to_cstr()) }
    \\    buf := unsafe { malloc(64) }
    \\    n := unsafe { snprintf(buf, 64, "%s=%lld/%.2f".to_cstr(), "k".to_cstr(), -12, 0.125) }
    \\    t := buf.to_str()
    \\    unsafe { free(buf) }
    \\    ok := q == 14 && r == 32 && s == 9.5 && none == 0.0 && p == 135 && m == 45 + 1000 + 25 + 65 && n == 10 && t == "k=-12/0.12"
    \\    io.println(if ok { t } else { "bad" })
    \\    0
    \\}
    \\
;

test "user dylibs: C varargs (ints, floats, cstr; a struct and stack args before them) run at -O0 and -O1" {
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    try harness.skipUnlessRunnable(io);
    try harness.expectStdoutAtBothLevelsWith(gpa, io, ".toy-test-ffi-varargs", varargs_src, &.{ "-L", try libDir() }, "k=-12/0.12\n");
}

test "user dylibs: a -j1 build equals a -j8 build at -O0 and -O1" {
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    try harness.expectDeterministicBuild(gpa, io, ".toy-test-ffi-j0", calls_src, &.{ "-O0", "-L", try libDir() }, 0);
    try harness.expectDeterministicBuild(gpa, io, ".toy-test-ffi-j1", calls_src, &.{ "-O1", "-L", try libDir() }, 0);
    try harness.expectDeterministicBuild(gpa, io, ".toy-test-ffi-sj0", structs_src, &.{ "-O0", "-L", try libDir() }, 0);
    try harness.expectDeterministicBuild(gpa, io, ".toy-test-ffi-sj1", structs_src, &.{ "-O1", "-L", try libDir() }, 0);
    try harness.expectDeterministicBuild(gpa, io, ".toy-test-ffi-cj0", callbacks_src, &.{ "-O0", "-L", try libDir() }, 0);
    try harness.expectDeterministicBuild(gpa, io, ".toy-test-ffi-cj1", callbacks_src, &.{ "-O1", "-L", try libDir() }, 0);
    try harness.expectDeterministicBuild(gpa, io, ".toy-test-ffi-vj0", varargs_src, &.{ "-O0", "-L", try libDir() }, 0);
    try harness.expectDeterministicBuild(gpa, io, ".toy-test-ffi-vj1", varargs_src, &.{ "-O1", "-L", try libDir() }, 0);
}

/// Run the built `toy` with `args` in `cwd_abs`, capturing its output (caller frees).
fn toyIn(gpa: std.mem.Allocator, io: Io, cwd_abs: []const u8, args: []const []const u8) !struct { out: []u8, err: []u8, code: u8 } {
    const r = try harness.toyIn(gpa, io, cwd_abs, args);
    return .{ .out = r.out, .err = r.err, .code = if (r.term == .exited) r.term.exited else 255 };
}

fn expectToy(gpa: std.mem.Allocator, io: Io, cwd: []const u8, args: []const []const u8, code: u8, stream: enum { out, err }, needles: []const []const u8) !void {
    const r = try toyIn(gpa, io, cwd, args);
    defer gpa.free(r.out);
    defer gpa.free(r.err);
    const text = if (stream == .out) r.out else r.err;
    errdefer std.debug.print("toy {s} {s} -> {d}\nstdout: {s}\nstderr: {s}\n", .{ args[0], args[1], r.code, r.out, r.err });
    try std.testing.expectEqual(code, r.code);
    for (needles) |n| {
        if (std.mem.indexOf(u8, text, n) == null) return error.TestExpectedSubstring;
    }
}

/// A fresh `root` with `files` written under it; returns its absolute path (owned).
fn project(gpa: std.mem.Allocator, io: Io, root: []const u8, files: []const [2][]const u8) ![:0]u8 {
    Io.Dir.cwd().deleteTree(io, root) catch {};
    try Io.Dir.cwd().createDirPath(io, root);
    for (files) |f| {
        const path = try std.fs.path.join(gpa, &.{ root, f[0] });
        defer gpa.free(path);
        try Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(path).?);
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = f[1] });
    }
    return Io.Dir.cwd().realPathFileAlloc(io, root, gpa);
}

const add_src = "extern \"toyffi\" { fn toyffi_add(a: int, b: int) -> int }\nfn main() -> int { unsafe { toyffi_add(40, 2) } }\n";

/// What the library errors say for the test target, whose system libraries the build reads.
const TargetLibs = struct {
    bad_file: []const u8,
    not_found: []const u8,
    not_found_note: []const u8,
    format_error: []const u8,
};

fn targetLibs() !TargetLibs {
    const t = (try harness.config()).target;
    return switch (t.os) {
        .macos => .{
            .bad_file = "vendor/libbad.dylib",
            .not_found = "/usr/local/lib, /usr/lib or the system library cache",
            .not_found_note = "on macOS toy looked for libtoy-no-such-lib.dylib, and the system library cache is the dyld shared cache",
            .format_error = "error[R0017]: library 'bad' cannot be linked: 'vendor/libbad.dylib': it is not a Mach-O file",
        },
        .linux => switch (t.arch) {
            inline else => |a| comptime blk: {
                const multiarch = @tagName(a) ++ "-linux-gnu";
                break :blk .{
                    .bad_file = "vendor/libbad.so",
                    .not_found = "/usr/local/lib, /usr/lib/" ++ multiarch ++ ", /lib/" ++ multiarch ++ ", /usr/lib64, /lib64, /usr/lib or /lib",
                    .not_found_note = "on Linux toy looked for libtoy-no-such-lib.so; a library that is not on this machine is named by the file the loader looks for, such as libtoy-no-such-lib.so.1",
                    .format_error = "error[R0017]: library 'bad' cannot be linked: 'vendor/libbad.so': it is not an ELF file",
                };
            },
        },
    };
}

test "library errors: a bad -l is a coded usage error, a bad extern library a diagnostic at its block" {
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    try harness.skipUnlessHostRun(io);
    const h = try targetLibs();
    const root = ".toy-test-ffi-errors";
    defer Io.Dir.cwd().deleteTree(io, root) catch {};
    const w = try project(gpa, io, root, &.{
        .{ "main.toy", add_src },
        .{ "missing.toy", "extern \"toy-no-such-lib\" { fn f() -> int }\nfn main() -> int { unsafe { f() } }\n" },
        .{ h.bad_file, "not a library\n" },
        .{ "vendor/libarc.a", "!<arch>\n" },
    });
    defer gpa.free(w);

    const usage_not_found = try std.fmt.allocPrint(gpa, "{s} (-l toy-no-such-lib)\nnote: {s}\n", .{ h.not_found, h.not_found_note });
    defer gpa.free(usage_not_found);
    const block_note = try std.fmt.allocPrint(gpa, "\n  = note: {s}\n1 error(s)", .{h.not_found_note});
    defer gpa.free(block_note);
    const ndjson_note = try std.fmt.allocPrint(gpa, "\"notes\":[\"{s}\"]}}", .{h.not_found_note});
    defer gpa.free(ndjson_note);
    inline for (.{ "build", "check" }) |verb| {
        try expectToy(gpa, io, w, &.{ verb, "main.toy", "-L", try libDir(), "-l", "toy-no-such-lib" }, 2, .err, &.{ "error[R0016]: library 'toy-no-such-lib' not found in ", usage_not_found });
        try expectToy(gpa, io, w, &.{ verb, "main.toy", "-L", try libDir(), "-lfoo.a" }, 2, .err, &.{"error[R0015]: library 'foo.a' is a static library; toy links only shared libraries (-l foo.a)"});
        try expectToy(gpa, io, w, &.{ verb, "main.toy", "-L", try libDir(), "-L", "vendor", "-l", "arc" }, 2, .err, &.{"error[R0015]: library 'arc' is only a static library ('vendor/libarc.a'); toy links only shared libraries"});
        try expectToy(gpa, io, w, &.{ verb, "main.toy", "-L", try libDir(), "-L", "vendor", "-l", "bad" }, 2, .err, &.{h.format_error});
        try expectToy(gpa, io, w, &.{ verb, "main.toy", "-L", "no-such-dir" }, 2, .err, &.{"invalid value 'no-such-dir' for -L (a directory)"});
        try expectToy(gpa, io, w, &.{ verb, "missing.toy" }, 1, .out, &.{ "error[R0016]: library 'toy-no-such-lib' not found", "missing.toy:1:8", block_note });
        try expectToy(gpa, io, w, &.{ verb, "main.toy" }, 1, .out, &.{"error[R0016]: library 'toyffi' not found"});
    }
    try expectToy(gpa, io, w, &.{ "check", "--format", "ndjson", "missing.toy" }, 1, .out, &.{ndjson_note});
    try expectToy(gpa, io, w, &.{ "check", "main.toy", "-L", try libDir(), "-l", "toyffi2" }, 0, .out, &.{});
    try expectToy(gpa, io, w, &.{ "run", "main.toy", "-L", try libDir(), "-o", "p0" }, 42, .out, &.{"p0 exited with code 42"});
}

test "library names on a Linux cross build: a library on disk is read, a runtime name or .so path is taken unread, a plain name must be found" {
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    try harness.requireToy(io);
    const root = ".toy-test-ffi-cross-names";
    defer Io.Dir.cwd().deleteTree(io, root) catch {};
    const w = try project(gpa, io, root, &.{
        .{ "main.toy", add_src },
        .{ "exact.toy", "extern \"libtoy-nope.so.1\" { fn f() -> int }\nfn main() -> int { unsafe { f() } }\n" },
        .{ "path.toy", "extern \"/opt/toy-nope/libq.so.2\" { fn q() -> int }\nfn main() -> int { unsafe { q() } }\n" },
        .{ "nope.toy", "extern \"toyffi\" { fn toyffi_nope() -> int }\nfn main() -> int { unsafe { toyffi_nope() } }\n" },
    });
    defer gpa.free(w);
    const linux: harness.runner.Config = .{ .target = .aarch64_linux, .runner = .native, .explicit_target = true };
    const t = "--target=aarch64-linux";
    const unread = "note: library 'libtoy-nope.so.1' is not on this machine, so toy does not check that it exports the C symbols the program calls\n";

    try expectToy(gpa, io, w, &.{ "check", t, "main.toy", "-L", linux.libDir() }, 0, .out, &.{});
    try expectToy(gpa, io, w, &.{ "check", t, "nope.toy", "-L", linux.libDir() }, 1, .out, &.{"error[R0019]: C symbol 'toyffi_nope' is not exported by library 'toyffi'"});
    try expectToy(gpa, io, w, &.{ "check", t, "main.toy", "-L", linux.libDir(), "-l", "toy-no-such-lib" }, 2, .err, &.{ "error[R0016]: library 'toy-no-such-lib' not found in ", "/usr/local/lib, /usr/lib/aarch64-linux-gnu, /lib/aarch64-linux-gnu, /usr/lib64, /lib64, /usr/lib or /lib (-l toy-no-such-lib)\nnote: on Linux toy looked for libtoy-no-such-lib.so; a library that is not on this machine is named by the file the loader looks for, such as libtoy-no-such-lib.so.1\n" });
    try expectToy(gpa, io, w, &.{ "check", t, "main.toy", "-L", linux.libDir(), "-l", "libtoy-nope.so.1" }, 0, .err, &.{unread});
    try expectToy(gpa, io, w, &.{ "check", t, "exact.toy" }, 0, .err, &.{unread});
    try expectToy(gpa, io, w, &.{ "build", t, "exact.toy", "-o", "x" }, 0, .err, &.{unread});
    try expectToy(gpa, io, w, &.{ "build", t, "path.toy", "-o", "p" }, 0, .err, &.{"note: library '/opt/toy-nope/libq.so.2' is not on this machine"});
    try expectToy(gpa, io, w, &.{ "build", t, "main.toy", "-L", linux.libDir(), "-o", "m" }, 0, .out, &.{});
    for ([_][2][]const u8{ .{ "x", "libtoy-nope.so.1" }, .{ "p", "/opt/toy-nope/libq.so.2" }, .{ "m", "libtoyffi.so" } }) |c| {
        var bytes: []u8 = &.{};
        defer gpa.free(bytes);
        const lib = (try loadCommand(gpa, io, w, c[0], c[1], &bytes)) orelse return error.TestExpectedLibrary;
        try std.testing.expectEqualStrings(c[1], lib.name);
    }
}

test "only the externs lowered code calls are imported, and only those are checked, at every opt level" {
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    try harness.skipUnlessRunnable(io);
    try skipUnlessHostTarget(io);
    const root = ".toy-test-ffi-reachable";
    defer Io.Dir.cwd().deleteTree(io, root) catch {};
    const src =
        \\extern fn labs(x: int) -> int
        \\extern fn toy_no_such_symbol(x: int) -> int
        \\extern fn toy_never_called() -> int
        \\extern "toyffi" {
        \\    fn toyffi_add(a: int, b: int) -> int
        \\    fn toyffi_nope() -> int
        \\}
        \\
        \\SYS :=: false
        \\
        \\fn main() -> int {
        \\    a := when SYS { unsafe { toy_no_such_symbol(1) } } else { unsafe { labs(-7) } }
        \\    b := when SYS { unsafe { toyffi_nope() } } else { unsafe { toyffi_add(1, 2) } }
        \\    a + b
        \\}
        \\
    ;
    const taken = try std.mem.replaceOwned(u8, gpa, src, "SYS :=: false", "SYS :=: true");
    defer gpa.free(taken);
    // A plain `if` is not a `when`: its arm is lowered, and only -O1 folds it away.
    const plain =
        \\extern fn toy_no_such_symbol(x: int) -> int
        \\
        \\SYS :=: false
        \\
        \\fn f(on: bool) -> int {
        \\    if on { return unsafe { toy_no_such_symbol(1) } }
        \\    3
        \\}
        \\
        \\fn main() -> int { f(SYS) }
        \\
    ;
    const w = try project(gpa, io, root, &.{ .{ "untaken.toy", src }, .{ "taken.toy", taken }, .{ "plain.toy", plain } });
    defer gpa.free(w);

    try expectToy(gpa, io, w, &.{ "check", "untaken.toy", "-L", try libDir() }, 0, .out, &.{});
    try expectToy(gpa, io, w, &.{ "check", "taken.toy", "-L", try libDir() }, 1, .out, &.{
        "error[R0019]: C symbol 'toy_no_such_symbol' is not exported by the system C library; a bare 'extern fn' binds to the system C library",
        "error[R0019]: C symbol 'toyffi_nope' is not exported by library 'toyffi'",
    });
    for ([_][]const u8{ "-O0", "-O1" }) |opt| {
        try expectToy(gpa, io, w, &.{ "build", "plain.toy", opt, "-o", "p" }, 1, .out, &.{"error[R0019]: C symbol 'toy_no_such_symbol'"});
    }
    try expectToy(gpa, io, w, &.{ "check", "plain.toy" }, 1, .out, &.{"error[R0019]: C symbol 'toy_no_such_symbol'"});
    try harness.buildIn(gpa, io, w, &.{ "build", "untaken.toy", "-L", try libDir(), "-o", "u" });
    try std.testing.expectEqual(@as(u8, 10), try harness.runExitIn(gpa, io, w, "u"));
    const image = try readIn(gpa, io, w, "u");
    defer gpa.free(image);
    for ([_][]const u8{ "labs", "toyffi_add" }) |sym| try std.testing.expect(try namesSymbol(image, sym));
    for ([_][]const u8{ "toy_no_such_symbol", "toy_never_called", "toyffi_nope" }) |sym| try std.testing.expect(!try namesSymbol(image, sym));

    try expectToy(gpa, io, w, &.{ "build", "taken.toy", "-L", try libDir(), "-o", "t" }, 1, .out, &.{
        "error[R0019]: C symbol 'toy_no_such_symbol' is not exported by the system C library; a bare 'extern fn' binds to the system C library",
        "error[R0019]: C symbol 'toyffi_nope' is not exported by library 'toyffi'",
        "taken.toy:2:11",
    });
}

test "core reads errno through when target.os: a binary imports only its OS's errno accessor" {
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    try harness.skipUnlessRunnable(io);
    const root = ".toy-test-ffi-errno";
    defer Io.Dir.cwd().deleteTree(io, root) catch {};
    const src =
        \\import std/fs
        \\
        \\fn main() -> int {
        \\    return match fs.read_file("no/such/file") {
        \\        .ok(_) -> 1,
        \\        .err(e) -> match e { .not_found -> 7, _ -> 2 },
        \\    }
        \\}
        \\
    ;
    const w = try project(gpa, io, root, &.{.{ "main.toy", src }});
    defer gpa.free(w);
    try harness.buildIn(gpa, io, w, &.{ "build", "main.toy", "-o", "e" });
    try std.testing.expectEqual(@as(u8, 7), try harness.runExitIn(gpa, io, w, "e"));
    const image = try readIn(gpa, io, w, "e");
    defer gpa.free(image);
    const macos = try format() == .macho;
    try std.testing.expectEqual(macos, try namesSymbol(image, "__error"));
    try std.testing.expectEqual(!macos, try namesSymbol(image, "__errno_location"));
}

test "warm rebuild: a changed library set relinks, and equals a cold build" {
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    try harness.skipUnlessRunnable(io);
    const root = ".toy-test-ffi-warm";
    defer Io.Dir.cwd().deleteTree(io, root) catch {};
    const lib_file = if (try format() == .macho) "libtoyffi.dylib" else "libtoyffi.so";
    const lib_path = try std.fs.path.join(gpa, &.{ try libDir(), lib_file });
    defer gpa.free(lib_path);
    const lib = try Io.Dir.cwd().readFileAlloc(io, lib_path, gpa, .unlimited);
    defer gpa.free(lib);
    const alt_lib = try std.fs.path.join(gpa, &.{ "alt", lib_file });
    defer gpa.free(alt_lib);
    const w = try project(gpa, io, root, &.{ .{ "main.toy", add_src }, .{ alt_lib, lib } });
    defer gpa.free(w);
    const alt = try std.fs.path.join(gpa, &.{ w, "alt" });
    defer gpa.free(alt);

    try harness.buildIn(gpa, io, w, &.{ "build", "main.toy", "-L", try libDir(), "-o", "p1" });
    try std.testing.expectEqual(@as(u8, 42), try harness.runExitIn(gpa, io, w, "p1"));
    const first = try readIn(gpa, io, w, "p1");
    defer gpa.free(first);
    try std.testing.expect(std.mem.indexOf(u8, first, try libDir()) != null);
    try std.testing.expect(std.mem.indexOf(u8, first, "libtoyffi2") == null);

    // Warm: the same sources, but the library now comes from alt/ and a second one is
    // loaded, so the rpath and the load commands must change.
    try harness.buildIn(gpa, io, w, &.{ "build", "main.toy", "-L", alt, "-L", try libDir(), "-l", "toyffi2", "-o", "p2" });
    try std.testing.expectEqual(@as(u8, 42), try harness.runExitIn(gpa, io, w, "p2"));
    const warm = try readIn(gpa, io, w, "p2");
    defer gpa.free(warm);
    try std.testing.expect(std.mem.indexOf(u8, warm, alt) != null);
    var warm_bytes: []u8 = &.{};
    defer gpa.free(warm_bytes);
    try std.testing.expect(try loadCommand(gpa, io, w, "p2", "libtoyffi2", &warm_bytes) != null);

    try harness.buildIn(gpa, io, w, &.{ "build", "main.toy", "-L", alt, "-L", try libDir(), "-l", "toyffi2", "-o", "p2", "--no-cache" });
    const cold = try readIn(gpa, io, w, "p2");
    defer gpa.free(cold);
    try std.testing.expectEqualSlices(u8, cold, warm);
}

/// Whether `image`, a binary for the test target, names the C symbol `sym`, as its format
/// spells it.
fn namesSymbol(image: []const u8, sym: []const u8) !bool {
    var buf: [128]u8 = undefined;
    const pre = if (try format() == .macho) "_" else "";
    return std.mem.indexOf(u8, image, try std.fmt.bufPrint(&buf, "{s}{s}\x00", .{ pre, sym })) != null;
}

/// Skip a test that checks externs against the system C library, whose exports toy reads
/// from this machine: a cross build has none of the target's to read.
fn skipUnlessHostTarget(io: Io) !void {
    const host = harness.runner.Target.host orelse return harness.runner.skip(io, "this host is not a target toy builds for");
    if (!host.eql((try harness.config()).target)) return harness.runner.skip(io, "the target's system C library is not on this machine");
}

fn readIn(gpa: std.mem.Allocator, io: Io, cwd_abs: []const u8, rel: []const u8) ![]u8 {
    const path = try std.fs.path.join(gpa, &.{ cwd_abs, rel });
    defer gpa.free(path);
    return Io.Dir.cwd().readFileAlloc(io, path, gpa, .unlimited);
}

/// The library `binary` (under `cwd_abs`) loads whose name holds `lib`, or null for none.
/// Its name borrows from `bytes.*`, the binary's bytes, which the caller frees.
fn loadCommand(gpa: std.mem.Allocator, io: Io, cwd_abs: []const u8, binary: []const u8, lib: []const u8, bytes: *[]u8) !?ObjRead.Library {
    bytes.* = try readIn(gpa, io, cwd_abs, binary);
    const libs = try ObjRead.libraries(try ObjRead.parse(bytes.*), gpa);
    defer gpa.free(libs);
    for (libs) |l| if (std.mem.indexOf(u8, l.name, lib) != null) return l;
    return null;
}

// The system linker reads a shared-cache library's versions from the SDK, toy from the
// running system's cache, so only the install name and compatibility version must
// agree; the current version may be newer on a host whose macOS is newer than its SDK.
test "a shared-cache library records the versions the system linker does" {
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    try harness.skipUnlessRunnable(io);
    if (try format() != .macho) return harness.runner.skip(io, "the shared cache is macOS's");
    const root = ".toy-test-ffi-versions";
    defer Io.Dir.cwd().deleteTree(io, root) catch {};
    const w = try project(gpa, io, root, &.{
        .{ "main.toy", "fn main() -> int { 0 }\n" },
        .{ "main.c", "int main(void) { return 0; }\n" },
    });
    defer gpa.free(w);

    const clang = (try harness.runTool(gpa, io, w, &.{ "clang", "main.c", "-lz", "-o", "c" })) orelse return error.SkipZigTest;
    clang.deinit(gpa);
    if (!std.meta.eql(clang.term, std.process.Child.Term{ .exited = 0 })) return error.SkipZigTest;
    try harness.buildIn(gpa, io, w, &.{ "build", "main.toy", "-l", "z", "-o", "t" });
    try std.testing.expectEqual(@as(u8, 0), try harness.runExitIn(gpa, io, w, "t"));
    var want_bytes: []u8 = &.{};
    defer gpa.free(want_bytes);
    const want = (try loadCommand(gpa, io, w, "c", "libz", &want_bytes)) orelse return error.SkipZigTest;
    var got_bytes: []u8 = &.{};
    defer gpa.free(got_bytes);
    const got = (try loadCommand(gpa, io, w, "t", "libz", &got_bytes)) orelse return error.TestExpectedLibz;
    try std.testing.expectEqualStrings(want.name, got.name);
    try std.testing.expectEqual(want.compat_version, got.compat_version);
    try std.testing.expect(got.current_version >= want.current_version);
}
