# Join points for case-of-case: a ceiling on the compiler, not built

**Status:** CLOSED RECORD.
**Date:** 2026-12-17
**Outcome:** rejected; the ceiling on the compiler's own run is −0.03%.
**Sources:** baseline `6a9cf21379` (`main` after #5628); the probe changed one
line of `compiler/ir/core_opt_simplify.mdk` and was not committed (below).
**Related work:** the 2026-12-15 gap table
([report](../2026-12-15-ocaml-ghc-optimisation-gaps.Hxt8iz/REPORT.md)), which
listed join points as an unmeasured candidate for the compiler's runs.

## Conclusion

The simplifier's case-of-case rule (R7) refuses to push a `match` into the
results of an `if` or `match` when an arm two or more results select is larger
than `copyBudget` (48 nodes); GHC would bind such an arm to a join point and
jump to it. Copying every such arm whatever its size is an upper bound on what
join points could save at run time: it removes the same constructor
allocations, at the price of code that join points would not duplicate.

With that bound in place, `medaka check compiler/driver/medaka_cli.mdk` runs
0.03% fewer instructions and the compiler binary grows 30,600 bytes (+0.12%).
Few sites in the compiler hit the budget, and those that do are not hot.
Join points are not worth building for the compiler's own workload; a program
whose hot path matches on a large repeated arm could still gain.

## Method and controls

- Probe: `copiesFit`'s bound `length rest * nodeCount body <= copyBudget`
  replaced by `<= 1000000`, so every selected arm may be copied. R8's lambda
  copy keeps its budget.
- The probe tree was rebuilt twice with `FORCE_EMITTER_REBUILD=1 make medaka`
  (benchmark-emitter procedure); the baseline is a separate worktree.
- `perf stat -e instructions:u`, `GC_MARKERS=1`, `GC_INITIAL_HEAP_SIZE=2 GiB`,
  six interleaved rounds after one warm-up each.

## Results

| Workload | Metric | Before | After | Change |
|---|---|---:|---:|---:|
| self-check (n=6) | instructions:u | 67.714 G | 67.692 G | −0.03% |
| `./medaka` | bytes | 26,104,880 | 26,135,480 | +0.12% |

Rounds: before 67.7134, 67.7158, 67.7169, 67.7125, 67.7111, 67.7126 G; after
67.6961, 67.6933, 67.6940, 67.6805, 67.6922, 67.6947 G.

## Evidence and validation

The probe ran only to measure; no tests were run on it and it was reverted.

## Limits and follow-up

- The bound covers R7's size refusals only. R7 also refuses when a selected
  arm reads a name bound on the way to its result, which a join point taking
  that name as a parameter would allow; that case is not measured here.
- The benchmark programs of the 2026-11-10 suite were not rerun.
