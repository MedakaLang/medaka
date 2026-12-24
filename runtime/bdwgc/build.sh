#!/bin/sh
# Build the vendored Boehm GC and print its install prefix on stdout.
#
# usage: sh runtime/bdwgc/build.sh
#
# The prefix is runtime/bdwgc/prefix: include/ and lib/libgc.a, a static archive
# built with position-independent code. Callers link it the way they link an
# installed libgc (GC_PREFIX layout). A build whose inputs match the stamp in the
# prefix is reused; otherwise the prefix is rebuilt from the release tarball, the
# patches beside this script (applied in the order PATCHES lists them) and the C
# compiler in $CC (default `cc`).
#
# Built prefixes are shared between checkouts through a cache directory,
# $MEDAKA_LIBGC_CACHE_DIR (default $MEDAKA_SCRATCH/medaka-libgc-cache, with
# MEDAKA_SCRATCH defaulting to /var/tmp/medaka-scratch). Set it empty to disable
# the cache. Progress goes to stderr; stdout carries only the prefix. Exits
# nonzero, printing nothing on stdout, when the build fails.
set -eu

HERE="$(CDPATH= cd -- "$(dirname "$0")" && pwd)"
VERSION=8.2.8
TARBALL="$HERE/gc-$VERSION.tar.gz"
TARBALL_SHA256=7649020621cb26325e1fb5c8742590d92fb48ce5c259b502faf7d9fb5dabb160
PATCHES="skip-empty-block-lists.patch collection-headroom.patch reuse-busy-empty-blocks.patch initial-mark-stack.patch many-under-manual-vdb.patch"
PREFIX="$HERE/prefix"
CC="${CC:-cc}"
export CC

say() { printf 'bdwgc: %s\n' "$*" >&2; }
die() { say "$*"; exit 1; }

sha256() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | cut -d' ' -f1
  else
    shasum -a 256 "$1" | cut -d' ' -f1
  fi
}

cpus() {
  getconf _NPROCESSORS_ONLN 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 2
}

command -v "$CC" >/dev/null 2>&1 || die "C compiler '$CC' not found"
[ -f "$TARBALL" ] || die "missing $TARBALL"
[ "$(sha256 "$TARBALL")" = "$TARBALL_SHA256" ] || die "$TARBALL does not have the recorded sha256"

# Everything the archive depends on: the sources, this script (it holds the
# configure flags), the compiler and the platform.
KEY="$( {
  echo "$TARBALL_SHA256"
  for p in $PATCHES; do sha256 "$HERE/$p"; done
  sha256 "$HERE/build.sh"
  command -v "$CC"
  "$CC" --version 2>&1 | head -1
  uname -sm
} | cksum | cut -d' ' -f1)"
KEY="$VERSION-$KEY"

if [ -f "$PREFIX/lib/libgc.a" ] && [ -f "$PREFIX/include/gc.h" ] \
   && [ "$(cat "$PREFIX/.medaka-libgc-key" 2>/dev/null)" = "$KEY" ]; then
  printf '%s\n' "$PREFIX"
  exit 0
fi

# Replace the prefix with a complete tree: move a fresh copy in under a
# temporary name, then rename, so a reader never sees half a prefix.
install_prefix() {
  src="$1"
  staged="$HERE/.prefix.$$"
  rm -rf "$staged"
  cp -R "$src" "$staged"
  rm -rf "$PREFIX"
  mv "$staged" "$PREFIX"
}

CACHE_DIR="${MEDAKA_LIBGC_CACHE_DIR-${MEDAKA_SCRATCH:-/var/tmp/medaka-scratch}/medaka-libgc-cache}"
if [ -n "$CACHE_DIR" ] && [ -f "$CACHE_DIR/$KEY/lib/libgc.a" ] \
   && [ "$(cat "$CACHE_DIR/$KEY/.medaka-libgc-key" 2>/dev/null)" = "$KEY" ]; then
  install_prefix "$CACHE_DIR/$KEY"
  say "reused $KEY from $CACHE_DIR"
  printf '%s\n' "$PREFIX"
  exit 0
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/medaka-bdwgc.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT HUP INT TERM
say "building libgc $VERSION with $CC"
tar xzf "$TARBALL" -C "$WORK"
SRC="$WORK/gc-$VERSION"
command -v patch >/dev/null 2>&1 || die "'patch' not found; install it to build the vendored libgc"
for p in $PATCHES; do
  (cd "$SRC" && patch -s -p1 < "$HERE/$p") || die "$p does not apply"
done
mkdir "$WORK/build"
# CFLAGS without -g: debug info would record this run's temporary directory, and
# the archive's bytes should depend only on the key's inputs.
# LOG_PHT_ENTRIES=21: libgc's page tables (the dirty pages of generational mode,
# the black lists) tell apart the pages of 8 GiB of heap. Its default of 18
# covers 1 GiB, and `check` of the compiler passes that: two pages a multiple
# of 1 GiB apart would share a dirty bit and a black-list bit. Each table is
# 256 KiB, and a collection clears two black-list tables.
if ! (cd "$WORK/build" && CFLAGS="-O2 -DLOG_PHT_ENTRIES=21" "$SRC/configure" --prefix="$WORK/inst" --libdir="$WORK/inst/lib" \
        --enable-static --disable-shared --with-pic --with-libatomic-ops=none \
        --disable-docs --disable-dependency-tracking > "$WORK/configure.log" 2>&1); then
  tail -20 "$WORK/configure.log" >&2
  die "configure failed"
fi
if ! (cd "$WORK/build" && make -j"$(cpus)" > "$WORK/make.log" 2>&1 && make install > "$WORK/install.log" 2>&1); then
  tail -20 "$WORK/make.log" >&2
  die "make failed"
fi
[ -f "$WORK/inst/lib/libgc.a" ] || die "make install produced no lib/libgc.a"
# Keep what a link needs: the headers and the archive. The libtool and pkg-config
# files name the temporary install directory, and cord is not used.
mkdir "$WORK/out" "$WORK/out/lib"
cp -R "$WORK/inst/include" "$WORK/out/include"
cp "$WORK/inst/lib/libgc.a" "$WORK/out/lib/libgc.a"
printf '%s\n' "$KEY" > "$WORK/out/.medaka-libgc-key"

if [ -n "$CACHE_DIR" ] && mkdir -p "$CACHE_DIR" 2>/dev/null; then
  staged="$CACHE_DIR/.$KEY.$$"
  if cp -R "$WORK/out" "$staged" 2>/dev/null; then
    # A concurrent build may have published the same key first; keep theirs
    # (`mv` onto an existing directory would nest ours inside it).
    [ -e "$CACHE_DIR/$KEY" ] || mv "$staged" "$CACHE_DIR/$KEY" 2>/dev/null || true
  fi
  rm -rf "$staged"
fi
install_prefix "$WORK/out"
say "built $KEY"
printf '%s\n' "$PREFIX"
