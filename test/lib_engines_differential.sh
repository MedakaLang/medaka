#!/usr/bin/env bash
# lib_engines_differential.sh — the body of the four-engine differential gate
# (docs/ops/TESTING-DESIGN.md §4.4).
#
# It is run by three registry gates, test/diff_compiler_engines_part{1,2,3}.sh, each a
# thin wrapper that sets ENGINE_PART=<k> and execs this file. The corpus is split
# because no single 4-vCPU runner finishes all of it inside the per-row budget, and a
# gate's `run` cannot carry arguments, so each part has to be its own file. This file
# sits outside the `diff_compiler_*` namespace on purpose: a `diff_compiler_*` pattern
# must resolve to the three parts, never to the parts PLUS the whole corpus again.
#
# ── Parts (ENGINE_PART=<k>, 1 <= k <= ENGINE_PARTS) ─────────────────────────────
# After the rejection-parity exclusion and before ONLY scoping, the corpus is sorted
# by key (LC_ALL=C) and part k keeps the fixtures whose index is k-1 mod ENGINE_PARTS.
# ENGINE_PARTS lives HERE and the wrappers pass only k, so the parts cannot disagree
# about N. Every corpus fixture is therefore in exactly one part, which is what keeps
# the per-key ledger and pin comparison below complete under a split: a ledger row or
# pin is checked by the one part that owns its key. With ENGINE_PART unset the whole
# corpus runs (the developer and CAPTURE entry point). Changing ENGINE_PARTS means
# adding or deleting a wrapper and its registry row; the guard below reds every part
# until the wrapper set matches.
#
# ENGINE_LIST=1 prints the selected fixture keys (after the part and ONLY filters) and
# exits 0 before any oracle check or build — the way to prove the parts cover the
# corpus exactly once.
# Every part run first lists all ENGINE_PARTS selections and exits 1 naming the first
# fixture that is held by two parts or by none, so a broken partition rule reds every
# part before any build.
#
# Medaka owns three independent implementations of its own semantics:
#
#   eval    the tree-walking interpreter   compiler/eval/eval.mdk         (`medaka run`)
#   native  the LLVM backend               compiler/backend/llvm_emit.mdk (`medaka build`)
#   wasm    the WasmGC backend             compiler/backend/wasm_emit.mdk
#
# …and, before this gate, no program in the tree was ever compared across all three.
# The one two-way check that existed (diff_compiler_llvm.sh) diffs the native
# binary's stdout against a `<fixture>.native.golden` FILE (renamed from
# `.eval.golden` by #559 — the name asserted an interpreter capture the file never
# was; every regenerator since the OCaml interpreter was deleted 2026-06-26 replays
# emit->clang->run, i.e. it IS native, comparing native against itself). This gate
# removes that circularity: it runs all three engines LIVE on the same source and
# diffs them against EACH OTHER.  No golden file mediates anything.
#
#   for each fixture f:   eval(f) == native(f) == wasm(f)
#
# Corpus: the UNION of the four emitter corpora PLUS the engines-only corpus —
#
#   test/llvm_fixtures/               untyped, prelude-free
#   test/llvm_fixtures_typed/         real prelude, TYPECHECKS
#   test/wasm/fixtures/               untyped, prelude-free
#   test/wasm/fixtures_typed/         real prelude, TYPECHECKS
#   test/engine_fixtures/             real prelude, ENGINES-ONLY (#530) — consumed by
#                                     NOTHING prelude-free, so it can host a
#                                     prelude-dependent program the four above cannot
#                                     (each of THOSE is also read by a prelude-free probe
#                                     gate). Live differential only; optional value pin.
#   test/llvm_fixtures_modules/*/     MULTI-MODULE programs (#708) — the module arm.
#                                     Each subdir is a program: entry.mdk + imported
#                                     sibling module(s), prelude-free.  The FIRST corpus
#                                     to run cross-module import / re-export / dispatch —
#                                     and the cross-module CTOR-COLLISION class (P0-9) —
#                                     through all three engines at once.  The `$f` fed to
#                                     the worker is the ENTRY file; every arm already uses
#                                     dirname("$f") as its loader root, so no
#                                     module-specific worker code is needed.
#
# (Corpus size is NOT hardcoded here on purpose — each directory's fixture count
# drifts as fixtures are added, and a hand-maintained total rots the moment it
# does. The gate derives and reports the live count itself; read it off a run.)
#
# Before this gate the two backends were validated on essentially disjoint corpora
# (5 basenames in common) — which is exactly why 7 of the 22 known divergences are
# wasm bugs on fixtures only the LLVM corpus ever had.
#
# ⚠️ The two TYPED corpora could not be here until 2026-07-14, and the reason is the
# whole point of that day's change (see "Arms" below).  The gate is a THREE-WAY
# differential, so a fixture must run on ALL THREE arms to be in the corpus at all —
# the corpus is therefore capped by the WEAKEST arm.  The wasm arm used to be the
# prelude-free probe `test/bin/wasm_emit_main` (parse → desugar → annotate → lower →
# emit: NO TYPECHECK, NO PRELUDE), so no fixture that needs the prelude could join,
# and the gate STRUCTURALLY COULD NOT EXPRESS A TYPE-DIRECTED BUG.  It could not have
# caught the record-update miscompile (#38).  Moving the wasm arm onto the shipping
# CLI raised the ceiling; the typed corpora walked in.
#
# The VM arm uses vm_autoprint_main to prepare checked bytecode and mark the
# boundary before module initialization. Its separate engine_vm_divergence.txt
# ledger pins explicit preparation refusals, returned VM faults and execution
# disagreements. Execution
# compares stdout with native/eval, native exit status and runtime error codes,
# and any absolute value pin. Missing phase reports and timeouts fail the gate.
# The VM verdict remains active when the optional Wasm arm is unavailable.
#
# A second VM arm, vmlink, runs each fixture through the shipping CLI,
# `medaka run --engine vm --allow-internal`, with MEDAKA_VM_LINK=require and
# MEDAKA_VM_LINK_REPORT=<file>. That is the only arm on the linked-package path: the
# closed-object arm above links no package, and an oracle cannot link the one embedded in
# `./medaka`. It compares stdout and exit status with the same references (native, eval,
# value pin) and requires the report to say path=linked with libraryFrames=0, so a
# fallback to the closed object reds the gate instead of passing as a closed run. It
# shares the VM ledger, with every row keyed `link:<corpus key>`.
#
# ── Three tiers ───────────────────────────────────────────────────────────────
#   T1  eval == native   over every fixture both engines can run   (no golden)
#   T2  native == wasm   over every fixture both engines can run
#   T3  all three agree                                            (headline)
#
# ── The known-failure ledger (test/engine_divergence.txt) ─────────────────────
# The 22 real divergences and the engine-unavailability cases are NOT skipped.  Each
# is an EXPLICIT ledger entry asserting the CURRENT (wrong) behaviour — rustc's
# `tests/crashes` model.  The gate fails BOTH ways:
#
#   * an un-ledgered disagreement            → FAIL (regression)
#   * a ledgered entry that starts PASSING   → FAIL ("promote it: delete the line")
#
# That second property is the whole point, and a plain skip-list cannot do it.  A
# silent skip is how this suite already lies to itself (docs/ops/TESTING-DESIGN.md §2.3).
# The per-entry diagnosis lives in test/ENGINE-DIVERGENCE.md.
#
# ── The auto-print contract (why there is an `eval_autoprint_main` probe) ──────
# Nearly every fixture in both corpora is a bare VALUE main (`main = 1 + 2`).
# `medaka build` rewrites that to `main = println <e>` (driver/main_autoprint.mdk)
# and the WasmGC emitter mirrors the same auto-print, as `medaka run` does since
# #2413.  The interpreter arm is compiler/entries/eval_autoprint_main.mdk =
# `medaka run`'s load→elaborate→evalModules path PLUS the same auto-print wrap,
# without the CLI's check gate.  Nothing else about the eval path differs from
# `medaka run`'s.
#
# ── Arms ──────────────────────────────────────────────────────────────────────
#   eval    test/bin/eval_autoprint_main <runtime> <core> <f> <dir(f)> <stdlib>
#   native  medaka build              --allow-internal <f> -o <UNIQUE>.bin && <UNIQUE>.bin
#   wasm    medaka build --target wasm --allow-internal <f> -o <UNIQUE>.wasm && node run.js
#
# ⚠️ ALL THREE ARMS ARE NOW THE COMPILER USERS ACTUALLY RUN.  Until 2026-07-14 the wasm
# arm shelled the probe `test/bin/wasm_emit_main`, whose entry (compiler/entries/
# wasm_emit_main.mdk) runs parse → desugar → annotate → lower → emit — NO TYPECHECK and
# NO PRELUDE.  That is a DIFFERENT COMPILER from `medaka build --target wasm`, and the
# consequences were not academic:
#
#   * `println` is an unbound variable on that path, and `.[i]` desugars to the `Index`
#     INTERFACE METHOD, which only resolves on a path that typechecks.  So the probe
#     rejected perfectly good programs, and its error message —
#         "wasm_emit gap — ref-mode: unbound variable 'index'"
#     — READS LIKE A BACKEND DEFECT.  Four fixtures (w7_array_*) were filed and ledgered
#     as `wasm:emitter-gap` on the strength of that wording.  They were never wasm bugs:
#     under `medaka build --target wasm` all four build and agree with native exactly.
#     TWELVE more ledger rows (char_lit, num_pi, num_e, num_int_min/max, uni_to_lower/
#     upper, abort_exit*, where_local_rec, where_sibling_ref, char_unicode) fell the same
#     way when the arm moved.  A gate that tests a configuration users never run will
#     keep filing its own artifacts as compiler bugs.
#     ⚠️ T-22 (2026-07-14, later the same day): the "wasm_emit gap — " prefix quoted above
#     is now GONE from wasm_emit.mdk's unbound-name panic — it asserted a category (backend
#     coverage gap) the emitter cannot verify, which is exactly what laundered these 16
#     fixtures into the ledger in the first place.  The panic now reads e.g. `unbound
#     variable 'index' (not a local, global value, constructor, or known function) [in
#     ...]` — an observation, not a conclusion.  See compiler/ERROR-QUALITY.md.
#
#   * and, per the corpus note above, it capped the corpus at the prelude-free fixtures.
#
# The wasm CLI path needs a COMPILED wasm emitter (MEDAKA_WASM_EMITTER = test/bin/
# wasm_emit_modules_main, built by test/wasm/build_wasm_oracle.sh), exactly as the LLVM
# path needs MEDAKA_EMITTER.  `medaka build --target wasm` runs wasm-tools parse+validate
# itself (build_cmd.mdk:wasmAssemble), so this gate no longer shells wasm-tools directly —
# but wasm-tools must still be on PATH for the CLI to find.
#
# ⚠️ The native arm's `-o` basename MUST be unique per fixture.  build_cmd.mdk derives
# its scratch IR path from the output BASENAME, not the full path
# (`/tmp/medaka_build_<baseOf outPath>.ll`), so N concurrent builds that all write
# `-o <somedir>/bin` fight over `/tmp/medaka_build_bin.ll` and silently produce each
# other's programs.  This gate hit exactly that: a stable-looking 20-vs-8 "backend
# disagreement" that was really one worker's IR linked into another's binary.  The
# unique-basename workaround below stays correct even once build_cmd is fixed.
#
# ── Exit ──────────────────────────────────────────────────────────────────────
#   0  every fixture matches its expected signature (clean, or ledgered-as-known)
#   1  a regression, or a ledgered known-failure that now passes (promote it)
#   2  ONLY for a genuine toolchain absence, worded to match run_gates.sh's
#      LEGIT_SKIP_RE.  A missing test/bin/* oracle exits 2 with a deliberately
#      NON-matching message, so run_gates reclassifies it as FAIL* (phantom skip) —
#      an unbuilt oracle means zero comparisons ran: infra rot, not a skip.
#   The gate never exits 0 having compared nothing (see the ZERO-COMPARISON checks).
#
# Usage:  bash test/lib_engines_differential.sh               # the whole corpus
#         sh test/diff_compiler_engines_part2.sh              # one part, as CI runs it
#         ENGINE_JOBS=8 bash test/lib_engines_differential.sh
#         VM_TIMEOUT=180 bash test/lib_engines_differential.sh  # default: 3 * TIMEOUT
#         VERBOSE=1 bash test/lib_engines_differential.sh    # every fixture's signature
#         bash test/lib_engines_differential.sh --one <fixture>  # one fixture, standalone.
#                                                              # exit 0: no pair of arms that
#                                                              # both ran disagrees, no pin
#                                                              # WRONG. exit 1: a pair disagrees
#                                                              # or a pin is WRONG. exit 2: clang,
#                                                              # native or eval oracle missing, the
#                                                              # eval oracle, native binary or node
#                                                              # runner cannot run, or no pair
#                                                              # of arms both ran. A missing wasm
#                                                              # oracle degrades to off and does not
#                                                              # change the exit code, as on the
#                                                              # main path.
#         CAPTURE=1 bash test/lib_engines_differential.sh    # rewrite the ledger (review the diff!)
#                                                          # (refused under ONLY/CORPUS_GLOB/ENGINE_PART)
#         ENGINE_PART=2 ENGINE_LIST=1 bash test/lib_engines_differential.sh  # part 2's keys
#         ONLY='llvmM/*' bash test/lib_engines_differential.sh   # scope to a SUBSET by corpus key
#                                                              # (CORPUS_GLOB= is an alias) —
#                                                              # runs the real ledger/pin
#                                                              # aggregation over just the
#                                                              # subset; prints a LOUD subset
#                                                              # banner (never a full-run green).
#
# run_gates.sh invokes every gate as `sh <gate>`, and /bin/sh is dash on Debian.  This
# gate needs bash (`${key//\//__}` substitution, `IFS=$'\t' read`), so re-exec under
# bash when we were not started by it.  Without this the gate dies with "Bad
# substitution" and exit 2 — which run_gates would (correctly) call a phantom skip.
[ -n "${BASH_VERSION:-}" ] || exec bash "$0" "$@"
set -u

# CAPTURE rewrites the whole shared ledger from the fixtures compared in THIS run, so
# under a scope (ONLY / CORPUS_GLOB / ENGINE_PART) it would drop every ledger row outside
# the scope. Refuse before any work; exit 1 so run_gates.sh cannot reclassify it as a
# phantom skip.
if [ -n "${CAPTURE:-}" ] && [ -n "${ONLY:-${CORPUS_GLOB:-${ENGINE_PART:-}}}" ]; then
  echo "REFUSED: CAPTURE=1 with ONLY/CORPUS_GLOB/ENGINE_PART would truncate test/engine_divergence.txt to the scoped rows (#1524)." >&2
  echo "         Run CAPTURE=1 over the full corpus (unset ONLY/CORPUS_GLOB/ENGINE_PART), or hand-append the one new row." >&2
  exit 1
fi

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MEDAKA="$ROOT/medaka"
EMITTER="$ROOT/medaka_emitter"
EVALBIN="$ROOT/test/bin/eval_autoprint_main"
# ENGINES_EVAL=on|off: whether the tree-walking interpreter arm runs. The merge-tier
# part wrappers set off: the two VM arms carry the interpreter's place against native
# there, and nightly.yml's engines-eval job runs the whole corpus with it on. Off, the
# eval-dependent fields (en, ew and the eval arm) are blanked on BOTH the observed and
# the ledgered signature, exactly as an unavailable wasm arm blanks its three, so an
# eval-only ledger row reads as known, never as a regression or a promotion.
ENGINES_EVAL="${ENGINES_EVAL:-on}"
case "$ENGINES_EVAL" in
  on|off) ;;
  *) echo "ENGINES_EVAL='$ENGINES_EVAL' is neither on nor off" >&2; exit 1 ;;
esac
VMBIN="${MEDAKA_VM_ORACLE:-$ROOT/test/bin/vm_autoprint_main}"
# The COMPILED wasm emitter the `medaka build --target wasm` CLI path shells out to
# (build_cmd.mdk reads it from $MEDAKA_WASM_EMITTER).  This is the real-prelude modules
# entry — NOT the prelude-free `wasm_emit_main` probe this gate used before 2026-07-14.
WASMBIN="${MEDAKA_WASM_EMITTER:-$ROOT/test/bin/wasm_emit_modules_main}"
RUNTIME="$ROOT/stdlib/runtime.mdk"
CORE="$ROOT/stdlib/core.mdk"
STDLIB="$ROOT/stdlib"
RUNJS="$ROOT/test/wasm/run.js"
LEDGER="$ROOT/test/engine_divergence.txt"
VMLEDGER="${MEDAKA_VM_LEDGER:-$ROOT/test/engine_vm_divergence.txt}"
# ── Absolute value pins (issue #86) ────────────────────────────────────────────
# The differential above only proves the three engines AGREE — a bug where all
# three agree and are all WRONG is invisible to it by construction (SHADOW-
# SEMANTICS S7 guarantees path agreement, so a unanimous-but-wrong answer can
# never surface as a cross-engine disagreement; this is exactly how #50 hid for
# months). test/engine_value_pins/<key>.pin, when present, pins the literal
# expected stdout for that fixture — an assertion independent of any engine.
# See test/engine_value_pins/README.md for format, the incremental-corpus
# rationale, and the deferred ledger-interaction gap (pins are seeded ONLY on
# fixtures with no row in $LEDGER).
PINDIR="$ROOT/test/engine_value_pins"
TIMEOUT="${TIMEOUT:-60}"
# Deep constant-stack VM cases execute tens of millions of recursive calls.
# Give the VM its own bounded deadline alongside the other engine arms.
VM_TIMEOUT="${VM_TIMEOUT:-$((TIMEOUT * 3))}"

# refusal_digest <stderr-file>: CRC and size of the file with the repo root stripped, so a
# pinned refusal does not depend on where the tree is checked out.
refusal_digest() {
  awk -v root="$ROOT/" '{
    while ((i = index($0, root)) != 0) $0 = substr($0, 1, i - 1) substr($0, i + length(root));
    print
  }' "$1" | cksum | awk '{print $1 "-" $2}'
}

# VM results are independent of the legacy three-engine signature. Refusals are
# explicit probe states; an initialization trap or user exit is an execution.
vm_result() {
  local work="$1" eval_state="$2" native_state="$3" vm_exit="$4" native_exit="$5" pin="$6"
  local state vn=na ve=na status=na codes=na native_code vm_code digest
  vm_ok=0; vm_pin=none; vm_compared=0
  state="$(cat "$work/vm.phase" 2>/dev/null || true)"
  vm_phase="$state"
  local termination
  termination="$(cat "$work/vm.termination" 2>/dev/null || true)"
  if [ "$termination" != exited ]; then
    echo "VM oracle did not exit normally (termination '$termination', status $vm_exit)" >&2; return 2
  fi
  case "$state" in
    refused:types|refused:entry|refused:bytecode|failed:runtime)
      if [ "$vm_exit" != 1 ] || [ -s "$work/vm.out" ] || [ ! -s "$work/vm.err" ]; then
        echo "invalid VM failure report ($state, status $vm_exit)" >&2; return 2
      fi
      digest="$(refusal_digest "$work/vm.err")"
      vm_sig="$state:$vm_exit:$digest"
      return 0
      ;;
    execution) ;;
    *) echo "VM oracle did not report execution or an explicit refusal (phase '$state', status $vm_exit)" >&2; return 2 ;;
  esac
  if [ "$native_state" = ran ]; then
    vm_compared=1
    if cmp -s "$work/vm.out" "$work/native.out"; then vn=eq; else vn=ne; fi
    if [ "$vm_exit" = "$native_exit" ]; then status=eq; else status=ne; fi
    native_code="$(sed -n 's/.*runtime error \[\(E-[A-Z0-9-]*\)\].*/\1/p' "$work/native.err" | head -n 1)"
    vm_code="$(sed -n 's/.*runtime error \[\(E-[A-Z0-9-]*\)\].*/\1/p' "$work/vm.err" | head -n 1)"
    if [ "$native_code" = "$vm_code" ]; then codes=eq; else codes=ne; fi
  fi
  if [ "$eval_state" = ran ]; then
    vm_compared=1
    if cmp -s "$work/vm.out" "$work/eval.out"; then ve=eq; else ve=ne; fi
  fi
  if [ -f "$pin" ]; then
    vm_compared=1
    if cmp -s "$work/vm.out" "$pin"; then vm_pin=ok; else vm_pin=wrong; fi
  fi
  if [ "$vm_compared" = 0 ]; then
    echo "executed VM result has no native/eval comparator or absolute value pin" >&2; return 2
  fi
  vm_sig="execution:$vn:$ve:$status:$codes:$vm_exit"
  if [ "$vn" != ne ] && [ "$ve" != ne ] && [ "$status" != ne ] && [ "$codes" != ne ] && [ "$vm_pin" != wrong ]; then
    if [ "$native_state" = ran ] || [ "$vm_exit" = 0 ]; then vm_ok=1; fi
  fi
  return 0
}

# vmlink_result <work> <eval-state> <native-state> <exit> <native-exit> <pin>: the verdict
# of the `medaka run --engine vm` arm. Sets vl_ok, vl_sig, vl_path, vl_pin, vl_compared.
# A refusal before the VM starts leaves no report; a refusal the link reports names
# path=refused. Both pin their normalized stderr. path=closed is never a pass and no
# ledger row can hold it: under MEDAKA_VM_LINK=require a closed run means the link was
# lost, which is the defect this arm exists to catch.
vmlink_result() {
  local work="$1" eval_state="$2" native_state="$3" vl_exit="$4" native_exit="$5" pin="$6"
  local termination report vn=na ve=na status=na codes=na native_code vl_code lf
  vl_ok=0; vl_compared=0; vl_path=none; vl_pin=none; vl_sig=""
  termination="$(cat "$work/vmlink.termination" 2>/dev/null || true)"
  if [ "$termination" != exited ]; then
    echo "vmlink run did not exit normally (termination '$termination', status $vl_exit)" >&2; return 2
  fi
  report="$(cat "$work/vmlink.report" 2>/dev/null || true)"
  [ -n "$report" ] && vl_path="$(printf '%s\n' "$report" | sed -n 's/^path=\([a-z]*\).*/\1/p' | head -n 1)"
  case "$vl_path" in
    none|refused)
      if [ "$vl_exit" = 0 ] || [ -s "$work/vmlink.out" ] || [ ! -s "$work/vmlink.err" ]; then
        echo "invalid vmlink failure report (path '$vl_path', status $vl_exit)" >&2; return 2
      fi
      if [ "$vl_path" = none ]; then vl_sig="refused:run:$vl_exit:$(refusal_digest "$work/vmlink.err")"
      else vl_sig="refused:link:$vl_exit:$(refusal_digest "$work/vmlink.err")"; fi
      return 0
      ;;
    closed) vl_sig="closed:$vl_exit"; return 0 ;;
    linked) ;;
    *) echo "vmlink report names no known path: $report" >&2; return 2 ;;
  esac
  lf="$(printf '%s\n' "$report" | sed -n 's/.* libraryFrames=\([0-9]*\).*/\1/p' | head -n 1)"
  if [ "${lf:-}" != 0 ]; then
    vl_sig="linkfault:libraryFrames=${lf:-unreported}"; return 0
  fi
  if [ "$native_state" = ran ]; then
    vl_compared=1
    if cmp -s "$work/vmlink.out" "$work/native.out"; then vn=eq; else vn=ne; fi
    if [ "$vl_exit" = "$native_exit" ]; then status=eq; else status=ne; fi
    native_code="$(sed -n 's/.*runtime error \[\(E-[A-Z0-9-]*\)\].*/\1/p' "$work/native.err" | head -n 1)"
    vl_code="$(sed -n 's/.*runtime error \[\(E-[A-Z0-9-]*\)\].*/\1/p' "$work/vmlink.err" | head -n 1)"
    if [ "$native_code" = "$vl_code" ]; then codes=eq; else codes=ne; fi
  fi
  if [ "$eval_state" = ran ]; then
    vl_compared=1
    if cmp -s "$work/vmlink.out" "$work/eval.out"; then ve=eq; else ve=ne; fi
  fi
  if [ -f "$pin" ]; then
    vl_compared=1
    if cmp -s "$work/vmlink.out" "$pin"; then vl_pin=ok; else vl_pin=wrong; fi
  fi
  if [ "$vl_compared" = 0 ]; then
    echo "executed vmlink result has no native/eval comparator or absolute value pin" >&2; return 2
  fi
  vl_sig="execution:$vn:$ve:$status:$codes:$vl_exit"
  if [ "$vn" != ne ] && [ "$ve" != ne ] && [ "$status" != ne ] && [ "$codes" != ne ] && [ "$vl_pin" != wrong ]; then
    if [ "$native_state" = ran ] || [ "$vl_exit" = 0 ]; then vl_ok=1; fi
  fi
  return 0
}

check_vm_ledger() {
  [ -f "$1" ] || { echo "missing VM divergence ledger: $1" >&2; return 1; }
  awk '
    FILENAME == ARGV[1] {
      if ($0 ~ /^[[:space:]]*(#|$)/) next;
      if (NF < 4 || $2 !~ /^(execution|refused|failed):/ || ++rows[$1] != 1) {
        print "invalid or duplicate VM ledger row: " $0 > "/dev/stderr"; bad = 1
      }
      next
    }
    NF { keys[$1] = 1 }
    END {
      for (key in rows) {
        corpus_key = key; sub(/^link:/, "", corpus_key)
        if (!(corpus_key in keys)) { print "orphan VM ledger row: " key > "/dev/stderr"; bad = 1 }
      }
      exit bad
    }
  ' "$1" "$2"
}

# These operations also let the native harness tests falsify the real grader
# without compiling a fixture or depending on an optional Wasm toolchain.
if [ "${1:-}" = --vm-verdict ]; then
  shift
  vm_result "$@" || exit 2
  printf '%s\t%s\t%s\n' "$vm_sig" "$vm_ok" "$vm_pin"
  [ "$vm_ok" = 1 ]
  exit $?
fi
if [ "${1:-}" = --vm-ledger-check ]; then
  check_vm_ledger "$2" "$3"
  exit $?
fi

# ── Rejection-parity exclusion (issue #709) ────────────────────────────────────
# A chunk of the corpus made ZERO cross-engine value comparison: prelude-free
# fixtures that REDEFINE a core name, which both shipping backends reject under a
# real `medaka build` (signature na:na:na:* — no two arms both `ran`). They asserted
# nothing about engine AGREEMENT (this gate's whole point), only that the backends
# reject identically — a real property, but a REJECTION one, not a differential one.
# They now live in test/rejection_parity_fixtures.txt and are asserted by
# test/diff_compiler_rejection_parity.sh; this gate EXCLUDES them so its headline
# count reflects fixtures that actually COMPARE across engines. The fixtures stay in
# their corpora (the prelude-free llvm_emit PROBE gates still consume them) — only
# their membership in THIS value differential is removed.
REJECT_MANIFEST="$ROOT/test/rejection_parity_fixtures.txt"

# keyfor <fixture-path> — the corpus-qualified key for a fixture, IDENTICAL to the
# per-worker keying below (factored out so the top-level corpus filter and the worker
# agree byte-for-byte). See the worker's own case block for why each corpus prefix is
# load-bearing (18 basenames collide across corpora as DIFFERENT files).
keyfor() {
  case "$1" in
    */engine_fixtures/*)       echo "engine/$(basename "$1" .mdk)" ;;
    */llvm_fixtures_modules/*) echo "llvmM/$(basename "$(dirname "$1")")" ;;
    */llvm_fixtures_typed/*)   echo "llvmT/$(basename "$1" .mdk)" ;;
    */wasm/fixtures_typed/*)   echo "wasmT/$(basename "$1" .mdk)" ;;
    */llvm_fixtures/*)         echo "llvm/$(basename "$1" .mdk)"  ;;
    */wasm/fixtures/*)         echo "wasm/$(basename "$1" .mdk)"  ;;
    *)                         echo "other/$(basename "$1" .mdk)" ;;
  esac
}

# Portable timeout (no coreutils on mac). A failed exec must not fall through: perl's bare
# exec would continue and exit 0 with no output, which reads as a clean empty result.
run_t() { perl -e 'alarm shift; exec @ARGV or do { print STDERR "run_t: cannot exec $ARGV[0]: $!\n"; exit 127 }' "$@"; }
# Preserve waitpid's signal bit: a user exit 139 is distinct from SIGSEGV.
run_vm_t() {
  perl -e '
    use Time::HiRes qw(time);
    my $timeout = shift; my $report = shift;
    my $start = time;
    my $pid = fork(); defined $pid or die "VM fork: $!\n";
    if (!$pid) { alarm $timeout; exec @ARGV or die "VM exec: $!\n"; }
    waitpid($pid, 0) == $pid or die "VM wait: $!\n";
    my $status = $?; my $signal = $status & 127;
    my @t = times;
    open my $cpu, ">", "$report.cpu" or die "VM cpu report: $!\n";
    printf $cpu "%.2f %.2f\n", $t[2] + $t[3], time - $start;
    close $cpu or die "VM cpu report close: $!\n";
    open my $out, ">", $report or die "VM termination report: $!\n";
    print $out $signal ? "signal:$signal\n" : "exited\n";
    close $out or die "VM termination report close: $!\n";
    exit($signal ? 128 + $signal : $status >> 8);
  ' "$@"
}
if [ "${1:-}" = --vm-process ]; then
  shift
  run_vm_t "$@"
  exit $?
fi
# unrunnable <status> <stdout-file> <stderr-file>: true when an arm could not run its
# program. That covers a file that exists but cannot start (a shebang to a missing
# interpreter, reported by run_t's exec marker), a loader failure (a missing shared
# library), and a missing helper such as perl, which the shell reports with status 127.
# The rule is status 126 or 127 with EMPTY stdout, or the exec marker. It treats a program
# that exits 127 with empty stdout as unrunnable too, so such a program is reported as an
# oracle failure (exit 2), not scored as a result. No corpus fixture exits that way.
unrunnable() {
  [ ! -s "$2" ] && { [ "$1" = 126 ] || [ "$1" = 127 ] || grep -q '^run_t: cannot exec' "$3"; }
}

# Toolchain and oracle preflight. The main path calls this before the fan-out, and every
# `--one` invocation calls it again, because a standalone run never passes through the
# fan-out. Without the per-invocation call, a missing eval oracle runs as an empty result
# and is scored `ran`, which fabricates a cross-engine disagreement.
require_toolchain() {
  # Genuine toolchain absence → exit 2, worded to MATCH run_gates.sh's LEGIT_SKIP_RE.
  command -v clang >/dev/null 2>&1 || { echo "no C compiler (clang) on PATH — skipping the engine gate"; exit 2; }

  # A missing oracle is NOT a legitimate skip: the gate would compare nothing.  Exit 2
  # with a message that deliberately does NOT match LEGIT_SKIP_RE, so run_gates.sh
  # reclassifies it as FAIL* (phantom skip: oracle/binary not built).
  [ -x "$MEDAKA" ]  || { echo "the native compiler was never built (missing $MEDAKA) — run: make medaka"; exit 2; }
  [ "$ENGINES_EVAL" = off ] || [ -x "$EVALBIN" ] || { echo "the eval oracle was never built (missing $EVALBIN) — run: FORCE=1 JOBS=1 sh test/build_oracles.sh --build-one $(basename "$EVALBIN")"; exit 2; }
  [ -x "$VMBIN" ] || { echo "the VM oracle was never built (missing $VMBIN) — run: JOBS=1 sh test/build_oracles.sh --build-one vm_autoprint_main"; exit 2; }
}

# Sets WASM_OK / WASM_OFF_WHY / NODE.  Factored out of the (former) inline preflight
# block so BOTH the normal parallel run and a standalone `--one` invocation (issue
# #448) can compute the same wasm-availability verdict — the parallel run calls this
# once up front and exports the result to every worker; a standalone `--one` call
# (which never goes through that fan-out) calls it for itself, below.
detect_wasm_ok() {
  WASM_OK=1; WASM_OFF_WHY=""
  NODE="${NODE:-node}"
  if ! [ -x "$WASMBIN" ]; then
    WASM_OK=0; WASM_OFF_WHY="test/bin/wasm_emit_modules_main not built (sh test/wasm/build_wasm_oracle.sh)"
  elif ! command -v wasm-tools >/dev/null 2>&1; then
    WASM_OK=0; WASM_OFF_WHY="wasm-tools not on PATH"
  else
    major=$("$NODE" -p 'process.versions.node.split(".")[0]' 2>/dev/null || echo 0)
    if [ "$major" -lt 24 ]; then
      export NVM_DIR="$HOME/.nvm"
      # shellcheck disable=SC1091
      [ -s "$NVM_DIR/nvm.sh" ] && \. "$NVM_DIR/nvm.sh" >/dev/null 2>&1 && nvm use 24 >/dev/null 2>&1 || true
      major=$("$NODE" -p 'process.versions.node.split(".")[0]' 2>/dev/null || echo 0)
    fi
    if [ "$major" -lt 24 ]; then
      WASM_OK=0; WASM_OFF_WHY="Node >= 24 required for finalized WasmGC (have $($NODE --version 2>/dev/null))"
    else
      NODE="$(command -v "$NODE")"
    fi
  fi
}

# ── Per-fixture worker ────────────────────────────────────────────────────────
# Writes key, legacy signature, three tier verdicts, pin verdict, VM signature and verdict.
# signature = "<en>:<nw>:<ew>:<eval>:<native>:<wasm>" — the three PAIRWISE verdicts
# (eq | ne | na) followed by the three arm availabilities (ran | na).  Clean =
# "eq:eq:eq:ran:ran:ran".  Plus <slug>.detail (the three outputs + why an arm is n/a).
if [ "${1:-}" = "--one" ]; then
  f="$2"
  require_toolchain

  # ── Standalone bootstrap (issue #448) ────────────────────────────────────
  # WORKDIR / RESULTDIR / WASM_OK / MEDAKA_EMITTER / MEDAKA_WASM_EMITTER are
  # normally injected into this worker's env ONLY by the xargs fan-out at the
  # bottom of this file (`WORKDIR="$WORK" RESULTDIR="$RESULTS" ... xargs ...
  # bash "$0" --one {}`).  A direct `sh test/lib_engines_differential.sh --one
  # <fixture>` — the whole point of a debug affordance — never goes through
  # that fan-out, so under `set -u` it died at "WORKDIR: unbound variable"
  # (~line 188 pre-fix) before running a single engine.  Detect that case
  # (WORKDIR unset ⇒ we were invoked standalone, not as a fan-out worker) and
  # compute the same sane single-run values the parallel path's preflight
  # would have exported, so the shared per-fixture body below runs identically
  # either way.
  standalone=0
  if [ -z "${WORKDIR:-}" ]; then
    standalone=1
    STANDALONE_TMP="$(mktemp -d)"
    WORKDIR="$STANDALONE_TMP/work"; RESULTDIR="$STANDALONE_TMP/results"
    mkdir -p "$WORKDIR" "$RESULTDIR"
    trap 'rm -rf "$STANDALONE_TMP"' EXIT
    detect_wasm_ok
    [ -x "$EMITTER" ] && export MEDAKA_EMITTER="$EMITTER"
    [ "$WASM_OK" = 1 ] && export MEDAKA_WASM_EMITTER="$WASMBIN"
  fi

  # Key by CORPUS + basename.  18 basenames collide across the four corpora as
  # DIFFERENT files (adt_option, fn_factorial, fn_gcd, fn_tailsum, global_chain,
  # ctor_pap_arity across the two untyped ones; arr_get, str_lit, uni_to_upper, …
  # between llvm_fixtures and its typed sibling; record_update_shared_field between
  # the two typed ones), so a bare basename would silently alias them.
  # NOTE the typed patterns must be tested FIRST: */llvm_fixtures/* does not match
  # llvm_fixtures_typed (the glob needs a literal /llvm_fixtures/), but relying on
  # that is a trap for the next person to add a corpus — be explicit.
  # ⚠️ The MODULE branch (*/llvm_fixtures_modules/*) MUST precede */llvm_fixtures/*:
  # the glob */llvm_fixtures/* needs a literal /llvm_fixtures/ path component and so
  # does NOT match /llvm_fixtures_modules/, but the ordering is load-bearing for the
  # next person who copies a corpus, so be explicit.  A module fixture's `$f` is the
  # program's ENTRY file (always named entry.mdk), so key by the PARENT DIR name — a
  # bare `basename entry.mdk` would collapse all 16 module programs onto one key.
  key="$(keyfor "$f")"
  slug="${key//\//__}"
  W="$WORKDIR/$slug"; mkdir -p "$W"
  : >"$W/eval.out"; : >"$W/native.out"; : >"$W/wasm.out"
  : >"$W/eval.err"; : >"$W/native.err"; : >"$W/wasm.err"
  : >"$W/vm.out"; : >"$W/vm.err"; : >"$W/vmlink.out"; : >"$W/vmlink.err"
  rm -f "$W/vm.phase" "$W/vm.termination" "$W/vmlink.report" "$W/vmlink.termination"

  # -- eval -------------------------------------------------------------------
  # `ran` unless the interpreter raised its own runtime error.  Today ANY internal
  # E-* (E-PANIC / E-STACK-OVERFLOW / E-INDEX-OOB) means the interpreter could not
  # carry the program to completion — it has no `exit` primitive, so a nonzero exit
  # is never a program-level exit.  Each such fixture is ledgered with its reason.
  if [ "$ENGINES_EVAL" = off ]; then
    eva=off
  else
    eva=ran
    eval_rc=0
    run_t "$TIMEOUT" "$EVALBIN" "$RUNTIME" "$CORE" "$f" "$(dirname "$f")" "$STDLIB" \
      >"$W/eval.out" 2>"$W/eval.err" || eval_rc=$?
    # An eval oracle that exists but cannot run passes the -x check in require_toolchain.
    # It writes nothing and would be scored `ran`, which fabricates a disagreement. See
    # `unrunnable` above for the rule.
    if unrunnable "$eval_rc" "$W/eval.out" "$W/eval.err"; then
      echo "the eval oracle cannot be executed (status $eval_rc): $EVALBIN — $(tail -n 1 "$W/eval.err")"
      rm -rf "$W"
      exit 2
    fi
    grep -q 'runtime error \[E-' "$W/eval.err" && eva=na
  fi

  # -- native -----------------------------------------------------------------
  # `ran` = a program was produced and executed, whatever its exit code (the abort_*
  # fixtures legitimately exit nonzero with their stdout already flushed).
  nat=ran
  nrc=na
  if ! run_t "$TIMEOUT" "$MEDAKA" build --allow-internal "$f" -o "$W/$slug.bin" \
        >"$W/native.err" 2>&1; then
    nat=na
  else
    nrc=0
    run_t "$TIMEOUT" "$W/$slug.bin" >"$W/native.out" 2>>"$W/native.err" || nrc=$?
    if unrunnable "$nrc" "$W/native.out" "$W/native.err"; then
      echo "the native binary for $key cannot be executed (status $nrc): $(tail -n 1 "$W/native.err")"
      rm -rf "$W"
      exit 2
    fi
  fi

  # -- wasm -------------------------------------------------------------------
  # THE SHIPPING CLI, exactly as the native arm above — same compiler, same front end,
  # same typecheck; only `--target wasm` differs.  `medaka build --target wasm` emits
  # the WAT (via MEDAKA_WASM_EMITTER) and runs wasm-tools parse+validate itself, so a
  # nonzero exit covers ALL of: front-end rejection, emitter gap, unassemblable WAT,
  # and a module that fails GC validation.  `na` = no module was produced.
  #
  # A module that validates but TRAPS at run counts as `ran` (empty stdout): a trap is
  # a real disagreement with the other engines, not an unavailability.
  #
  # The unique `-o` basename matters here for the same reason it does on the native arm
  # (see the warning above) — and `$slug` is already corpus-qualified, so the four
  # corpora's 18 colliding basenames cannot collide in scratch either.
  wsm=ran
  if [ "$WASM_OK" != 1 ]; then
    wsm=off
  elif ! run_t "$TIMEOUT" "$MEDAKA" build --target wasm --allow-internal "$f" \
        -o "$W/$slug.wasm" >"$W/wasm.err" 2>&1; then
    wsm=na
  else
    wrc=0
    run_t "$TIMEOUT" "$NODE" "$RUNJS" "$W/$slug.wasm" >"$W/wasm.out" 2>>"$W/wasm.err" || wrc=$?
    if unrunnable "$wrc" "$W/wasm.out" "$W/wasm.err"; then
      echo "the node runner for $key cannot be executed (status $wrc): $(tail -n 1 "$W/wasm.err")"
      rm -rf "$W"
      exit 2
    fi
  fi

  # -- VM ---------------------------------------------------------------------
  # Preparation and execution have separate probe states. The execution marker
  # is written before loading the object, which also runs its initializers.
  vrc=0
  run_vm_t "$VM_TIMEOUT" "$W/vm.termination" env MEDAKA_VM_PHASE="$W/vm.phase" "$VMBIN" \
    "$RUNTIME" "$CORE" "$f" "$(dirname "$f")" "$STDLIB" \
    >"$W/vm.out" 2>"$W/vm.err" || vrc=$?
  if unrunnable "$vrc" "$W/vm.out" "$W/vm.err"; then
    echo "the VM oracle cannot be executed (status $vrc): $VMBIN — $(tail -n 1 "$W/vm.err")"
    rm -rf "$W"
    exit 2
  fi
  if ! vm_result "$W" "$eva" "$nat" "$vrc" "$nrc" "$PINDIR/$key.pin"; then
    echo "invalid VM worker result for $key" >&2
    rm -rf "$W"
    exit 1
  fi

  # -- VM, linked package -----------------------------------------------------
  # The shipping CLI. --allow-internal matches the native arm above: the fixtures
  # that use internal externs, which plain `run` refuses. MEDAKA_VM_LINK=require turns any
  # fallback to the closed object into a refusal, and the report file says which path ran.
  # stdin is /dev/null, as for the native binary.
  vlrc=0
  run_vm_t "$VM_TIMEOUT" "$W/vmlink.termination" env MEDAKA_VM_LINK=require \
    MEDAKA_VM_LINK_REPORT="$W/vmlink.report" "$MEDAKA" run --engine vm --allow-internal "$f" \
    >"$W/vmlink.out" 2>"$W/vmlink.err" </dev/null || vlrc=$?
  if unrunnable "$vlrc" "$W/vmlink.out" "$W/vmlink.err"; then
    echo "the vmlink arm cannot be executed (status $vlrc): $MEDAKA — $(tail -n 1 "$W/vmlink.err")"
    rm -rf "$W"
    exit 2
  fi
  if ! vmlink_result "$W" "$eva" "$nat" "$vlrc" "$nrc" "$PINDIR/$key.pin"; then
    echo "invalid vmlink worker result for $key" >&2
    rm -rf "$W"
    exit 1
  fi
  vl_time="$(cat "$W/vmlink.termination.cpu" 2>/dev/null || echo '0.00 0.00')"
  vl_cpu="${vl_time% *}"; vl_wall="${vl_time#* }"

  # -- compare ----------------------------------------------------------------
  # The signature carries all THREE pairwise verdicts, not one collapsed "agree"
  # flag.  That matters: a collapsed flag cannot distinguish "eval disagrees with
  # native" from "only wasm disagrees", so when the wasm arm is unavailable the gate
  # could not soundly decide what to still enforce — and would either drop T1
  # silently or fire spurious regressions.  Six independently-maskable fields fix it.
  #
  #   <en>:<nw>:<ew>:<e>:<n>:<w>     pair ∈ eq | ne | na     arm ∈ ran | na
  #
  # A clean fixture is  eq:eq:eq:ran:ran:ran  (the default for anything un-ledgered).
  pair() {  # pair <armA> <armB> <fileA> <fileB>
    if [ "$1" != ran ] || [ "$2" != ran ]; then echo na
    elif cmp -s "$3" "$4"; then echo eq
    else echo ne; fi
  }
  en=$(pair "$eva" "$nat" "$W/eval.out"   "$W/native.out")
  nw=$(pair "$nat" "$wsm" "$W/native.out" "$W/wasm.out")
  ew=$(pair "$eva" "$wsm" "$W/eval.out"   "$W/wasm.out")

  # tier verdicts (pass/fail/na) for the tallies
  case "$en" in eq) t1=pass ;; ne) t1=fail ;; *) t1=na ;; esac
  case "$nw" in eq) t2=pass ;; ne) t2=fail ;; *) t2=na ;; esac
  t3=na
  if [ "$en" != na ] && [ "$nw" != na ] && [ "$ew" != na ]; then
    t3=pass
    [ "$en" = eq ] && [ "$nw" = eq ] && [ "$ew" = eq ] || t3=fail
  fi

  # -- absolute value pin (issue #86) ------------------------------------------
  # pin_v = "-"        no test/engine_value_pins/$key.pin for this fixture (the
  #                    overwhelming common case today — incremental corpus)
  #         "ok"       a .pin exists and every arm that `ran` matches it exactly
  #         "WRONG:<arms>"  a .pin exists and at least one arm that `ran`
  #                    does NOT match it (comma-joined list of the wrong arms)
  # An arm that did not `ran` is simply not checked — it degrades out, same as
  # the cross-engine pairs above degrade to `na` when an arm is unavailable.
  pin_v="-"
  pinfile="$PINDIR/$key.pin"
  if [ -f "$pinfile" ]; then
    pin_v=ok; wrong=""
    [ "$eva" = ran ] && { cmp -s "$pinfile" "$W/eval.out"   || wrong="${wrong}eval,"; }
    [ "$nat" = ran ] && { cmp -s "$pinfile" "$W/native.out" || wrong="${wrong}native,"; }
    [ "$wsm" = ran ] && { cmp -s "$pinfile" "$W/wasm.out"   || wrong="${wrong}wasm,"; }
    [ "$vm_pin" = wrong ] && wrong="${wrong}vm,"
    [ "$vl_pin" = wrong ] && wrong="${wrong}vmlink,"
    [ -n "$wrong" ] && pin_v="WRONG:${wrong%,}"
  fi

  sig="$en:$nw:$ew:$eva:$nat:$wsm"
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$key" "$sig" "$t1" "$t2" "$t3" "$pin_v" "$vm_sig" "$vm_ok" \
    "$vl_sig" "$vl_ok" "$vl_cpu" "$vl_wall" "$vl_path" > "$RESULTDIR/$slug.sig"

  {
    printf '  eval   [%-3s] %s\n' "$eva" "$(head -c 200 "$W/eval.out"   | tr '\n' '|')"
    printf '  native [%-3s] %s\n' "$nat" "$(head -c 200 "$W/native.out" | tr '\n' '|')"
    printf '  wasm   [%-3s] %s\n' "$wsm" "$(head -c 200 "$W/wasm.out"   | tr '\n' '|')"
    printf '  vm     [%s, exit %s] %s\n' "$vm_phase" "$vrc" "$(head -c 200 "$W/vm.out" | tr '\n' '|')"
    printf '  vm-signature: %s\n' "$vm_sig"
    [ "$vm_ok" = 1 ] || printf '  vm-why: %s\n' "$(head -3 "$W/vm.err" | tr '\n' ' ')"
    printf '  vmlink [path=%s, exit %s] %s\n' "$vl_path" "$vlrc" "$(head -c 200 "$W/vmlink.out" | tr '\n' '|')"
    printf '  vmlink-signature: %s  report: %s\n' "$vl_sig" "$(cat "$W/vmlink.report" 2>/dev/null)"
    [ "$vl_ok" = 1 ] || printf '  vmlink-why: %s\n' "$(head -3 "$W/vmlink.err" | tr '\n' ' ')"
    [ "$eva" = na ] && printf '  eval-why:   %s\n' "$(grep -m1 'runtime error' "$W/eval.err")"
    [ "$nat" = na ] && printf '  native-why: %s\n' "$(head -1 "$W/native.err")"
    # The CLI's wasm failure is a 2-3 line report (`error: <what>` then the tool's own
    # stderr), and the SECOND line is the diagnosis — so print the head, not the tail.
    [ "$wsm" = na ] && printf '  wasm-why:   %s\n' "$(head -3 "$W/wasm.err" | tr '\n' ' ')"
    [ "$pin_v" != - ] && printf '  pin        [%s] %s\n' "$pin_v" "$(head -c 200 "$pinfile" 2>/dev/null | tr '\n' '|')"
  } > "$RESULTDIR/$slug.detail"

  [ -n "${VERBOSE:-}" ] && printf '%-34s %s\n' "$key" "$sig"
  rm -rf "$W"
  # Standalone verdict. The fan-out ignores worker status and reads the .sig files, so
  # the verdict only shapes a direct `--one` call: 2 = no pair of arms both ran, so
  # nothing was compared; 1 = a pair disagrees or a value pin is WRONG; 0 otherwise.
  # On a nonzero exit the signature and per-arm detail go to stdout. The detail file
  # lives in the trapped temp dir, so it cannot be read afterwards, and VERBOSE is not
  # needed. The fan-out's log is left unchanged.
  rc=0; compared=0
  for p in "$en" "$nw" "$ew"; do case "$p" in eq|ne) compared=1 ;; esac; done
  [ "$vm_compared" = 1 ] && compared=1
  [ "$vl_compared" = 1 ] && compared=1
  if [ "$en" = ne ] || [ "$nw" = ne ] || [ "$ew" = ne ]; then rc=1; fi
  [ "$vm_ok" = 1 ] || rc=1
  [ "$vl_ok" = 1 ] || rc=1
  case "$pin_v" in WRONG:*) rc=1 ;; esac
  if [ "$compared" = 0 ]; then
    [ "$standalone" = 1 ] && echo "no pair of arms both ran, nothing compared (key $key)" >&2
    [ "$rc" = 0 ] && rc=2
  fi
  if [ "$standalone" = 1 ] && [ "$rc" != 0 ]; then
    printf '%s  %s  vm=%s  vmlink=%s\n' "$key" "$sig" "$vm_sig" "$vl_sig"
    cat "$RESULTDIR/$slug.detail"
  fi
  exit "$rc"
fi

# All FOUR emitter corpora — the two untyped (prelude-free) and, since the wasm arm
# moved onto the shipping CLI, the two TYPED ones as well — PLUS test/engine_fixtures/
# (#530): a prelude-bearing corpus consumed by NOTHING prelude-free, so it can hold a
# prelude-dependent program (e.g. Float totalOrder) the four emitter corpora structurally
# cannot (each of those is ALSO read by a prelude-FREE probe gate that would redden).
# See the header and test/engine_fixtures/README.md.  It joins the LIVE differential
# only — no golden, no signature capture; an engine_value_pins/engine/<name>.pin (below)
# is the sole per-fixture pinned artifact and it holds the program's OUTPUT VALUE, which
# moves only on a real semantic change, never on an inert prelude edit.
# The MODULE arm (#708): each subdir of test/llvm_fixtures_modules/ is a MULTI-FILE
# program whose ENTRY is entry.mdk plus its imported sibling module file(s).  This is
# the FIRST corpus to run cross-module semantics — import / re-export / cross-module
# dispatch, and the cross-module CONSTRUCTOR-COLLISION class (the P0-9 shape:
# installConsts/findCell last-write-wins across modules) — through all THREE engines
# at once; before this the module corpora were checked pairwise at best
# (eval_modules → two interpreters, no backend; wasm/fixtures_modules → native vs
# wasm, no eval).  The per-fixture worker needs NO module-specific code: it already
# feeds `dirname "$f"` to every arm as the loader root, and `medaka build`/the eval
# probe walk the import graph from the entry's directory — so passing the entry file
# is sufficient.  These fixtures are PRELUDE-FREE (only runtime externs), so the wasm
# arm does not hit the real-prelude point-free-impl WAT gap that GAP-skips
# diff_wasm_modules.sh, and all three engines run cleanly.
MODULE_ENTRIES="$(ls "$ROOT"/test/llvm_fixtures_modules/*/entry.mdk 2>/dev/null)"
CORPUS="$(ls "$ROOT"/test/llvm_fixtures/*.mdk \
             "$ROOT"/test/llvm_fixtures_typed/*.mdk \
             "$ROOT"/test/wasm/fixtures/*.mdk \
             "$ROOT"/test/wasm/fixtures_typed/*.mdk \
             "$ROOT"/test/engine_fixtures/*.mdk 2>/dev/null)"
[ -n "$MODULE_ENTRIES" ] && CORPUS="$CORPUS
$MODULE_ENTRIES"
[ -n "$CORPUS" ] || { echo "the fixture corpus is empty — the gate compared nothing"; exit 2; }

# ── Drop the rejection-parity sub-corpus (issue #709) ─────────────────────────
# Every key in test/rejection_parity_fixtures.txt makes ZERO cross-engine value
# comparison (both backends reject it identically); it is asserted by
# test/diff_compiler_rejection_parity.sh instead. Exclude it here so the headline
# count reflects fixtures that actually compare. The manifest carries no ledger
# rows for these keys either (they were removed alongside this filter), so an
# excluded fixture can never masquerade as a still-known divergence.
if [ -s "$REJECT_MANIFEST" ]; then
  excl="$(grep -vE '^\s*(#|$)' "$REJECT_MANIFEST" 2>/dev/null || true)"
  if [ -n "$excl" ]; then
    CORPUS="$(printf '%s\n' "$CORPUS" | while IFS= read -r p; do
      [ -n "$p" ] || continue
      printf '%s\n' "$excl" | grep -qxF "$(keyfor "$p")" && continue
      printf '%s\n' "$p"
    done)"
    [ -n "$CORPUS" ] || { echo "the rejection-parity filter emptied the corpus — bug in test/rejection_parity_fixtures.txt"; exit 2; }
  fi
fi

# Validate against the full corpus before partitioning or ONLY filtering, so a
# scoped check neither loses other rows nor accepts duplicate or orphaned gaps.
if ! check_vm_ledger "$VMLEDGER" <(printf '%s\n' "$CORPUS" | while IFS= read -r path; do keyfor "$path"; done); then
  exit 1
fi

# ── Parts (see the header): keep sorted-key index k-1 mod ENGINE_PARTS ────────
ENGINE_PARTS=3
PART_TAG=""
if [ -n "${ENGINE_PART:-}" ]; then
  case "$ENGINE_PART" in
    *[!0-9]*) part_ok=0 ;;
    *) part_ok=1 ;;
  esac
  if [ "$part_ok" = 0 ] || [ "$ENGINE_PART" -lt 1 ] || [ "$ENGINE_PART" -gt "$ENGINE_PARTS" ]; then
    echo "ENGINE_PART='$ENGINE_PART' is not an integer in 1..$ENGINE_PARTS" >&2
    exit 1
  fi
  # A missing or extra wrapper would leave a slice of the corpus run by no row, or by
  # two; red every part until the wrapper set is exactly part1..part$ENGINE_PARTS.
  n_wrappers="$(ls "$ROOT"/test/diff_compiler_engines_part*.sh 2>/dev/null | grep -c . || true)"
  k=1
  while [ "$k" -le "$ENGINE_PARTS" ]; do
    [ -f "$ROOT/test/diff_compiler_engines_part$k.sh" ] || n_wrappers=-1
    k=$((k + 1))
  done
  if [ "$n_wrappers" != "$ENGINE_PARTS" ]; then
    echo "ENGINE_PARTS=$ENGINE_PARTS but test/ does not hold exactly test/diff_compiler_engines_part1..$ENGINE_PARTS.sh:" >&2
    ls "$ROOT"/test/diff_compiler_engines_part*.sh >&2 2>/dev/null
    exit 1
  fi
  total_before_part="$(printf '%s\n' "$CORPUS" | grep -c . || true)"
  # The partition rule, in one place: the selection below and the completeness check
  # both call it, so the check proves the rule the parts actually run.
  sorted_corpus="$(printf '%s\n' "$CORPUS" | while IFS= read -r p; do
    [ -n "$p" ] || continue
    printf '%s\t%s\n' "$(keyfor "$p")" "$p"
  done | LC_ALL=C sort -t "$(printf '\t')" -k1,1)"
  part_select() {
    printf '%s\n' "$sorted_corpus" \
      | awk -F'\t' -v n="$ENGINE_PARTS" -v k="$1" '(NR - 1) % n == k - 1 { print $2 }'
  }
  # Completeness: the parts' selections must be pairwise disjoint and their union must
  # equal the unpartitioned list, else some fixture is run by no part (or two). Listing
  # only, so it costs seconds and runs before any oracle check or build.
  all_paths="$(printf '%s\n' "$sorted_corpus" | awk -F'\t' 'NF { print $2 }' | LC_ALL=C sort)"
  seen_paths=""
  k=1
  while [ "$k" -le "$ENGINE_PARTS" ]; do
    this_paths="$(part_select "$k" | LC_ALL=C sort)"
    dup="$(printf '%s\n%s\n' "$seen_paths" "$this_paths" | grep -v '^$' | LC_ALL=C sort | uniq -d | head -n 1 || true)"
    if [ -n "$dup" ]; then
      echo "ENGINE PARTITION NOT DISJOINT: part $k also selects a fixture an earlier part holds: $dup" >&2
      exit 1
    fi
    seen_paths="$(printf '%s\n%s\n' "$seen_paths" "$this_paths" | grep -v '^$' || true)"
    k=$((k + 1))
  done
  missing="$(printf '%s\n' "$seen_paths" | LC_ALL=C sort | LC_ALL=C comm -13 - <(printf '%s\n' "$all_paths") | head -n 1)"
  if [ -n "$missing" ]; then
    echo "ENGINE PARTITION NOT COVERING: no part selects fixture: $missing" >&2
    exit 1
  fi
  CORPUS="$(part_select "$ENGINE_PART")"
  part_n="$(printf '%s\n' "$CORPUS" | grep -c . || true)"
  [ "${part_n:-0}" -gt 0 ] || { echo "part $ENGINE_PART/$ENGINE_PARTS selected no fixture — the gate compared nothing"; exit 2; }
  PART_TAG="PART $ENGINE_PART/$ENGINE_PARTS"
  part_msg="$PART_TAG: $part_n of $total_before_part fixtures (sorted-key index mod $ENGINE_PARTS == $((ENGINE_PART - 1)))"
  if [ -n "${ENGINE_LIST:-}" ]; then echo "$part_msg" >&2; else echo "$part_msg"; fi
fi

# ── Corpus scoping (issue #723): ONLY=<glob> / CORPUS_GLOB=<glob> ─────────────
# Scope the differential to the fixtures whose corpus-qualified KEY matches <glob>
# (a shell glob, e.g. ONLY='llvmM/*' for the whole module arm, ONLY='llvm/adt_*',
# ONLY='wasmT/record_update*'; keys are keyfor()'s output — llvm/… llvmT/… wasm/…
# wasmT/… engine/… llvmM/<dir>).  This turns a 16-fixture module-addition or a
# handful-of-promotions validation from a full ~7-min run into ~30s.  CORPUS_GLOB
# is an accepted alias for ONLY.
#
# The full AGGREGATION below — ledger diff, PROMOTE detection, value pins, and
# every ZERO-COMPARISON guard — STILL runs, over just the subset.  Scoping composes
# with the aggregation; it does NOT route through the `--one` worker, which is the
# xargs worker and skips ledger/pin comparison entirely.
#
# 🚨 #450 silent-narrowing hazard: a scoped run must NEVER be mistakable for a full
# run.  It is a SUBSET, and we say so LOUDLY — a banner naming the glob and the
# subset/total counts BEFORE the run, and a "SUBSET" summary headline + trailing
# reminder AFTER — so a green here can never be read as the whole corpus passing.
# Do NOT trust a scoped green as CI-equivalent; it is an iteration aid, nothing more.
SCOPE_GLOB="${ONLY:-${CORPUS_GLOB:-}}"
total_before_scope=""
if [ -n "$SCOPE_GLOB" ]; then
  total_before_scope="$(printf '%s\n' "$CORPUS" | grep -c . || true)"
  CORPUS="$(printf '%s\n' "$CORPUS" | while IFS= read -r p; do
    [ -n "$p" ] || continue
    case "$(keyfor "$p")" in
      $SCOPE_GLOB) printf '%s\n' "$p" ;;
    esac
  done)"
  scoped_n="$(printf '%s\n' "$CORPUS" | grep -c . || true)"
  if [ -z "$CORPUS" ] || [ "${scoped_n:-0}" -eq 0 ]; then
    echo "ONLY/CORPUS_GLOB='$SCOPE_GLOB' matched no fixture keys — nothing to run." >&2
    echo "  keys look like: llvm/<name>  llvmT/<name>  wasm/<name>  wasmT/<name>  engine/<name>  llvmM/<dir>" >&2
    echo "  (the glob is matched against the corpus KEY, not the file path)." >&2
    exit 2
  fi
  if [ -z "${ENGINE_LIST:-}" ]; then
    echo "██████████████████████████████████████████████████████████████████████"
    echo "██  SCOPED RUN — THIS IS A SUBSET, NOT THE FULL ENGINES GATE          ██"
    echo "██    ONLY / CORPUS_GLOB = '$SCOPE_GLOB'"
    echo "██    running $scoped_n of $total_before_scope comparable fixtures — $((total_before_scope - scoped_n)) NOT run"
    echo "██    A green here does NOT mean the gate passes.  Re-run WITHOUT ONLY= ██"
    echo "██    (the full corpus) before trusting it — #450 silent-narrowing.    ██"
    echo "██████████████████████████████████████████████████████████████████████"
  fi
fi

# ENGINE_LIST: the selected keys, then stop — before any oracle check or build.
if [ -n "${ENGINE_LIST:-}" ]; then
  printf '%s\n' "$CORPUS" | while IFS= read -r p; do
    [ -n "$p" ] && keyfor "$p"
  done
  exit 0
fi

# ── Preflight ─────────────────────────────────────────────────────────────────
require_toolchain

# The wasm arm DEGRADES rather than skipping: with no wasm-tools / Node 24 we still
# run T1 (eval == native), the tier that removes the golden circularity.  Skipping
# the whole gate over an optional third arm would silently drop every live two-engine
# comparison — the exact failure mode docs/ops/TESTING-DESIGN.md §2.3 indicts.
detect_wasm_ok

# ── MEDAKA_REQUIRE_WASM — the degradation is right for a dev box, WRONG for CI ──
#
# Default-off, so a dev box with no wasm toolchain keeps the honest, announced
# degradation above (T1 still gates fully).  CI sets it to 1 on the rows that run these parts:
# the toolchain is GUARANTEED there, so an unavailable wasm arm means the WIRING broke, and
# a wiring break must never again be reported as a green two-engine run (#597).
#
# ⚠️ `exit 1`, NOT `exit 2`.  run_gates.sh:47 carries
#     LEGIT_SKIP_RE='no C compiler|libgc \(bdw-gc\)|not on PATH'
# and this gate's own reason string is "wasm-tools not on PATH" — which MATCHES that
# regex.  An exit 2 would therefore be reclassified at run_gates.sh:101 as a
# LEGITIMATE skip and the shard would stay GREEN — reintroducing the exact silence
# this flag exists to abolish.  exit 1 is an unconditional FAIL.  Verified by hand:
#     echo 'wasm-tools not on PATH' | grep -qE 'no C compiler|libgc \(bdw-gc\)|not on PATH'  -> match
if [ "${MEDAKA_REQUIRE_WASM:-0}" = 1 ] && [ "$WASM_OK" != 1 ]; then
  echo "MEDAKA_REQUIRE_WASM=1 but the wasm arm is unavailable: $WASM_OFF_WHY" >&2
  echo "  CI guarantees wasm-tools + Node 24 + test/bin/wasm_emit_modules_main on the rows that run this gate;" >&2
  echo "  if this fired in CI the toolchain wiring regressed — see the setup-medaka step in .github/workflows/ci.yml." >&2
  exit 1
fi

[ -x "$EMITTER" ] && export MEDAKA_EMITTER="$EMITTER"
# `medaka build --target wasm` reads the compiled wasm emitter from here (build_cmd.mdk);
# without it the CLI falls back to `medaka run`ning the emitter entry, which cannot
# resolve the `args` extern.  Exactly the MEDAKA_EMITTER contract, one target over.
[ "$WASM_OK" = 1 ] && export MEDAKA_WASM_EMITTER="$WASMBIN"

WORK="$(mktemp -d)"; RESULTS="$(mktemp -d)"
trap 'rm -rf "$WORK" "$RESULTS"' EXIT

# CI FAST PATH: precompile runtime/medaka_rt.c ONCE for the whole gate run, then
# point every per-fixture `medaka build` at it via MEDAKA_RT_OBJ. Otherwise each
# of the native builds recompiles the byte-identical runtime from scratch. The COMPILER produces the object (`--emit-rt-obj`) with
# exactly the flags its own link uses, so it can't drift; the inline-vs-prebuilt
# binary is proven byte-identical by test/diff_compiler_rt_obj.sh. Best-effort:
# if the precompile fails we simply don't export it and every build falls back to
# the (unchanged) inline compile. medaka_rt.c can't change mid-run, so a single
# object built at startup has no staleness surface.
RTOBJ="$WORK/medaka_rt.o"
if MEDAKA_ROOT="$ROOT" "$MEDAKA" build --emit-rt-obj "$RTOBJ" >/dev/null 2>&1 && [ -f "$RTOBJ" ]; then
  export MEDAKA_RT_OBJ="$RTOBJ"
fi

# CI FAST PATH #2 (issue #118): the same trick one level up, and a much bigger win.
# The PRELUDE is 88% of a small program's emitted IR (270 of 281 defines on a
# nine-line fixture), and clang -O2 re-optimises all of it on every one of these
# builds. Precompile it ONCE and point every build at it via
# MEDAKA_PRELUDE_OBJ; each build then only compiles its own code plus its
# per-program `@mdk_disp_*` dispatchers. Same discipline as the runtime object
# above: the COMPILER emits it (`--emit-prelude-obj`) with exactly the flags its own
# link uses, so they cannot drift; stdlib/core.mdk can't change mid-run, so a single
# object built at startup has no staleness surface; and it is best-effort — if the
# precompile fails we don't export it and every build falls back to the (unchanged)
# inline path. The two link paths are proven to produce identically-behaving programs
# by test/diff_compiler_prelude_obj.sh.
#
# This gate running ON the fast path is deliberate, and is the strongest validation
# it gets: every fixture × 3 engines, every native arm built against the shared
# prelude.o, differentially compared against eval and wasm. A prelude.o that baked in
# anything program-specific cannot survive that.
PRELUDEOBJ="$WORK/prelude.o"
if MEDAKA_ROOT="$ROOT" MEDAKA_EMITTER="${MEDAKA_EMITTER:-}" \
     "$MEDAKA" build --emit-prelude-obj "$PRELUDEOBJ" >/dev/null 2>&1 && [ -f "$PRELUDEOBJ" ]; then
  export MEDAKA_PRELUDE_OBJ="$PRELUDEOBJ"
fi

n_dispatched="$(printf '%s\n' "$CORPUS" | wc -l | tr -d ' ')"

# Fan-out. NOTE this gate deliberately does NOT honour run_gates.sh's INNER_JOBS
# (which it exports to every gate as $JOBS). Each fixture pays three front ends, a
# clang link and a node run, so the pool width is set by ENGINE_JOBS alone, default
# NCPU/2 (minimum 2) — e.g. ENGINE_JOBS=2 on a shared or loaded box.
NCPU="$(sysctl -n hw.logicalcpu 2>/dev/null || nproc 2>/dev/null || echo 4)"
JOBS="${ENGINE_JOBS:-$(( NCPU / 2 ))}"
[ "${JOBS:-0}" -ge 2 ] 2>/dev/null || JOBS=2
printf '%s\n' "$CORPUS" \
  | MEDAKA="$MEDAKA" EVALBIN="$EVALBIN" WASMBIN="$WASMBIN" RUNTIME="$RUNTIME" CORE="$CORE" \
    STDLIB="$STDLIB" RUNJS="$RUNJS" NODE="$NODE" TIMEOUT="$TIMEOUT" VM_TIMEOUT="$VM_TIMEOUT" VERBOSE="${VERBOSE:-}" \
    WASM_OK="$WASM_OK" ENGINES_EVAL="$ENGINES_EVAL" MEDAKA_EMITTER="${MEDAKA_EMITTER:-}" \
    MEDAKA_WASM_EMITTER="${MEDAKA_WASM_EMITTER:-}" \
    MEDAKA_RT_OBJ="${MEDAKA_RT_OBJ:-}" \
    MEDAKA_PRELUDE_OBJ="${MEDAKA_PRELUDE_OBJ:-}" \
    WORKDIR="$WORK" RESULTDIR="$RESULTS" \
    xargs -P "$JOBS" -I{} bash "$0" --one {}

cat "$RESULTS"/*.sig 2>/dev/null | sort > "$WORK/all.tsv"
compared=$(wc -l < "$WORK/all.tsv" | tr -d ' ')
[ "$compared" -gt 0 ] || { echo "ZERO-COMPARISON: not one fixture produced a result — the gate did not run"; exit 2; }

# Completeness check (issue #448 follow-up, same shape as #637's fix to the sibling
# xargs -P aggregation gates): a worker killed mid-run under xargs -P (the
# documented xargs -P-pool-killed hazard on this box) writes no .sig file at all,
# so it would otherwise vanish from EVERY tally below — a silently-shrunk "green"
# run reporting fewer comparisons than were actually dispatched, never announcing
# it ran less than the full corpus. N == 0 dispatched can't reach here (the CORPUS
# emptiness check above already exits first), but the formula is safe for it too.
if [ "$compared" -ne "$n_dispatched" ]; then
  missing=$((n_dispatched - compared))
  echo "FAIL: $missing of $n_dispatched workers produced no result — a worker died/was killed; this run is INCOMPLETE, not green."
  exit 1
fi

# ── CAPTURE: rewrite the ledger from the observed signatures ──────────────────
# Emits a line only for a fixture that is NOT clean.  The category+reason text is
# carried over from the existing ledger where the key survives; a NEW divergence gets
# a literal TODO a human must fill in, so a fresh bug can never slip in wearing a
# plausible-looking excuse it inherited from its neighbours.
if [ -n "${CAPTURE:-}" ] && [ "$ENGINES_EVAL" = off ]; then
  echo "CAPTURE=1 needs every arm: rerun with ENGINES_EVAL=on" >&2
  exit 1
fi
if [ -n "${CAPTURE:-}" ]; then
  {
    sed -n '1,/^# Regenerate with CAPTURE=1/p' "$LEDGER" 2>/dev/null
    echo
    while IFS=$'\t' read -r key sig _t1 _t2 _t3; do
      [ "$sig" = "eq:eq:eq:ran:ran:ran" ] && continue
      old="$(awk -v k="$key" '$1==k { for (i=3;i<=NF;i++) printf "%s%s", $i, (i<NF?" ":"") }' "$LEDGER" 2>/dev/null | head -1)"
      [ -n "$old" ] || old="TODO TODO-diagnose-this-new-divergence"
      printf '%-34s %-26s %s\n' "$key" "$sig" "$old"
    done < "$WORK/all.tsv"
  } > "$LEDGER.new"
  mv "$LEDGER.new" "$LEDGER"
  echo "captured $LEDGER — REVIEW THE DIFF, and replace any TODO with a real diagnosis"
fi

# ── Compare each fixture's signature against the ledger ───────────────────────
# expected(key) = the ledger's signature, else "agree:ran:ran:ran" (i.e. clean).
regress=0; promote=0; clean=0; known=0; unverified=0; pinfail=0
vmclean=0; vmknown=0; vmregress=0; vmpromote=0
vlclean=0; vlknown=0; vlregress=0; vlpromote=0; vllinked=0
# An arm that is off blanks the fields that depend on it, on both sides: wasm the
# three of nw, ew, w; eval the three of en, ew, e. What survives still gates fully.
mask() {
  echo "$1" | awk -F: -v w="$WASM_OK" -v e="$ENGINES_EVAL" '{
    if (w != 1) { $2 = "-"; $3 = "-"; $6 = "-" }
    if (e == "off") { $1 = "-"; $3 = "-"; $4 = "-" }
    print $1":"$2":"$3":"$4":"$5":"$6
  }'
}
CLEAN="$(mask "eq:eq:eq:ran:ran:ran")"
: >"$WORK/regress.txt"; : >"$WORK/promote.txt"; : >"$WORK/pinfail.txt"
: >"$WORK/vm-regress.txt"; : >"$WORK/vm-promote.txt"
: >"$WORK/vl-regress.txt"; : >"$WORK/vl-promote.txt"

while IFS=$'\t' read -r key sig t1 t2 t3 pin_v vm_sig vm_ok vl_sig vl_ok _vl_cpu _vl_wall vl_path; do
  exp="$(awk -v k="$key" '$1==k {print $2}' "$LEDGER" 2>/dev/null | head -1)"
  led=1; [ -n "$exp" ] || { exp="eq:eq:eq:ran:ran:ran"; led=0; }

  # An arm that is off → blank its dependent fields on BOTH sides (`mask` above).
  # What survives still gates fully and soundly: no silent drop, no spurious regression.
  if [ "$WASM_OK" != 1 ] || [ "$ENGINES_EVAL" = off ]; then
    sig="$(mask "$sig")"
    exp="$(mask "$exp")"
  fi
  [ "$WASM_OK" = 1 ] || unverified=$((unverified+1))

  if [ "$sig" = "$exp" ]; then
    if [ "$led" = 1 ]; then known=$((known+1)); else clean=$((clean+1)); fi
  elif [ "$led" = 1 ] && [ "$sig" = "$CLEAN" ]; then
    promote=$((promote+1))
    printf 'PROMOTE  %s\n  ledger asserts: %s\n  actual now:     %s   ← it PASSES\n  → delete its line from test/engine_divergence.txt (and note the fix in test/ENGINE-DIVERGENCE.md)\n\n' \
      "$key" "$exp" "$sig" >> "$WORK/promote.txt"
  else
    regress=$((regress+1))
    { printf 'REGRESS  %s\n  expected: %s\n  actual:   %s\n' "$key" "$exp" "$sig"
      cat "$RESULTS/${key//\//__}.detail" 2>/dev/null
      echo; } >> "$WORK/regress.txt"
  fi

  vm_expected="$(awk -v k="$key" '$1==k {print $2}' "$VMLEDGER")"
  if [ -n "$vm_expected" ] && [ "$vm_ok" = 1 ]; then
    vmpromote=$((vmpromote + 1))
    printf 'VM PROMOTE %s\n  ledger: %s\n  actual: %s\n  Remove the resolved row from test/engine_vm_divergence.txt.\n\n' \
      "$key" "$vm_expected" "$vm_sig" >> "$WORK/vm-promote.txt"
  elif [ -n "$vm_expected" ] && [ "$vm_expected" = "$vm_sig" ]; then
    vmknown=$((vmknown + 1))
  elif [ -z "$vm_expected" ] && [ "$vm_ok" = 1 ]; then
    vmclean=$((vmclean + 1))
  else
    vmregress=$((vmregress + 1))
    {
      printf 'VM REGRESS %s\n  expected: %s\n  actual:   %s\n' "$key" "${vm_expected:-agreement with available references and exit status}" "$vm_sig"
      cat "$RESULTS/${key//\//__}.detail"
      echo
    } >> "$WORK/vm-regress.txt"
  fi

  [ "$vl_path" = linked ] && vllinked=$((vllinked + 1))
  vl_expected="$(awk -v k="link:$key" '$1==k {print $2}' "$VMLEDGER")"
  if [ -n "$vl_expected" ] && [ "$vl_ok" = 1 ]; then
    vlpromote=$((vlpromote + 1))
    printf 'VMLINK PROMOTE %s\n  ledger: %s\n  actual: %s\n  Remove the resolved row link:%s from test/engine_vm_divergence.txt.\n\n' \
      "$key" "$vl_expected" "$vl_sig" "$key" >> "$WORK/vl-promote.txt"
  elif [ -n "$vl_expected" ] && [ "$vl_expected" = "$vl_sig" ]; then
    vlknown=$((vlknown + 1))
  elif [ -z "$vl_expected" ] && [ "$vl_ok" = 1 ]; then
    vlclean=$((vlclean + 1))
  else
    vlregress=$((vlregress + 1))
    {
      printf 'VMLINK REGRESS %s\n  expected: %s\n  actual:   %s\n' "$key" "${vl_expected:-path=linked, libraryFrames=0 and agreement with available references and exit status}" "$vl_sig"
      cat "$RESULTS/${key//\//__}.detail"
      echo
    } >> "$WORK/vl-regress.txt"
  fi

  # -- absolute value pin (issue #86) ------------------------------------------
  # Independent of the agree/disagree signature above: a PINFAIL fires even when
  # sig==exp==eq:eq:eq (all engines agreeing but disagreeing with the pin is
  # exactly what a pin exists to catch — the whole point per #86).
  case "$pin_v" in
    WRONG:*)
      pinfail=$((pinfail+1))
      { printf 'PINFAIL  %s\n  pin file: test/engine_value_pins/%s.pin\n  expected: %s\n  wrong on: %s\n' \
          "$key" "$key" "$(cat "$PINDIR/$key.pin" 2>/dev/null | tr '\n' '|')" "${pin_v#WRONG:}"
        cat "$RESULTS/${key//\//__}.detail" 2>/dev/null
        echo; } >> "$WORK/pinfail.txt"
      ;;
  esac
done < "$WORK/all.tsv"

tier() { awk -F'\t' -v c="$1" -v v="$2" '$c==v' "$WORK/all.tsv" | wc -l | tr -d ' '; }
t1p=$(tier 3 pass); t1f=$(tier 3 fail); t1n=$(tier 3 na)
t2p=$(tier 4 pass); t2f=$(tier 4 fail); t2n=$(tier 4 na)
t3p=$(tier 5 pass); t3f=$(tier 5 fail); t3n=$(tier 5 na)

echo
echo "══════════════════════════════════════════════════════════════════════"
if [ -n "$SCOPE_GLOB" ]; then
  echo " 4-ENGINE DIFFERENTIAL ${PART_TAG:+$PART_TAG }— ⚠️ SUBSET $compared of ${total_before_scope:-?} fixtures  [ONLY='$SCOPE_GLOB'] ⚠️"
elif [ -n "$PART_TAG" ]; then
  echo " 4-ENGINE DIFFERENTIAL $PART_TAG — $compared of $total_before_part fixtures (llvm ∪ llvm_typed ∪ wasm ∪ wasm_typed ∪ engine ∪ llvm_modules)"
else
  echo " 4-ENGINE DIFFERENTIAL — $compared fixtures (llvm ∪ llvm_typed ∪ wasm ∪ wasm_typed ∪ engine ∪ llvm_modules)"
fi
echo "══════════════════════════════════════════════════════════════════════"
if [ "$ENGINES_EVAL" = on ]; then
  printf ' T1  eval   == native   %4d agree  %3d differ  %3d n/a\n' "$t1p" "$t1f" "$t1n"
else
  printf ' T1  eval   == native   NOT RUN — ENGINES_EVAL=off (nightly.yml runs the eval arm)\n'
fi
if [ "$WASM_OK" = 1 ] && [ "$ENGINES_EVAL" = off ]; then
  printf ' T2  native == wasm     %4d agree  %3d differ  %3d n/a\n' "$t2p" "$t2f" "$t2n"
  printf ' T3  all three agree    NOT RUN — the eval arm is off\n'
elif [ "$WASM_OK" = 1 ]; then
  printf ' T2  native == wasm     %4d agree  %3d differ  %3d n/a\n' "$t2p" "$t2f" "$t2n"
  printf ' T3  all three agree    %4d agree  %3d differ  %3d n/a\n' "$t3p" "$t3f" "$t3n"
else
  printf ' T2  native == wasm     NOT RUN — %s\n' "$WASM_OFF_WHY"
  printf ' T3  all three agree    NOT RUN — wasm arm unavailable (T1 still gates)\n'
fi
echo "──────────────────────────────────────────────────────────────────────"
printf ' clean                  %4d\n' "$clean"
printf ' known (ledgered)       %4d   test/engine_divergence.txt\n' "$known"
printf ' REGRESSIONS            %4d\n' "$regress"
printf ' PROMOTIONS (now pass)  %4d\n' "$promote"
printf ' PINFAIL (value pins)   %4d   test/engine_value_pins/\n' "$pinfail"
printf ' VM clean              %4d\n' "$vmclean"
printf ' VM known (ledgered)   %4d   test/engine_vm_divergence.txt\n' "$vmknown"
printf ' VM REGRESSIONS        %4d\n' "$vmregress"
printf ' VM PROMOTIONS         %4d\n' "$vmpromote"
printf ' VMLINK clean          %4d   (path=linked on %d of %d)\n' "$vlclean" "$vllinked" "$compared"
printf ' VMLINK known (ledgered) %2d   test/engine_vm_divergence.txt, link: rows\n' "$vlknown"
printf ' VMLINK REGRESSIONS    %4d\n' "$vlregress"
printf ' VMLINK PROMOTIONS     %4d\n' "$vlpromote"
# CPU seconds the vmlink arm spent per fixture (user+sys of the run, children included),
# overall and per corpus, and the fixtures over 20 s CPU or wall.
awk -F'\t' '{
    split($1, k, "/"); c = k[1]; cpu = $11 + 0; n[c]++; t[c] += cpu; N++; T += cpu; W += $12
    if (cpu > m[c]) m[c] = cpu
    if (cpu > M) M = cpu
    if (cpu > 20 || $12 + 0 > 20) slow = slow sprintf("    %s  cpu %.2f s  wall %.2f s\n", $1, cpu, $12)
  } END {
    printf " VMLINK cpu s/fixture  mean %.2f  max %.2f  total %.1f  (%d fixtures; wall total %.1f s)\n", T / N, M, T, N, W
    for (c in n) printf "   %-6s n=%-4d mean %.2f  max %.2f  total %.1f\n", c, n[c], t[c] / n[c], m[c], t[c]
    printf " VMLINK fixtures over 20 s (cpu or wall):%s\n", slow == "" ? " none" : "\n" slow
  }' "$WORK/all.tsv"
echo "══════════════════════════════════════════════════════════════════════"

[ "$regress" -gt 0 ] && { echo; cat "$WORK/regress.txt"; }
[ "$vmregress" -gt 0 ] && { echo; cat "$WORK/vm-regress.txt"; }
[ "$vmpromote" -gt 0 ] && { echo; cat "$WORK/vm-promote.txt"; }
[ "$vlregress" -gt 0 ] && { echo; cat "$WORK/vl-regress.txt"; }
[ "$vlpromote" -gt 0 ] && { echo; cat "$WORK/vl-promote.txt"; }
if [ "$promote" -gt 0 ]; then
  echo
  cat "$WORK/promote.txt"
  echo "A known-failure entry started PASSING.  That is good news and a HARD FAIL:"
  echo "the ledger must be promoted, or the fix will silently rot back later."
fi
if [ "$pinfail" -gt 0 ]; then
  echo
  cat "$WORK/pinfail.txt"
  echo "An absolute value pin does not match live output — ALL FOUR ENGINES MAY"
  echo "STILL AGREE (a cross-engine PASS does not imply a PINFAIL here is spurious):"
  echo "that unanimous-but-wrong shape is exactly what test/engine_value_pins/ exists"
  echo "to catch.  Fix the engine(s), or if the pin itself was wrong, fix the pin —"
  echo "either way, HARD FAIL."
fi

# Never report success having compared nothing.
if [ "$t1p" -eq 0 ] && [ "$t2p" -eq 0 ] && [ "$vmclean" -eq 0 ]; then
  echo "ZERO-COMPARISON: no tier made a single passing comparison — the gate did not run"
  exit 1
fi

# The vmlink arm must itself have passed a fixture, else a broken link path reads green
# off the other arms alone.
if [ "$vlclean" -eq 0 ]; then
  echo "ZERO-COMPARISON: the vmlink arm passed no fixture — the linked-package path was not exercised"
  exit 1
fi

# ── The same lie, one level down (#597) ───────────────────────────────────────
# An empty corpus satisfies every check above vacuously: zero fixtures means zero
# REGRESS, zero PROMOTE, zero PINFAIL — a green report about nothing.
if [ "$compared" -eq 0 ]; then
  echo "ZERO-CORPUS: not a single fixture was enumerated — the gate compared nothing" >&2
  exit 1
fi

# And under REQUIRE_WASM, WASM_OK=1 only proves the TOOLCHAIN is present, not that the
# wasm arm ever ran over a fixture.  A corpus-selection bug that fed T2 zero fixtures
# would otherwise report a green "T2 native == wasm  0 agree  0 differ" — the wiring
# check passing while the comparison it guards never happened.
if [ "${MEDAKA_REQUIRE_WASM:-0}" = 1 ] && [ "$((t2p + t2f))" -eq 0 ]; then
  echo "MEDAKA_REQUIRE_WASM=1 and the wasm toolchain is present, but T2 (native == wasm)" >&2
  echo "  ran over ZERO fixtures ($t2p agree / $t2f differ / $t2n n/a of $compared) — a" >&2
  echo "  corpus-selection bug, not a green run." >&2
  exit 1
fi

# Last word on a scoped run: repeat the SUBSET warning so a green tail can never
# be mistaken for a full-gate pass (#450), even when only the summary is skimmed.
if [ -n "$SCOPE_GLOB" ]; then
  echo
  echo "⚠️  SUBSET RUN — only $compared of ${total_before_scope:-?} fixtures ran (ONLY='$SCOPE_GLOB')."
  echo "⚠️  This is NOT a full engines-gate pass. Re-run WITHOUT ONLY= before trusting green."
fi

[ "$regress" -eq 0 ] && [ "$promote" -eq 0 ] && [ "$pinfail" -eq 0 ] && [ "$vmregress" -eq 0 ] && [ "$vmpromote" -eq 0 ] \
  && [ "$vlregress" -eq 0 ] && [ "$vlpromote" -eq 0 ]
