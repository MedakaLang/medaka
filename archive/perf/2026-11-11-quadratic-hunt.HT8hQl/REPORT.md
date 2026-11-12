# Five superlinear paths in lint, `check --json` and `path`

**Status:** CLOSED RECORD.
**Date:** 2026-11-11
**Outcome:** improvement. Five fixes, each measured against a baseline binary built from the same
base; two were found by chance while probing, three by scaling sweeps.
**Sources:** base `2d433dafbf0d65fe35e1aa246dc3563aa80699f6`; candidate = base plus the diff of the
PR that carries this report. `medaka.base` = `make medaka` at the base; `medaka` = `make medaka`
after the edits (same worktree, same box).
**Related work:** none filed beforehand.

## Conclusion

Each fix removes a `List` scan or rebuild that ran once per element. Each was measured on a
synthetic input that isolates the shape, then checked for regression on the shapes people actually
have.

| # | Site | Shape of the bug | Effect at the stress size |
|---|---|---|---|
| 1 | `rule-clause-map` (`lint_rule_clause_map.mdk`) | `clausesOf name prog` rescans the file once per top-level name | `lint --only=rule-clause-map`, 4000 functions: 1774 ms to 441 ms (10708 M to 2376 M instructions) |
| 2 | `rule-concat-to-interp` (`concatOperands`) | `concatOperands l ++ [r]` down a left spine is O(k²) per call and the visitor calls it at every node of the spine | 1600-part `++` chain: 8115 ms to 66 ms (55410 M to 422 M instructions) |
| 3 | `check --json` (`cjRangeOfLoc`) | `indexSource src` (a scan of the whole file) once per diagnostic range and once per fix range | 1000 errors: 2072 ms to 211 ms (13541 M to 3028 M instructions); JSON byte-identical |
| 4 | `path.joinAll` | left fold of `joinPath` copies the accumulated string at every seam | 16000 segments: 135 ms to 1.3 ms |
| 5 | `path.matchGlob` | state set held as pattern-suffix lists; the adjacent-duplicate test compares lists | `repeat 400 "*a"` against 800 `a`: 374 ms to 36 ms |

The typical case is unchanged within noise (see "Common case"). Fix 4 keeps the old fold for 64
segments or fewer because the piece-list version was measurably slower there (287 ns against 49 ns
for three segments on the first cut).

Claims are scoped to the probes below. None of these is a whole-compiler speedup: on the
compiler's own files `lint` and `check` are within noise of the baseline.

## Method and controls

Workloads are generated, not taken from the repository: [gen.py](repro/gen.py) (N functions with a
doctest, a comment and a three-constructor match each), [gen2.py](repro/gen2.py) (one shape per
run: `strs`, `do`, `where`, `ctors`, ...), [generr.py](repro/generr.py) (N files-worth of one
error kind). The stdlib sweep is [b2.mdk.txt](repro/b2.mdk.txt), built with `medaka build`; it times
`f n` and `f (4n)` in one process and prints the ratio (linear is 4, quadratic is 16).
[b4.mdk.txt](repro/b4.mdk.txt) holds verbatim copies of the pre-change `joinAll` and glob matcher and runs
them against the stdlib's new ones in one process, including a differential.

- Heap pinned: `GC_INITIAL_HEAP_SIZE=2147483648` on every timing run.
- Per-rule lint timing: [rules2.sh.txt](repro/rules2.sh.txt) runs `lint --internal --only=<rule>` once per
  rule in `medaka lint --list-rules`; a rule is suspect when it grows more than linearly between
  `g1k` and `g4k`.
- Two-arm timing: [ab.sh.txt](repro/ab.sh.txt) is the first-cut script and is superseded; the
  tables below come from the same idea with two corrections. Each arm is a binary built with
  `make medaka` in its own git worktree (baseline at `2d433dafb`, candidate at the PR head), min of
  5 wall-clock runs with the arms alternating, then one `perf stat -e instructions:u` per arm. The
  box was loaded throughout, so instruction counts are the primary figure.
- Why two worktrees: the first cut compared a copied older binary against the rebuilt working tree.
  Every `make medaka` re-stamps the shipped prelude artifacts (`stdlib/core.mdke` and friends), so
  the copied binary re-elaborated `stdlib/core.mdk` on each `check` (about 270 M instructions, 0.1
  to 0.25 s per run) and its "before" column was inflated on every `check`-based row. `lint` rows
  and the in-process stdlib benchmark were not affected. The tables below are re-measured.
- `lint` of a file inside the compiler project builds a project index on the first run after a
  binary change (10 s, then 2.4 s, then 0.4 s) and alternating binaries evict each other's index;
  those rows were run arm after arm, wall-clock only.
- Per-stage profile: `MEDAKA_PERF=1 test/bin/profile_main stdlib/runtime.mdk stdlib/core.mdk <file>`.

## Results

Scaling, before and after (min of 5 wall-clock runs; instructions from one `perf stat` run):

| Workload | Metric | Before | After | Change |
|---|---|---:|---:|---:|
| `g4k` (4000 fns, 24k decls), `lint --internal --only=rule-clause-map` | wall | 1774 ms | 441 ms | -75% |
| same | instructions | 10708 M | 2376 M | -78% |
| `g1k`, same | wall / instructions | 173 ms / 1182 M | 114 ms / 633 M | -34% / -46% |
| `g4k`, full `lint` | wall / instructions | 4334 ms / 21626 M | 2637 ms / 13291 M | -39% / -39% |
| `g1k`, full `lint` | wall / instructions | 403 ms / 2943 M | 371 ms / 2394 M | -8% / -19% |
| `s_strs_4` (1600-part `++` chain), `lint --only=rule-concat-to-interp` | wall / instructions | 8115 ms / 55410 M | 66 ms / 422 M | -99% |
| `s_strs_1` (400 parts), same | wall / instructions | 166 ms / 978 M | 28 ms / 95 M | -83% / -90% |
| `e_unbound_4` (1000 unbound-name errors), `check --json` | wall / instructions | 2072 ms / 13541 M | 211 ms / 3028 M | -90% / -78% |
| `e_exhaust_4` (1000 non-exhaustive matches), `check --json` | wall / instructions | 2090 ms / 11316 M | 174 ms / 901 M | -92% / -92% |
| `e_type_4` (1000 type errors), `check --json` | wall / instructions | 1811 ms / 9605 M | 171 ms / 884 M | -91% / -91% |
| `e_type_1` (250 type errors), `check --json` | wall / instructions | 138 ms / 860 M | 62 ms / 322 M | -55% / -63% |
| `joinAll`, 16000 segments | per call | 135.4 ms | 1.28 ms | -99% |
| `joinAll`, 4000 segments | per call | 5.15 ms | 0.34 ms | -93% |
| `joinAll`, 1000 segments | per call | 0.58 ms | 0.086 ms | -85% |
| `joinAll`, 200 segments | per call | 57.2 us | 22.5 us | -61% |
| `matchGlob (repeat 400 "*a") (repeat 800 "a")` | per call | 374 ms | 36 ms | -90% |
| `matchGlob (repeat 200 "*a") (repeat 400 "a")` | per call | 47.9 ms | 8.4 ms | -82% |

Common case:

| Workload | Before | After |
|---|---:|---:|
| `joinAll` of 2 / 3 / 8 / 32 / 64 segments (b4, same process) | 25 / 83 / 246 / 5352 / 12797 ns | 31 / 74 / 257 / 5222 / 12249 ns |
| `matchGlob "*.mdk" "lexer.mdk"` | 2443 ns | 2265 ns |
| `matchGlob "src/**/*.mdk" "src/a/b/lexer.mdk"` | 3951 ns | 4158 ns |
| `matchGlob "*a*a*a*a*a*b"` vs 24 `a` | 27.9 us | 22.4 us |
| `check --json` of one type error | 167 M instr | 167 M instr |
| `check --json` of `compiler/frontend/lexer.mdk` (no diagnostics) | 2882 M instr | 2882 M instr |
| `lint compiler/frontend/lexer.mdk` (wall, warm) | 93 ms | 91 ms |
| `lint compiler/backend/wasm_emit.mdk` (wall, warm) | 385 ms | 337 ms |
| `lint --internal compiler/frontend/resolve.mdk` (wall, warm) | 215 ms | 236 ms |

The `check --json` rows with one diagnostic and none are identical to the instruction, which is
what the lazy index is for: a file with no located diagnostic builds no index. The three `lint`
rows are within the noise of a loaded box.

Correctness checks on the stdlib fixes (b4): 20000 random segment lists over
`{"a","b","/","","//","x/"}` give 0 differences between old and new `joinAll`; 20000 random
pattern/path pairs over `{a,b,*,?,ab,/,**,.,a/}` give 0 differences between old and new
`matchGlob`.

## Evidence and validation

- `medaka test stdlib/path.mdk`: 60 doctests and the props pass, including three new props
  (`joinAll` against the `joinPath` fold; the piece-wise join against the fold; a join past the 64-segment cap with slashes at the seams).
- `compiler/tools/lint_rule_fixtures_test.mdk` 67/67, `lint_fix_test.mdk` 14/14,
  `lint_test.mdk` 34/34, `driver/diagnostics_test.mdk` 33/33 (one new test: a file's JSON entry
  equals the diagnostics rendered one by one).
- `check --json` output for the 250-error files of three error kinds is byte-identical to the
  baseline's (`cmp`).
- Snapshots for the four touched compiler files were re-blessed.
- Not run locally: the full gate suite (the stdlib change makes preflight the whole suite, per
  [L-BLAST-RADIUS]); CI carries it.

## Limits and follow-up

- All stress inputs are synthetic and large (1000 to 24000 declarations). Real files in this
  repository see little of it: the lint rules were already near-linear on `wasm_emit.mdk`.
- A first `lint` of `wasm_emit.mdk` took 42 s once and 0.4 to 0.7 s afterwards. That is the project
  index being built on the first run after a binary change (see Method), not a rule.
- Found and not fixed:
  - `markNumlitOpTaint` (`tc_occurrence.mdk`) scans every numeric literal recorded so far in the
    module at each arithmetic operator, and `tagAllLitLocs` (`tc_unify.mdk`) does the same at each
    join. On `g4k` that is about 16% of `check` (perf, `normalizeLink` plus `rootIdOf`) and makes
    `typecheck` allocation grow 5.6x for 4x the input. On `llvm_emit.mdk` and `typecheck_test.mdk`
    it is under 1%, and a fix touches the typechecker's diagnostic provenance, so it was left.
  - `core_opt_lift.mdk` (`runsOf`, `admit` per run, `callsOnly` over the whole group) is quadratic
    in the members of one `where` or `let` group: `lower` goes from 0.28 s to 3.2 s and allocation
    14x for 400 to 1600 helpers. Realistic groups are tens of members.
- The stdlib sweep (about 150 functions over list, string, map, set, hash_map, array, bytes, regex,
  csv, json, diff, test and Debug/Display rendering) found no other superlinear function; the
  deliberately quadratic ones (`nub`, `tally`, `editScript` with edits proportional to n) were
  skipped.
