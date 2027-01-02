#!/bin/sh
# BOOTSTRAP / SEED-CURRENCY GATE — rebuild the native Medaka emitter from the
# checked-in gzipped IR seed (compiler/seed/emitter.ll.gz), with no `medaka run`.
#
# Two roles:
#   • `make bootstrap` (strict, default): release/CI gate that the committed seed is
#     CURRENT — gunzip(seed) builds seed_emitter, which re-emits the build-driver graph
#     to emitter2.ll; C3a asserts seed == emitter2 byte-for-byte (hard fail on drift).
#   • COLD-START build leg (SEED_TOLERANT=1, set by build_native_medaka.sh): a C3a
#     mismatch is only a WARNING — a lagging seed still builds a working emitter_v0
#     (clang'd from emitter2.ll = the CURRENT-source re-emission), which then compiles
#     current source.  The build never aborts on a slightly-old seed.
#
# Flow (mirrors test/selfcompile_fixpoint.sh MINUS the interpreted `$MAIN run` emit
# step — the seed REPLACES it):
#   1. gunzip(seed.gz) -> seed.ll ; clang(seed.ll)+runtime+libgc -> seed_emitter
#   2. seed_emitter <runtime> <core> <build-driver> <compiler> <stdlib> -> emitter2.ll
#      (the seed emitter re-emitting the build driver's own graph; trim trailing ()).
#   3. C3a check:  cmp -s seed.ll  emitter2.ll  (strict: fail; tolerant: warn).
#   4. clang(emitter2.ll) -> medaka_emitter   (the bootstrapped native emitter binary,
#      usable as MEDAKA_EMITTER for `medaka build`).
#
# OPT-IN like the other LLVM gates: skips cleanly (exit 2) when clang or libgc is
# absent.  Run on-demand / per-release, NOT per-PR.
#
# Usage:  sh test/bootstrap_from_seed.sh [out-path] [tolerant]
#         SEED_TOLERANT=1 sh test/bootstrap_from_seed.sh   (cold-start build leg)
#         BOOTSTRAP_ENTRY=<x>.mdk sh test/bootstrap_from_seed.sh <out-path>
#           The seed's emitter compiles that program, a file of compiler/, to out-path
#           in place of the build driver; it is no re-emission of the seed, so step 3
#           is not taken.
# Exit:   0 iff seed_emitter builds, (strict) emitter2 == seed, and medaka_emitter builds;
#         2 if clang/libgc absent (opt-in skip); 1 on any divergence or build failure.
#
# Artifacts (in repo root, for the MEDAKA_EMITTER build check):  ./medaka_emitter
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SEED_GZ="$ROOT/compiler/seed/emitter.ll.gz"
DRIVER="${BOOTSTRAP_ENTRY:-$ROOT/compiler/entries/llvm_emit_modules_main.mdk}"
RT="$ROOT/runtime/medaka_rt.c"
PROCESS_RT="$ROOT/runtime/medaka_process.c"
STDIO_RT="$ROOT/runtime/medaka_stdio.c"
RUNTIME="$ROOT/stdlib/runtime.mdk"
CORE="$ROOT/stdlib/core.mdk"
SELFHOST="$ROOT/compiler"
STDLIB="$ROOT/stdlib"
CC="${CC:-clang}"
STACK_SIZE="${STACK_SIZE:-0x20000000}"
OUT="${1:-$ROOT/medaka_emitter}"

# ── SEED POLICY (changed 2026-07-13): re-mint only when NECESSARY ─────────────
#
# There are TWO different properties here, and conflating them is what drove 41
# re-mints (86 MB — 40% of the whole repo's git history is dead seed blobs):
#
#   (a) the seed WORKS   — gunzip(seed) builds an emitter that can compile the
#                          CURRENT compiler source. This is genuinely REQUIRED.
#   (b) the seed IS CURRENT — its IR is byte-identical to what current source
#                          emits today (C3a). This is a DRIFT DETECTOR, not a
#                          requirement.
#
# You only ever NEED (a). Demanding (b) forces a re-mint on ANY emitter-graph
# change, which is why the seed was re-minted four times in two days.
#
# And (a) survives FAR longer than (b) — demonstrated on 2026-07-13: the seed was
# stale (C3a FAILING) and CI's cold bootstrap from it passed anyway, seven times
# over. A lagging seed still builds a working emitter_v0.
#
# So the DEFAULT is now TOLERANT: C3a drift is a WARNING; the hard failure is
# reserved for a seed that can no longer do its job. Byte-currency is checked
# EXPLICITLY at checkpoints (`make bootstrap`, or SEED_STRICT=1) and re-minted
# then — not reflexively on every emitter touch.
#
#   default / CI      -> tolerant: seed must WORK. Drift warns.
#   make bootstrap    -> strict:   seed must be byte-CURRENT. Use at checkpoints,
#   SEED_STRICT=1        release, or before cutting a seed re-mint.
#
# ⚠️ Do NOT "simplify" this back into one strict gate. The point is that a drift
# warning is INFORMATIVE and a build failure is ACTIONABLE, and they are not the
# same event.
SEED_TOLERANT="${SEED_TOLERANT:-1}"
[ "${SEED_STRICT:-0}" = "1" ] && SEED_TOLERANT=0
[ "${2:-}" = "tolerant" ] && SEED_TOLERANT=1
[ "${2:-}" = "strict" ] && SEED_TOLERANT=0

[ -f "$SEED_GZ" ] || { echo "missing seed: $SEED_GZ (mint with test/refresh_seed.sh)"; exit 1; }
command -v "$CC" >/dev/null 2>&1 || { echo "no C compiler ($CC) on PATH — skipping (opt-in)"; exit 2; }
command -v gunzip >/dev/null 2>&1 || { echo "gunzip not found (needed to expand the seed)"; exit 1; }

WORK="$(mktemp -d)"
SEED_CC=""
trap '[ -z "$SEED_CC" ] || kill "$SEED_CC" 2>/dev/null; rm -rf "$WORK"' EXIT

ABI_VERSION="$(awk '
  /^[[:space:]]*#[[:space:]]*define[[:space:]]+MDK_ABI_VERSION([[:space:]]|$)/ {
    count++
    if ($0 ~ /^#define MDK_ABI_VERSION [0-9]+$/) version = $3
    else invalid = 1
  }
  END { if (count == 1 && !invalid) print version }
' "$ROOT/runtime/medaka_abi.h")"
case "$ABI_VERSION" in ''|*[!0-9]*) echo "FAIL: invalid runtime ABI version"; exit 1 ;; esac
abi_matches() {
  if [ "$(head -n 1 "$1")" != "; mdk-abi-version $ABI_VERSION" ]; then
    echo "FAIL: $1 does not match runtime ABI $ABI_VERSION"
    return 1
  fi
}

# Expand the gzipped committed seed to plain LLVM IR for clang.
SEED="$WORK/seed.ll"
if ! gunzip -c "$SEED_GZ" > "$SEED" 2>"$WORK/gz.err"; then
  echo "FAIL (gunzip seed): $(cat "$WORK/gz.err")"; exit 1
fi
if ! abi_matches "$SEED"; then
  echo "  The seed is of the ABI version before. If this tree raises the version, run"
  echo "  sh test/refresh_seed.sh --raise-abi, which makes a seed of the new one."
  exit 1
fi

# The seed is compiled while libgc is found, which on a checkout without a built
# prefix means built: the compile needs no header of it, and the two are the
# longest steps ahead of the first emit (12 s and 10 s on a four-core CI runner).
SEED_OBJ="$WORK/seed.o"
"$CC" -c "$SEED" -o "$SEED_OBJ" 2>"$WORK/cc1.err" &
SEED_CC=$!

# GC_PREFIX, then the vendored libgc (runtime/bdwgc), then the installed one: the
# order of test/build_native_medaka.sh. The vendored prefix holds only libgc.a, so
# `-lgc` links the archive.
if [ -n "${GC_PREFIX:-}" ] && [ -f "$GC_PREFIX/include/gc.h" ]; then
  GC_CFLAGS="-I$GC_PREFIX/include"; GC_LIBS="-L$GC_PREFIX/lib -lgc"
elif GC_VENDORED="$(sh "$ROOT/runtime/bdwgc/build.sh")"; then
  GC_CFLAGS="-I$GC_VENDORED/include"; GC_LIBS="-L$GC_VENDORED/lib -lgc"
elif command -v pkg-config >/dev/null 2>&1 && pkg-config --exists bdw-gc 2>/dev/null; then
  GC_CFLAGS="$(pkg-config --cflags bdw-gc)"; GC_LIBS="$(pkg-config --libs bdw-gc)"
elif GC_PREFIX="$(brew --prefix bdw-gc 2>/dev/null)" && [ -n "$GC_PREFIX" ] && [ -f "$GC_PREFIX/include/gc.h" ]; then
  GC_CFLAGS="-I$GC_PREFIX/include"; GC_LIBS="-L$GC_PREFIX/lib -lgc"
elif printf '#include <gc.h>\nint main(void){return 0;}\n' | "$CC" -x c - -lgc -o /dev/null 2>/dev/null; then
  GC_CFLAGS=""; GC_LIBS="-lgc"
else
  echo "libgc (bdw-gc) not found — skipping (opt-in; install bdw-gc or set GC_PREFIX)"; exit 2
fi

trim_unit() {
  f="$1"
  if [ "$(tail -c 3 "$f" | od -An -tx1 | tr -d ' \n')" = "28290a" ]; then
    head -c $(( $(wc -c < "$f") - 3 )) "$f" > "$f.trim" && mv "$f.trim" "$f"
  fi
}

# ---- STEP 1: clang the SEED into a native emitter ---------------------------
SEED_EMITTER="$WORK/seed_emitter"
echo "step 1: clang(seed) -> seed_emitter (stack $STACK_SIZE) ..."
if ! wait "$SEED_CC"; then
  SEED_CC=""
  echo "FAIL (clang seed): $(cat "$WORK/cc1.err")"; exit 1
fi
SEED_CC=""
if ! "$CC" -pthread $GC_CFLAGS "$SEED_OBJ" "$RT" "$ROOT"/runtime/vm/*.c "$PROCESS_RT" "$STDIO_RT" $GC_LIBS -lm -o "$SEED_EMITTER" 2>"$WORK/cc1.err"; then
  echo "FAIL (clang seed): $(cat "$WORK/cc1.err")"; exit 1
fi

# ---- STEP 2: seed_emitter re-emits the build driver's graph from CURRENT srcs --
EMITTER2="$WORK/emitter2.ll"
echo "step 2: seed_emitter re-emitting the build driver's graph ..."
if ! "$SEED_EMITTER" "$RUNTIME" "$CORE" "$DRIVER" "$SELFHOST" "$STDLIB" > "$EMITTER2" 2>"$WORK/e2.err"; then
  echo "FAIL (seed_emitter crashed):"; cat "$WORK/e2.err"; exit 1
fi
trim_unit "$EMITTER2"
abi_matches "$EMITTER2" || exit 1

# ---- STEP 3: C3a — seed reproduces from current sources --------------------
if [ -n "${BOOTSTRAP_ENTRY:-}" ]; then
  :
elif cmp -s "$SEED" "$EMITTER2"; then
  echo "C3a PASS: seed == native re-emission from current sources, byte-for-byte"
else
  if [ "$SEED_TOLERANT" = "1" ]; then
    echo "C3a WARN: committed seed differs from native re-emission (lagging seed)."
    echo "  -> building from emitter2 anyway (tolerant cold-start); re-mint with: sh test/refresh_seed.sh"
  else
    echo "C3a FAIL: seed differs from native re-emission (stale seed or emitter changed)"
    echo "  -> refresh with: sh test/refresh_seed.sh"
    cmp "$SEED" "$EMITTER2" | head -3; diff "$SEED" "$EMITTER2" | head -20
    exit 1
  fi
fi

# ---- STEP 4: clang emitter2 -> the bootstrapped native emitter binary -------
# The default is -O2, for a caller that keeps and reuses this emitter.  A caller
# that runs it once and rebuilds it (the cold path of build_native_medaka.sh, CI's
# seed step) passes EMITTER_OPT=-O0: the -O2 compile costs more than the one emit
# it speeds up.  The IR an emitter prints does not depend on this level.
echo "step 4: clang(emitter2) -> $OUT ..."
if ! "$CC" -pthread "${EMITTER_OPT:--O2}" $GC_CFLAGS "$EMITTER2" "$RT" "$ROOT"/runtime/vm/*.c "$PROCESS_RT" "$STDIO_RT" $GC_LIBS -lm -o "$OUT" 2>"$WORK/cc2.err"; then
  echo "FAIL (clang medaka_emitter): $(cat "$WORK/cc2.err")"; exit 1
fi

echo
echo "BOOTSTRAP-FROM-SEED PASS: built $OUT from the gzipped seed."
