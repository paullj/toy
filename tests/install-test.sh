#!/usr/bin/env bash
# Runs packages/site/static/install.sh against a fake release on disk, under every POSIX
# shell here (sh, and dash where installed): the latest and a pinned tag install, and a
# bad checksum, a missing release and an unsupported host fail and install nothing.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
script=$root/packages/site/static/install.sh
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

if command -v sha256sum >/dev/null 2>&1; then sha() { sha256sum "$@"; }; else sha() { shasum -a 256 "$@"; }; fi

# releases/download/<tag>/ and releases/latest/download/, as GitHub serves them.
release() {
    local tag=$1 dir=$2 target name
    mkdir -p "$dir"
    for target in aarch64-macos aarch64-linux x86_64-linux; do
        name=toy-$tag-$target
        mkdir -p "$work/stage/$name"
        printf '#!/bin/sh\necho "toy %s %s"\n' "${tag#v}" "$target" >"$work/stage/$name/toy"
        chmod +x "$work/stage/$name/toy"
        tar -czf "$dir/$name.tar.gz" -C "$work/stage" "$name"
    done
    (cd "$dir" && sha toy-*.tar.gz >SHA256SUMS)
}
release v0.1.0 "$work/releases/download/v0.1.0"
release v0.2.0 "$work/releases/download/v0.2.0"
release v0.2.0 "$work/releases/latest/download"

# A host is chosen by a uname and a sysctl on PATH. sysctl's hw.optional.arm64 is 1 on
# Apple silicon, where a Rosetta shell's uname -m says x86_64.
fake_uname() {
    local arm64=${3:-0} d="$work/host/$1-$2-${3:-0}"
    mkdir -p "$d"
    printf "#!/bin/sh\ncase \"\$1\" in -s) echo %s ;; -m) echo %s ;; esac\n" "$1" "$2" >"$d/uname"
    printf "#!/bin/sh\n[ \"\$2\" = hw.optional.arm64 ] && echo %s\n" "$arm64" >"$d/sysctl"
    chmod +x "$d/uname" "$d/sysctl"
    echo "$d"
}

fails=0
n=0
# check <name> <shell> <os> <arch>[/arm64] <want exit> <want installed output, or ""> <want stderr substring> [tag]
# An arch of x86_64/arm64 is a Rosetta shell on Apple silicon. RELEASES overrides the
# release root.
check() {
    local name=$1 sh=$2 os=$3 arch=${4%/arm64} want_exit=$5 want_out=$6 want_err=$7 arm64=0
    [ "$4" = "$arch" ] || arm64=1
    shift 7
    local dir="$work/bin-$n" got_exit=0 err
    n=$((n + 1))
    err=$(PATH="$(fake_uname "$os" "$arch" "$arm64"):$PATH" TOY_INSTALL_BASE_URL="file://${RELEASES:-$work/releases}" TOY_INSTALL_DIR="$dir" \
        "$sh" "$script" "$@" 2>&1 >/dev/null) || got_exit=$?
    local bad=""
    [ "$got_exit" = "$want_exit" ] || bad="exit $got_exit, want $want_exit"
    if [ -n "$want_out" ]; then
        [ "$("$dir/toy" 2>&1)" = "$want_out" ] || bad="$bad; installed toy says '$("$dir/toy" 2>&1 || true)', want '$want_out'"
    else
        [ ! -e "$dir/toy" ] || bad="$bad; installed a toy"
    fi
    case "$err" in *"$want_err"*) ;; *) bad="$bad; stderr lacks '$want_err'" ;; esac
    if [ -n "$bad" ]; then
        echo "FAIL $name ($sh): $bad"
        printf '  %s\n' "$err"
        fails=$((fails + 1))
    else
        echo "ok   $name ($sh)"
    fi
}

shells=(sh)
command -v dash >/dev/null 2>&1 && shells+=(dash)
for sh in "${shells[@]}"; do
    check "latest, macOS" "$sh" Darwin arm64 0 "toy 0.2.0 aarch64-macos" ""
    check "latest, Linux arm64" "$sh" Linux aarch64 0 "toy 0.2.0 aarch64-linux" ""
    check "pinned, Linux x86_64" "$sh" Linux x86_64 0 "toy 0.1.0 x86_64-linux" "" v0.1.0
    check "pinned without v" "$sh" Linux x86_64 0 "toy 0.1.0 x86_64-linux" "" 0.1.0
    check "missing release" "$sh" Linux x86_64 1 "" "does release v9.9.9 exist" v9.9.9
    check "Intel macOS" "$sh" Darwin x86_64 1 "" "Intel macOS"
    check "Rosetta shell on Apple silicon" "$sh" Darwin x86_64/arm64 0 "toy 0.2.0 aarch64-macos" ""
    RELEASES="$work/none" check "latest, no release yet" "$sh" Linux x86_64 1 "" "no published release yet"
    check "unknown host" "$sh" FreeBSD amd64 1 "" "no toy release for FreeBSD amd64"
done

# A corrupted archive must not install.
printf 'x' >>"$work/releases/download/v0.1.0/toy-v0.1.0-x86_64-linux.tar.gz"
for sh in "${shells[@]}"; do
    check "bad checksum" "$sh" Linux x86_64 1 "" "checksum mismatch" v0.1.0
done

# An existing toy is replaced.
dir="$work/bin-replace"
mkdir -p "$dir"
echo old >"$dir/toy"
PATH="$(fake_uname Darwin arm64):$PATH" TOY_INSTALL_BASE_URL="file://$work/releases" TOY_INSTALL_DIR="$dir" sh "$script" >/dev/null
if [ "$("$dir/toy")" = "toy 0.2.0 aarch64-macos" ] && [ -z "$(find "$dir" -name '.toy.tmp*')" ]; then
    echo "ok   replaces an existing toy"
else
    echo "FAIL replaces an existing toy"
    fails=$((fails + 1))
fi

# A directory toy cannot write to fails before touching it.
dir="$work/readonly"
mkdir -p "$dir"
chmod 555 "$dir"
if PATH="$(fake_uname Linux x86_64):$PATH" TOY_INSTALL_BASE_URL="file://$work/releases" TOY_INSTALL_DIR="$dir" sh "$script" 2>"$work/err" >/dev/null; then
    echo "FAIL a read-only install dir: installed"
    fails=$((fails + 1))
elif grep -q "not writable" "$work/err" && [ -z "$(ls -A "$dir")" ]; then
    echo "ok   a read-only install dir fails"
else
    echo "FAIL a read-only install dir: $(cat "$work/err")"
    fails=$((fails + 1))
fi
chmod 755 "$dir"

[ "$fails" = 0 ] || { echo "$fails failed"; exit 1; }
