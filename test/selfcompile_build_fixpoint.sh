#!/bin/sh
# shell-because: trust-anchor — circular: checks the machinery a native gate would run inside
# SELF-COMPILE C3 for the BUILD DRIVER — verify the STRICT multi-module emit driver
# (compiler/entries/llvm_emit_modules_main.mdk, the one `medaka build` actually shells out to)
# fixpoints. This is the fixpoint check that gates a merge; the same check over the
# gap-tolerant bootstrap driver (test/selfcompile_fixpoint.sh) runs nightly.
#
# ── OCaml-FREE (REROOT-PLAN Phase 0, §2f) ──────────────────────────────────────
# Reference emission is bootstrapped from the COMMITTED gzipped seed
# (compiler/seed/emitter.ll.gz), not from `main.exe run` (no OCaml, no `dune`).
# The seed IS minted from THIS build driver's graph, so the seed converges on it
# in a single re-emit (empirically SEED_IR == REF, and REF == the OCaml
# interpreter's emission, byte-for-byte — 2026-06-12).  The three-stage chain below
# is identical to test/selfcompile_fixpoint.sh; see that file's SEMANTIC NOTE for
# why the seed-bootstrapped reference is not a weakening at fixpoint.
#
# Chain (DRIVER = llvm_emit_modules_main.mdk = D):
#   seed_emitter (clang of gz seed) --emit D--> SEED_IR ; clang -> emitA
#   emitA --emit D--> REF   (converged reference; == old OCaml INTERP.ll)
#   clang(REF) -> emitB ; IR1 = emitB --emit D-->   C3a: IR1 == REF
#   clang(IR1) -> emitC ; IR2 = emitC --emit D-->   C3b: IR1 == IR2 (fixpoint)
#
# If C3a or C3b FAIL for this driver, the seed cannot be minted from it — STOP.
#
# Usage:  sh test/selfcompile_build_fixpoint.sh
# Exit:   0 iff C3a AND C3b hold; 2 if seed/clang/libgc missing (opt-in); 1 on divergence.
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SEED_GZ="$ROOT/compiler/seed/emitter.ll.gz"
DRIVER="$ROOT/compiler/entries/llvm_emit_modules_main.mdk"
RT="$ROOT/runtime/medaka_rt.c"
RUNTIME="$ROOT/stdlib/runtime.mdk"
CORE="$ROOT/stdlib/core.mdk"
SELFHOST="$ROOT/compiler"
STDLIB="$ROOT/stdlib"
CC="${CC:-clang}"
STACK_SIZE="${STACK_SIZE:-0x20000000}"

[ -f "$SEED_GZ" ] || { echo "missing seed: $SEED_GZ (mint with test/refresh_seed.sh)"; exit 2; }
command -v "$CC" >/dev/null 2>&1 || { echo "no C compiler ($CC) on PATH — skipping"; exit 2; }
command -v gunzip >/dev/null 2>&1 || { echo "gunzip not found (needed to expand the seed)"; exit 2; }

if command -v pkg-config >/dev/null 2>&1 && pkg-config --exists bdw-gc 2>/dev/null; then
  GC_CFLAGS="$(pkg-config --cflags bdw-gc)"; GC_LIBS="$(pkg-config --libs bdw-gc)"
elif GC_PREFIX="$(brew --prefix bdw-gc 2>/dev/null)" && [ -n "$GC_PREFIX" ] && [ -f "$GC_PREFIX/include/gc.h" ]; then
  GC_CFLAGS="-I$GC_PREFIX/include"; GC_LIBS="-L$GC_PREFIX/lib -lgc"
elif printf '#include <gc.h>\nint main(void){return 0;}\n' | "$CC" -x c - -lgc -o /dev/null 2>/dev/null; then
  GC_CFLAGS=""; GC_LIBS="-lgc"
else
  echo "libgc (bdw-gc) not found — skipping (install bdw-gc, or set GC_PREFIX)"; exit 2
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

trim_unit() {
  f="$1"
  if [ "$(tail -c 3 "$f" | od -An -tx1 | tr -d ' \n')" = "28290a" ]; then
    head -c $(( $(wc -c < "$f") - 3 )) "$f" > "$f.trim" && mv "$f.trim" "$f"
  fi
}

# OrdMap delegates to generic map functions. Pin the String workers in the
# compiler closure so source-order budget competition cannot silently undo it.
assert_string_workers() {
  for target in 6d3664363137305f5f676574 6d3664363137305f5f686173; do
    if ! grep -Eq "^define .*@mdk.user.247370656369616c697a652431323a${target}31373a636f72653a3a4f72647c537472696e677c" "$1"; then
      echo "FAIL: compiler lost a String map.get/map.has dictionary worker"
      return 1
    fi
  done
}

emit() { "$1" "$RUNTIME" "$CORE" "$DRIVER" "$SELFHOST" "$STDLIB"; }
clang_ir() { "$CC" -pthread $GC_CFLAGS "$1" "$RT" $GC_LIBS -lm -o "$2" 2>"$WORK/$(basename "$2").cc.err"; }

# ── seed bootstrap (replaces the old `$MAIN run` interpreted emission) ──────────
# emitA is the seed's emission of D, compiled. The seed step of CI's build job
# builds that same emitter (test/bootstrap_from_seed.sh: clang(seed) -> emit D ->
# clang -O0) and shares it as the medaka-seed-emitter bundle; MEDAKA_SEED_BUNDLE names its
# directory. It is used as emitA only when it was built at this checkout's commit
# from this committed seed and its bytes are the ones it recorded. Emission does
# not depend on the opt level emitA was compiled at, so REF is the same bytes
# either way. With no bundle (unset, or no such directory: CI's download failed)
# emitA is built from the seed here; a bundle that is there and does not verify
# fails the gate, so a green run that was offered one has used it.
sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1"; else shasum -a 256 "$1"; fi | awk '{print $1}'
}
recorded_sha() { awk -v f="$2" '$2 == f || $2 == "*" f {print $1}' "$1"; }
bundle_emitter() {
  b="${MEDAKA_SEED_BUNDLE:-}"
  [ -n "$b" ] && [ -d "$b" ] || return 1
  [ -f "$b/medaka_emitter" ] && [ -f "$b/inputs.sha256" ] && [ -f "$b/revision" ] || { echo "seed bundle: $b is incomplete"; return 2; }
  head_rev="$(git -C "$ROOT" rev-parse HEAD 2>/dev/null)" || { echo "seed bundle: no git HEAD to match"; return 2; }
  [ "$(cat "$b/revision")" = "$head_rev" ] || { echo "seed bundle: built at $(cat "$b/revision"), this checkout is $head_rev"; return 2; }
  want_seed="$(recorded_sha "$b/inputs.sha256" compiler/seed/emitter.ll.gz)"
  [ -n "$want_seed" ] && [ "$want_seed" = "$(sha256_of "$SEED_GZ")" ] || { echo "seed bundle: built from a different seed"; return 2; }
  want_emitter="$(recorded_sha "$b/inputs.sha256" medaka_emitter)"
  [ -n "$want_emitter" ] && [ "$want_emitter" = "$(sha256_of "$b/medaka_emitter")" ] || { echo "seed bundle: the emitter is not the one recorded"; return 2; }
  cp "$b/medaka_emitter" "$EMITA" && chmod +x "$EMITA" || { echo "seed bundle: could not install the emitter"; return 2; }
}

EMITA="$WORK/emitA"
bundle_rc=0
bundle_emitter || bundle_rc=$?
if [ "$bundle_rc" = 2 ]; then
  echo "FAIL (seed bundle): MEDAKA_SEED_BUNDLE=$MEDAKA_SEED_BUNDLE is there but does not verify"; exit 1
elif [ "$bundle_rc" = 0 ]; then
  echo "step 0: emitA = CI's seed-bootstrapped emitter ($MEDAKA_SEED_BUNDLE, verified)"
else
  SEED="$WORK/seed.ll"
  echo "step 0: gunzip committed seed ..."
  if ! gunzip -c "$SEED_GZ" > "$SEED" 2>"$WORK/gz.err"; then
    echo "FAIL (gunzip seed): $(cat "$WORK/gz.err")"; exit 1
  fi
  SEED_EMITTER="$WORK/seed_emitter"
  echo "step 0: clang(seed) -> seed_emitter ..."
  if ! clang_ir "$SEED" "$SEED_EMITTER"; then
    echo "FAIL (clang seed): $(cat "$WORK/seed_emitter.cc.err")"; exit 1
  fi
  SEED_IR="$WORK/SEED_IR.ll"
  echo "step 0: seed_emitter -> build driver IR ..."
  if ! emit "$SEED_EMITTER" > "$SEED_IR" 2>"$WORK/seedir.err"; then
    echo "FAIL (seed_emitter emit):"; cat "$WORK/seedir.err"; exit 1
  fi
  trim_unit "$SEED_IR"
  echo "step 0: clang(SEED_IR) -> emitA ..."
  if ! clang_ir "$SEED_IR" "$EMITA"; then
    echo "FAIL (clang emitA): $(cat "$WORK/emitA.cc.err")"; exit 1
  fi
fi

# REF = the converged reference (replaces the old INTERP.ll C3a oracle).
REF="$WORK/REF.ll"
echo "step 1: emitA -> REF (converged seed-bootstrapped reference; replaces INTERP.ll) ..."
if ! emit "$EMITA" > "$REF" 2>"$WORK/ref.err"; then
  echo "FAIL (emitA emit):"; cat "$WORK/ref.err"; exit 1
fi
trim_unit "$REF"
assert_string_workers "$REF" || exit 1

EMITB="$WORK/emitB"; IR1="$WORK/IR1.ll"
echo "step 2: clang(REF) -> emitB ..."
if ! clang_ir "$REF" "$EMITB"; then
  echo "FAIL (clang emitB): $(cat "$WORK/emitB.cc.err")"; exit 1
fi
echo "step 2: IR1 — emitB re-emitting the build driver's graph ..."
if ! emit "$EMITB" > "$IR1" 2>"$WORK/ir1.err"; then
  echo "FAIL (native emitB crashed):"; cat "$WORK/ir1.err"; exit 1
fi
trim_unit "$IR1"

c3a=0
if cmp -s "$REF" "$IR1"; then c3a=1; echo "C3a PASS: IR1 == seed-bootstrapped reference, byte-for-byte"
else echo "C3a FAIL"; cmp "$REF" "$IR1" | head -3; diff "$REF" "$IR1" | head -20; fi

# C3b is implied when C3a holds: IR1 == REF byte-for-byte means emitC = clang(IR1) is
# built from the very bytes emitB = clang(REF) was, so IR2 would be emitB's output
# again.  When C3a fails, IR1 is a new program and step 3 is the only fixpoint evidence.
c3b=0
if [ "$c3a" -eq 1 ]; then
  c3b=1
  echo "C3b PASS (implied by C3a: emitC would be clang of the bytes emitB was, so IR2 == IR1) — FIXPOINT"
else
  EMITC="$WORK/emitC"
  echo "step 3: clang IR1 -> emitC ..."
  if ! clang_ir "$IR1" "$EMITC"; then
    echo "FAIL (clang emitC): $(cat "$WORK/emitC.cc.err")"; exit 1
  fi
  IR2="$WORK/IR2.ll"
  echo "step 3: IR2 — emitC re-emitting ..."
  if ! emit "$EMITC" > "$IR2" 2>"$WORK/ir2.err"; then
    echo "FAIL (emitC crashed):"; cat "$WORK/ir2.err"; exit 1
  fi
  trim_unit "$IR2"

  if cmp -s "$IR1" "$IR2"; then c3b=1; echo "C3b PASS: IR1 == IR2 — FIXPOINT"
  else echo "C3b FAIL"; cmp "$IR1" "$IR2" | head -3; diff "$IR1" "$IR2" | head -20; fi
fi

echo
printf 'BUILD-DRIVER C3a (IR1==seed-ref): %s   C3b (IR1==IR2): %s\n' \
  "$([ "$c3a" -eq 1 ] && echo YES || echo NO)" \
  "$([ "$c3b" -eq 1 ] && echo YES || echo NO)"
[ "$c3a" -eq 1 ] && [ "$c3b" -eq 1 ]
