//! The ELF library reader behind `LibResolver`: find a user shared library and read the
//! name a binary records to load it (its `DT_SONAME`) and the C symbols it exports (its
//! `.dynsym`).
//!
//! A cross build (#60 T14) usually has no library of the target on disk: the user then
//! names the file the loader looks for (`-l libfoo.so.1`, `extern "libfoo.so.1"`), which
//! is recorded as given and whose symbols go unchecked. A plain `-l foo` must be found,
//! since only the file says which `libfoo.so.N` it is.
//!
//! A block's symbols are checked against its library's own `.dynsym`, though the loader's
//! namespace is flat: what the library loads (`DT_NEEDED`) is mostly the system C
//! library, which a cross build does not have, so following it would leave nothing
//! checked there. The system libraries' exports (#60 T13) are libc.so.6, libm.so.6 and
//! what they load (the dynamic linker), read from the target's system folders; on a host
//! without them (a cross build) the check cannot tell and accepts the symbol.

const std = @import("std");
const Io = std.Io;
const Elf = @import("Elf.zig");
const Image = @import("Image.zig");
const LibResolver = @import("LibResolver.zig");
const Target = @import("../Target.zig");

const Found = LibResolver.Found;
const Cache = LibResolver.Cache;

/// The reader for `arch`'s libraries: each ISA has its own system folders and machine.
pub fn resolver(arch: Target.Arch) *const LibResolver.Resolver {
    return switch (arch) {
        inline else => |a| &For(a).resolver,
    };
}

fn For(comptime arch: Target.Arch) type {
    return struct {
        const machine: u16 = switch (arch) {
            .aarch64 => EM_AARCH64,
            .x86_64 => EM_X86_64,
        };
        const multiarch = @tagName(arch) ++ "-linux-gnu";

        /// Searched after every `-L` folder: the folders glibc's loader and linker search
        /// on Debian-style (multiarch), Fedora-style (lib64) and other distributions. On a
        /// host that keeps libc.so.6 in none of them, bare externs go unchecked with a note.
        const default_dirs = [_][]const u8{ "/usr/local/lib", "/usr/lib/" ++ multiarch, "/lib/" ++ multiarch, "/usr/lib64", "/lib64", "/usr/lib", "/lib" };

        const system: Exports = .{ .needed = &Elf.system_libraries };

        pub const resolver: LibResolver.Resolver = .{
            .os_name = "Linux",
            .system_name = "glibc (libc.so.6)",
            .suffix = ".so",
            .default_dirs = &default_dirs,
            .cache = null,
            .runtime_example = ".so.1",
            .max_libraries = std.math.maxInt(Image.LibraryIndex),
            .system = &system,
            .find = find,
            .isPath = isPath,
            .has = has,
            .systemOnDisk = systemOnDisk,
        };

        fn systemOnDisk(arena: std.mem.Allocator, io: Io, cache: *Cache) LibResolver.FindError!bool {
            for (Elf.system_libraries) |name| if (try needed(arena, io, cache, name) == null) return false;
            return true;
        }

        fn has(arena: std.mem.Allocator, io: Io, cache: *Cache, exports: LibResolver.Exports, sym: []const u8) LibResolver.FindError!bool {
            const e: *const Exports = @ptrCast(@alignCast(exports));
            return hasDepth(arena, io, cache, e, sym, 0);
        }

        /// Whether `e` or a library it loads defines `sym`. True when a library it loads
        /// is not on disk, or the chain is deeper than any real one.
        fn hasDepth(arena: std.mem.Allocator, io: Io, cache: *Cache, e: *const Exports, sym: []const u8, depth: u8) !bool {
            if (e.defines(sym)) return true;
            if (depth == 8) return true;
            for (e.needed) |name| {
                const dep = (try needed(arena, io, cache, name)) orelse return true;
                if (try hasDepth(arena, io, cache, dep, sym, depth + 1)) return true;
            }
            return false;
        }

        /// The system library `name`, found in the system folders. Null when none holds
        /// a library of this machine.
        fn needed(arena: std.mem.Allocator, io: Io, cache: *Cache, name: []const u8) !?*const Exports {
            if (std.mem.indexOfScalar(u8, name, '/') != null) return loadCached(arena, io, cache, name);
            for (default_dirs) |d| {
                if (try loadCached(arena, io, cache, try std.fs.path.join(arena, &.{ d, name }))) |e| return e;
            }
            return null;
        }

        fn loadCached(arena: std.mem.Allocator, io: Io, cache: *Cache, path: []const u8) !?*const Exports {
            const gop = try cache.getOrPut(arena, path);
            if (gop.found_existing) return @ptrCast(@alignCast(gop.value_ptr.*));
            gop.key_ptr.* = try arena.dupe(u8, path);
            gop.value_ptr.* = null;
            const lib = switch (try read(arena, io, path)) {
                .ok => |lib| lib,
                .missing, .bad => return null,
            };
            gop.value_ptr.* = lib.exports;
            return lib.exports;
        }

        /// Look `name` up. A static archive or object is refused. `c` and `m`, and their
        /// runtime names, are the system libraries. A path (`isPath`) is read as given;
        /// a runtime name (`libfoo.so.1`) is searched for as is; both are taken unread
        /// when not on disk. Any other name is `lib<name>.so` in `dirs`, then
        /// `default_dirs`, which must be found. A folder holding only an archive or a
        /// library of another machine does not stop the search; if nothing better turns
        /// up, that is what is reported.
        fn find(arena: std.mem.Allocator, io: Io, name: []const u8, dirs: []const []const u8) LibResolver.FindError!Found {
            if (isStatic(name)) return .{ .static = name };
            if (isSystem(name)) return .system;
            if (std.mem.indexOfScalar(u8, name, '/') != null) return switch (try read(arena, io, name)) {
                .ok => |lib| try found(arena, io, lib, name),
                .missing => if (isRuntimeName(std.fs.path.basename(name))) .{ .unverified = .{ .name = name } } else .not_found,
                .bad => |why| .{ .unusable = .{ .path = name, .why = why } },
            };
            const runtime = isRuntimeName(name);
            const file = if (runtime) name else try std.fmt.allocPrint(arena, "lib{s}.so", .{name});
            var fallback: ?Found = null;
            for ([2][]const []const u8{ dirs, &default_dirs }) |group| for (group) |dir| {
                const path = try std.fs.path.join(arena, &.{ dir, file });
                switch (try read(arena, io, path)) {
                    .ok => |lib| return found(arena, io, lib, path),
                    .missing => {},
                    .bad => |why| if (fallback == null) {
                        fallback = .{ .unusable = .{ .path = path, .why = why } };
                    },
                }
                if (fallback == null and !runtime) {
                    const archive = try std.fmt.allocPrint(arena, "{s}/lib{s}.a", .{ dir, name });
                    if (exists(io, archive)) fallback = .{ .static = archive };
                }
            };
            return fallback orelse if (runtime) .{ .unverified = .{ .name = name } } else .not_found;
        }

        /// The library read from `path`, recorded by its SONAME. A library found outside
        /// the system folders also records its folder as a run path, so the binary runs
        /// where it was built, as `@rpath` does on macOS. One with no SONAME is recorded
        /// by its absolute path, which the loader opens as is.
        fn found(arena: std.mem.Allocator, io: Io, lib: Lib, path: []const u8) !Found {
            const real = Io.Dir.cwd().realPathFileAlloc(io, path, arena) catch try arena.dupe(u8, path);
            const dir = std.fs.path.dirname(real) orelse "/";
            const e = try arena.create(Exports);
            e.* = .{ .syms = lib.exports.syms, .strs = lib.exports.strs };
            const soname = lib.soname orelse return .{ .library = .{ .library = .{ .name = real }, .search_path = null, .exports = e } };
            if (isSystem(soname)) return .system;
            const system_dir = for (default_dirs) |d| {
                if (std.mem.eql(u8, d, dir)) break true;
            } else false;
            return .{ .library = .{ .library = .{ .name = try arena.dupe(u8, soname) }, .search_path = if (system_dir) null else dir, .exports = e } };
        }

        const Read = union(enum) { ok: Lib, missing, bad: []const u8 };

        fn read(arena: std.mem.Allocator, io: Io, path: []const u8) !Read {
            const bytes = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 30)) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.FileNotFound, error.NotDir, error.IsDir => return .missing,
                else => return .{ .bad = "it cannot be read" },
            };
            return switch (try parse(arena, bytes, machine)) {
                .ok => |lib| .{ .ok = lib },
                .bad => |why| .{ .bad = why },
            };
        }
    };
}

/// The system libraries by every name a program may give them. glibc 2.34 moved libpthread
/// and libdl into libc, leaving these files empty for old binaries.
fn isSystem(name: []const u8) bool {
    for (LibResolver.system_aliases ++ Elf.system_libraries ++ [_][]const u8{ "libpthread.so.0", "libdl.so.2" }) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

const isStatic = LibResolver.isStatic;
const exists = LibResolver.exists;

/// True for the name of a shared library file: `libfoo.so`, or `libfoo.so.1.2` with its
/// version.
fn isRuntimeName(name: []const u8) bool {
    const at = std.mem.indexOf(u8, name, ".so") orelse return false;
    if (at == 0) return false;
    const rest = name[at + ".so".len ..];
    if (rest.len == 0) return true;
    if (rest[0] != '.' or rest.len == 1) return false;
    for (rest[1..]) |c| if (!std.ascii.isDigit(c) and c != '.') return false;
    return true;
}

/// True when `name` is to be used as given rather than searched for as `lib<name>.so`.
fn isPath(name: []const u8) bool {
    return std.mem.indexOfScalar(u8, name, '/') != null or isRuntimeName(name);
}

/// The C symbols a library defines, and the libraries it loads, which define the rest of
/// what loading it brings in. The slices borrow the bytes read.
const Exports = struct {
    /// `.dynsym`'s entries and their string table.
    syms: []const u8 = &.{},
    strs: []const u8 = &.{},
    /// Its `DT_NEEDED` names, followed for the system libraries only.
    needed: []const []const u8 = &.{},

    fn defines(e: *const Exports, sym: []const u8) bool {
        var off: usize = 0;
        while (off + SYM_SIZE <= e.syms.len) : (off += SYM_SIZE) {
            const s = e.syms[off..][0..SYM_SIZE];
            const shndx = std.mem.readInt(u16, s[6..8], .little);
            const bind = s[4] >> 4;
            if (shndx == SHN_UNDEF or (bind != STB_GLOBAL and bind != STB_WEAK and bind != STB_GNU_UNIQUE)) continue;
            const at = std.mem.readInt(u32, s[0..4], .little);
            if (at >= e.strs.len) continue;
            if (std.mem.eql(u8, std.mem.sliceTo(e.strs[at..], 0), sym)) return true;
        }
        return false;
    }
};

const Lib = struct { soname: ?[]const u8, exports: *Exports };

const Parsed = union(enum) { ok: Lib, bad: []const u8 };

/// Read a shared object of `machine` through its section headers: `.dynsym` and the
/// `.dynamic` entries, each with the string table its header links.
fn parse(arena: std.mem.Allocator, b: []const u8, machine: u16) !Parsed {
    if (b.len < EHDR_SIZE or !std.mem.eql(u8, b[0..4], "\x7fELF")) return .{ .bad = try notElf(arena, b) };
    if (b[4] != ELFCLASS64 or b[5] != ELFDATA2LSB) return .{ .bad = "it is not a 64-bit little-endian ELF file" };
    if (std.mem.readInt(u16, b[16..18], .little) != ET_DYN) return .{ .bad = "it is not a shared library" };
    if (std.mem.readInt(u16, b[18..20], .little) != machine) return .{ .bad = "it is built for another machine" };
    const shoff = std.mem.readInt(u64, b[0x28..0x30], .little);
    const shentsize = std.mem.readInt(u16, b[0x3a..0x3c], .little);
    const shnum = std.mem.readInt(u16, b[0x3c..0x3e], .little);
    const malformed: Parsed = .{ .bad = "its section headers are malformed" };
    if (shnum != 0 and shentsize < SHDR_SIZE) return malformed;
    const e = try arena.create(Exports);
    e.* = .{};
    var soname: ?[]const u8 = null;
    var needed: std.ArrayList([]const u8) = .empty;
    for (0..shnum) |i| {
        const sh = slice(b, shoff + i * shentsize, SHDR_SIZE) orelse return malformed;
        const sh_type = std.mem.readInt(u32, sh[4..8], .little);
        if (sh_type != SHT_DYNSYM and sh_type != SHT_DYNAMIC) continue;
        const body = section(b, sh) orelse return malformed;
        const link = std.mem.readInt(u32, sh[40..44], .little);
        const strs = section(b, slice(b, shoff + @as(u64, link) * shentsize, SHDR_SIZE) orelse return malformed) orelse return malformed;
        if (sh_type == SHT_DYNSYM) {
            e.syms = body;
            e.strs = strs;
            continue;
        }
        var off: usize = 0;
        while (off + 16 <= body.len) : (off += 16) {
            const tag = std.mem.readInt(i64, body[off..][0..8], .little);
            if (tag == DT_NULL) break;
            if (tag != DT_NEEDED and tag != DT_SONAME) continue;
            const at = std.mem.readInt(u64, body[off + 8 ..][0..8], .little);
            if (at >= strs.len) return malformed;
            const s = std.mem.sliceTo(strs[@intCast(at)..], 0);
            if (tag == DT_SONAME) soname = s else try needed.append(arena, s);
        }
    }
    e.needed = needed.items;
    return .{ .ok = .{ .soname = soname, .exports = e } };
}

/// Why a file that is not ELF cannot be linked. Distributions ship some `lib<name>.so`
/// files as GNU ld scripts (`INPUT(libncursesw.so.6 -ltinfo)`) that point the system
/// linker at the real library; toy does not follow them, so the reason names that file.
fn notElf(arena: std.mem.Allocator, b: []const u8) ![]const u8 {
    var it = std.mem.tokenizeAny(u8, b, " \t\r\n()");
    var script = false;
    while (it.next()) |w| {
        if (std.mem.eql(u8, w, "INPUT") or std.mem.eql(u8, w, "GROUP")) script = true;
        if (script and isRuntimeName(std.fs.path.basename(w)) and std.mem.indexOf(u8, w, ".so.") != null)
            return std.fmt.allocPrint(arena, "it is a linker script, which toy does not read; name the library it loads instead, '{s}'", .{std.fs.path.basename(w)});
    }
    return if (script) "it is a linker script, which toy does not read; name the shared library it loads instead" else "it is not an ELF file";
}

fn slice(b: []const u8, off: u64, len: u64) ?[]const u8 {
    const end = std.math.add(u64, off, len) catch return null;
    if (end > b.len) return null;
    return b[@intCast(off)..@intCast(end)];
}

fn section(b: []const u8, sh: []const u8) ?[]const u8 {
    return slice(b, std.mem.readInt(u64, sh[24..32], .little), std.mem.readInt(u64, sh[32..40], .little));
}

const EHDR_SIZE = 64;
const SHDR_SIZE = 64;
const SYM_SIZE = 24;
const ELFCLASS64 = 2;
const ELFDATA2LSB = 1;
const ET_DYN = 3;
const EM_AARCH64 = 183;
const EM_X86_64 = 62;
const SHT_DYNSYM = 11;
const SHT_DYNAMIC = 6;
const SHN_UNDEF = 0;
const STB_GLOBAL = 1;
const STB_WEAK = 2;
const STB_GNU_UNIQUE = 10;
const DT_NULL = 0;
const DT_NEEDED = 1;
const DT_SONAME = 14;

/// A minimal shared object for tests: an ELF header, `.dynstr`, `.dynsym` defining
/// `syms`, `.dynamic` with `soname` (when given) and `needed`, and their section headers.
pub fn fakeSharedObject(a: std.mem.Allocator, arch: Target.Arch, soname: ?[]const u8, needed: []const []const u8, syms: []const []const u8) ![]u8 {
    var strs: std.ArrayList(u8) = .empty;
    try strs.append(a, 0);
    const strAt = struct {
        fn f(al: std.mem.Allocator, s: *std.ArrayList(u8), name: []const u8) !u64 {
            const at = s.items.len;
            try s.appendSlice(al, name);
            try s.append(al, 0);
            return at;
        }
    }.f;
    var dynsym: std.ArrayList(u8) = .empty;
    try dynsym.appendNTimes(a, 0, SYM_SIZE);
    for (syms) |s| {
        var e = [_]u8{0} ** SYM_SIZE;
        std.mem.writeInt(u32, e[0..4], @intCast(try strAt(a, &strs, s)), .little);
        e[4] = (STB_GLOBAL << 4) | 2;
        std.mem.writeInt(u16, e[6..8], 1, .little);
        try dynsym.appendSlice(a, &e);
    }
    var dynamic: std.ArrayList(u8) = .empty;
    for (needed) |n| {
        var d: [16]u8 = undefined;
        std.mem.writeInt(i64, d[0..8], DT_NEEDED, .little);
        std.mem.writeInt(u64, d[8..16], try strAt(a, &strs, n), .little);
        try dynamic.appendSlice(a, &d);
    }
    if (soname) |n| {
        var d: [16]u8 = undefined;
        std.mem.writeInt(i64, d[0..8], DT_SONAME, .little);
        std.mem.writeInt(u64, d[8..16], try strAt(a, &strs, n), .little);
        try dynamic.appendSlice(a, &d);
    }
    try dynamic.appendNTimes(a, 0, 16);

    const str_off: u64 = EHDR_SIZE;
    const sym_off = std.mem.alignForward(u64, str_off + strs.items.len, 8);
    const dyn_off = sym_off + dynsym.items.len;
    const sh_off = dyn_off + dynamic.items.len;
    const out = try a.alloc(u8, @intCast(sh_off + 4 * SHDR_SIZE));
    @memset(out, 0);
    @memcpy(out[0..4], "\x7fELF");
    out[4] = ELFCLASS64;
    out[5] = ELFDATA2LSB;
    out[6] = 1;
    std.mem.writeInt(u16, out[16..18], ET_DYN, .little);
    std.mem.writeInt(u16, out[18..20], switch (arch) {
        .aarch64 => EM_AARCH64,
        .x86_64 => EM_X86_64,
    }, .little);
    std.mem.writeInt(u64, out[0x28..0x30], sh_off, .little);
    std.mem.writeInt(u16, out[0x3a..0x3c], SHDR_SIZE, .little);
    std.mem.writeInt(u16, out[0x3c..0x3e], 4, .little);
    @memcpy(out[@intCast(str_off)..][0..strs.items.len], strs.items);
    @memcpy(out[@intCast(sym_off)..][0..dynsym.items.len], dynsym.items);
    @memcpy(out[@intCast(dyn_off)..][0..dynamic.items.len], dynamic.items);
    const headers = [_]struct { t: u32, off: u64, size: u64, link: u32 }{
        .{ .t = 0, .off = 0, .size = 0, .link = 0 },
        .{ .t = 3, .off = str_off, .size = strs.items.len, .link = 0 },
        .{ .t = SHT_DYNSYM, .off = sym_off, .size = dynsym.items.len, .link = 1 },
        .{ .t = SHT_DYNAMIC, .off = dyn_off, .size = dynamic.items.len, .link = 1 },
    };
    for (headers, 0..) |h, i| {
        const sh = out[@intCast(sh_off + i * SHDR_SIZE)..][0..SHDR_SIZE];
        std.mem.writeInt(u32, sh[4..8], h.t, .little);
        std.mem.writeInt(u64, sh[24..32], h.off, .little);
        std.mem.writeInt(u64, sh[32..40], h.size, .little);
        std.mem.writeInt(u32, sh[40..44], h.link, .little);
    }
    return out;
}

const testing = std.testing;

test "runtime names: lib<name>.so with an optional numeric version" {
    for ([_][]const u8{ "libz.so", "libz.so.1", "libfoo.so.1.2.3", "/opt/x/libq.so.0" }) |n| try testing.expect(isRuntimeName(n));
    for ([_][]const u8{ "z", "libz.so.", "libz.so.x", ".so", "libz.sox", "libz.dylib" }) |n| try testing.expect(!isRuntimeName(n));
}

const TestDir = struct {
    tmp: testing.TmpDir,
    threaded: std.Io.Threaded,
    arena: std.heap.ArenaAllocator,
    path: []const u8 = "",

    fn init(t: *TestDir) !void {
        t.tmp = testing.tmpDir(.{});
        t.threaded = .init(testing.allocator, .{});
        t.arena = .init(testing.allocator);
        t.path = try t.tmp.dir.realPathFileAlloc(t.threaded.io(), ".", t.arena.allocator());
    }

    fn deinit(t: *TestDir) void {
        t.arena.deinit();
        t.threaded.deinit();
        t.tmp.cleanup();
    }

    fn put(t: *TestDir, name: []const u8, data: []const u8) !void {
        try t.tmp.dir.writeFile(t.threaded.io(), .{ .sub_path = name, .data = data });
    }
};

test "a library found in a -L folder is recorded by its SONAME, with the folder as its run path" {
    var t: TestDir = undefined;
    try t.init();
    defer t.deinit();
    const a = t.arena.allocator();
    const r = resolver(.aarch64);
    try t.put("libtoyq.so", try fakeSharedObject(a, .aarch64, "libtoyq.so.2", &.{}, &.{"q_one"}));
    const f = try r.find(a, t.threaded.io(), "toyq", &.{t.path});
    try testing.expectEqualStrings("libtoyq.so.2", f.library.library.name);
    try testing.expectEqualStrings(t.path, f.library.search_path.?);
    var cache: Cache = .empty;
    try testing.expect(try r.has(a, t.threaded.io(), &cache, f.library.exports, "q_one"));
    try testing.expect(!try r.has(a, t.threaded.io(), &cache, f.library.exports, "q_two"));
}

test "a library's exports are its own, not what it loads" {
    var t: TestDir = undefined;
    try t.init();
    defer t.deinit();
    const a = t.arena.allocator();
    const r = resolver(.x86_64);
    try t.put("libtop.so", try fakeSharedObject(a, .x86_64, "libtop.so", &.{"libdep.so.1"}, &.{"top"}));
    try t.put("libdep.so.1", try fakeSharedObject(a, .x86_64, "libdep.so.1", &.{}, &.{"dep"}));
    const f = try r.find(a, t.threaded.io(), "top", &.{t.path});
    var cache: Cache = .empty;
    try testing.expect(try r.has(a, t.threaded.io(), &cache, f.library.exports, "top"));
    try testing.expect(!try r.has(a, t.threaded.io(), &cache, f.library.exports, "dep"));
    try t.put("libgone.so", try fakeSharedObject(a, .x86_64, null, &.{"libtoy-gone.so.9"}, &.{}));
    const g = try r.find(a, t.threaded.io(), "gone", &.{t.path});
    // No SONAME: the loader opens the absolute path it is recorded by.
    try testing.expect(std.mem.endsWith(u8, g.library.library.name, "/libgone.so"));
    try testing.expect(std.fs.path.isAbsolute(g.library.library.name));
    try testing.expectEqual(@as(?[]const u8, null), g.library.search_path);
}

test "a library not on disk: a plain name is not found, a runtime name or .so path is taken unread" {
    var t: TestDir = undefined;
    try t.init();
    defer t.deinit();
    const a = t.arena.allocator();
    const io = t.threaded.io();
    const r = resolver(.aarch64);
    try testing.expect((try r.find(a, io, "toy-no-such-lib", &.{t.path})) == .not_found);
    try testing.expectEqualStrings("libtoy-nope.so.1", (try r.find(a, io, "libtoy-nope.so.1", &.{t.path})).unverified.name);
    try testing.expectEqualStrings("/opt/toy-nope/libq.so", (try r.find(a, io, "/opt/toy-nope/libq.so", &.{})).unverified.name);
    try testing.expect((try r.find(a, io, "/opt/toy-nope/libq", &.{})) == .not_found);
    // On disk, a runtime name is read like any library.
    try t.put("libtoyr.so.1", try fakeSharedObject(a, .aarch64, "libtoyr.so.1", &.{}, &.{"r"}));
    try testing.expectEqualStrings("libtoyr.so.1", (try r.find(a, io, "libtoyr.so.1", &.{t.path})).library.library.name);
}

test "the system libraries, archives, another machine's library and a non-ELF file" {
    var t: TestDir = undefined;
    try t.init();
    defer t.deinit();
    const a = t.arena.allocator();
    const io = t.threaded.io();
    const r = resolver(.aarch64);
    for ([_][]const u8{ "c", "m", "pthread", "dl", "libc.so.6", "libm.so.6", "libpthread.so.0", "libdl.so.2" }) |n| try testing.expect((try r.find(a, io, n, &.{})) == .system);
    try testing.expectEqualStrings("libz.a", (try r.find(a, io, "libz.a", &.{})).static);
    try t.put("libarc.a", "!<arch>\n");
    try testing.expect(std.mem.endsWith(u8, (try r.find(a, io, "arc", &.{t.path})).static, "/libarc.a"));
    try t.put("libx86.so", try fakeSharedObject(a, .x86_64, "libx86.so", &.{}, &.{}));
    try testing.expectEqualStrings("it is built for another machine", (try r.find(a, io, "x86", &.{t.path})).unusable.why);
    try t.put("libtext.so", "hello\n");
    try testing.expectEqualStrings("it is not an ELF file", (try r.find(a, io, "text", &.{t.path})).unusable.why);
    try t.put("libncurses.so", "INPUT(libncursesw.so.6 -ltinfo)\n");
    try testing.expectEqualStrings("it is a linker script, which toy does not read; name the library it loads instead, 'libncursesw.so.6'", (try r.find(a, io, "ncurses", &.{t.path})).unusable.why);
    try t.put("libg.so", "/* GNU ld script */\nGROUP ( -lg_real )\n");
    try testing.expectEqualStrings("it is a linker script, which toy does not read; name the shared library it loads instead", (try r.find(a, io, "g", &.{t.path})).unusable.why);
}

test "the system libraries' exports come from disk, or are unknown when not there" {
    var t: TestDir = undefined;
    try t.init();
    defer t.deinit();
    const a = t.arena.allocator();
    const r = resolver(.aarch64);
    var cache: Cache = .empty;
    const on_disk = for (For(.aarch64).default_dirs) |d| {
        if (exists(t.threaded.io(), try std.fs.path.join(a, &.{ d, "libc.so.6" }))) break true;
    } else false;
    try testing.expectEqual(on_disk, !try r.has(a, t.threaded.io(), &cache, r.system, "toy_no_such_symbol"));
    try testing.expectEqual(on_disk, try r.systemOnDisk(a, t.threaded.io(), &cache));
    try testing.expect(try r.has(a, t.threaded.io(), &cache, r.system, "write"));
}
