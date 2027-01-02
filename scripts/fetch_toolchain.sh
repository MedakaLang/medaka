#!/bin/sh
# scripts/fetch_toolchain.sh -- the clang and lld a Linux release package carries.
#
# usage: sh scripts/fetch_toolchain.sh DIR
#
# Downloads LLVM's own release archive for this machine's architecture, checks it
# against the SHA-256 recorded here, and writes to DIR, which must not exist yet:
#   bin/clang, bin/ld.lld         the programs a native build runs
#   lib/clang/<major>/include     clang's own headers
#   lib/*.so.*                    the shared libraries those programs need beyond
#                                 glibc and libgcc, copied from the system this runs on
#   LICENSE.TXT                   LLVM's licence
#
# Run it on Ubuntu 22.04, where LLVM builds the archive: an older system's libstdc++ is too
# old for its programs, and a newer one's raises the glibc a package needs. The script fails
# when anything it copied needs a glibc newer than GLIBC_MAX, the oldest a release supports.
# The version is the one CI compiles with (.github/actions/setup-medaka); change them together.
# MEDAKA_LLVM_ARCHIVE names an archive already downloaded, checked the same way.
set -eu

VERSION=21.1.8
MAJOR=21
GLIBC_MAX=2.34

say() { printf 'fetch_toolchain: %s\n' "$*" >&2; }
die() { say "$*"; exit 1; }

[ $# -eq 1 ] || die "usage: sh scripts/fetch_toolchain.sh DIR"
OUT="$1"
[ ! -e "$OUT" ] || die "$OUT exists already"
[ "$(uname -s)" = Linux ] || die "only a Linux package carries a toolchain"

case "$(uname -m)" in
  x86_64) NAME="LLVM-$VERSION-Linux-X64"
    SHA256=b3b7f2801d15d50736acea3c73982994d025b01c2f035b91ae3b49d1b575732b ;;
  aarch64|arm64) NAME="LLVM-$VERSION-Linux-ARM64"
    SHA256=65ce0b329514e5643407db2d02a5bd34bf33d159055dafa82825c8385bd01993 ;;
  *) die "no LLVM archive is recorded for $(uname -m)" ;;
esac

PARENT="$(dirname -- "$OUT")"
mkdir -p -- "$PARENT"
WORK="$(mktemp -d "$PARENT/.toolchain.XXXXXX")"
trap 'rm -rf -- "$WORK"' EXIT

ARCHIVE="${MEDAKA_LLVM_ARCHIVE:-}"
if [ -z "$ARCHIVE" ]; then
  ARCHIVE="$WORK/llvm.tar.xz"
  say "downloading $NAME.tar.xz (about 1.9 GB)"
  curl -fsSL --retry 3 -o "$ARCHIVE" \
    "https://github.com/llvm/llvm-project/releases/download/llvmorg-$VERSION/$NAME.tar.xz"
fi
[ "$(sha256sum "$ARCHIVE" | cut -d' ' -f1)" = "$SHA256" ] || die "$NAME.tar.xz does not have the recorded sha256"

say "unpacking clang and lld"
mkdir "$WORK/llvm" "$WORK/out" "$WORK/out/bin" "$WORK/out/lib" "$WORK/out/lib/clang"
xz -dc -T0 "$ARCHIVE" | tar -C "$WORK/llvm" --strip-components=1 -xf - \
  "$NAME/bin/clang-$MAJOR" "$NAME/bin/lld" "$NAME/lib/clang/$MAJOR/include"

cp "$WORK/llvm/bin/clang-$MAJOR" "$WORK/out/bin/clang"
cp "$WORK/llvm/bin/lld" "$WORK/out/bin/ld.lld"
strip "$WORK/out/bin/clang" "$WORK/out/bin/ld.lld"
mkdir "$WORK/out/lib/clang/$MAJOR"
cp -R "$WORK/llvm/lib/clang/$MAJOR/include" "$WORK/out/lib/clang/$MAJOR/include"

# The programs look for libraries in ../lib first ($ORIGIN). glibc's own are left out, since a
# program must use the ones of the system it runs on, and so is libgcc_s, which comes with the
# gcc package a native build needs anyway.
ldd "$WORK/out/bin/clang" "$WORK/out/bin/ld.lld" | grep 'not found' >&2 && die "a library LLVM needs is not installed here"
ldd "$WORK/out/bin/clang" "$WORK/out/bin/ld.lld" | sed -n 's/.*=> \(\/[^ ]*\) .*/\1/p' | sort -u |
  while read -r lib; do
    case "$(basename -- "$lib")" in
      libgcc_s.so.*|libc.so.*|libm.so.*|libpthread.so.*|libdl.so.*|librt.so.*|ld-linux*) ;;
      *) cp -L -- "$lib" "$WORK/out/lib/" ;;
    esac
  done
# A program's search path is not used for what its libraries need in turn, so each library
# gets one of its own.
patchelf --set-rpath '$ORIGIN' "$WORK"/out/lib/*.so.*

curl -fsSL --retry 3 -o "$WORK/out/LICENSE.TXT" \
  "https://raw.githubusercontent.com/llvm/llvm-project/llvmorg-$VERSION/LICENSE.TXT"
for f in "$WORK"/out/bin/* "$WORK"/out/lib/*.so.*; do
  need="$(objdump -T "$f" | grep -oE 'GLIBC_[0-9.]+' | sed 's/GLIBC_//' | sort -Vu | tail -1)"
  [ "$(printf '%s\n' "$need" "$GLIBC_MAX" | sort -V | tail -1)" = "$GLIBC_MAX" ] ||
    die "$(basename -- "$f") needs glibc $need; a release supports $GLIBC_MAX"
done

"$WORK/out/bin/clang" --version >&2
"$WORK/out/bin/ld.lld" --version >&2
mv -- "$WORK/out" "$OUT"
say "wrote $OUT"
