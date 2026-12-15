# A larger dictionary-specialization budget

**Status:** CLOSED RECORD.
**Date:** 2026-12-15
**Outcome:** improvement. The whole self-check (`medaka check
compiler/driver/medaka_cli.mdk`) runs 0.10% fewer instructions; the binary is
6 KB larger.
**Sources:** base `9199892566` (worktree build); the change is the commit after
it on the local branch `perf/tracking-20261214`.
**Related work:** [the dictionary specialization design](../../design/DICTIONARY-SPECIALIZATION-MVP.md),
[the OCaml/GHC gap table](../2026-12-15-ocaml-ghc-optimisation-gaps.Hxt8iz/REPORT.md)
(row "specialise overloaded functions").

## Conclusion

`defaultSpecializeBudget` admitted 16 workers per program, 2 per function and
768 added nodes. On the compiler's own build it refused 18 calls for the
worker limit (among them `map.splitAt` inside the `map.difference` and
`set.difference` workers) and the `RegKey` `map.get`/`map.set` calls for the
per-function limit, since `map.get` and `map.set` already had `Int` and `String`
workers. GHC specialises every overloaded call it can see at a known instance,
bounded only by its unfolding size.

The new defaults are 64 workers, 6 per function and 4096 added nodes; the body
limit stays 96. The compiler's build now selects 29 workers
([selected.txt](selected.txt)) and meets none of the limits.

## Method and controls

Each arm runs from its own worktree with its own `medaka` built by
`make medaka`. Self-check counts are `perf stat -e instructions:u` with
`GC_MARKERS=1 GC_INITIAL_HEAP_SIZE=2147483648`, eight rounds with the arms
interleaved after one discarded warm-up ([selfcheck8.sh](selfcheck8.sh)). Probe
counts are callgrind Ir with one GC marker and a 4 GiB initial heap
(mutator only).

## Results

| Workload | Metric | Before | After | Change |
|---|---|---:|---:|---:|
| self-check | instructions:u, mean of rounds 1–5 | 67.922 G | 67.855 G | −0.10% |
| `check frontend/lexer.mdk` | callgrind Ir, pinned heap | 1,807,903,816 | 1,806,277,550 | −0.09% |
| `check types/tc_infer.mdk` | callgrind Ir, pinned heap | 12,190,370,235 | 12,179,113,577 | −0.09% |
| `medaka` binary | bytes | 26,018,112 | 26,024,384 | +6,272 |

The eight self-check rounds per arm are in [selfcheck-8x.txt](selfcheck-8x.txt),
with a third arm, `base`, at `1927df6c34` (68.412 G), which puts the previous
commit's inlining work at −0.71% on the same workload. Rounds 6 to 8 of the
`polished-frolicking-finch` arm (67.914, 69.029 and 68.000 G) are excluded:
source under `compiler/` was edited in that worktree while they ran, so they
checked a larger program. Rounds 1 to 5 of that arm lie within 2.4 M of each
other.

## Evidence and validation

`compiler/ir/core_specialize_test.mdk` passes 22 of 22, with the pinned
per-function default moved from 2 to 6. Twelve gates pass: the three engine
shards, `selfcompile_fixpoint`, `diff_compiler_lint_baseline`,
`diff_compiler_selfproc`, `diff_compiler_emitted_code_floor`,
`diff_compiler_dispatch_shape` and the four `pds_test_constant_time_*` gates.

## Limits and follow-up

The gain is small because the newly specialized calls are not the hot ones:
`RegKey` lookups were already about 0.3% of `check`. `TabKey` comparison
reaches `impl List compare` with a dictionary the specializer leaves open
(`open-or-required-dictionary`), which this budget does not change.
