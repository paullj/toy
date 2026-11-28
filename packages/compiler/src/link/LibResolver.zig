//! Library discovery: one interface, one reader per object format.
//!
//! The driver (`driver/Libraries.zig`) resolves each library a program names and checks
//! that it exports the C symbols the program calls. What a library file is, where the
//! system keeps libraries, which names mean the system C library and which name a
//! binary records to load one are the format's, so each reader answers them behind
//! `Resolver`, and `of` picks it from the target. The Mach-O reader is `Dylib.zig`, the
//! ELF reader `ElfLib.zig`. A cross build takes a library missing from disk by its exact
//! runtime name (`Found.unverified`) and skips its symbol check with a note (#60 T14).
//! wasm (#79) has no library files: a library string is an import module name, so its
//! resolver takes every name unverified, and says nothing of it (`unchecked_reason`).

const std = @import("std");
const Io = std.Io;
const Image = @import("Image.zig");
const Target = @import("../Target.zig");

/// A library's export table, as its reader holds it. Opaque outside the reader.
pub const Exports = *const anyopaque;

/// Libraries the export check read on the way to another's (re-exports, dependencies),
/// by path; null for one that is not a readable library. Each is read once per link.
pub const Cache = std.StringHashMapUnmanaged(?Exports);

/// Where a library name led. Strings are allocated in the arena `find` got.
pub const Found = union(enum) {
    /// One of the system libraries every program loads.
    system,
    library: struct {
        library: Image.Library,
        /// A folder the binary must ask the loader to search, for a library recorded by
        /// a relative name.
        search_path: ?[]const u8,
        exports: Exports,
    },
    /// A library not on disk, named by the file the loader looks for (a cross build, #60
    /// T14). It loads by that name, and its C symbols cannot be checked.
    unverified: Image.Library,
    /// Only a static archive or object matched: the path of the first one.
    static: []const u8,
    not_found,
    /// A file that is not a library this target loads, and why.
    unusable: struct { path: []const u8, why: []const u8 },
};

pub const FindError = error{OutOfMemory};

/// What every library diagnostic calls the system libraries every program loads. The
/// words are the same on every target (#60 D12); a note on each diagnostic says what
/// they are on one (`Resolver.systemNote` and the like).
pub const system_c_library = "the system C library";
/// What a library diagnostic calls `Resolver.cache`.
pub const system_cache = "the system library cache";

/// The names that mean the system C library on every target: libm, libpthread and libdl
/// are part of it on macOS and on glibc 2.34 and later, so naming one loads nothing more.
/// Each reader adds its own file names for it.
pub const system_aliases = [_][]const u8{ "c", "m", "pthread", "dl" };

/// True for a name that is a static archive or an object file, which cannot be loaded
/// at run time.
pub fn isStatic(name: []const u8) bool {
    return std.mem.endsWith(u8, name, ".a") or std.mem.endsWith(u8, name, ".o");
}

pub fn exists(io: Io, path: []const u8) bool {
    Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

/// One object format's reader.
pub const Resolver = struct {
    /// The OS the reader's binaries run on, as the note names it.
    os_name: []const u8,
    /// The system C library's real name on that OS, for the note.
    system_name: []const u8,
    /// A shared library's file name ending, as in `lib<name><suffix>`.
    suffix: []const u8,
    /// Searched after every `-L` folder, as the system linker does.
    default_dirs: []const []const u8,
    /// Where a search looks after the folders, by its real name; null for nowhere.
    cache: ?[]const u8,
    /// The version ending of a library's runtime name, as in `lib<name><example>`, when a
    /// library missing from disk can be named by that file instead; null when it cannot.
    runtime_example: ?[]const u8 = null,
    /// Why a library's C symbols go unchecked when it, or the system C library, is taken
    /// without its file (`Found.unverified`, `systemOnDisk`); null for a target whose
    /// libraries never have one on disk, which says nothing.
    unchecked_reason: ?[]const u8 = "is not on this machine",
    /// How many libraries beyond the system libraries one binary can load.
    max_libraries: Image.LibraryIndex,
    /// The system libraries' exports.
    system: Exports,
    /// Look `name` up: a path (`isPath`) as given, else in `dirs` then `default_dirs`.
    find: *const fn (arena: std.mem.Allocator, io: Io, name: []const u8, dirs: []const []const u8) FindError!Found,
    /// True when `name` is a path to use as given rather than a library to search for.
    isPath: *const fn (name: []const u8) bool,
    /// Whether `exports` holds the C symbol `sym`. True when the reader cannot tell, so
    /// the check never rejects a symbol the loader would bind.
    has: *const fn (arena: std.mem.Allocator, io: Io, cache: *Cache, exports: Exports, sym: []const u8) FindError!bool,
    /// Whether `system`'s exports can be read on this host, so `has` can reject a symbol.
    systemOnDisk: *const fn (arena: std.mem.Allocator, io: Io, cache: *Cache) FindError!bool,

    /// The note on a diagnostic that says "the system C library".
    pub fn systemNote(r: *const Resolver, a: std.mem.Allocator) ![]const u8 {
        return std.fmt.allocPrint(a, "on {s} " ++ system_c_library ++ " is {s}", .{ r.os_name, r.system_name });
    }

    /// The note on a diagnostic that says "shared library".
    pub fn sharedNote(r: *const Resolver, a: std.mem.Allocator) ![]const u8 {
        return std.fmt.allocPrint(a, "on {s} a shared library is lib<name>{s}", .{ r.os_name, r.suffix });
    }

    /// The note on a failed search for `name`: the file it looked for, which shows a
    /// name written with its `lib` prefix, what `system_cache` is, and how to name a
    /// library that is not on this machine.
    pub fn searchNote(r: *const Resolver, a: std.mem.Allocator, name: []const u8) ![]const u8 {
        var head = try std.fmt.allocPrint(a, "on {s} toy looked for lib{s}{s}", .{ r.os_name, name, r.suffix });
        if (r.cache) |c| head = try std.fmt.allocPrint(a, "{s}, and " ++ system_cache ++ " is {s}", .{ head, c });
        const v = r.runtime_example orelse return head;
        return std.fmt.allocPrint(a, "{s}; a library that is not on this machine is named by the file the loader looks for, such as lib{s}{s}", .{ head, name, v });
    }
};

/// The reader for `target`'s libraries.
pub fn of(target: Target) *const Resolver {
    return switch (target.objectFormat()) {
        .macho => &@import("Dylib.zig").resolver,
        .elf => @import("ElfLib.zig").resolver(target.arch),
    };
}

/// What a program links beyond the system libraries: the libraries to load, the folders
/// their relative names need, and the C symbols bound to one of them. Every slice is
/// borrowed from whoever built it.
pub const Linking = struct {
    libraries: []const Image.Library = &.{},
    search_paths: []const []const u8 = &.{},
    /// Sorted by name, one entry per symbol.
    bindings: []const Binding = &.{},

    /// The library (an index into `libraries`) the bare C symbol `name` binds to; null
    /// for the system libraries.
    pub fn libraryOf(self: Linking, name: []const u8) ?Image.LibraryIndex {
        const i = Image.indexByName(Binding, self.bindings, name) orelse return null;
        return self.bindings[i].library;
    }
};

pub const Binding = struct { name: []const u8, library: Image.LibraryIndex };

const testing = std.testing;

test "libraryOf finds a bound symbol and defaults to the system libraries" {
    const l: Linking = .{ .bindings = &.{ .{ .name = "crc32", .library = 0 }, .{ .name = "q_one", .library = 1 }, .{ .name = "z_far", .library = 300 } } };
    try testing.expectEqual(@as(?Image.LibraryIndex, 0), l.libraryOf("crc32"));
    try testing.expectEqual(@as(?Image.LibraryIndex, 1), l.libraryOf("q_one"));
    try testing.expectEqual(@as(?Image.LibraryIndex, 300), l.libraryOf("z_far"));
    try testing.expectEqual(@as(?Image.LibraryIndex, null), l.libraryOf("write"));
}

test "the target picks its reader: Mach-O for macOS, ELF per ISA for Linux" {
    try testing.expectEqualStrings(".dylib", of(.aarch64_macos).suffix);
    try testing.expectEqualStrings(".so", of(.aarch64_linux).suffix);
    try testing.expect(of(.aarch64_linux) != of(.x86_64_linux));
    try testing.expect(std.mem.indexOf(u8, of(.x86_64_linux).default_dirs[1], "x86_64-linux-gnu") != null);
    for ([_][]const u8{ "/usr/lib64", "/lib64" }) |d| {
        for (of(.aarch64_linux).default_dirs) |have| {
            if (std.mem.eql(u8, have, d)) break;
        } else return error.TestExpectedEqual;
    }
}

fn stubResolver(cache: ?[]const u8) Resolver {
    const S = struct {
        const none: u8 = 0;
        fn find(_: std.mem.Allocator, _: Io, _: []const u8, _: []const []const u8) FindError!Found {
            return .not_found;
        }
        fn isPath(_: []const u8) bool {
            return false;
        }
        fn has(_: std.mem.Allocator, _: Io, _: *Cache, _: Exports, _: []const u8) FindError!bool {
            return true;
        }
        fn systemOnDisk(_: std.mem.Allocator, _: Io, _: *Cache) FindError!bool {
            return false;
        }
    };
    return .{ .os_name = "Linux", .system_name = "libc.so.6", .suffix = ".so", .default_dirs = &.{}, .cache = cache, .max_libraries = 1, .system = &S.none, .find = S.find, .isPath = S.isPath, .has = S.has, .systemOnDisk = S.systemOnDisk };
}

test "the notes name the target's real files, with and without a system library cache" {
    var pa: std.heap.ArenaAllocator = .init(testing.allocator);
    defer pa.deinit();
    const a = pa.allocator();
    const bare = stubResolver(null);
    try testing.expectEqualStrings("on Linux the system C library is libc.so.6", try bare.systemNote(a));
    try testing.expectEqualStrings("on Linux a shared library is lib<name>.so", try bare.sharedNote(a));
    try testing.expectEqualStrings("on Linux toy looked for liblibz.so", try bare.searchNote(a, "libz"));
    const cached = stubResolver("ld.so.cache");
    try testing.expectEqualStrings("on Linux toy looked for libz.so, and the system library cache is ld.so.cache", try cached.searchNote(a, "z"));
    const macho = of(.aarch64_macos);
    try testing.expectEqualStrings("on macOS the system C library is libSystem", try macho.systemNote(a));
    try testing.expectEqualStrings("on macOS toy looked for libtoy-nope.dylib, and the system library cache is the dyld shared cache", try macho.searchNote(a, "toy-nope"));
    const elf = of(.aarch64_linux);
    try testing.expectEqualStrings("on Linux the system C library is glibc (libc.so.6)", try elf.systemNote(a));
    try testing.expectEqualStrings("on Linux toy looked for libfoo.so; a library that is not on this machine is named by the file the loader looks for, such as libfoo.so.1", try elf.searchNote(a, "foo"));
}
