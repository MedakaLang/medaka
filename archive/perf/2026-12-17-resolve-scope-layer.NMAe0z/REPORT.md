# The resolver's prelude scope as a shared layer; one scope lookup per module

**Status:** CLOSED RECORD.
**Date:** 2026-12-17
**Outcome:** improvement at the default heap (−0.48% instructions) and at 8 GiB
(−0.24%); +1.7% at a 2 GiB initial heap, where the six collections fall at
points with more live data.
**Sources:** baseline `6a9cf21379` (`main` after #5628); candidate is the commit
that adds this report.
**Related work:** the 2026-12-15 gap table
([report](../2026-12-15-ocaml-ghc-optimisation-gaps.Hxt8iz/REPORT.md)).

## Conclusion

A call-graph profile of `medaka check compiler/driver/medaka_cli.mdk` on the
baseline put two avoidable costs near the top of the compiler's own code:

1. **`resolve.buildEnvMM`, 2.5% of the run, 1.8% of it in `Map.set` on
   `String` keys.** Every module inserted its own and imported names into a
   copy of the prelude's three membership maps (values, types, constructors),
   path-copying a prelude-sized tree per insert. `Env` now keeps the module's
   names in their own maps and the prelude's maps as a second layer that
   `hasValue`, `hasType` and `hasCtor` test after the module's. The two layers
   answer membership exactly as the merged map did; the did-you-mean pools,
   built only on an error path, merge the two layers' keys into the one sorted
   list the merged map gave.
2. **`tc_module.checkBodyImpl`'s `valueBound` filter, 3.6% of the run.** It asks
   `scopeClassIn gctx mid n` for every name of the module, its imports and
   every method name in the program, and each call looked the module's scope
   up by its id again. `scopeClassFrom` now looks the scope up when given the
   module id, so `checkBodyImpl` and `moduleMarkCtx` pay one module lookup per
   module, as `ladderMarkCtx`'s partial application already suggested.

Together: −0.48% instructions on the self-check at the default heap, −0.24% at
8 GiB. At a 2 GiB initial heap the same binary runs +1.7%: the mutator does
less (fewer `memcmp` and allocator samples), but its six collections now fall
where more is live, and marking grows by about 1.2 G instructions. The 2 GiB
measurement is also bimodal for this binary (one run in eight at −0.6%). The
first change alone measured −0.40% at 2 GiB.

The output is unchanged: `check --json` of the whole compiler is byte-identical
apart from one warning's line number in the edited `resolve.mdk`, and the 296
fixtures under `test/error_quality_fixtures` and `test/check_json_fixtures`
give byte-identical `check --json` output.

## Method and controls

- Two trees: a detached worktree at the baseline and this branch, each with its
  own `./medaka` from `make medaka`.
- Workload: `medaka check compiler/driver/medaka_cli.mdk` (the whole compiler,
  385 files), one discarded warm-up per tree, rounds interleaved.
- Metric: `perf stat -e instructions:u`, `GC_MARKERS=1`, at three heaps:
  `GC_INITIAL_HEAP_SIZE` unset (default), 2 GiB and 8 GiB. The default-heap
  rounds also ran with address randomisation off (`setarch -R`).
- The 2 GiB attribution comes from instruction-sampled profiles of both arms
  (`perf record -e instructions:u -c 2000000`, ASLR off), compared by leaf
  symbol: the extra samples are in `GC_push_contents_hdr`,
  `GC_header_cache_miss`, `GC_push_marked` and `GC_mark_from`. The collection
  count (`GC_PRINT_STATS`) is six in both arms.
- The scripts are [selfcheck8.sh](selfcheck8.sh) (`HEAP` sets the initial heap)
  and [selfcheck_def.sh](selfcheck_def.sh); both name a machine-local scratch
  directory for their temporary files.

## Results

| Workload | Metric | Before | After | Change |
|---|---|---:|---:|---:|
| self-check, default heap (n=3) | instructions:u | 80.337 G | 79.949 G | −0.48% |
| self-check, 8 GiB heap (n=4) | instructions:u | 57.236 G | 57.099 G | −0.24% |
| self-check, 2 GiB heap (n=8) | instructions:u, mode | 67.713 G | 68.84 G | +1.66% |
| self-check, 2 GiB heap, first change only (n=5) | instructions:u | 67.713 G | 67.442 G | −0.40% |

Every arm's runs agree to within 0.01% except the candidate at 2 GiB (seven
runs at 68.83–68.84 G, one at 67.31 G). Raw rounds:
[default heap](selfcheck-default-heap.txt), [8 GiB](selfcheck-8gib.txt),
[2 GiB](selfcheck-2gib.txt), [2 GiB, first change only](selfcheck-2gib-layer-only.txt).

## Evidence and validation

- `resolve_test` (91), `visibility_test` (22), `tc_mark_test` (43),
  `tc_module_test` (29) and `typecheck_test` (197) pass.
- `check --json` identity as stated in the conclusion.
- The LEG A golden `frontend.resolve` gains the four new helpers only.

## Limits and follow-up

- The 2 GiB loss is the known sensitivity of a single workload to where the
  collections fall (the 2026-12-15 lambda-to-loop report saw the same at
  2 GiB); it is not a cost of the change's own work.
- `valueBound` still tests every method name in the program for every module;
  only the scope lookup per name is gone. A smaller candidate set would need
  an argument that a method name outside the module's own and imported names
  can only be bound at the prelude rung.
