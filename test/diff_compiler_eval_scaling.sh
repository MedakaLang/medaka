#!/bin/sh
# shell-because: instrumentation — valgrind/cachegrind/wall-clock instrumentation plus statistics; wrap gains nothing
# diff_compiler_eval_scaling.sh — scaling checks for eval, Core eval and the VM.
# The VM arm grades stack growth, execution Ir and four-import startup allocation.
#
# THE HOLE THIS CLOSES
# --------------------
# The tree-walking interpreter (compiler/eval/eval.mdk — `medaka run`, doctests,
# repl) and the Core-IR interpreter (compiler/ir/core_ir_eval.mdk — `cevalModules`)
# were covered for CORRECTNESS only (diff_compiler_eval*.sh / _core_ir*.sh). No
# profiler ran them, so a quadratic in the tree-walker's env/frame handling or the
# Core-IR evaluator's dispatch/lowering would ship silently. This gate runs both
# over synthetic inputs of size N, 2N, 4N and grades the GROWTH RATIO — the same
# scaling discipline as diff_compiler_perf_scaling.sh, applied where nothing looked.
#
# DETERMINISTIC METRICS: allocation, lookup operations, and list-match instructions
# -----------------------------------------------------------------------------
# Allocation and counted lookups miss non-allocating scans in pattern matching.
# In particular, comparing lengths before matching [] made list traversals
# quadratic while both metrics stayed linear. The listmatch Callgrind arm below
# measures inclusive matchPat instructions at 4000/8000 elements, independently
# of startup and typechecking. It fails at a 3.0 ratio and rejects missing symbols
# or insufficient signal. EVAL_LISTMATCH_ONLY=1 runs just that arm;
# EVAL_LISTMATCH_PROFILE selects a paired no-LTO oracle for a baseline comparison.
# EVAL_ASYNC_ONLY=1 runs just the native async scheduler shapes.
# Missing measurement tools and stale local oracles fail the arm.
# Wall time remains ungraded because shared-host stalls and GC are noisy.
# The remaining arms grade these signals through profile_eval_main:
#
#   ALLOCATION (primary)  GC-allocated bytes are deterministic and see a frame/env
#                         COPY quadratic (a tree-walker that copied the whole env per
#                         call would allocate O(n^2)). Baseline-subtracted per stage.
#   OP-COUNT   (secondary) util.contains/util.lookupAssoc scan steps (support/opcount.mdk,
#                         the emitPhaseAO 5th column). Noise-free like allocation but
#                         ALSO sees a pure O(n^2) SCAN that allocates nothing — the
#                         List-as-set class. This is how the Core-IR lowering quadratic
#                         the `bigmatch` shape once exercised (dedupHeads, #960 — now
#                         fixed) was caught; the ledger it seeded is now empty (below).
#
# Both are deterministic ⇒ ONE run per size suffices (no min-of-K, no heap-pin, no
# floor). A stage whose net op-delta is below OP_FLOOR is graded on ALLOCATION alone
# and its op arm SELF-SKIPS (loudly) — most eval/ceval stages add ~0 counted ops
# (their per-iteration env lookup is eval-internal, not util.contains/lookupAssoc),
# so the op arm is a targeted tripwire, not a universal one.
#
# THE SHAPES (each stresses a different interpreter structure)
# -----------------------------------------------------------
#   tailrec   — deep TAIL recursion. Stresses env/frame allocation and the value
#               representation over a long iteration. ALLOC linear (~2.0). Depth is
#               capped below eval.mdk's 25000-frame guard, so N tops out at 16000.
#   listbuild — a list BUILDER (non-tail `range`) + a fold. Stresses cons allocation
#               and list traversal. ALLOC linear (~2.0).
#   bigmatch  — a value classified by an N-arm `match` over an N-constructor data
#               type, driven a FIXED number of times. Both interpreters lower/interpret
#               it in ALLOC-linear time; the ALLOC arm is the live regression guard here.
#               The CORE-IR evaluator LOWERS it first (lowerGroups →
#               core_ir_lower.distinctConHeads → dedupHeads); that lowering WAS an
#               O(arms^2) List-as-set scan (dedupHeads), FIXED in #960, so its op-count
#               is now flat and its op arm self-skips (see KNOWN_SLOW_OPS below).
#   bigmatch_lits — the LITERAL sibling of bigmatch: N arms are distinct INTEGER
#               LITERALS (0..N-1) + a wildcard default, so the CORE-IR evaluator lowers
#               it through the LITERAL switch (buildLitSwitch → distinctLits/dedupLits
#               and specLitRow), NOT the constructor path. That lowering compared
#               literals with the derived `Eq Lit`, which ALLOCATES on every call
#               (verified by profiling: GC_malloc_kind ← mdk_alloc ← mdk_impl_Lit_eq
#               dominated a wide literal match's lowering). It ran once per
#               (row × distinct-literal): dedupLits' List-as-set dedup scan AND
#               specLitRow's per-branch matrix rescan were BOTH O(arms^2) — and,
#               unlike dedupHeads' counted `contains` (#960), used the UNcounted
#               `anyList`/raw `==`, so the quadratic was invisible to the OP arm yet
#               STARK in ALLOCATION (the compare allocates). #970 made it linear: an
#               OrdMap-set dedup (litKey-keyed) + an alloc-free `litEq` in specLitRow
#               (mirroring the constructor path's alloc-free `String ==`). The ALLOC
#               arm on `ceval` is the live guard: reverting either fix to the derived
#               allocating `==` reddens it (dedupLits alone worst-r≈3.1; specLitRow
#               alone ≈3.5; both ≈3.7 at N=3000/6000/12000). Op stays flat (uncounted).
#
# NON-ZERO-GRADED ASSERTION (PERF-CI-COVERAGE.md §8): the gate refuses to exit 0 if
# the ALLOC arm graded nothing — a blind spot must name itself, never pass silently.
# The OP arm additionally hard-fails on graded-nothing ONLY while a quadratic is
# LEDGERED (that entry MUST grade). With an empty ledger (post-#960) a healthy tree
# drives no counted scan above the floor, so the op arm grades nothing and says so
# (a NOTE) — a real op-scan quadratic above the floor still fails per-shape in grade().
#
# Usage:  sh test/diff_compiler_eval_scaling.sh
# Exit:   0 all interpreters scale as expected; 1 a shape regressed (or a ledgered
#         quadratic was FIXED and needs promotion); 2 opt-in skip (oracle missing).
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"

# Absolute budgets cover regressions that preserve the closed runner's growth
# rate. The four-import count includes all managed allocations before main.
# Callgrind counts only the linked VM execution of a runtime-supplied argument.
linked_vm_budget() (
  set -eu
  work=$1
  mkdir "$work/install"
  ln -s "$ROOT/stdlib" "$work/install/stdlib"
  ln -s "$ROOT/runtime" "$work/install/runtime"
  export MEDAKA_ROOT="$work/install" MEDAKA_STRICT=1 MEDAKA_VM_LINK=require GC_MARKERS=1
  cli="$ROOT/medaka"

  cat > "$work/imports.mdk" <<'MDK'
import fs
import regex
import json
import map

main = println (floatToInt (allocBytes ()))
MDK
  cat > "$work/fib.mdk" <<'MDK'
fib : Int -> Int
fib n = if n < 2 then n else fib (n - 1) + fib (n - 2)

main = match args ()
  [n] => println (fib (optionOr 0 (stringToInt n)))
  _ => println 0
MDK

  MEDAKA_VM_LINK_REPORT="$work/imports.route" "$cli" run --engine vm "$work/imports.mdk" > "$work/bytes"
  awk 'NR == 1 && NF == 1 && $1 ~ /^[0-9]+$/ && $1 > 0 && $1 <= 201326592 {ok=1}
       END {exit !(NR == 1 && ok)}' "$work/bytes" || {
    echo "FAIL: linked VM four-import startup budget is 192 MiB, observed bytes: $(cat "$work/bytes")"
    exit 1
  }
  for n in 0 25; do
    MEDAKA_VM_LINK_REPORT="$work/fib-$n.route" valgrind --tool=callgrind \
      --collect-atstart=no --toggle-collect=mdk_vm_run --log-file="$work/fib-$n.log" \
      --callgrind-out-file="$work/fib-$n.cg" "$cli" run --engine vm "$work/fib.mdk" "$n" > "$work/fib-$n.out" || {
        cat "$work/fib-$n.log" >&2; exit 1
      }
    case "$n" in 0) answer=0 ;; 25) answer=75025 ;; esac
    printf '%s\n' "$answer" > "$work/expected"
    cmp "$work/expected" "$work/fib-$n.out"
    awk '$1 == "events:" && NF == 2 && $2 == "Ir" {events++}
         $1 == "totals:" && NF == 2 && $2 ~ /^[0-9]+$/ {rows++; ir=$2}
         END {if (events != 1 || rows != 1 || ir <= 0) exit 1; print ir}' \
      "$work/fib-$n.cg" > "$work/fib-$n.ir" || { echo "FAIL: missing linked VM Ir for fib $n"; exit 1; }
  done
  for route in "$work/imports.route" "$work/fib-0.route" "$work/fib-25.route"; do
    awk '/(^| )path=linked( |$)/ && /(^| )libraryFrames=0( |$)/ && /(^| )lowered=user( |$)/ {ok=1}
         END {exit !(NR == 1 && ok)}' "$route" || {
      echo "FAIL: expected user bytecode linked against the installed library"
      cat "$route" >&2
      exit 1
    }
  done
  small=$(cat "$work/fib-0.ir")
  large=$(cat "$work/fib-25.ir")
  if [ "$large" -le "$small" ] || [ "$large" -gt 125000000 ]; then
    echo "FAIL: linked VM fib 25 budget is 125000000 Ir, observed $large (fib 0: $small)"
    exit 1
  fi
  echo "PASS: linked VM four imports $(cat "$work/bytes") bytes; fib 0/25 $small/$large Ir"
  # A library loop crosses into bytecode once per element: `leaf` runs on the C
  # stack of the loop, `call` as an execution of its own.
  cat > "$work/leaf.mdk" <<'MDK'
main = match args ()
  [n] => println (fold (a x => a + x) 0 [1..=optionOr 0 (stringToInt n)])
  _ => println 0
MDK
  cat > "$work/call.mdk" <<'MDK'
add : Int -> Int -> Int
@noinline
add a x = a + x

main = match args ()
  [n] => println (fold (a x => 0 + add a x) 0 [1..=optionOr 0 (stringToInt n)])
  _ => println 0
MDK
  for row in "leaf 0 0 0" "leaf 20000 200010000 1000" "call 0 0 0" "call 20000 200010000 1900"; do
    set -- $row
    valgrind --tool=callgrind --collect-atstart=no --toggle-collect=mdk_vm_run \
      --log-file="$work/$1-$2.log" --callgrind-out-file="$work/$1-$2.cg" \
      "$cli" run --engine vm "$work/$1.mdk" "$2" > "$work/$1-$2.out" || {
        cat "$work/$1-$2.log" >&2; exit 1
      }
    [ "$(cat "$work/$1-$2.out")" = "$3" ] || {
      echo "FAIL: linked VM $1 callback printed $(cat "$work/$1-$2.out"), not $3"; exit 1
    }
    ir=$(awk '$1 == "totals:" && NF == 2 {print $2}' "$work/$1-$2.cg")
    [ "${ir:-0}" -gt 0 ] || { echo "FAIL: missing linked VM Ir for $1 callback $2"; exit 1; }
    if [ "$2" -eq 0 ]; then base_ir=$ir; continue; fi
    each=$(( (ir - base_ir) / $2 ))
    if [ "$each" -le 0 ] || [ "$each" -gt "$4" ]; then
      echo "FAIL: linked VM $1 callback budget is $4 Ir an element, observed $each"; exit 1
    fi
    echo "PASS: linked VM $1 callback $each Ir an element"
  done
)

# Profile only execution of an already checked, encoded and initialized object.
# Bytecode dispatch counts cannot see quadratic work inside a C instruction;
# inclusive machine instructions include that work and stack growth copies.
vm_scaling() (
  set -eu
  command -v valgrind >/dev/null && command -v callgrind_annotate >/dev/null || {
    echo "FAIL: VM scaling requires valgrind and callgrind_annotate"; exit 1
  }
  compiler_vm="$ROOT/test/bin/vm_object_main"
  [ -x "$compiler_vm" ] || { echo "FAIL: build vm_object_main first"; exit 1; }
  if [ -z "${CI:-}" ]; then
    newer_vm="$(find "$ROOT/compiler" "$ROOT/stdlib" -name '*.mdk' \
      ! -name '*_test.mdk' -newer "$compiler_vm" -print)"
    runtime_vm="$(find "$ROOT/runtime" \( -name '*.c' -o -name '*.h' \) \
      -newer "$compiler_vm" -print)"
    [ -z "$newer_vm$runtime_vm" ] || { echo "FAIL: stale vm_object_main"; exit 1; }
  fi
  work_vm="$(mktemp -d "${TMPDIR:-/tmp}/medaka-vm-scaling.XXXXXX")"
  trap 'rm -rf "$work_vm"' EXIT HUP INT TERM
  set --
  if [ -n "${GC_PREFIX:-}" ]; then
    set -- -I"$GC_PREFIX/include" -L"$GC_PREFIX/lib"
  elif pkg-config --exists bdw-gc 2>/dev/null; then
    set -- $(pkg-config --cflags --libs-only-L bdw-gc)
  elif gc_prefix_vm=$(brew --prefix bdw-gc 2>/dev/null); then
    set -- -I"$gc_prefix_vm/include" -L"$gc_prefix_vm/lib"
  fi
  clang -std=c11 -O2 -g -fno-lto -pthread -I"$ROOT/runtime" "$@" \
    "$ROOT/test/vm/profile.c" "$ROOT"/runtime/vm/*.c \
    "$ROOT/runtime/medaka_rt.c" "$ROOT/runtime/medaka_process.c" \
    -lgc -lm -o "$work_vm/probe"
  for shape_vm in tailrec depth listwalk; do
    : > "$work_vm/metrics"
    for n_vm in 2000 4000 8000; do
      case "$shape_vm" in
        tailrec)
          printf 'count : Int -> Int -> Int\ncount n acc = if n == 0 then acc else count (n - 1) (acc + 1)\nmain = count %s 0\n' "$n_vm" > "$work_vm/input.mdk" ;;
        depth)
          printf 'count : Int -> Int\ncount n = if n == 0 then 0 else 1 + count (n - 1)\nmain = count %s\n' "$n_vm" > "$work_vm/input.mdk" ;;
        listwalk)
          printf 'build : Int -> List Int\nbuild n = if n == 0 then [] else n :: build (n - 1)\nwalk : List Int -> Int -> Int\nwalk xs acc = match xs\n  [] => acc\n  _ :: rest => walk rest (acc + 1)\nmain = walk (build %s) 0\n' "$n_vm" > "$work_vm/input.mdk" ;;
      esac
      perl -e 'alarm shift; exec @ARGV or die $!' 120 \
        "$compiler_vm" "$ROOT/stdlib/runtime.mdk" "$ROOT/stdlib/core.mdk" \
        "$work_vm/input.mdk" "$work_vm/input.bco" \
        > "$work_vm/entry" 2> "$work_vm/compile.err" || {
          cat "$work_vm/compile.err"; exit 1
        }
      entry_vm="$(cat "$work_vm/entry")"
      case "$entry_vm" in ''|*[!0-9]*) echo "FAIL: invalid VM entry index"; exit 1 ;; esac
      [ ! -s "$work_vm/compile.err" ] || { cat "$work_vm/compile.err"; exit 1; }
      GC_INITIAL_HEAP_SIZE=268435456 perl -e 'alarm shift; exec @ARGV or die $!' 120 \
        valgrind --tool=callgrind --collect-atstart=no --toggle-collect=mdk_vm_run \
        --callgrind-out-file="$work_vm/profile.cg" \
        "$work_vm/probe" "$work_vm/input.bco" "$entry_vm" \
        > "$work_vm/result" 2> "$work_vm/profile.err" || {
          cat "$work_vm/profile.err"; exit 1
        }
      awk -v n="$n_vm" -v shape="$shape_vm" '
        NF != 4 {exit 1}
        {for (i=1; i<=4; i++) if ($i !~ /^[0-9]+$/) exit 1}
        $1 != n || $2 < n || $3 == 0 || $4 == 0 {exit 1}
        shape != "depth" && ($3 > 16 || $4 > 256) {exit 1}
        shape == "depth" && ($3 < n || $3 > n+16 || $4 < $3 || $4 > 64*$3) {exit 1}
        END {if (NR != 1) exit 1}
      ' "$work_vm/result" || {
        echo "FAIL: VM $shape_vm at $n_vm returned invalid value or space metrics"
        cat "$work_vm/result"; exit 1
      }
      callgrind_annotate --auto=no --inclusive=yes --show=Ir --show-percs=no --threshold=100 \
        "$work_vm/profile.cg" > "$work_vm/annotated"
      ir_vm="$(awk 'index($0, ":mdk_vm_run ") {gsub(/,/, "", $1); count++; value=$1}
        END {if (count == 1) print value}' "$work_vm/annotated")"
      case "$ir_vm" in ''|*[!0-9]*) echo "FAIL: missing or ambiguous VM Ir"; exit 1 ;; esac
      [ "$ir_vm" -gt 100000 ] || { echo "FAIL: insufficient VM Ir signal"; exit 1; }
      printf '%s %s %s\n' "$n_vm" "$ir_vm" "$(cat "$work_vm/result")" >> "$work_vm/metrics"
    done
    awk -v shape="$shape_vm" '
      {printf "VM %s N=%s: Ir=%s steps=%s frames=%s words=%s\n", shape, $1, $2, $4, $5, $6
       if (NR > 1 && ($2 <= previous || $2 >= 3*previous)) bad=1
       if (NR > 1 && shape != "depth" && ($5 != frames || $6 != words)) bad=1
       previous=$2; frames=$5; words=$6}
      END {if (NR != 3 || bad) {print "FAIL: VM execution or tail space does not scale"; exit 1}}
    ' "$work_vm/metrics"
  done
  linked_vm_budget "$work_vm"
  echo "PASS: VM scaling checked 3 shapes at 3 sizes with Ir and stack metrics"
)

# The scheduler of stdlib/async.mdk must not look at the tasks that wait when
# nothing woke them, and a bind must not cost what it is nested in.  Each shape is
# run natively with N of the thing it names and with none; whole-process Ir, with
# a heap no collection grows, is stable to about a hundred instructions.
async_scaling() (
  set -eu
  command -v valgrind >/dev/null || { echo "FAIL: async scaling requires valgrind"; exit 1; }
  work_async="$(mktemp -d "${TMPDIR:-/tmp}/medaka-async-scaling.XXXXXX")"
  trap 'rm -rf "$work_async"' EXIT HUP INT TERM
  cat > "$work_async/shapes.mdk" <<'MDK'
import async.{Async, Wait, awaitAny, liftIO, run, waitAt, waitRead, yield}
import async.cancel_token.{CancelToken}
import async.channel.{Channel}
import async.scope.{Scope, scope}
import time.duration.{hours}
import time.instant.{Instant}

turns : Int -> Async e Unit
turns n = if n <= 0 then deferPure () else deferThen yield (_ => turns (n - 1))

children : Scope -> Int -> (Int -> Async e Unit) -> Async e Unit
children owner n child =
  if n <= 0 then
    deferPure ()
  else
    deferThen (Scope.spawn owner (child n)) (_ => children owner (n - 1) child)

nestLeft : Int -> Async e Int -> Async e Int
nestLeft n task =
  if n <= 0 then
    task
  else
    nestLeft (n - 1) (deferThen task (x => deferPure (x + 1)))

below : Int -> CancelToken -> Async e CancelToken
below n token =
  if n <= 0 then
    deferPure token
  else
    deferThen (CancelToken.child token) (below (n - 1))

shape : Scope -> String -> Int -> Ref Int -> Async <IO> Unit
shape _ "chain" n count = deferMap (x => count := x) (nestLeft n (deferPure 0))
shape owner "alarms" n count = defer
  far <- liftIO (_ => Instant.shift (hours 9) (Instant.now ()))
  waiters owner n count (token => [CancelToken.wait token, waitAt far])
shape owner "descriptors" n count = defer
  server <- liftIO (_ => resultOrPanic "listen" (netTcpListen "127.0.0.1" 0))
  waiters owner n count (token => [
    CancelToken.wait token,
    waitRead (listenSocketFd server),
  ])
shape owner "tokens" n count = defer
  root <- CancelToken.new ()
  leaf <- below n root
  _ <- Scope.spawn
    owner
    (deferThen (awaitAny [CancelToken.wait leaf]) (_ => deferPure (count := n)))
  _ <- turns n
  CancelToken.cancel root
shape owner "receivers" n count = defer
  channel <- Channel.new 1
  _ <- children owner n (_ =>
    deferMap (_ => count := !count + 1) (Channel.recv channel))
  _ <- turns n
  children owner n (k => deferMap (_ => ()) (Channel.send channel k))
shape _ _ _ _ = deferPure ()

waiters : Scope ->
  Int ->
  Ref Int ->
  (CancelToken -> List (Wait <IO>)) ->
  Async <IO> Unit
waiters owner n count waits = defer
  token <- CancelToken.new ()
  _ <- children owner n (_ =>
    deferMap (_ => count := !count + 1) (awaitAny (waits token)))
  _ <- turns n
  CancelToken.cancel token

main : <IO> Unit
main = match args ()
  [name, n] =>
    let count = Ref 0
    run (scope (owner => shape owner name (optionOr 0 (stringToInt n)) count))
    println !count
  _ => println 0
MDK
  "$ROOT/medaka" build "$work_async/shapes.mdk" -o "$work_async/shapes" \
    > "$work_async/build.log" 2>&1 || { cat "$work_async/build.log"; exit 1; }
  # A shape, and the Ir allowed for each of its 1000 elements: about twice what
  # it takes.  At 250 elements each may take no less than two thirds of that at 1000.
  for row in "chain 1400" "alarms 15000" "descriptors 17000" "tokens 6500" "receivers 24000"; do
    set -- $row
    for n_async in 0 250 1000; do
      GC_MARKERS=1 GC_INITIAL_HEAP_SIZE=1073741824 perl -e 'alarm shift; exec @ARGV or die $!' 120 \
        valgrind --tool=callgrind --log-file="$work_async/log" \
        --callgrind-out-file="$work_async/$n_async.cg" \
        "$work_async/shapes" "$1" "$n_async" > "$work_async/out" || {
          cat "$work_async/log"; exit 1
        }
      [ "$(cat "$work_async/out")" = "$n_async" ] || {
        echo "FAIL: async $1 at $n_async printed $(cat "$work_async/out")"; exit 1
      }
      ir=$(awk '$1 == "totals:" && NF == 2 {print $2}' "$work_async/$n_async.cg")
      [ "${ir:-0}" -gt 0 ] || { echo "FAIL: missing Ir for async $1 at $n_async"; exit 1; }
      case "$n_async" in 0) none=$ir ;; 250) few=$(( (ir - none) / 250 )) ;; 1000) many=$(( (ir - none) / 1000 )) ;; esac
    done
    if [ "$many" -le 0 ] || [ "$many" -gt "$2" ] || [ $((2 * many)) -gt $((3 * few)) ]; then
      echo "FAIL: async $1 takes $few Ir an element at 250 and $many at 1000, budget $2"; exit 1
    fi
    echo "PASS: async $1 takes $few Ir an element at 250 and $many at 1000"
  done
)

if [ "${EVAL_VM_ONLY:-0}" = 1 ] && [ "${EVAL_LISTMATCH_ONLY:-0}" = 1 ]; then
  echo "FAIL: choose only one scaling subset"
  exit 1
fi
if [ "${EVAL_LISTMATCH_ONLY:-0}" != 1 ] && [ "${EVAL_ASYNC_ONLY:-0}" != 1 ]; then
  vm_scaling
  vm_status=$?
  [ "$vm_status" -eq 0 ] || exit "$vm_status"
fi
[ "${EVAL_VM_ONLY:-0}" = 1 ] && exit 0
if [ "${EVAL_LISTMATCH_ONLY:-0}" != 1 ] && [ "${EVAL_VM_ONLY:-0}" != 1 ]; then
  async_scaling
  async_status=$?
  [ "$async_status" -eq 0 ] || exit "$async_status"
fi
[ "${EVAL_ASYNC_ONLY:-0}" = 1 ] && exit 0

# Empty-list clauses occur on every tail of ordinary list traversals. Allocation
# and lookup counters cannot see a redundant length scan here; count instructions
# inside matchPat instead, excluding CLI startup and typechecking.
listmatch_ir() (
  command -v valgrind >/dev/null && command -v callgrind_annotate >/dev/null || {
    echo "FAIL: listmatch Ir requires valgrind and callgrind_annotate"
    exit 1
  }
  binary_ir="${EVAL_LISTMATCH_PROFILE:-$ROOT/test/bin/profile_eval_main}"
  source_ir="${MEDAKA_ROOT:-$ROOT}"
  cli_ir="${MEDAKA:-$ROOT/medaka}"
  [ -x "$binary_ir" ] || { echo "FAIL: build the no-LTO profile_eval_main oracle first"; exit 1; }
  # CI's artifact key proves source identity; local direct runs need the same
  # timestamp guard that run_gates applies to its selected oracles.
  if [ -z "${CI:-}" ]; then
    newer_ir="$(find "$source_ir/compiler" "$source_ir/stdlib" -name '*.mdk' \
      ! -name '*_test.mdk' -newer "$binary_ir" -print)" || exit 1
    runtime_ir="$(find "$source_ir/runtime" \( -name '*.c' -o -name '*.h' \) \
      -newer "$binary_ir" -print)" || exit 1
    [ -z "$newer_ir$runtime_ir" ] || { echo "FAIL: stale listmatch oracle; rebuild profile_eval_main"; exit 1; }
  fi
  work_ir="$(mktemp -d "${TMPDIR:-/tmp}/medaka-listmatch.XXXXXX")" || exit 1
  trap 'rm -rf "$work_ir"' EXIT HUP INT TERM
  module_ir="$(printf '%s' eval.patterns | od -An -v -tx1 | tr -d ' \n')"
  symbol_ir="mdk.user.$(printf 'm%s__matchPat' "$module_ir" | od -An -v -tx1 | tr -d ' \n')"
  for n_ir in 4000 8000; do
    {
      printf 'buildList : Int -> List Int\nbuildList n = if n <= 0 then [] else n :: buildList (n - 1)\n'
      printf 'countList : List Int -> Int\ncountList xs = match xs\n  [] => 0\n  _ :: rest => 1 + countList rest\n'
      printf 'main = if countList (buildList %s) == %s then putStrLn "matched" else panic "wrong list count"\n' "$n_ir" "$n_ir"
    } > "$work_ir/probe.mdk"
    MEDAKA_STRICT=1 "$cli_ir" check "$work_ir/probe.mdk" \
      > "$work_ir/check.stdout" 2> "$work_ir/check.stderr" || {
        cat "$work_ir/check.stderr"; exit 1
      }
    MEDAKA_STRICT=1 MEDAKA_PERF=1 GC_INITIAL_HEAP_SIZE=2147483648 \
      perl -e 'alarm shift; exec @ARGV or die $!' 180 \
      valgrind --tool=callgrind \
      --callgrind-out-file="$work_ir/out.cg" "$binary_ir" \
      "$source_ir/stdlib/runtime.mdk" "$source_ir/stdlib/core.mdk" "$work_ir/probe.mdk" \
      > "$work_ir/stdout" 2> "$work_ir/stderr" || {
        cat "$work_ir/stderr"; exit 1
      }
    awk '$1=="[perf]" && $2=="eval" {e++} $1=="[perf]" && $2=="ceval" {c++}
      END {exit !(e==1 && c==1)}' "$work_ir/stderr" || {
        echo "FAIL: listmatch did not finish both interpreter stages"; cat "$work_ir/stderr"; exit 1
      }
    callgrind_annotate --auto=no --inclusive=yes --threshold=100 "$work_ir/out.cg" \
      > "$work_ir/annotated" || exit 1
    count_ir="$(awk -v sym=":$symbol_ir " 'index($0,sym) {gsub(/,/, "", $1); count++; value=$1}
      END {if(count == 1) print value}' "$work_ir/annotated")"
    case "$count_ir" in ''|*[!0-9]*) echo "FAIL: missing or ambiguous matchPat Ir at N=$n_ir"; exit 1 ;; esac
    [ "$count_ir" -gt 100000 ] || { echo "FAIL: listmatch instruction signal too small"; exit 1; }
    if [ "$n_ir" = 4000 ]; then small_ir="$count_ir"; else large_ir="$count_ir"; fi
  done
  awk -v a="$small_ir" -v b="$large_ir" 'BEGIN {
    printf "listmatch Ir: %s -> %s, ratio %.3f (limit 3.0)\n", a, b, b/a
    if (b/a >= 3.0) {print "FAIL: empty-list pattern matching is superlinear"; exit 1}
  }'
)

listmatch_ir || exit $?
[ "${EVAL_LISTMATCH_ONLY:-0}" = 1 ] && exit 0

PROFILE="$ROOT/test/bin/profile_eval_main"
RUNTIME="$ROOT/stdlib/runtime.mdk"
CORE="$ROOT/stdlib/core.mdk"

[ -x "$PROFILE" ] || {
  echo "build oracles first: FORCE=1 JOBS=1 sh test/build_oracles.sh --build-one profile_eval_main (missing $PROFILE)"
  exit 2
}

# FAIL threshold per doubling — same calibration as perf_scaling: linear 2.0,
# n log n ~2.1, quadratic 4.0. 3.0 admits n log n with slack and catches n^2.
THRESH="${EVAL_THRESH:-3.0}"

# A stage whose net op-delta (largest N) is below this is graded on ALLOCATION only;
# its op ratio would be computed out of a tiny constant and means nothing.
OP_FLOOR="${EVAL_OP_FLOOR:-1000}"

# ── The shapes' N bands ──────────────────────────────────────────────────────
# tailrec/listbuild scale the iteration/list dimension; bigmatch scales the match
# ARM (= constructor) count, so its N is smaller (parse + lower of N ctors).
TAILREC_N="${EVAL_TAILREC_N:-4000}"      # 4000/8000/16000  (16000 < eval's 25000 guard)
LISTBUILD_N="${EVAL_LISTBUILD_N:-4000}"  # 4000/8000/16000
BIGMATCH_N="${EVAL_BIGMATCH_N:-500}"     # 500/1000/2000
# bigmatch_lits scales the distinct-LITERAL arm count. N is larger than bigmatch's
# because the residual per-branch matrix rescan (specLitRow) is O(arms^2) in TIME
# (alloc-free, like the constructor path) — so the ALLOC signal of a regression only
# clears the linear base at these sizes: at 3000/6000/12000 reverting even the
# minority dedupLits fix alone lands worst-r≈3.1 (> the 3.0 FAIL line), with margin
# for the specLitRow/both reverts. Deterministic (alloc), so the margin is stable.
BIGMATCH_LITS_N="${EVAL_BIGMATCH_LITS_N:-3000}"  # 3000/6000/12000

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT INT TERM

# ── KNOWN SUPERLINEAR (a self-draining LEDGER, NOT a skip-list) ───────────────
# Same model as perf_scaling's KNOWN_SUPERLINEAR / references_scaling's design: an
# entry asserts the CURRENT, WRONG behaviour of a KNOWN-unfixed op-scan quadratic so
# (a) it cannot get worse silently and (b) an ACCIDENTAL FIX is DETECTED and demands
# promotion. (b) is the whole point. The list is EMPTY right now — it self-drained:
#
#   ceval:bigmatch (op) was the sole entry — the CORE-IR match lowering's `dedupHeads`
#   (core_ir_lower.mdk) did `contains c seen` against a GROWING `seen` List, an O(arms^2)
#   List-as-set scan (measured 124750→499500→1999000, r≈4.0, pure n^2). FIXED in #960:
#   `dedupHeads` now tests membership through an OrdMap-backed set (O(log n), UNcounted),
#   so the net op-count collapsed to ~0 and the shape's op arm now self-skips below the
#   floor. #960 CLOSED; the entry was promoted out. The MECHANISM below stays live so the
#   NEXT op-scan quadratic can be ledgered the same way.
# A ledgered "<stage>:<shape>" entry is graded against a WINDOW [PROMOTE_BELOW, CEIL]
# on its worst doubling ratio: below PROMOTE_BELOW ⇒ FIXED, promote out (FAIL); above
# CEIL ⇒ worsened (FAIL); inside ⇒ ledgered-OK.
KNOWN_SLOW_OPS=""
# ratio window for a ledgered quadratic: it must stay quadratic (>= PROMOTE_BELOW) but
# not get worse than CEIL. 4.0 is pure-n^2; 3.0 would mean it dropped toward linear
# (fixed). Retained for the next op-scan quadratic (op-count is deterministic, so the
# CEIL headroom is belt-and-braces, not noise tolerance).
LEDGER_PROMOTE_BELOW="${EVAL_LEDGER_PROMOTE_BELOW:-3.0}"
LEDGER_CEIL="${EVAL_LEDGER_CEIL:-4.5}"

is_ledgered() {
  for k in $KNOWN_SLOW_OPS; do [ "$k" = "$1" ] && return 0; done
  return 1
}

# ── Generators ───────────────────────────────────────────────────────────────
gen_tailrec() {
  n=$1; f=$2
  # A tail-recursive countdown. eval.mdk has no TCO, so this recurses N frames deep
  # in the interpreter (native, 256MB worker stack) — N is kept under the 25000-frame
  # guard. Allocation is O(N) (one frame per step); a frame/env COPY regression is O(N^2).
  printf 'loop : Int -> Int -> Int\nloop n acc = match n\n  0 => acc\n  _ => loop (n - 1) (acc + 1)\nmain = println (loop %s 0)\n' "$n" > "$f"
}

gen_listbuild() {
  n=$1; f=$2
  # Build an N-element list via non-tail `range`, then fold it. Stresses cons
  # allocation + list traversal. The separate listmatch instruction arm covers
  # empty-list matching; this shape also exercises the non-tail builder and fold.
  {
    printf 'range : Int -> Int -> List Int\n'
    printf 'range lo hi = match lo < hi\n  False => []\n  True => lo :: range (lo + 1) hi\n'
    printf 'sum : List Int -> Int\n'
    printf 'sum xs = match xs\n  [] => 0\n  y :: ys => y + sum ys\n'
    printf 'main = println (sum (range 0 %s))\n' "$n"
  } > "$f"
}

gen_bigmatch() {
  n=$1; f=$2
  # data T with N NULLARY constructors; classify is an N-arm match hitting the LAST
  # arm (worst-case linear scan in the tree-walker), driven a FIXED number of times.
  # The tree-walker interprets the match directly (op FLAT); the Core-IR evaluator
  # LOWERS it via distinctConHeads/dedupHeads (the #960 O(arms^2) scan, now fixed —
  # op FLAT, ALLOC linear). The ALLOC arm is the live scaling guard for this shape.
  printf 'data T =\n' > "$f"
  i=0; while [ "$i" -lt "$n" ]; do
    if [ "$i" -eq 0 ]; then printf '  C%s\n' "$i"; else printf '  | C%s\n' "$i"; fi
    i=$((i+1))
  done >> "$f"
  printf 'classify : T -> Int\nclassify v = match v\n' >> "$f"
  i=0; while [ "$i" -lt "$n" ]; do printf '  C%s => %s\n' "$i" "$i"; i=$((i+1)); done >> "$f"
  last=$((n - 1))
  printf 'drive : Int -> Int -> Int\n' >> "$f"
  printf 'drive k acc = match k\n  0 => acc\n  _ => drive (k - 1) (acc + classify C%s)\n' "$last" >> "$f"
  printf 'main = println (drive 400 0)\n' >> "$f"
}

gen_bigmatch_lits() {
  n=$1; f=$2
  # classify is an N-arm match over N distinct INTEGER LITERALS (0..N-1) + a wildcard
  # default (an Int literal match needs one for exhaustiveness), hitting the LAST
  # literal, driven a FIXED number of times. This drives the CORE-IR evaluator's
  # LITERAL switch lowering (buildLitSwitch → distinctLits/dedupLits + specLitRow) —
  # the derived-`Eq Lit`-allocates O(arms^2) that #970 fixed — NOT the constructor
  # path bigmatch exercises. The tree-walker interprets the match directly (op/alloc
  # ~flat in N); the ALLOC arm on `ceval` (which does the lowering) is the live guard.
  printf 'classify : Int -> Int\nclassify v = match v\n' > "$f"
  i=0; while [ "$i" -lt "$n" ]; do printf '  %s => %s\n' "$i" "$i"; i=$((i+1)); done >> "$f"
  printf '  _ => 0\n' >> "$f"
  last=$((n - 1))
  printf 'drive : Int -> Int -> Int\n' >> "$f"
  printf 'drive k acc = match k\n  0 => acc\n  _ => drive (k - 1) (acc + classify %s)\n' "$last" >> "$f"
  printf 'main = println (drive 400 0)\n' >> "$f"
}

# ── Measure: run the profiler ONCE, print "<stage> <allocMB> <opDelta>" per stage ─
# The profiler line is  [perf] <label>\t<t>s\t<MB>MB\t<ops>\t<opDelta>  — parse with
# awk -F'\t' and read fields 3 (alloc) and 5 (op); the <ops> field 4 is free-form
# with spaces (see support/timer.mdk:emitPhaseAO). Deterministic ⇒ one run suffices.
measure() {
  MEDAKA_PERF=1 "$PROFILE" "$RUNTIME" "$CORE" "$1" 2>&1 \
    | awk -F'\t' '/^\[perf\] (eval|ceval)\t/ {
        split($1, a, " "); m = $3; gsub(/MB/, "", m); print a[2], m, $5 }'
}

# baseline (empty program): subtract each stage's fixed prelude-eval constant so the
# ALLOC ratio reflects what the INPUT costs, not the ~1 MB constant that dominates at
# small N (the same trap perf_scaling's BASE_ALLOC subtraction avoids).
BASE_FIX="$WORK/_baseline.mdk"
printf 'main = println 1\n' > "$BASE_FIX"
BASE_OUT="$(measure "$BASE_FIX")"
base_alloc() { printf '%s\n' "$BASE_OUT" | awk -v s="$1" '$1==s{print $2; exit}'; }
base_op()    { printf '%s\n' "$BASE_OUT" | awk -v s="$1" '$1==s{print $3; exit}'; }
BASE_EVAL_A="$(base_alloc eval)";  BASE_EVAL_O="$(base_op eval)"
BASE_CEVAL_A="$(base_alloc ceval)"; BASE_CEVAL_O="$(base_op ceval)"
case "$BASE_EVAL_A" in ''|*[!0-9.]*) echo "FAIL: could not measure baseline eval alloc (harness bug)"; exit 1 ;; esac
case "$BASE_CEVAL_A" in ''|*[!0-9.]*) echo "FAIL: could not measure baseline ceval alloc (harness bug)"; exit 1 ;; esac

echo "baseline: eval ${BASE_EVAL_A}MB / ${BASE_EVAL_O} ops   ceval ${BASE_CEVAL_A}MB / ${BASE_CEVAL_O} ops"
echo "threshold=$THRESH  op-floor=$OP_FLOOR"
echo

fail=0
alloc_graded=0
op_graded=0

# stage_field <full measure output> <stage> <field#>  (2=alloc, 3=op)
sf() { printf '%s\n' "$1" | awk -v s="$2" -v c="$3" '$1==s{print $c; exit}'; }

# grade one (shape, stage) across the three sizes.
#   $1 shape  $2 stage  $3 base-alloc  $4 base-op  $5 outN  $6 out2N  $7 out4N
grade() {
  shape="$1"; stage="$2"; bA="$3"; bO="$4"; oN="$5"; o2N="$6"; o4N="$7"
  aN="$(sf "$oN" "$stage" 2)";  a2N="$(sf "$o2N" "$stage" 2)";  a4N="$(sf "$o4N" "$stage" 2)"
  pN="$(sf "$oN" "$stage" 3)";  p2N="$(sf "$o2N" "$stage" 3)";  p4N="$(sf "$o4N" "$stage" 3)"

  # ── VALIDATE EACH PER-N MEASUREMENT — a missing figure is a LOUD FAIL, never a silent 0. ─
  # sf() returns "" if a `[perf] eval|ceval` line was ABSENT for a size (profiler crash /
  # OOM / a loaded-runner timeout — and note compiler/ir/core_ir_eval.mdk has NO
  # recursion-depth guard, unlike eval.mdk's 25000-frame limit, so a future N-bump or a
  # slow runner could crash `ceval` mid-run). Without this guard the empty string flows
  # into `"" - base` = 0 -> r1/r2 = 0 -> bad=0 -> the gate PASSES silently, and the
  # alloc_graded/op_graded counters do NOT save it (they are bumped only AFTER a valid
  # ratio is computed, below). Mirror of diff_compiler_perf_scaling.sh's per-N guard: a
  # concatenation is empty OR carries any non-[0-9.] char ⇒ some size did not measure.
  # Grade nothing for this stage — a partial ratio is worse than none.
  # ⚠️ CHECK EACH VALUE INDIVIDUALLY, NOT A CONCATENATION. An empty trailing/middle
  # figure VANISHES in "$aN$a2N$a4N" ("21.5"+"41.4"+"" = "21.541.4", still all-numeric),
  # so a concatenation guard sails right past exactly the missing-4N case this catches
  # (verified: it did, and the alloc arm then computed r2=-0.129 without failing). Loop.
  for _v in "$aN" "$a2N" "$a4N"; do
    case "$_v" in
      ''|*[!0-9.]*)
        echo "  FAIL: $shape:$stage produced a missing/garbled ALLOCATION measurement at some N (aN='$aN' a2N='$a2N' a4N='$a4N') — a [perf] line was absent (profiler crash / OOM / timeout). Refusing to grade a partial ratio."
        fail=1; return ;;
    esac
  done
  for _v in "$pN" "$p2N" "$p4N"; do
    case "$_v" in
      ''|*[!0-9.]*)
        echo "  FAIL: $shape:$stage produced a missing/garbled OP-COUNT measurement at some N (pN='$pN' p2N='$p2N' p4N='$p4N') — a [perf] line was absent (profiler crash / OOM / timeout). Refusing to grade a partial ratio."
        fail=1; return ;;
    esac
  done

  # ── ALLOCATION arm (primary) — baseline-subtracted net, sustained-both-doublings. ─
  read na n2 n4 r1 r2 <<EOF
$(awk -v a="$aN" -v b="$a2N" -v c="$a4N" -v base="$bA" 'BEGIN{
    na=a-base; n2=b-base; n4=c-base;
    r1=(na>0)?n2/na:0; r2=(n2>0)?n4/n2:0;
    printf "%.3f %.3f %.3f %.3f %.3f", na, n2, n4, r1, r2 }')
EOF
  printf '  %-9s %-5s ALLOC net MB %s -> %s -> %s   r1=%s r2=%s\n' "$shape" "$stage" "$na" "$n2" "$n4" "$r1" "$r2"
  alloc_graded=$((alloc_graded + 1))
  bad="$(awk -v r1="$r1" -v r2="$r2" -v t="$THRESH" 'BEGIN{ print (r1>=t && r2>=t) ? 1 : 0 }')"
  if [ "$bad" = "1" ]; then
    echo "  FAIL: $shape:$stage ALLOCATION is super-linear (r1=$r1 r2=$r2 >= $THRESH) — a frame/env/list quadratic in the interpreter."
    fail=1
  fi

  # ── OP-COUNT arm (secondary) — net delta; self-skip below floor; ledger otherwise. ─
  read qN q2 q4 s1 s2 <<EOF
$(awk -v a="$pN" -v b="$p2N" -v c="$p4N" -v base="$bO" 'BEGIN{
    qN=a-base; q2=b-base; q4=c-base;
    s1=(qN>0)?q2/qN:0; s2=(q2>0)?q4/q2:0;
    printf "%d %d %d %.3f %.3f", qN, q2, q4, s1, s2 }')
EOF
  below="$(awk -v q="$q4" -v f="$OP_FLOOR" 'BEGIN{ print (q < f) ? 1 : 0 }')"
  if [ "$below" = "1" ]; then
    printf '  %-9s %-5s OP   net %s ops at 4N < floor %s — op arm SKIPPED (graded on alloc only)\n' "$shape" "$stage" "$q4" "$OP_FLOOR"
    return
  fi
  printf '  %-9s %-5s OP   net ops %s -> %s -> %s   s1=%s s2=%s\n' "$shape" "$stage" "$qN" "$q2" "$q4" "$s1" "$s2"
  op_graded=$((op_graded + 1))
  if is_ledgered "$stage:$shape"; then
    # ledgered quadratic: must stay inside the [PROMOTE_BELOW, CEIL] window.
    worst="$(awk -v s1="$s1" -v s2="$s2" 'BEGIN{ print (s1>s2)?s1:s2 }')"
    if awk -v w="$worst" -v lo="$LEDGER_PROMOTE_BELOW" 'BEGIN{ exit !(w < lo) }'; then
      echo "  FAIL: LEDGER $stage:$shape dropped to ~linear (worst r=$worst < $LEDGER_PROMOTE_BELOW) — the ledgered op-scan quadratic was FIXED. PROMOTE it out of KNOWN_SLOW_OPS and close the tracking issue."
      fail=1
    elif awk -v w="$worst" -v hi="$LEDGER_CEIL" 'BEGIN{ exit !(w > hi) }'; then
      echo "  FAIL: LEDGER $stage:$shape WORSENED (worst r=$worst > $LEDGER_CEIL) — the known quadratic got worse."
      fail=1
    else
      echo "  ($stage:$shape is a LEDGERED, currently-unfixed O(arms^2) — worst r=$worst, inside [$LEDGER_PROMOTE_BELOW, $LEDGER_CEIL]. See KNOWN_SLOW_OPS.)"
    fi
  else
    bad="$(awk -v s1="$s1" -v s2="$s2" -v t="$THRESH" 'BEGIN{ print (s1>=t && s2>=t) ? 1 : 0 }')"
    if [ "$bad" = "1" ]; then
      echo "  FAIL: $shape:$stage OP-COUNT is super-linear (s1=$s1 s2=$s2 >= $THRESH) — a List-as-set scan (util.contains/lookupAssoc) in the interpreter."
      fail=1
    fi
  fi
}

run_shape() {
  shape="$1"; base="$2"
  n2=$((base * 2)); n4=$((base * 4))
  case "$shape" in
    tailrec)   gen_tailrec   "$base" "$WORK/a.mdk"; gen_tailrec   "$n2" "$WORK/b.mdk"; gen_tailrec   "$n4" "$WORK/c.mdk" ;;
    listbuild) gen_listbuild "$base" "$WORK/a.mdk"; gen_listbuild "$n2" "$WORK/b.mdk"; gen_listbuild "$n4" "$WORK/c.mdk" ;;
    bigmatch)  gen_bigmatch  "$base" "$WORK/a.mdk"; gen_bigmatch  "$n2" "$WORK/b.mdk"; gen_bigmatch  "$n4" "$WORK/c.mdk" ;;
    bigmatch_lits) gen_bigmatch_lits "$base" "$WORK/a.mdk"; gen_bigmatch_lits "$n2" "$WORK/b.mdk"; gen_bigmatch_lits "$n4" "$WORK/c.mdk" ;;
  esac
  echo "── $shape  (N=$base, $n2, $n4) ──"
  oN="$(measure "$WORK/a.mdk")"; o2N="$(measure "$WORK/b.mdk")"; o4N="$(measure "$WORK/c.mdk")"
  grade "$shape" eval  "$BASE_EVAL_A"  "$BASE_EVAL_O"  "$oN" "$o2N" "$o4N"
  grade "$shape" ceval "$BASE_CEVAL_A" "$BASE_CEVAL_O" "$oN" "$o2N" "$o4N"
  echo
}

run_shape tailrec       "$TAILREC_N"
run_shape listbuild     "$LISTBUILD_N"
run_shape bigmatch      "$BIGMATCH_N"
run_shape bigmatch_lits "$BIGMATCH_LITS_N"

# ── NON-ZERO-GRADED assertion (PERF-CI-COVERAGE.md §8) ───────────────────────
if [ "$alloc_graded" -eq 0 ]; then
  echo "FAIL: the ALLOCATION arm graded NOTHING — a blind spot must name itself, not pass silently."
  fail=1
fi
# The op arm hard-fails on graded-NOTHING ONLY when a quadratic is LEDGERED (that entry
# MUST grade, else its measurement broke). With an EMPTY ledger (the #960 dedupHeads scan
# is fixed) a healthy tree legitimately drives no counted util.contains/lookupAssoc scan
# above the floor at these sizes, so grading nothing is EXPECTED — a loud NOTE, not a fail.
# Any REAL op-scan quadratic above the floor still hard-fails per-shape in grade(); this
# guard governs only the graded-NOTHING meta-case.
if [ "$op_graded" -eq 0 ]; then
  if [ -n "$KNOWN_SLOW_OPS" ]; then
    echo "FAIL: the OP-COUNT arm graded NOTHING but [$KNOWN_SLOW_OPS] is LEDGERED — the ledgered quadratic's op measurement is broken (a ledgered entry MUST grade). The op tripwire is dead."
    fail=1
  else
    echo "NOTE: the OP-COUNT arm graded nothing (ledger empty; no counted scan above op-floor $OP_FLOOR at these sizes). The op tripwire is armed but idle — a NEW super-linear op scan would still fail per-shape."
  fi
fi

if [ "$fail" -eq 0 ]; then
  echo "PASS: eval, Core and VM scaling checks passed."
  exit 0
fi
exit 1
