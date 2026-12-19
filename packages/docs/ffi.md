# Calling C (FFI)

A program calls a C function by declaring it as an `extern` and calling it inside
`unsafe { }`. Run examples: `tests/corpora/language-features/ffi/` (`cstr.toy` and `cstr_libc.toy`
for C strings, `float32.toy`, `structs.toy`, `struct_ptr.toy` and `struct_libc.toy` for `float32`
and C structs, `callback.toy`, `callback_qsort.toy` and `callback_panic.toy` for
callbacks, `varargs.toy` for varargs) and
`tests/corpora/language-features/modules/ffi_extern/` and `ffi_dylib/`.

```toy
extern fn putchar(c: int32) -> int32

extern {
    fn labs(x: int) -> int
    fn toupper(c: int32) -> int32
}

fn main() -> int {
    unsafe { putchar(toupper(104)) }
    unsafe { putchar(10) }
    return unsafe { labs(-7) }
}
```

## Declaring externs

- A bare `extern fn name(params) -> R` declares one C function. It has no body and no
  type parameters, and its name is the C symbol, never qualified by the module. A `mut`
  param must be an extern struct; it is a C pointer (see [Structs](#structs)). A
  trailing `...` declares a C variadic function (see [Varargs](#varargs)).
- An `extern "lib" { .. }` block declares several functions of one library, one per
  line, and links that library (see [Libraries](#libraries)). A block without a name,
  `extern { .. }`, and a bare `extern fn` both bind to the system C library, which
  holds libc and libm (on macOS, libSystem).
- An extern follows the `pub` rules of any fn: without `pub` it is private to its
  module, and `pub extern fn` or a `pub fn` inside a block exports it to importers,
  qualified (`c.labs`) or selected (`import c.{labs}`). `pub` goes on each function
  of a block, not on the block (P0003).
- The bundled `core/` modules declare the standard library's own externs. A module
  outside `core/` cannot name them (R0005); std wraps them in safe functions.

## Types

An extern's params and return use C ABI types: an integer of any width, `float` (C
`double`), `float32` (C `float`), `bool`, `rawptr` (C `void*`), `cstr` (C `const char*`, see
[C strings](#c-strings)) and an extern struct (see [Structs](#structs)). A param may also
be a function type, a C function pointer (see [Callbacks](#callbacks)). Omitting
`-> R` is a `void` return, and `-> never` is a C function that does not return (`exit`,
`abort`). Any other type is T0037, reported once at the type; the extern stays
declared, so its calls add no second error.

Calls follow the target's C convention (see [Targets](targets.md)): Apple's arm64
convention on `aarch64-macos`, AAPCS64 on `aarch64-linux` and System V on
`x86_64-linux`. A narrow integer or `bool` returned by C is widened to its toy width, and
a `float` or `float32` goes in a floating-point register. On `aarch64-macos`, arguments
that go on the stack are packed at their own size and alignment, as C expects there.

### float32

`float32` is a single-precision float, a type of its own beside `float`; it works in toy code
as well as at the C boundary.

- A float literal is a `float32` where one is expected (`x: float32 = 0.1`, a `float32` param, or
  beside a `float32` operand: `x *. 2.0`), rounded to the nearest `float32`.
- The dotted operators (`+. -. *. /.`, `<. >. <=. >=.`) and `==`/`!=` take two `float32`s.
  A `float32` and a `float` do not mix (T0044); convert one.
- `x.into()` converts between `float32` and `float`: to `float` exactly, to `float32` rounded
  to nearest (a value past the `float32` range becomes `inf`, as in C). An integer converts
  to `float32` with `into` as it does to `float`, and a `float32` to an `int` with `try_into`.
- With std/float (which std/io brings), a `float32` prints the fewest digits that read back
  as the same `float32`: `0.1`, not `0.10000000149011612`.

## Structs

An `extern struct` is a struct whose fields are C types: integers of any width, `float32`,
`float`, `bool`, `rawptr`, `cstr` and other extern structs. Any other field is T0037. It
cannot be generic (P0003). In toy code it is an ordinary struct: it is built, copied,
compared and printed like any other, and can have methods.

```toy
import std/io

extern struct DivT { quot: int32, rem: int32 }
extern struct Timeval { sec: int, usec: int32 }

extern {
    fn div(num: int32, den: int32) -> DivT
    fn gettimeofday(mut tv: Timeval, tz: int) -> int32
}

fn main() -> int {
    d := unsafe { div(17, 5) }
    io.println(d)                            # DivT{quot: 3, rem: 2}
    tv := Timeval { sec: 0, usec: 0 }
    unsafe { gettimeofday(tv, 0) }           # C writes tv in place
    io.println(tv.sec > 0)
    return 0
}
```

At an extern call it crosses in C layout: each field at its C size and alignment, the
struct padded to its largest alignment, as C lays out the same declaration.

- **By value** it follows the target's convention. On arm64 (macOS and Linux) a struct
  of one to four fields that are all `float32` or all `float` (nested structs counted
  field by field) goes in V registers; any other struct of up to 16 bytes in one or two
  X registers; a larger one as a pointer to a copy the callee may change. A struct result
  comes back the same way, a large one through the buffer the caller points `x8` at. On
  `x86_64-linux` (System V) a struct of up to 16 bytes goes by each 8-byte half: one of
  integers in a general register, one of floats in an XMM register; a larger one is
  copied onto the stack, and a larger result comes back through a buffer the caller
  passes. A struct that does not fit in the registers left goes on the stack whole.
- **By pointer**, a `mut` param (`fn fill(mut s: S)` is C's `void fill(struct S *s)`):
  the argument must be a variable or another place, as for a toy `mut` param, and C
  reads and writes it in place. The pointer is valid only during the call, so a C
  library must not keep it.

Toy code holds an extern struct in its own layout and copies it to and from C layout
at each call, so the pointer a `mut` param passes is to that copy, written back when the
call returns. A struct holding a `cstr` or a `rawptr` keeps what they point at alive
like any other struct field.

A `str` is not allowed in a program's extern (T0037): it is a pointer and a length
with no NUL at the end, so a C function reading a `const char*` would run past it.
Use `cstr`. Only `core/` uses a `str` there, spread to a C `buf, len` pair for
functions such as `write`.

## C strings

A `cstr` is one pointer to NUL-terminated bytes, passed and returned as a single C
argument. It is a builtin type, like `rawptr`; its conversions come with
`import std/ffi`:

```toy
import std/ffi
import std/io

extern {
    fn strlen(s: cstr) -> int
    fn getenv(name: cstr) -> cstr
    fn free(p: cstr)
}

extern "toyffi" {
    fn toyffi_shout(s: cstr) -> cstr  # returns a malloc'd copy the caller frees
}

fn main() -> int {
    n := unsafe { strlen("hello".to_cstr()) }
    home := unsafe { getenv("HOME".to_cstr()) }
    if !home.is_null() { io.println(home.to_str()) }
    loud := unsafe { toyffi_shout("hi".to_cstr()) }
    io.println(loud.to_str())
    unsafe { free(loud) }
    return n
}
```

- `s.to_cstr()` copies `s` into a new NUL-terminated buffer on the gc heap. The
  collector owns it and keeps it alive while toy code holds the `cstr` (a local, a
  field, a `Vec` element), and frees it after that. A C function may read it during the
  call; if C keeps the pointer after the call returns (a callback context, a cache),
  that is the program's risk: keep the `cstr` alive in toy for as long as C uses it, or
  give C a copy it owns. A NUL inside `s` ends the C string there.
- `c.to_str()` copies the bytes up to the NUL into a new `str`, so the `str` never
  points into C memory. It panics on a null `cstr`.
- `c.is_null()` tells whether C returned `NULL`. A `cstr` is nullable, as the C
  pointer is: check it before `to_str` when the C function may return `NULL`.
- Toy never frees a `cstr` that C returns. When the C API says the caller owns the
  string, copy it with `to_str` and then call the library's free function through an
  extern, as above. A `cstr` from `to_cstr` must not be passed to `free`: the collector
  owns it.
- The collector traces a `cstr` like a `rawptr`: a pointer into its heap (the start of
  a `to_cstr` buffer, or a pointer into it that C returned, such as `strchr`'s) keeps the
  buffer alive, and a pointer into C memory is left alone.

## Callbacks

An extern param of a function type is a C function pointer. Its own params and return
must be C types as above (a `void` callback omits `-> R`); anything else, a function type
inside it included, is T0037. A return of a function type is T0037 too.

```toy
import std/io

extern struct I64 { v: int }
extern struct Six { a: int, b: int, c: int, d: int, e: int, f: int }

extern {
    fn qsort(mut base: Six, n: int, size: int, cmp: fn(rawptr, rawptr) -> int32)
    fn memcpy(mut dst: I64, src: rawptr, n: int) -> rawptr
}

fn read(p: rawptr) -> int {
    cell := I64 { v: 0 }
    unsafe { memcpy(cell, p, 8) }
    cell.v
}

fn by_value(a: rawptr, b: rawptr) -> int32 {
    if read(a) < read(b) { -1 } else if read(a) > read(b) { 1 } else { 0 }
}

fn main() -> int {
    xs := Six { a: 5, b: 3, c: 9, d: 1, e: 8, f: 2 }
    unsafe { qsort(xs, 6, 8, by_value) }                     # a named fn
    io.println(xs.a)                                         # 1
    unsafe { qsort(xs, 6, 8, fn(a, b) { by_value(b, a) }) }  # a lambda that captures nothing
    io.println(xs.a)                                         # 9
    return 0
}
```

C calls the pointer with its own arguments and nothing else, so the argument must be
code with no environment, one of:

- a top-level function named directly (`by_value`, or `m.by_value` from a module);
- an associated function named through its type (`Order.by_value`, `Box[int].make`);
- a lambda that captures nothing, typed from the param as any lambda is;
- a local fn that captures nothing.

Anything else is T0080 at the argument: a lambda or local fn that reads a local around
it, a bound method (`acc.get`), or any other function value (a local `f := by_value`, a
field, a call result), whose environment the compiler cannot prove empty. Local fns that
name each other share one environment, so a local fn that captures nothing is still
rejected when it shares one with a sibling that does; so is a lambda that calls a local
fn, since it captures that fn as a value. To give a
callback state, pass it through the callback's params, such as the `void*` context many
C APIs hand back.

**How it is called.** The compiler gives each such function a small adapter that C calls
in its own convention, as an extern call passes arguments: a narrow integer or `bool`
arrives with only its low bits defined and is widened, a `float32` arrives in an `s`
register, stack arguments are packed at their C size, and an extern struct arrives and
returns in C layout (V registers for an HFA, X registers up to 16 bytes, else through a
pointer, `x8` for a result). The adapter then calls the toy function. The pointer is the
adapter's address in the program's code, so it stays valid for the whole run: C may keep
it and call it later.

**Stack walks.** A call of an extern a program declares goes through a second adapter,
which records its own frame while C runs: C may run a callback it was handed earlier (a
stored handler, a signal raised) from any call, not only from one that is passed a
callback. The callback's adapter links its frame to the newest recorded one, so a stack
walk steps over the C frames between them and never reads them: C code need not keep a
frame chain (code built without frame pointers does not).

**Panics.** A panic inside a callback ends the program as any panic does: the message and
a backtrace go to stderr and the process exits with 1. It does not unwind through the C
frames, so C code above it gets no chance to clean up. The backtrace names the C frames
between two toy frames as one `<C>` line and, like every backtrace, ends at `main`.

**Collections.** A callback may allocate and collect. The collector steps over the C frames
to the toy frames below them, whose roots it finds precisely, so what the toy caller of
the extern holds stays alive, its arguments to C included. A pointer to the gc heap that
only C keeps (in a register, or in its own memory after the call returns) is not a root:
keep the value alive in toy code while C uses it.

## Varargs

A C variadic function such as `printf` declares its named params, then `...` last:

```toy
import std/io
import std/ffi

extern {
    fn printf(f: cstr, ...) -> int32
    fn fflush(f: int) -> int32
    fn snprintf(buf: cstr, n: int, f: cstr, ...) -> int32
    fn malloc(n: int) -> cstr
    fn free(p: cstr)
}

fn main() -> int {
    unsafe { printf("%lld %s %.2f\n".to_cstr(), 42, "hi".to_cstr(), 2.5) }
    unsafe { fflush(0) }       # printf buffers; flush before toy writes to stdout
    buf := unsafe { malloc(64) }
    unsafe { snprintf(buf, 64, "%d-%g".to_cstr(), 7, 0.25) }
    io.println(buf.to_str())   # 7-0.25
    unsafe { free(buf) }
    return 0
}
```

- `...` is allowed only as the last param of an extern, bare or in a block (P0006
  anywhere else). A call to a variadic extern still needs `unsafe`.
- A call passes the named params as any extern call does, then any number of extra
  args. Fewer args than named params is T0039.
- Each extra arg must be a type C has already promoted: `int`, `int64` or `uint64`, `float`
  (a C `double`), `cstr` or `rawptr`. Anything else is T0081 at the arg: a narrower int,
  `bool`, `float32`, `str`, a struct. Widen first, as in `w: int = n.into()` or
  `d: float = x.into()`, and pass a `str` as `s.to_cstr()`.
- The extra args have no expected type, so an integer literal is an `int` and a float
  literal a `float`, which is what `%d`, `%lld`, `%f` and `%g` read.

**How it is called.** On `aarch64-macos`, Apple's convention for variadic functions
differs from standard AAPCS64: the named params go in registers and on the stack as for
any C call, but every extra arg goes on the stack, in its own 8-byte slot, even when
argument registers are left. On `aarch64-linux` and `x86_64-linux` the extra args go
as named params do. Toy follows each, so `printf` reads its args where it expects them.

**Output order.** `printf` writes into libc's stdout buffer, while `io.print` writes to
the file descriptor directly. Call `fflush(0)` (all streams) after `printf` when the
program also prints with `io`, or format into a buffer with `snprintf` and print that.

## unsafe

The compiler cannot check what a C function does with its arguments, so every call to
an extern sits lexically inside `unsafe { }`, or it is T0079. The rule covers a bare
call, a qualified call (`c.labs(x)`), a pipe (`x |> labs`) and a call in a lambda
written inside the `unsafe` block. `unsafe { .. }` is an expression with the value of
its last line, so it wraps just the call: `n := unsafe { labs(x) }`. In a condition,
put it in parentheses: `if (unsafe { read(fd, p, 1) }) <= 0 { .. }`.

An extern is a symbol of another library, not toy code, so it cannot be used as a
value (T0049): wrap it in a toy function to pass it around.

A safe API wraps the call once and checks what C cannot:

```toy
extern { fn putchar(c: int32) -> int32 }

pub fn put(c: int32) {
    unsafe { putchar(c) }
}
```

## Libraries

Each library a program names is loaded by the binary as a shared library, and each C
function binds to the library of its block, so the loader looks it up there. The
system C library is always loaded first. On macOS each library is one `LC_LOAD_DYLIB`,
the system C library is libSystem, and the binding is dyld's two-level namespace. On
Linux each library is one `DT_NEEDED`, the system C library is glibc (`libc.so.6` and
`libm.so.6`), and the loader's namespace is flat.

```toy
extern "sqlite3" {
    fn sqlite3_libversion_number() -> int32
}

extern "toyffi" {
    fn toyffi_add(a: int, b: int) -> int
}

fn main() -> int {
    if (unsafe { sqlite3_libversion_number() }) < 3000000 { return 1 }
    unsafe { toyffi_add(40, 2) }
}
```

```
toy build main.toy -L path/to/lib     # finds libtoyffi.dylib on macOS, libtoyffi.so on Linux
toy run main.toy -L path/to/lib -l z  # also loads libz
```

**Finding a library.** A name such as `"toyffi"` or `-l toyffi` is looked up as the
shared library `libtoyffi` in each `-L` folder in order, then in the target's system
folders. On macOS a shared library is `libtoyffi.dylib`, the folders are `/usr/local/lib`
and `/usr/lib`, and then comes the dyld shared cache, where macOS keeps its system
libraries (`z`, `sqlite3`, `curl`, ...) with no file on disk. On Linux it is
`libtoyffi.so`, and the folders are `/usr/local/lib`, the target's multiarch folders
(`/usr/lib/aarch64-linux-gnu`, `/lib/aarch64-linux-gnu`), `/usr/lib64`, `/lib64`,
`/usr/lib` and `/lib`. A name that contains a `/` or ends in the shared library
extension (on Linux, also a versioned file such as `libz.so.1`) is a path, used as
given, relative to the working directory. `"c"`, `"m"`, `"pthread"` and `"dl"` name the
system C library itself and add nothing, as do `"System"` on macOS and the runtime names
of glibc's libraries on Linux. The same
library named twice, by blocks in several modules or by `-l`, is loaded once. A block
with no functions binds nothing, so it links nothing; use `-l` to load a library
without declaring a function of it.

**Cross builds.** A build for Linux on a machine that does not have the target's
libraries cannot find a plain name, since only the file says which `libfoo.so.<N>` the
loader opens. Name that file instead: `-l libfoo.so.1` or `extern "libfoo.so.1"`. A
runtime name or a `.so` path that is not on disk is recorded as given, and the build
says in a note that its C symbols go unchecked; so are a bare `extern fn`'s when the
target's system C library is not on disk.

**`-l` and `-L`.** `build`, `run` and `check` take both, repeatable, attached or not
(`-lz`, `-L lib`). `-l name` loads a library even when no block names it; a function
still binds to a library only through an `extern "name"` block, and a bare `extern fn`
always binds to the system C library. `check` resolves the libraries as `build` does, so it
reports the same errors. A `-L` that is not a folder is a usage error.

**Errors.** Each is reported once, at the block's library string (at the extern for
R0018 and R0019), or for a `-l` as a usage error (exit 2) naming the flag. The messages
use the same words on every target. Where one names the system C library, a shared
library or the system library cache, a note under it names the real file for the target
(on macOS: libSystem, `lib<name>.dylib` and the dyld shared cache; on Linux: glibc
(`libc.so.6`) and `lib<name>.so`):

| code | when |
|---|---|
| R0015 | the name is a static archive or object (`.a`, `.o`), or only `lib<name>.a` exists |
| R0016 | no shared library `lib<name>` in any searched folder; the error lists them |
| R0017 | the file is not a shared library the target loads (on macOS an arm64 Mach-O dylib, on Linux an ELF shared object of the target's machine; a linker script is refused with the library it names) |
| R0018 | one C symbol is bound to two different libraries, or a block binds one the toy runtime or std imports from the system C library |
| R0019 | the library does not export the extern's C symbol (a bare `extern fn` is checked against the system C library); reported at the extern, and only for an extern the program calls outside an untaken `when` arm |

Static linking (`.a`, `.o`) is not supported; build the library with `cc -shared`.

**Where dyld finds it at run time (macOS).** The binary records each library by its own
install name (its `LC_ID_DYLIB`), as the system linker does:

- An absolute install name (`/usr/lib/libz.1.dylib`, `/opt/homebrew/opt/x/lib/libx.dylib`)
  is recorded as is; the library must be there when the program runs.
- `@rpath/libx.dylib` (what Zig and CMake write) is recorded as is, plus an
  `LC_RPATH` for the folder the library was found in, so the program runs where it
  was built. To ship it elsewhere, put the library where the rpath points, or run
  with `DYLD_LIBRARY_PATH`.
- `@loader_path/..` and `@executable_path/..` are recorded as is: the library must sit
  at that place relative to the binary.
- A bare install name (`libx.dylib`, what `cc -shared` writes without
  `-install_name`) would make dyld look in the working directory, so the absolute path
  the library was found at is recorded instead.

Each `LC_LOAD_DYLIB` also carries the library's current and compatibility versions
from its `LC_ID_DYLIB`, which dyld checks at launch: a library on disk supplies them
from its file, and a shared-cache library from its image in the running system's
cache. So `-l z` records `/usr/lib/libz.1.dylib (compatibility version 1.0.0, current
version 1.2.12)`, as `clang -lz` does. The system linker reads a shared-cache
library's versions from the SDK instead, so a current version can be newer than the
one `clang` records; the compatibility version is the same.

libSystem is always recorded with fixed versions, so a program's bytes do not depend
on the macOS it was built on unless it links another shared-cache library.

**Where the loader finds it at run time (Linux).** The binary records each library by
its `DT_SONAME` (`libtoyffi.so`, `libz.so.1`), as the system linker does. A library found
outside the system folders also gets that folder as a `DT_RUNPATH`, so the program
runs where it was built; to ship it elsewhere, put the library in a system folder or run
with `LD_LIBRARY_PATH`. A library with no `DT_SONAME` is recorded by the absolute path
it was found at. A runtime name taken unread (a cross build) is recorded as given.

The libraries are worked out again on every build from the sources and flags; the
linked image is never cached, so a warm build after changing `-l`, `-L` or a block's
library relinks against the new set.

## Not yet

- Static libraries (`.a`, `.o`), and libraries in a project manifest.
- Fixed-size arrays in an extern struct, and a C pointer to a struct that C returns or
  keeps (a `rawptr` toy cannot read).
- A callback with captures, or one a C function returns (a C function pointer toy can
  call).
