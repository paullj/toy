#!/bin/sh
# Installs toy from a GitHub release.
#
#   curl -fsSL https://paullj.github.io/toy/install.sh | sh              # latest
#   curl -fsSL https://paullj.github.io/toy/install.sh | sh -s -- v0.1.0 # a version
#
# TOY_INSTALL_DIR picks the directory (default ~/.local/bin).
set -eu

base=${TOY_INSTALL_BASE_URL:-https://github.com/paullj/toy/releases}
dir=${TOY_INSTALL_DIR:-${HOME:?}/.local/bin}
tag=${1:-latest}

die() {
    printf 'install.sh: %s\n' "$*" >&2
    exit 1
}

os=$(uname -s)
arch=$(uname -m)
# A Rosetta shell on Apple silicon reports x86_64, but the arm64 build runs there natively.
if [ "$os/$arch" = Darwin/x86_64 ] && [ "$(sysctl -n hw.optional.arm64 2>/dev/null)" = 1 ]; then
    arch=arm64
fi
case "$os/$arch" in
    Darwin/arm64 | Darwin/aarch64) target=aarch64-macos ;;
    Linux/aarch64 | Linux/arm64) target=aarch64-linux ;;
    Linux/x86_64 | Linux/amd64) target=x86_64-linux ;;
    *) die "no toy release for $os $arch. Supported: macOS on Apple silicon (arm64), Linux arm64, Linux x86_64. Intel macOS and Windows are not supported; build from source: https://github.com/paullj/toy" ;;
esac

case "$tag" in
    latest) url=$base/latest/download ;;
    v*) url=$base/download/$tag ;;
    *)
        tag=v$tag
        url=$base/download/$tag
        ;;
esac

if command -v curl >/dev/null 2>&1; then
    fetch() { curl -fsSL --retry 3 -o "$2" "$1"; }
elif command -v wget >/dev/null 2>&1; then
    fetch() { wget -q -O "$2" "$1"; }
else
    die "needs curl or wget"
fi

if command -v sha256sum >/dev/null 2>&1; then
    sha256() { sha256sum "$1" | cut -d ' ' -f 1; }
elif command -v shasum >/dev/null 2>&1; then
    sha256() { shasum -a 256 "$1" | cut -d ' ' -f 1; }
else
    die "needs sha256sum or shasum to check the download"
fi

tmp=$(mktemp -d 2>/dev/null || mktemp -d -t toy)
trap 'rm -rf "$tmp" "$dir/.toy.tmp.$$"' EXIT
trap 'exit 1' HUP INT TERM

if [ "$tag" = latest ]; then
    missing="does the repository have no published release yet?"
else
    missing="does release $tag exist?"
fi
fetch "$url/SHA256SUMS" "$tmp/SHA256SUMS" || die "could not download $url/SHA256SUMS ($missing)"

# Asset names carry the tag, so the latest release's name is read from its checksum list:
# releases/latest/download/ then needs no API call.
line=$(awk -v t="-$target.tar.gz" '{ f = $2; sub(/^\*/, "", f) } length(f) > length(t) && substr(f, length(f) - length(t) + 1) == t { print $1, f; exit }' "$tmp/SHA256SUMS")
[ -n "$line" ] || die "release $tag has no $target build"
want=${line%% *}
asset=${line#* }

fetch "$url/$asset" "$tmp/$asset" || die "could not download $url/$asset"
got=$(sha256 "$tmp/$asset")
[ "$got" = "$want" ] || die "checksum mismatch for $asset (expected $want, got $got)"

mkdir "$tmp/x"
tar -xzf "$tmp/$asset" -C "$tmp/x"
bin=$tmp/x/${asset%.tar.gz}/toy
[ -f "$bin" ] || die "$asset holds no toy binary"

mkdir -p "$dir" 2>/dev/null || die "cannot create $dir (set TOY_INSTALL_DIR to a writable directory)"
[ -w "$dir" ] || die "$dir is not writable (set TOY_INSTALL_DIR to a writable directory)"
# Copy beside the old binary, then rename over it: a running toy keeps its file, and an
# interrupted copy never leaves a broken toy in place.
cp "$bin" "$dir/.toy.tmp.$$"
chmod 755 "$dir/.toy.tmp.$$"
mv -f "$dir/.toy.tmp.$$" "$dir/toy"

printf 'installed %s to %s/toy\n' "${asset%.tar.gz}" "$dir"
case ":${PATH:-}:" in
    *":$dir:"*) ;;
    *) printf "%s is not on PATH; add it to your shell profile:\n  export PATH=\"%s:\$PATH\"\n" "$dir" "$dir" ;;
esac
