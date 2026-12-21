# Changelog

## [v0.1.0](https://github.com/paullj/toy/releases/tag/v0.1.0) - 2026-12-21

The first release. toy is a statically typed language that compiles to native code
with its own code generator, linker and code signing.

- **Targets**: builds for macOS (Apple silicon) and Linux (arm64, x86-64) from any of
  these hosts.
- **Types**: local type inference, generics, protocols, structs, enums and pattern
  matching, `Option` and `Result` with `?`.
- **Control flow**: `if`, loops, `match`, the pipe operator `|>`, closures.
- **Compile time**: constants and `when`, which picks code per target.
- **Runtime**: a garbage-collected heap, a small standard library, and C interop
  (`extern`, structs by value).
- **Tooling**: `toy check`, `toy fmt`, `toy run`, an LSP, coded diagnostics with
  `toy explain`, incremental and parallel builds, and an optimizer at `-O1`.
