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
| 1 | `rule-clause-map` (`lint_rule_clause_map.mdk`) | `clausesOf name prog` rescans the file once per top-level name | `lint --only=rule-clause-map`, 4000 functions: 1907 ms to 540 ms (of which about 450 ms is load) |
| 2 | `rule-concat-to-interp` (`concatOperands`) | `concatOperands l ++ [r]` down a left spine is O(k²) per call and the visitor calls it at every node of the spine | 1600-part `++` chain: 8718 ms to 72 ms |
| 3 | `check --json` (`cjRangeOfLoc`) | `indexSource src` (a scan of the whole file) once per diagnostic range and once per fix range | 1000 errors: 2363 ms to 369 ms; JSON byte-identical |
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
- Two-arm timing: [ab.sh.txt](repro/ab.sh.txt), min of 3 wall-clock runs per arm. **The box was at load
  6 to 38 throughout**, so wall-clock numbers below are for the large effects only; the small
  cases were judged by in-process comparison (b4) or by instruction counts.
- Instruction counts: `perf stat -x, -e instructions:u` (deterministic, load-independent).
- Per-stage profile: `MEDAKA_PERF=1 test/bin/profile_main stdlib/runtime.mdk stdlib/core.mdk <file>`.

## Results

Scaling, before and after (wall ms, min of 3, heap pinned):

| Workload | Metric | Before | After | Change |
|---|---|---:|---:|---:|
| `g4k` (4000 fns, 24k decls), `lint --internal --only=rule-clause-map` | wall | 1907 | 540 | -72% |
| `g1k`, same | wall | 171 | 115 | -33% |
| `g4k`, full `lint` | wall | 3251 | 1978 | -39% |
| `g1k`, full `lint` | wall | 407 | 302 | -26% |
| `s_strs_4` (1600-part `++` chain), `lint --only=rule-concat-to-interp` | wall | 8718 | 72 | -99% |
| `s_strs_1` (400 parts), same | wall | 186 | 28 | -85% |
| `e_unbound_4` (1000 unbound-name errors), `check --json` | wall | 2363 | 369 | -84% |
| `e_exhaust_4` (1000 non-exhaustive matches), `check --json` | wall | 2776 | 302 | -89% |
| `e_type_4` (1000 type errors), `check --json` | wall | 2378 | 323 | -86% |
| `e_type_1` (250 type errors), `check --json` | instructions | 1135 M | 326 M | -71% |
| `joinAll`, 16000 segments | per call | 135.4 ms | 1.28 ms | -99% |
| `joinAll`, 4000 segments | per call | 5.15 ms | 0.34 ms | -93% |
| `joinAll`, 1000 segments | per call | 0.58 ms | 0.086 ms | -85% |
| `joinAll`, 200 segments | per call | 57.2 us | 22.5 us | -61% |
| `matchGlob (repeat 400 "*a") (repeat 800 "a")` | per call | 374 ms | 36 ms | -90% |
| `matchGlob (repeat 200 "*a") (repeat 400 "a")` | per call | 47.9 ms | 8.4 ms | -82% |

Common case (all within the noise of a loaded box unless stated):

| Workload | Before | After |
|---|---:|---:|
| `joinAll` of 2 / 3 / 8 / 32 / 64 segments (b4, same process) | 25 / 83 / 246 / 5352 / 12797 ns | 31 / 74 / 257 / 5222 / 12249 ns |
| `matchGlob "*.mdk" "lexer.mdk"` | 2443 ns | 2265 ns |
| `matchGlob "src/**/*.mdk" "src/a/b/lexer.mdk"` | 3951 ns | 4158 ns |
| `matchGlob "*a*a*a*a*a*b"` vs 24 `a` | 27.9 us | 22.4 us |
| `lint compiler/frontend/lexer.mdk` | 16747 M instr | 16747 M instr |
| `lint compiler/backend/wasm_emit.mdk` | 18352 M instr | 18313 M instr |
| `check --json` of one type error | 441 M instr | 170 M instr |

The 16.7 G floor under the two `lint` rows is in both arms and I did not establish what it counts;
only the difference between arms is used. The `check --json` one-error row carries a constant
offset of about 272 M instructions that also appears on a clean file (3164 M against 2889 M, no
diagnostics, so the changed code does not run); I attribute it to the baseline binary differing from
the tree, not to the change, and do not claim it. The 250-error row's saving beyond that offset is
about 537 M instructions.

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
- A first `lint` of `wasm_emit.mdk` took 42 s once and 0.4 to 0.7 s on every later run; I could not
  reproduce it and attribute it to a cold cache. Not investigated further.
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
