# Targets

toy builds programs for three targets:

| target | system | CPU | binary |
|---|---|---|---|
| `aarch64-macos` | macOS | arm64 (Apple silicon) | Mach-O, signed ad hoc |
| `aarch64-linux` | Linux with glibc | arm64 | ELF, dynamically linked against glibc |
| `x86_64-linux` | Linux with glibc | x86-64 | ELF, dynamically linked against glibc |

toy does not build for Windows or wasm32 yet, and it does not build for Intel Macs.

## Installing

Each [release](https://github.com/paullj/toy/releases) has a prebuilt `toy` for each of
the three targets. The install script picks the one for the machine it runs on:

```sh
curl -fsSL https://paullj.github.io/toy/install.sh | sh                # latest release
curl -fsSL https://paullj.github.io/toy/install.sh | sh -s -- v0.1.0   # a given release
```

It checks the download against the release's `SHA256SUMS` and stops if they differ, then
installs `toy` to `~/.local/bin`. `TOY_INSTALL_DIR` picks another directory:

```sh
curl -fsSL https://paullj.github.io/toy/install.sh | TOY_INSTALL_DIR="$HOME/bin" sh
```

On any other machine, build toy from source with [Zig 0.16](https://ziglang.org/download/):
`zig build -Doptimize=ReleaseFast` in a clone of the repository puts it in `zig-out/bin`.

## Choosing a target

`--target` picks the target. `toy build`, `toy run`, `toy check` and a bare `toy <file>`
take it. Without it, toy builds for the machine it runs on.

| `--target` | target |
|---|---|
| `native` (the default) | the machine toy runs on |
| `aarch64-macos` | arm64 macOS |
| `aarch64-linux`, or `aarch64-linux-gnu` | arm64 Linux |
| `x86_64-linux`, or `x86_64-linux-gnu` | x86-64 Linux |

The `-gnu` spellings name the same target as the short ones and build the same bytes.
Any other value is a usage error that lists these. On a machine that is none of the
three targets, such as an Intel Mac, `native` is an error too, and so is a build or run
with no `--target`. `toy check` and the language server still work there without
`--target`: they check the program as `aarch64-macos` sees it.

```sh
toy build main.toy                         # for this machine
toy build main.toy --target x86_64-linux   # for x86-64 Linux
toy check main.toy --target aarch64-linux  # check it as the arm64 Linux build sees it
```

## Cross-compiling

Every machine toy runs on builds for every target. toy needs no other toolchain, linker,
SDK or sysroot: it writes the Mach-O and ELF files itself, and signs a Mach-O binary ad
hoc itself, as macOS requires of arm64 programs. The C library functions a program
calls are written into the binary by name, so a Mac builds a Linux program without
glibc, and a Linux machine builds a macOS program without the macOS SDK.

```sh
toy build hello.toy --target aarch64-linux -o hello-arm64
toy build hello.toy --target x86_64-linux -o hello-x86_64
toy build hello.toy --target aarch64-macos -o hello-mac
```

When a program calls a bare `extern fn` and the target's C library is not on the build
machine, toy cannot check that the library exports the function, and says so in a note:

```
note: the system C library is not on this machine, so toy does not check that it exports the C symbols bare externs call
```

`toy run` runs only programs built for the machine it runs on. For another target it
stops before building:

```
$ toy run hello.toy --target x86_64-linux
error: toy run runs only programs built for this host (aarch64-macos), not for x86_64-linux
  = help: build it with 'toy build --target x86_64-linux' and run the binary on a machine of that target
```

## How each target is built

| | `aarch64-macos` | `aarch64-linux` | `x86_64-linux` |
|---|---|---|---|
| Object format | Mach-O, a PIE | ELF, a PIE | ELF, a PIE |
| C calling convention | Apple's arm64 | AAPCS64 | System V |
| Libraries loaded | libSystem | `libc.so.6`, `libm.so.6` | `libc.so.6`, `libm.so.6` |
| Dynamic linker | dyld | `/lib/ld-linux-aarch64.so.1` | `/lib64/ld-linux-x86-64.so.2` |
| Signing | ad hoc, by toy | none | none |

## Running on Linux

A Linux binary needs glibc. It loads glibc's dynamic linker from the path in the table
above, then `libc.so.6` and `libm.so.6`, and any library the program names. Systems
built on another C library, such as musl on Alpine Linux, cannot run it.

The binary asks for each C function without a symbol version, so the loader binds it to
the oldest version glibc has. toy states no minimum glibc version. CI runs the test
programs on GitHub's `ubuntu-latest` and `ubuntu-24.04-arm` runners.

The binary loads on kernels with 4, 16 or 64 KiB pages.

## Running a Linux binary on a Mac

Docker runs a Linux binary on a Mac. Mount the folder that holds it, and pick the
platform of its CPU: `linux/arm64` for `aarch64-linux`, `linux/amd64` for
`x86_64-linux`. Docker runs an x86-64 binary on an Apple silicon Mac through
emulation.

```sh
toy build hello.toy --target aarch64-linux -o hello-arm64
docker run --rm --platform linux/arm64 -v "$PWD":/work -w /work debian:stable-slim ./hello-arm64

toy build hello.toy --target x86_64-linux -o hello-x86_64
docker run --rm --platform linux/amd64 -v "$PWD":/work -w /work debian:stable-slim ./hello-x86_64
```

A macOS binary built on Linux is already signed, so it runs on a Mac as it is.

## C libraries in a cross build

A program that calls C names its libraries with `extern "name"` blocks and `-l`. A cross
build often runs on a machine that does not have the target's libraries, so for a Linux
target name the file the loader opens, such as `-l libfoo.so.1`, not `-l foo`. A macOS
target has no such form: a library other than the system C library must be on the build
machine. The rules are under Cross builds in
[Calling C](https://github.com/paullj/toy/blob/main/packages/docs/ffi.md#libraries).

`c`, `m`, `pthread` and `dl` name the system C library on every target. They add
nothing to the binary and never need a file.

## Code for one target

The standard library is the same on every target, so a program does not change between
them. The parts that differ live in `core`, the private modules under the standard
library. They read `core/target`, whose consts `os` (`.macos`, `.linux`), `arch`
(`.aarch64`, `.x86_64`) and `profile` (`.debug`, `.release`) come from the build. A
`when` on them picks code at compile time: only the arm taken for the target is
compiled, so a Linux binary never refers to a macOS-only C function.

```toy
import core/target

# Linux and macOS number CLOCK_MONOTONIC differently.
pub MONOTONIC: int32 =: when target.os { .macos -> 6, .linux -> 1 }

pub fn platform() -> str {
    os := when target.os == .macos { "macOS" } else { "Linux" }
    arch := when target.arch {
        .aarch64 -> "arm64",
        .x86_64 -> "x86-64",
    }
    return os.concat(" on ").concat(arch)
}
```

Only a `core` module may import `core/target`. A program or a `std` module that
imports it gets R0020.
