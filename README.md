# <img src="docs/images/icon-small.png" alt="" width="36" align="top"> toy

A high level, general purpose programming language. Statically typed and compiled to native code with a runtime.

Just for learning language design and compiler construction. Not intended for production use. Zero dependencies is not a goal, but building from scratch is preferred; for example, we have our own codegen, linking, codesign instead of relying on external tools.

## Install

On macOS (Apple silicon) or Linux (arm64 or x86-64):

```sh
curl -fsSL https://paullj.github.io/toy/install.sh | sh                # latest release
curl -fsSL https://paullj.github.io/toy/install.sh | sh -s -- v0.1.0   # a given release
```

The script downloads the release archive for your machine from
[GitHub releases](https://github.com/paullj/toy/releases), checks it against the release's
`SHA256SUMS` and stops if they differ, and installs `toy` to `~/.local/bin`. Set
`TOY_INSTALL_DIR` to install elsewhere:

```sh
curl -fsSL https://paullj.github.io/toy/install.sh | TOY_INSTALL_DIR="$HOME/bin" sh
```

Windows and Intel Macs are not supported. To build from source, with
[Zig 0.16](https://ziglang.org/download/):

```sh
git clone https://github.com/paullj/toy
cd toy && zig build -Doptimize=ReleaseFast   # toy is in zig-out/bin
```
