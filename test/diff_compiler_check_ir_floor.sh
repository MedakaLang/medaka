#!/bin/sh
# shell-because: instrumentation — valgrind/cachegrind/wall-clock instrumentation plus statistics; wrap gains nothing
# diff_compiler_check_ir_floor.sh — the constant-factor floor gate in the perf suite:
# a deterministic cachegrind-`Ir` ABSOLUTE CEILING per CLI verb on a hello-world
# workload. Introduced by S-5-floor-ratchet (epic #2036 Wave 2) covering `check` only;
# widened to `check`/`build`/`run`/`test` by S-verb-ir-ceilings (#2332, sprint 10
# "hold-the-gains"). The gate NAME is deliberately unchanged (`check_ir_floor`) so the
# registry row, shard assignment and CI plumbing stay put — read it as "the check-in
# floor gate", not "the `check`-verb floor gate".
#
# Companion to test/perf_baseline.sh, which MEASURES these same cachegrind Ir numbers
# every run but is deliberately assertion-free (test/CI-COVERAGE-TOOLS.txt) — nothing
# there fails when a constant factor a sprint spent effort removing silently comes back.
# This gate is the assertion half.
#
# WHY AN ABSOLUTE CEILING IS SOUND HERE (same argument as diff_compiler_ir_size.sh's
# header): cachegrind Ir for a fixed program on a fixed binary is DETERMINISTIC — it
# counts retired instructions, not wall-clock, so it carries none of a timer's OS-jitter
# noise. Each hello-world run is cheap (~2-3s of valgrind emulation, not a scaling
# sweep), so this is FOUR Cachegrind points, not a ladder — see
# diff_compiler_ir_scaling.sh / diff_compiler_stage_ir_scaling.sh /
# diff_compiler_perf_scaling.sh for the ratio-graded ladders this gate deliberately does
# NOT try to be.
#
# ⚠️ diff_compiler_stage_ir_scaling.sh refuses a whole-process `build` Ir arm because
# fixed process cost DILUTES a RATIO. That refusal does not transfer here: an ABSOLUTE
# ceiling is only made MORE stable by fixed cost, not less.
#
# WHAT THIS GATE IS NOT: it does not assert anything about per-verb WALL-CLOCK targets
# (a separate, separately-reviewed proposal) — this is a different metric (Ir, not
# wall-clock), derived from measurements taken on this tree.
#
# WORKLOAD SCOPE: hello-world only. A `gzip/` project-workload arm was measured and
# deliberately NOT added (S-verb-ir-ceilings): one project-workload cachegrind run costs
# 8.6s (`check`) to 11.0s (`build`) against ~2-3s for a hello run, so four project arms
# would take this gate from ~11s to ~50s and out of its registered `cost = "cheap"`
# merge-tier class. The project-scale Ir signal lives in the ratio ladders above and in
# compiler/PERF-BASELINE.md's `## Table`. This is a known, stated gap, not an oversight.
#
# CEILING DERIVATION (measured on the sprint-10 box, same method as test/perf_baseline.sh's
# `ir_of`: `valgrind --tool=cachegrind --cache-sim=no --branch-sim=no`, with
# GC_INITIAL_HEAP_SIZE pinned to 1GiB; two back-to-back runs per verb, on
# test/native_cli_fixtures/run/hello.mdk, at sprint/hold-the-gains base 696450f05):
#
#   verb    run 1        run 2        spread    CEIL (= measured x1.20, rounded up to 5M)
#   check   608,364,935  608,364,935  0.000%    735,000,000
#   build   432,798,160  432,798,346  0.00004%  520,000,000
#   run     650,931,402  650,931,287  0.00002%  785,000,000
#   test    417,591,437  417,591,437  0.000%    505,000,000
#
# The 20% headroom convention is inherited unchanged from this gate's original `check`
# arm: enough to absorb legitimate prelude/typecheck/emit drift across future slices
# without flaking, while still catching the multi-tens-of-percent constant-factor
# regression class the perf epic exists to prevent. For scale, the pre-fix `check` figure
# this gate was born to catch (~1,382,929,374 Ir at b6d029cd) is +88% over its ceiling.
#
# Note that these four numbers are all LOWER than compiler/PERF-BASELINE.md's `## Table`
# (regenerated 49cf34646, 2026-08-31: check 625M, build 621M, run 845M, test 606M). The
# `## Table` predates an unrelated `test-vehicle-floor` sprint merging into main; the
# numbers here are the freshly measured ones for THIS tree and are what the ceilings are
# derived from. Neither set is wrong; they describe different trees.
#
# WHY EACH ARM EARNS ITS PLACE:
#   check  — front-door load+resolve+typecheck+policy cost; the original arm.
#   build  — adds Core IR lowering and LLVM emission. Cachegrind does NOT trace the
#            forked `clang` child, so this Ir is the compiler's OWN cost, not clang's.
#   run    — the eval engine's cost; the only arm that grades compiler/eval/eval.mdk's
#            interpreter, which `check` and `build` never enter.
#   test   — the doctest/property driver's load+scan path (hello has no doctests, so this
#            arm grades the FIXED cost of getting to "no doctests found", which is
#            exactly the constant factor this gate is about).
#
# Usage:  sh test/diff_compiler_check_ir_floor.sh
#         CHECK_IR_CEIL=<n> sh test/diff_compiler_check_ir_floor.sh   # per-verb override
#         BUILD_IR_CEIL / RUN_IR_CEIL / TEST_IR_CEIL                  # ... for testing
#         LINT_IR_CEIL / CHECKPOLICY_IR_CEIL                          # the two workload cells
# Exit:   0 every measured Ir is at or under its ceiling
#         1 any verb over ceiling, or the harness could not measure something (never a
#           silent no-op)
#         2 native medaka/emitter/valgrind not available (opt-in skip, same as the other
#           cachegrind-based gates)
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MEDAKA="$ROOT/medaka"
EMITTER="${MEDAKA_EMITTER:-$ROOT/medaka_emitter}"
HELLO_FILE="$ROOT/test/native_cli_fixtures/run/hello.mdk"

[ -x "$MEDAKA" ]  || { echo "build native first: make medaka (missing $MEDAKA)"; exit 2; }
[ -x "$EMITTER" ] || { echo "build native first: make medaka (missing $EMITTER)"; exit 2; }
[ -f "$HELLO_FILE" ] || { echo "missing fixture: $HELLO_FILE"; exit 2; }
command -v valgrind >/dev/null 2>&1 || { echo "no valgrind on PATH — required for the Ir co-metric"; exit 2; }

export MEDAKA_ROOT="$ROOT" MEDAKA_EMITTER="$EMITTER"

# CEILINGS — see the derivation table above. Each is ~20% over a value measured on this
# tree. Do NOT quietly bump one if it starts failing — re-measure, understand what
# regrew, and only then adjust WITH a comment (same discipline as
# diff_compiler_ir_size.sh).
# RE-DERIVED 2026-09-02 (effects-lane PR #2491, on top of main dda57d221), same method
# (cachegrind, GC_INITIAL_HEAP_SIZE pinned to 1GiB, hello.mdk), one run per verb:
#
#   verb    main dda57d221   this tree       CEIL (= measured x1.20, rounded up to 5M)
#   check   706,374,377      729,831,411     880,000,000
#   build   (not re-run)     512,703,259     615,000,000
#   run     763,641,635      788,736,518     950,000,000
#   test    (not re-run)     495,239,502     595,000,000
#
# main had already drifted to within 4% of the sprint-10 `check` ceiling (608M -> 706M)
# and within 1.5% of the `build` one, and the CI runner measures ~10M Ir above this box,
# so the PR's +3.3% tipped `check`/`run` over. That +3.3% was split by cross-loading the
# PR binary against main's stdlib: 11M is the prelude growing by the `Deferred*` family
# (proportional to prelude size); the rest is declaration-time passes the PR added
# (declared-kind checks, the polarity seed, the D-3 detector — the detector's
# every-impl-method row pairing now exits early when the interface has no index-only
# effect variable, which is what brought the local figure back under the old ceiling).
# The 20% convention is re-applied to the fresh measurement.
# RE-DERIVED 2026-09-08 (#2705 M2 phase 2, branch `typecheck-rearch-2`), same method,
# one run per verb on this box and on the CI runner (run 34293665669):
#
#   verb    base 2a0a1e0f3   this box        CI runner       CEIL (= CI x1.20, up to 5M)
#   check   ~730,000,000     1,034,339,075   1,048,007,588   1,260,000,000
#   build   ~513,000,000       667,610,759     675,259,197     815,000,000
#   run     ~789,000,000     1,094,363,945   1,108,871,552   1,335,000,000
#   test    ~495,000,000       650,104,879     658,142,405     790,000,000
#
# What regrew is ONE thing, understood and owned, not creep: every Module-arm driver
# now marks and SOLVES (#2705 — `check` runs the same mark pre-pass, impl-body
# inference and graph-end resolver drain that only `elaborateModules` ran before), and
# on a hello-world that is the once-per-process cost of solving the PRELUDE: ~+300M Ir
# on `check`/`run` (the check pass), ~+160M on `build`/`test`.  It is the cold cell of
# ruling 7's measurement (SA-10a item 11: +62% cold, +20% warm on the memo path), and
# #2719 (a per-binding solve memo) is the unit that brings it back down — when it
# lands, re-derive these four DOWN with it rather than leaving the headroom.  The 20%
# convention is applied to the CI figure, which this gate is graded on.
# RE-DERIVED (S-hold-the-gains, #2848, sprint/emit-less-ir base 7dee7cd49), same method,
# two back-to-back runs per verb on this box (no CI-runner figure available to this
# slice, so the local box figure stands in for it, same as the pre-#2705 derivations):
#
#   verb    run 1        run 2        spread     CEIL (= measured x1.20, up to 5M)
#   check   892,675,492  892,671,872  0.0004%    1,075,000,000
#   build   578,604,169  578,604,816  0.0001%      695,000,000
#   run     630,247,976  630,248,593  0.0001%      760,000,000
#   test    563,378,538  563,378,538  0.000%        680,000,000
#
# All four fell from the #2705 M2 ceilings above: the sprint's two prior slices
# (S-dead-tails, dropping the dead `@mdk_nonexhaustive_match` tail on exhaustive
# switches; S-known-rep-discriminant, testing the cheapest discriminant a ctor roster
# proves) shrink emitted-IR volume, and the prelude every hello-world pays is part of
# that same graph. The 20% convention is re-applied to the fresh local measurement.
# RE-DERIVED (N4, `Int` traps, branch `integer-n4-int-traps`), same method, this box:
#
#   verb    this tree       CEIL (= measured x1.20, up to 5M)
#   check   1,113,040,407   1,340,000,000
#   run       772,233,072     930,000,000
#   test      696,730,907     840,000,000
#   (build unchanged: 313,149,578 under its 695,000,000 ceiling)
#
# What regrew, split by cross-loading (same binary, each tree's stdlib; the
# fingerprinted compiler/ held equal): on `check`, about two thirds is the prelude
# growing by what N4 moved into it (the `Eq`/`Ord`/`Num U64` impls an operator at
# `U64` needs in scope, the `U64` hash fold and its step, `checkedAdd`/`checkedSub`/
# `checkedMul`), which every program typechecks; the rest is the binary itself
# (overflow-checked `Int` arithmetic throughout the compiler, about +1% on a
# whole-compiler `check`).  On `run` the prelude accounts for all of it: the N4
# binary alone is slightly cheaper than main's.
CEIL_check="${CHECK_IR_CEIL:-1340000000}"
CEIL_build="${BUILD_IR_CEIL:-695000000}"
CEIL_run="${RUN_IR_CEIL:-930000000}"
CEIL_test="${TEST_IR_CEIL:-840000000}"

# ── S-pin-the-wins (#2332, this-sprint slice) — two WORKLOAD cells, not hello-world ──
# The four ceilings above are hello-world only (by this gate's own stated scope).
# S-pin-the-wins adds two workload-specific cells to pin the two prior-slice wins an
# absolute hello-world ceiling cannot see — each cell is its own fixed command on its
# own fixture, graded against ITS OWN measured cost, not the hello-world baseline.
#
# LINT cell — `medaka lint --disable rule-stdlib-reimpl compiler/tools/lint_cmd.mdk`
# (S-lint-pays-for-what-it-uses, #2351/#2062): skip buildStdlibIndexResult (a full-stdlib
# parse) when the only consuming rule (rule-stdlib-reimpl) is excluded. DERIVED
# 2026-09-15 (S-pin-the-wins, this tree, base be76ffe99b), cachegrind method, two
# back-to-back runs, plus a revert of compiler/tools/{lint,lint_cmd,mcp}.mdk and
# compiler/driver/medaka_cli.mdk to 7cebc7617's parent to confirm falsifiability:
#
#   run 1          run 2          spread   reverted (pre-fix)   CEIL (fixed x1.20, up to 5M)
#   2,926,667,237  2,926,672,579  0.0002%  5,866,772,911        3,515,000,000
#
# Reverting drives the number 67% over ceiling — unlike the resolve.mdk case below,
# this win is large relative to its own workload, so an absolute ceiling sees it.
#
# RE-POINTED 2026-10-29 (lint rule modules): `compiler/tools/lint.mdk` is now a
# 59-line facade over the `lint_*` modules, so linting it cost 3.5M Ir and the
# ceiling above could no longer see the index build (1.01G). The workload is now
# `compiler/tools/lint_cmd.mdk`, a large file that still pays the whole-stdlib
# parse whenever `rule-stdlib-reimpl` is enabled. Same method, cachegrind, two
# back-to-back runs:
#
#   run 1        run 2        with the index built (no --disable)   CEIL (x1.20, up to 5M)
#   136,011,113  136,012,241  1,143,456,963                         165,000,000
#
# Building the index despite `--disable` drives the cell 7x over its ceiling.
# Every rule that declares an index need must be named in the cell's `--disable`
# list: rule-stdlib-reimpl, rule-bool-simplify, rule-concat-to-interp, rule-double-reverse,
# rule-fuse-list-pipeline and rule-match-to-map (stdlib rows), rule-let-underscore-unit, rule-discarded-result,
# rule-foldable-on-result, rule-walker-wildcard,
# rule-comment-stale-backtick and rule-unused-import (project rows).
#
# CHECK-POLICY cell — `medaka check-policy demo/plugin_good.mdk --allow
# "Cache,Log,FFI" --fn transform` (S-prelude-on-the-cold-verbs, half (a)): converge
# check-policy's three re-parse/re-desugar sites onto the shared `desugaredPrelude`
# memo. DERIVED 2026-09-15 (S-pin-the-wins, this tree), same method, plus a revert
# of compiler/tools/check_policy.mdk to be76ffe99's parent:
#
#   run 1        run 2        spread   reverted (pre-fix)   CEIL (fixed x1.20, up to 5M)
#   895,902,089  895,903,446  0.0002%  1,087,657,364        1,080,000,000
#
# Margin is tight (reverted exceeds ceiling by ~0.7%, not the wide margin the
# hello-world ceilings carry), because this fix's own win on this workload
# (-17.6%) sits close to the 20% headroom convention's boundary — it clears the
# ceiling but not by much. If this cell starts flaking, re-derive rather than
# widen blindly (same discipline as every other ceiling in this file).
#
# RE-DERIVED 2026-09-25 (effects data half, PR #3445), same method. The verb had
# grown to within 0.5% of the 2026-09-15 ceiling across the effects
# rearchitecture (#3393 landed named authorities, label identity and the scoped
# authority solver on every check), and this branch's first CI run exceeded it
# by 0.4% (1,084,647,134 Ir) while the tree measured under it locally:
#
#   this tree (PR #3445 head)   CEIL (= measured x1.20, up to 5M)
#   1,070,149,634               1,285,000,000
#
# The data half's own hot-path additions were trimmed before re-deriving
# (provenance skips atom-free rows, the signature seams walk index binders
# once, the validation pass looks a head's kinds up only for a written index
# literal, the resolver's binder scope is one pass, and a program with no
# existential pays nothing per pattern): each was measured, and together they
# moved this cell by under 0.5%, so the remaining growth is #3393's.
#
# NOT ADDED: a cell for S-suggest-pools-lazy (resolve.mdk's on-demand did-you-mean
# pools). Its own multi-module `check gzip/main.mdk` measurement (see
# reports/S-suggest-pools-lazy.md §6.3, re-confirmed on this tree) is -0.99%
# (2,625,651,287 reverted vs. 2,599,659,942 fixed) — reverting does NOT push the
# number over a ceiling sized at fixed x1.20 (3,119,591,930). Per this slice's own
# pre-license (#2854: the 20% headroom cannot see a single-slice-scale
# regression), an absolute Ir ceiling is the WRONG instrument for this win, and
# none is added here. A mechanism-specific assertion was also not added: the
# memoized pools (`sugValuePool`/`sugTypePool`, compiler/frontend/resolve.mdk) are
# private to that module and not on any exported surface a black-box CLI probe or
# a `*_test.mdk` sibling (which sees only the public surface, per AGENTS.md's
# [P-TEST-SIBLING]) can observe — exporting them for a test hook would touch
# resolve.mdk's snapshot/LEG-A corpus for a test-only change, outside this
# slice's licensed sites. See the slice report's Notes.
CEIL_lint="${LINT_IR_CEIL:-165000000}"
CEIL_checkpolicy="${CHECKPOLICY_IR_CEIL:-1285000000}"

LINT_TARGET="$ROOT/compiler/tools/lint_cmd.mdk"
POLICY_FILE="$ROOT/demo/plugin_good.mdk"
[ -f "$LINT_TARGET" ] || { echo "missing fixture: $LINT_TARGET"; exit 2; }
[ -f "$POLICY_FILE" ] || { echo "missing fixture: $POLICY_FILE"; exit 2; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/mdk-checkirfloor.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT INT TERM

# measure_ir VERB -> echoes the cachegrind Ir total, or "" if it could not be read.
# The heap is pinned so allocator growth policy cannot make the count workload-dependent.
measure_ir() {
  _verb="$1"
  GC_INITIAL_HEAP_SIZE=1073741824
  export GC_INITIAL_HEAP_SIZE
  case "$_verb" in
    check) set -- "$MEDAKA" check "$HELLO_FILE" ;;
    build) set -- "$MEDAKA" build "$HELLO_FILE" -o "$WORK/hello.bin" ;;
    run)   set -- "$MEDAKA" run "$HELLO_FILE" ;;
    test)  set -- "$MEDAKA" test "$HELLO_FILE" ;;
    lint)  set -- "$MEDAKA" lint --disable rule-stdlib-reimpl,rule-let-underscore-unit,rule-discarded-result,rule-foldable-on-result,rule-walker-wildcard,rule-comment-stale-backtick,rule-unused-import,rule-bool-simplify,rule-concat-to-interp,rule-double-reverse,rule-fuse-list-pipeline,rule-match-to-map "$LINT_TARGET" ;;
    checkpolicy)
      set -- "$MEDAKA" check-policy "$POLICY_FILE" --allow "Cache,Log,FFI" --fn transform ;;
    *)     echo "measure_ir: unknown verb '$_verb'" >&2; return 1 ;;
  esac
  valgrind --tool=cachegrind --cache-sim=no --branch-sim=no \
    --cachegrind-out-file="$WORK/cg.$_verb.out" \
    "$@" >/dev/null 2>"$WORK/vg.$_verb.err"
  _vg_status=$?
  unset GC_INITIAL_HEAP_SIZE
  if [ "$_vg_status" -ne 0 ]; then
    printf 'measure_ir: wrapped `medaka %s` exited %s under valgrind — not grading a corrupted Ir count.\n' "$_verb" "$_vg_status" >&2
    return 1
  fi
  grep -a 'I  *refs:' "$WORK/vg.$_verb.err" | sed 's/.*I *refs: *//' | tr -d ' ,'
}

fails=0
measured=0

for verb in check build run test lint checkpolicy; do
  eval "ceil=\$CEIL_$verb"

  case "$verb" in
    lint)         workload="lint --disable rule-stdlib-reimpl,rule-let-underscore-unit,rule-discarded-result,rule-foldable-on-result,rule-walker-wildcard,rule-comment-stale-backtick,rule-unused-import,rule-bool-simplify,rule-concat-to-interp,rule-double-reverse,rule-fuse-list-pipeline,rule-match-to-map compiler/tools/lint_cmd.mdk" ;;
    checkpolicy)  workload="check-policy demo/plugin_good.mdk (--allow Cache,Log,FFI --fn transform)" ;;
    *)            workload="hello-world \`$verb\`" ;;
  esac

  ir="$(measure_ir "$verb")"

  case "$ir" in
    ''|*[!0-9]*)
      printf 'FAIL: could not measure cachegrind Ir for `medaka %s` — harness bug.\n' "$verb" >&2
      cat "$WORK/vg.$verb.err" >&2
      fails=$((fails + 1))
      continue
      ;;
  esac

  measured=$((measured + 1))

  if [ "$ir" -gt "$ceil" ]; then
    printf 'FAIL (CEILING): %s cost %s Ir, over the %s ceiling.\n' "$workload" "$ir" "$ceil"
    fails=$((fails + 1))
  else
    printf 'PASS: %s = %s Ir (ceiling %s).\n' "$workload" "$ir" "$ceil"
  fi
done

if [ "$measured" -eq 0 ]; then
  echo "FAIL: measured nothing at all — this gate must never be a silent no-op." >&2
  exit 1
fi

if [ "$fails" -gt 0 ]; then
  printf '\n%s verb(s) over ceiling or unmeasurable.\n' "$fails"
  printf '  This is the constant-factor-regression class this gate ratchets against\n'
  printf '  (epic #2036): a CLI verb'\''s fixed startup/typecheck/emit/eval cost regrew.\n'
  printf '  Compare against compiler/PERF-BASELINE.md and re-run test/perf_baseline.sh to\n'
  printf '  see where the instructions went. Do NOT just raise the ceiling — find what regrew.\n'
  exit 1
fi

printf '\nall %s verb(s) under ceiling.\n' "$measured"
exit 0
