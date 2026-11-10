#!/bin/sh
# shell-because: instrumentation — sets a runtime env knob (MDK_GC_STRESS) on compiled programs and must run against an alternate runtime tree (MEDAKA_ROOT) to prove it can go red; a native test cannot select a runtime arm
# Forced-collection gate for runtime/medaka_rt.c's allocator.
#
# MDK_GC_STRESS=N makes every Nth out-of-line allocator trip run a full collection
# first (see mdk_gc_stress_tick), so a runtime that frees a live cell, or hands out
# one cell twice, shows up as a changed program output instead of a once-a-month
# flake. Each row builds a native program that an existing gate already pins, runs
# it under the knob, and compares stdout with that gate's own golden byte for byte.
#
# Corpus (golden owner in brackets):
#   test/stack_fixtures      deep cons/ADT/dispatch chains, heavy NORMAL-kind churn
#                            [<name>.eval.golden], N=200 (N=1 runs for minutes there)
#   test/llvm_fixtures_typed strings, floats, closures, dictionaries, records;
#                            string cells take the pointer-free path
#                            [<name>.eval.golden], N=1
#   test/gc_stress_fixtures  word_counts: 20k live strings in a String-keyed map; no
#                            existing golden-bearing fixture holds enough live
#                            pointer-free cells to expose a head-only free list
#                            [word_counts.golden, recomputed outside Medaka], N=20
#   test/gc_stress_fixtures  pap_heap: 20k partial applications held only in a list
#                            while the collector runs; each PAP cell is the sole
#                            holder of its closure, so a heap-stored interior pointer
#                            in a PAP is freed once interior pointers are off
#                            [pap_heap.golden, computed by hand], N=20
#   test/process_runtime_fixtures/submission_typed.mdk
#                            launches a process through the submission worker, the
#                            second GC_pthread_create thread kind; the worker itself
#                            calls no allocator, so this row covers that thread's
#                            existence and stack, not allocation
#                            [expected line pinned in test/process_runtime_test.mdk], N=1
#
# Every row runs twice: as built, and with GC_ALL_INTERIOR_POINTERS=1 in the
# environment (the F1 pass). That variable re-enables interior pointers inside
# GC_INIT; the runtime must then keep its inline allocator off, or libgc stops
# tracing each cell's last word and live data is freed.
#
# Seeded mutants (scripts/perf_alloc/arms.py) that this gate must show RED:
# mut_ptrfree_roots_unpushed (pointer-free free lists without the push-other-roots
# callback), mut_ptrfree_head_only (history: head-only list on the pre-#5060
# runtime) and mut_interior_pap.
#
# Overrides: MEDAKA_BIN (compiler, default ./medaka), MEDAKA_ROOT (runtime tree the
# compiler builds against: the seeded-mutant check in scripts/perf_alloc points it
# at an unsound arm and expects this gate to go RED).
set -u

ROOT="$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)"
MEDAKA="${MEDAKA_BIN:-$ROOT/medaka}"
WORK="${TMPDIR:-/tmp}/medaka-gc-stress-$$"
trap 'rm -rf "$WORK"' EXIT HUP INT TERM
mkdir -p "$WORK"

[ -x "$MEDAKA" ] || {
  echo "SKIP: $MEDAKA not built — run: make medaka"
  exit 2
}

# A foreign runtime tree is a symlink farm whose source fingerprint cannot match.
if [ -z "${MEDAKA_ROOT:-}" ]; then MEDAKA_STRICT=1; export MEDAKA_STRICT; fi

run_t() { perl -e 'alarm shift; exec @ARGV or die qq(exec: $!)' "$@"; }

fail=0
checked=0

# row <name> <source> <golden file | inline:TEXT> <N>
row() {
  name="$1"; src="$2"; golden="$3"; n="$4"
  checked=$((checked + 1))
  run_t 120 "$MEDAKA" build "$src" -o "$WORK/$name" >"$WORK/$name.build" 2>&1
  rc=$?
  if [ "$rc" -ne 0 ]; then
    fail=$((fail + 1)); echo "FAIL $name: build rc=$rc: $(tail -1 "$WORK/$name.build")"; return
  fi
  case "$golden" in
    inline:*) printf '%s\n' "${golden#inline:}" >"$WORK/$name.want" ;;
    *) cp "$golden" "$WORK/$name.want" ;;
  esac
  MDK_GC_STRESS="$n" run_t 120 "$WORK/$name" >"$WORK/$name.out" 2>"$WORK/$name.err"
  rc=$?
  if [ "$rc" -ne 0 ]; then
    fail=$((fail + 1)); echo "FAIL $name: exit $rc under MDK_GC_STRESS=$n: $(tail -1 "$WORK/$name.err")"; return
  fi
  if cmp -s "$WORK/$name.out" "$WORK/$name.want"; then
    echo "ok   $name (MDK_GC_STRESS=$n)"
  else
    fail=$((fail + 1)); echo "FAIL $name: stdout differs from golden under MDK_GC_STRESS=$n"
    diff "$WORK/$name.want" "$WORK/$name.out" | head -6
  fi
  # With the inline allocator off every allocation is a counted trip, so the same
  # cadence would collect hundreds of times more often; 250x keeps the pass fast.
  n1=$((n * 250))
  GC_ALL_INTERIOR_POINTERS=1 MDK_GC_STRESS="$n1" run_t 120 "$WORK/$name" >"$WORK/$name.out1" 2>"$WORK/$name.err1"
  rc=$?
  if [ "$rc" -ne 0 ]; then
    fail=$((fail + 1)); echo "FAIL $name: exit $rc under GC_ALL_INTERIOR_POINTERS=1 (MDK_GC_STRESS=$n1): $(tail -1 "$WORK/$name.err1")"; return
  fi
  if cmp -s "$WORK/$name.out1" "$WORK/$name.want"; then
    echo "ok   $name (GC_ALL_INTERIOR_POINTERS=1)"
  else
    fail=$((fail + 1)); echo "FAIL $name: stdout differs from golden under GC_ALL_INTERIOR_POINTERS=1"
    diff "$WORK/$name.want" "$WORK/$name.out1" | head -6
  fi
}

SF="$ROOT/test/stack_fixtures"
for f in chain_deep_adt dispatch_group_deep guard_arm_trmc mixed_ctor_deep mymap_deep_multi node_deep_multifield upto_deep_single; do
  row "$f" "$SF/$f.mdk" "$SF/$f.eval.golden" 200
done

TF="$ROOT/test/llvm_fixtures_typed"
for f in str_concat str_int str_slice str_lit num_float_to_string float_typelost_hof closure_ret_float tuple_float_arith record_update_shared_field impl_andthen_list; do
  row "$f" "$TF/$f.mdk" "$TF/$f.eval.golden" 1
done

BF="$ROOT/test/bench_fixtures"
row strbuild "$BF/strbuild.mdk" "inline:20000" 50
row bintrees "$BF/bintrees.mdk" "inline:13107000" 200

row word_counts "$ROOT/test/gc_stress_fixtures/word_counts.mdk" "$ROOT/test/gc_stress_fixtures/word_counts.golden" 20

row pap_heap "$ROOT/test/gc_stress_fixtures/pap_heap.mdk" "$ROOT/test/gc_stress_fixtures/pap_heap.golden" 20

row submission_typed "$ROOT/test/process_runtime_fixtures/submission_typed.mdk" "inline:submitted native passed" 1

echo "$checked rows, $fail failing"
[ "$fail" -eq 0 ]
