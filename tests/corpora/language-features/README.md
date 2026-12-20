# examples

Each `.toy` file exercises **one** language feature and is annotated with a
machine-readable header so the set doubles as a test corpus. Everything here
either runs cleanly or, under `errors/`, fails compilation on purpose.

## Layout

| Dir             | Feature area                                              |
| --------------- | --------------------------------------------------------- |
| `basics/`       | literals, arithmetic, bindings, blocks, unit, exit code   |
| `functions/`    | calls, forward references, recursion, the `never` type    |
| `control-flow/` | if/else, while/loop/for, break/continue, labels, `&&`/`\|\|` |
| `structs/`      | construction, by-value copy, field stores, struct returns |
| `io/`           | runtime output via `print`                                |
| `closures/`     | function types, function values, lambdas, local fns, bound methods, specialized generic calls, `_` captures and escape analysis (frame envs at -O1) |
| `generics/`     | generic fns and structs, type-arg inference (incl. lambdas and `_` from the other args), methods with their own type params |
| `places/`       | `mut` parameters: by-address arguments (locals, fields), forwarding, generics, aliasing, captured by non-escaping closures (incl. bound methods) |
| `ref/`          | `Ref[T]` shared cells from `std/ref`: `Ref.new`, `get` / `set`, cell identity `==`, inferred `T` |
| `vec/`          | `Vec[T]` from `std/vec`: literals, `with_capacity`, `push` / `get`, indexing, and the closure methods `each`, `map`, `filter`, `fold`, `any`, `all`, `find`, `sort`, `sort_by` (stable, in place) |
| `option/`       | the prelude `Option[T]` / `Result[T, E]`: constructors, `?`, the built-in `is_*` / `expect` / `or`, and the closure methods from `std/option`: `map`, `then`, `or_else` (the lazy `or`), `map_error` |
| `map/`          | `Map[K, V]` from `std/map`: `set` / `get`, `for k, v`, and the closure methods `each`, `filter`, `map` (the values), plus `keys()` / `values()` as a `Vec`, all in insertion order |
| `set/`          | `Set[T]` from `std/set`: `add` / `contains`, `for x`, and the closure methods `each`, `filter`, `map`, in insertion order |
| `string/`       | the prelude `str`: `concat`, `to_string`, and the methods from `std/str`: `split`, `join`, `trim`, `contains`, `starts_with`, `ends_with`, `replace`, and `chars()` (UTF-8 decoding, U+FFFD for invalid input) |
| `os/`           | `std/os`: `args()` (with `# args:`), `env(name)` (with `# env:`), and `exit(code)` |
| `time/`         | `std/time`: `now()` and `Instant.elapsed()`, `Duration` math, `sleep(d)`, and `unix()` / `unix_ns()` |
| `rand/`         | `std/rand`: `seeded(seed)` and `from_os()` Rngs, `next`, `below`, `range`, `float`, `bool`, and `choose` / `shuffle` |
| `fs/`           | `std/fs`: `read_file`, `write_file`, `append_file`, `remove` and `exists` in the fixture's cwd, each `IoError`, and `File` handles from `open`, `create` and `append` (chunked reads, writes, use after close) |
| `float/`        | `std/float`: float `Display` (shortest round-trip digits, exponent outside [1e-4, 1e16), inf/NaN, fields) and `float.parse` round trips |
| `gc/`           | the mark-sweep collector: roots, tracing, reclaiming churned garbage, and `std/gc`'s `collect()` / `collections()` |
| `frames/`       | function frames past the 4 KiB a single instruction addresses (about 5 KiB, 40 KiB and 1 MiB), with heap roots at the far end across collections, and recursion deep enough to need small frames |
| `errors/`       | programs that are *supposed* to fail to compile           |

## Annotation convention

Every file starts with a `# Feature:` line and one or more `# expect:` lines:

```
# Feature: <one line describing the feature exercised>
# expect: exit <N>             # process exit code (main's int return, & 0xFF)
# expect: stdout "<bytes>"     # exact stdout; \n / \r / \t / \" escapes
# expect: stderr "<substr>"   # stderr CONTAINS substr (repeatable); same escapes
# expect: compile-error "<substr>"  # must fail to compile; substr appears in a diagnostic
```

`# expect: stderr` is a substring match, not an exact one: a panic's backtrace
holds frame offsets that change with code layout, and C frames (`<C>`) whose
addresses change with ASLR.

A program's run can also be given input:

```
# stdin: "<bytes>"             # piped to stdin; repeats concatenate; empty by default
# args: "a" "b c"              # argv[1..], each word quoted; repeats append
# env: K=V                     # the environment holds only these variables
```

stdin is always a pipe, never the harness's own, and the environment starts empty.
Each program runs with its worker's scratch directory as cwd.

A file may carry several `expect` lines (e.g. both `stdout` and `exit`). The
prose after `# Feature:` and any further `#` comments explain the expected
result so the example is self-documenting.

## Running

The manifest-driven corpus harness (`packages/compiler/tests/corpus.zig`, enumerated
by `corpus_manifest.zon`) compiles each example (and, for non-error cases, runs it)
and verifies every `# expect:` directive in-process. It runs under `zig build test`
(or `zig build test-bin` then `./zig-out/bin/toy-corpus-test`); the single-file
examples here and the multi-file programs under `modules/` are both covered. It reports
every failing fixture, and `TOY_CORPUS=<path substring>` runs only the matching ones
(`TOY_CORPUS=closures/capture_loop ./zig-out/bin/toy-corpus-test`). The manifest holds
each corpus's exact fixture count, so adding or removing a fixture means updating it,
and a fixture that goes missing fails the suite.

`TOY_GC_STRESS=1 ./zig-out/bin/toy-corpus-test` (or `mise run test:gc-stress`) is the
GC stress mode: every program is built with the hidden `--gc-stress` flag, which
collects before every heap allocation, at `-O0` and at `-O1`, and must meet the same
`# expect:` lines. A missing GC root or a wrong trace then shows up in any program that
allocates, not only in one that outgrows the collection budget. A program whose output
counts collections, or that allocates too much to collect each time, opts out with
`# gc-stress: skip`.

Every harness that builds and runs programs (the corpus, the integration tests and the
differential fuzzer) builds for `TOY_TEST_TARGET` (a `--target` spelling; the host by
default) and runs each binary through `TOY_TEST_RUNNER`: `native` (the default) on this
machine, or `docker:linux/arm64` / `docker:linux/amd64` in a Docker container through
`tests/run-docker.sh`. A Mac tests a Linux target with both:
`TOY_TEST_TARGET=aarch64-linux TOY_TEST_RUNNER=docker:linux/arm64 ./zig-out/bin/toy-corpus-test`.
A test whose binary the runner cannot run skips and says why. `mise run run:docker
linux/arm64 ./prog` runs one binary the same way. `TOY_CORPUS_OUT=<dir>` builds every
runnable fixture into `<dir>` and runs nothing; `TOY_CORPUS_IN=<dir>` runs those binaries
on another machine, as CI does: it cross-builds the corpus on `ubuntu-latest` and runs it
on `macos-15` (`aarch64-macos`), `ubuntu-24.04-arm` (`aarch64-linux`) and
`ubuntu-latest` (`x86_64-linux`). `TOY_CORPUS_O1=1` also builds each `# expect:`
fixture at `-O1`, so a cross-run checks `-O0` against `-O1` on each target.
`TOY_CORPUS_HOST_ONLY=1` keeps only the fixtures with a `# host:` pin; `zig build
test-host` runs them, with the unit and integration tests, on each target's own CI
runner. `incremental.sh` and `bench/opt-check.sh` also take `TOY_TEST_TARGET`: for a
target this machine cannot run they compare the emitted code only.

A program whose run depends on what an arch translator does not give it opts out of
runs through one (a `docker:` runner of another arch than the host's, which OrbStack
runs through Rosetta) with `# emulated: skip`. Such a runner neither builds nor runs it;
a cross-build (`TOY_CORPUS_OUT`) still builds it, and a native host of its target runs it.
