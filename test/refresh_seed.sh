# RE-MINT the checked-in IR seed (compiler/seed/emitter.ll.gz).
#
# The seed is the textual LLVM IR of the BUILD driver
# (compiler/entries/llvm_emit_modules_main.mdk) emitting its OWN module graph.  It is the
# COLD-START bootstrap entry point: test/bootstrap_from_seed.sh rebuilds a native
# emitter from it.  Because the native emitter reproduces this IR
# byte-for-byte (the C3b fixpoint property), the seed can be minted by the NATIVE
# emitter, with no `medaka run` needed.
#
# Flow:
#   1. Ensure ./medaka_emitter is CURRENT: warm-rebuild it from source via
#      build_native_medaka.sh (cold-bootstraps from the existing seed if
#      there is no emitter yet).  This is what makes the mint reflect current source.
#   2. ./medaka_emitter <runtime> <core> <build-driver> <compiler> <stdlib>  ->  IR
#      (the native emitter emitting the build driver's own graph; trim trailing ()).
#   3. gzip -> compiler/seed/emitter.ll.gz   (committed; ~4.5 MB gz vs ~44.5 MB raw, measured 4554167 / 44542257 bytes).
#
# Run on-demand (per-release / deliberate refresh), NOT per-PR.
#
# RAISING THE RUNTIME ABI VERSION (--raise-abi).  Neither the kept emitter nor the
# seed can start that build: both print IR of the version before, which does not link
# with the new runtime.  So the seed's emitter is linked with the last runtime/ of its
# own version, from git, and compiles this tree's compiler against it; the emitter that
# gives prints IR of the new version, which is the new seed.  The C header is printed
# from runtime_layout.mdk on the way, and an ordinary refresh then has to give the
# same seed.
# Raise `abiVersion` in compiler/backend/runtime_layout.mdk first, with the C that
# needs it (compiler/RUNTIME-DESIGN.md section 8.5 says when).
#
# Usage:  sh test/refresh_seed.sh [--raise-abi]
set -eu
RAISE_ABI=0
case "${1:-}" in
  '') ;;
  --raise-abi) RAISE_ABI=1 ;;
  *) echo "usage: sh test/refresh_seed.sh [--raise-abi]" >&2; exit 2 ;;
esac
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
EMITTER="$ROOT/medaka_emitter"
DRIVER="$ROOT/compiler/entries/llvm_emit_modules_main.mdk"
RUNTIME="$ROOT/stdlib/runtime.mdk"
CORE="$ROOT/stdlib/core.mdk"
SELFHOST="$ROOT/compiler"
STDLIB="$ROOT/stdlib"
SEED_GZ="$ROOT/compiler/seed/emitter.ll.gz"

trim_unit() {
  f="$1"
  if [ "$(tail -c 3 "$f" | od -An -tx1 | tr -d ' \n')" = "28290a" ]; then
    head -c $(( $(wc -c < "$f") - 3 )) "$f" > "$f.trim" && mv "$f.trim" "$f"
  fi
}

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# mint EMITTER_BINARY: that emitter emits the build driver's own graph, which is the
# seed's IR, and the gzip of it is the committed seed.
mint() {
  TMP="$WORK/seed.ll"
  echo "minting seed: NATIVE emission of the build driver's own graph ..."
  "$1" "$RUNTIME" "$CORE" "$DRIVER" "$SELFHOST" "$STDLIB" > "$TMP"
  trim_unit "$TMP"
  [ -s "$TMP" ] || { echo "FAIL: empty seed IR"; exit 1; }
  # `-n` leaves the scratch file's name and mtime out of the header, so the
  # committed bytes are a function of the IR alone, the same from every checkout.
  mkdir -p "$(dirname "$SEED_GZ")"
  gzip -9 -n -c "$TMP" > "$SEED_GZ"
  echo "seed refreshed: $SEED_GZ ($(wc -c < "$SEED_GZ") bytes gz, $(wc -c < "$TMP") bytes raw)"
}

# 1. Make the native emitter current from CURRENT source (cold-bootstraps
#    from the existing seed if no emitter binary exists yet).  Build to a scratch
#    `medaka` we discard — we only need the up-to-date $EMITTER side effect.
# 2, 3. Mint with it.
refresh() {
  echo "ensuring native emitter is current from source ..."
  FORCE_EMITTER_REBUILD=1 sh "$ROOT/test/build_native_medaka.sh" "$WORK/medaka" > "$WORK/build.log" 2>&1 \
    || { cat "$WORK/build.log"; exit 1; }
  [ -x "$EMITTER" ] || { echo "FAIL: no $EMITTER after warm rebuild"; exit 1; }
  mint "$EMITTER"
}

# The version the C header on stdin defines.
header_version() { sed -n 's/^#define MDK_ABI_VERSION \([0-9][0-9]*\)$/\1/p'; }

# The newest commit whose runtime/ is of ABI version $1: HEAD, or the parent of a
# commit that changed the header.
commit_of_abi() {
  for _c in HEAD $(git -C "$ROOT" log --format='%H^' -- runtime/medaka_abi.h); do
    if [ "$(git -C "$ROOT" show "$_c:runtime/medaka_abi.h" 2>/dev/null | header_version)" = "$1" ]; then
      git -C "$ROOT" rev-parse "$_c"
      return 0
    fi
  done
  return 1
}

raise_abi() {
  NEW="$(sed -n 's/^abiVersion = \([0-9][0-9]*\)$/\1/p' "$ROOT/compiler/backend/runtime_layout.mdk")"
  OLD="$(gunzip -c "$SEED_GZ" 2>/dev/null | sed -n '1s/^; mdk-abi-version \([0-9][0-9]*\)$/\1/p')"
  [ -n "$NEW" ] && [ -n "$OLD" ] || { echo "FAIL: cannot read the ABI version of the source ('$NEW') or of the seed ('$OLD')"; exit 1; }
  if [ "$NEW" -le "$OLD" ]; then
    echo "FAIL: abiVersion is $NEW and the seed is of version $OLD, so there is nothing to raise."
    echo "  Raise abiVersion in compiler/backend/runtime_layout.mdk first, or refresh the seed without --raise-abi."
    exit 1
  fi
  FROM="$(commit_of_abi "$OLD")" || { echo "FAIL: no commit in this history has a runtime/ of ABI version $OLD"; exit 1; }
  echo "raising the runtime ABI version from $OLD to $NEW (the runtime of $OLD is $FROM's)"

  # This tree's compiler and stdlib beside the runtime the seed links with.
  PREV="$WORK/previous"
  mkdir -p "$PREV/test"
  git -C "$ROOT" archive "$FROM" runtime > "$WORK/runtime.tar"
  tar -xf "$WORK/runtime.tar" -C "$PREV"
  ln -s "$SELFHOST" "$PREV/compiler"
  ln -s "$STDLIB" "$PREV/stdlib"
  cp "$ROOT/test/bootstrap_from_seed.sh" "$PREV/test/"

  by_the_seed() {
    echo "compiling $1 with the seed's emitter and the runtime of ABI $OLD ..."
    BOOTSTRAP_ENTRY="$PREV/compiler/entries/$1" EMITTER_OPT=-O0 \
      sh "$PREV/test/bootstrap_from_seed.sh" "$2" > "$WORK/bootstrap.log" 2>&1 \
      || { cat "$WORK/bootstrap.log"; exit 1; }
  }
  by_the_seed runtime_layout_gen_main.mdk "$WORK/header"
  by_the_seed llvm_emit_modules_main.mdk "$WORK/emitter"
  "$WORK/header" > "$WORK/medaka_abi.h"
  [ "$(header_version < "$WORK/medaka_abi.h")" = "$NEW" ] \
    || { echo "FAIL: the header printed from runtime_layout.mdk is not of ABI version $NEW"; exit 1; }
  mint "$WORK/emitter"
  cp "$WORK/medaka_abi.h" "$ROOT/runtime/medaka_abi.h"

  # The seed has to be what an emitter built from it prints.
  cp "$SEED_GZ" "$WORK/before.gz"
  refresh
  if ! cmp -s "$WORK/before.gz" "$SEED_GZ"; then
    cp "$SEED_GZ" "$WORK/before.gz"
    refresh
    cmp "$WORK/before.gz" "$SEED_GZ" || { echo "FAIL: two refreshes gave two seeds"; exit 1; }
  fi
  echo "raised: runtime/medaka_abi.h and compiler/seed/emitter.ll.gz are of ABI version $NEW. Commit both."
  echo "Check with: sh test/bootstrap_from_seed.sh <out-path> strict"
}

if [ "$RAISE_ABI" = 1 ]; then raise_abi; else refresh; fi
