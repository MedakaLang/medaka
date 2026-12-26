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
# The knob collects only just before a refill, and a refill is the only place libgc
# lazily sweeps a size class into a new list. At N=1 every sweep therefore follows a
# fresh mark, so an N=1 row cannot see a cell that was freed while it sat on a free
# list; only rows with N > 1 exercise free-list retention. The N=1 rows cover what N=1
# can: reuse of freed cells, zeroing, and the allocator's other paths.
#
# Corpus (golden owner in brackets):
#   test/stack_fixtures      deep cons/ADT/dispatch chains, heavy NORMAL-kind churn
#                            [<name>.eval.golden], N=200 (N=1 runs for minutes there)
#   test/llvm_fixtures_typed strings, floats, closures, dictionaries, records
#                            [<name>.eval.golden], N=1; no retention coverage (above)
#   test/gc_stress_fixtures  word_counts: 20k live strings in a String-keyed map; the
#                            pointer-free retention row at N=20
#                            [word_counts.golden, recomputed outside Medaka]
#   test/gc_stress_fixtures  string_sizes: live strings of every length 0..420, so
#                            pointer-free cells in every size class up to 384 bytes,
#                            at N=4, 5 and 6; red if any one class's list is not pushed
#                            [string_sizes.golden, derived in the fixture's header]
#   test/gc_stress_fixtures  pap_heap: 20k partial applications held only in a list
#                            while the collector runs; each PAP cell is the sole
#                            holder of its closure, so a heap-stored interior pointer
#                            in a PAP is freed once interior pointers are off
#                            [pap_heap.golden, computed by hand], N=20
#   test/gc_stress_fixtures  stale_words: expression trees built, differentiated,
#                            simplified and dropped; run once, not under the knob,
#                            with a bound on the heap, red if mdk_alloc_fields leaves
#                            a cell's unowned last word unwritten
#                            [stale_words.golden, recomputed outside Medaka]
#   test/process_runtime_fixtures/submission_typed.mdk
#                            launches a process through the submission worker, the
#                            second GC_pthread_create thread kind; the worker itself
#                            calls no allocator, so this row covers that thread's
#                            existence and stack, not allocation
#                            [expected line pinned in test/process_runtime_test.mdk], N=1
#
# Every row runs twice: as built, and with GC_ALL_INTERIOR_POINTERS=1 in the
# environment. That variable re-enables interior pointers inside GC_INIT; the runtime
# must then keep its inline allocators off, or libgc traces each cell's last word
# wrongly and live data is freed.
#
# Seeded mutants (scripts/perf_alloc/arms.py) that this gate must show RED:
# mut_ptrfree_roots_unpushed (pointer-free free lists without the push-other-roots
# callback), mut_ptrfree_skip_top (the callback never pushes the 369..384 byte class),
# mut_interior_pap, mut_fields_lists_kept (mdk_alloc_fields's lists survive a
# collection whose sweep frees their cells) and mut_fields_padding_kept (the
# stale_words heap bound).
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

# run_cmp <name> <label> <stress> [VAR=value ...]: run the built program under
# MDK_GC_STRESS=<stress> and the extra variables; count a failure on a non-zero exit
# or stdout that differs from the row's golden.
run_cmp() {
  name="$1"; label="$2"; stress="$3"; shift 3
  run_t 120 env "$@" MDK_GC_STRESS="$stress" "$WORK/$name" >"$WORK/$name.out" 2>"$WORK/$name.err"
  rc=$?
  if [ "$rc" -ne 0 ]; then
    fail=$((fail + 1)); echo "FAIL $name: exit $rc under $label (MDK_GC_STRESS=$stress): $(tail -1 "$WORK/$name.err")"
  elif cmp -s "$WORK/$name.out" "$WORK/$name.want"; then
    echo "ok   $name ($label, MDK_GC_STRESS=$stress)"
  else
    fail=$((fail + 1)); echo "FAIL $name: stdout differs from golden under $label (MDK_GC_STRESS=$stress)"
    diff "$WORK/$name.want" "$WORK/$name.out" | head -6
  fi
}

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
  run_cmp "$name" "as built" "$n"
  # With the inline allocators off every allocation is a counted trip, so the same
  # cadence would collect hundreds of times more often; 250x keeps the pass fast.
  run_cmp "$name" "GC_ALL_INTERIOR_POINTERS=1" $((n * 250)) GC_ALL_INTERIOR_POINTERS=1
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

row string_sizes "$ROOT/test/gc_stress_fixtures/string_sizes.mdk" "$ROOT/test/gc_stress_fixtures/string_sizes.golden" 4
# A size class left off the pushed lists is caught only when a collection lands
# while that class's list holds cells, and the refill cadence decides where
# collections land; a single cadence misses it at some allocator layouts.
run_cmp string_sizes "as built" 5
run_cmp string_sizes "as built" 6

row pap_heap "$ROOT/test/gc_stress_fixtures/pap_heap.mdk" "$ROOT/test/gc_stress_fixtures/pap_heap.golden" 20

row submission_typed "$ROOT/test/process_runtime_fixtures/submission_typed.mdk" "inline:submitted native passed" 1

# heap_row <name> <source> <golden> <max KiB>: build and run once with
# GC_PRINT_STATS=1; count a failure on a non-zero exit, stdout that differs from
# the golden, or a heap that ever exceeds <max KiB>.  The stale_words row keeps
# little live, and its heap stays near 2 MiB; an mdk_alloc_fields that leaves a
# cell slot's unowned last word unwritten lets stale pointers retain old trees,
# and the heap passes 24 MiB.  GC_FREE_SPACE_DIVISOR=1 keeps the runtime's
# divisor and drops its 32 MiB floor under the allocation between two
# collections, which would hide both sizes.
heap_row() {
  name="$1"; src="$2"; golden="$3"; max="$4"
  checked=$((checked + 1))
  run_t 120 "$MEDAKA" build "$src" -o "$WORK/$name" >"$WORK/$name.build" 2>&1
  rc=$?
  if [ "$rc" -ne 0 ]; then
    fail=$((fail + 1)); echo "FAIL $name: build rc=$rc: $(tail -1 "$WORK/$name.build")"; return
  fi
  run_t 120 env GC_PRINT_STATS=1 GC_FREE_SPACE_DIVISOR=1 "$WORK/$name" >"$WORK/$name.out" 2>"$WORK/$name.err"
  rc=$?
  heap=$(sed -n 's/.*, heap \([0-9][0-9]*\) KiB.*/\1/p' "$WORK/$name.err" | sort -n | tail -1)
  if [ "$rc" -ne 0 ]; then
    fail=$((fail + 1)); echo "FAIL $name: exit $rc: $(tail -1 "$WORK/$name.err")"
  elif ! cmp -s "$WORK/$name.out" "$golden"; then
    fail=$((fail + 1)); echo "FAIL $name: stdout differs from golden"
    diff "$golden" "$WORK/$name.out" | head -6
  elif [ -z "$heap" ]; then
    fail=$((fail + 1)); echo "FAIL $name: GC_PRINT_STATS printed no heap size"
  elif [ "$heap" -gt "$max" ]; then
    fail=$((fail + 1)); echo "FAIL $name: heap reached $heap KiB, over $max KiB"
  else
    echo "ok   $name (heap at most $heap KiB, bound $max KiB)"
  fi
}

heap_row stale_words "$ROOT/test/gc_stress_fixtures/stale_words.mdk" "$ROOT/test/gc_stress_fixtures/stale_words.golden" 8192

echo "$checked rows, $fail failing"
[ "$fail" -eq 0 ]
