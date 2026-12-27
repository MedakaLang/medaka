# A property file's bridges are elaborated over its entry alone

**Status:** CLOSED RECORD.
**Date:** 2026-12-26 (UTC)
**Outcome:** improvement for `medaka test` of a file with imports whose properties need a custom `Arbitrary`; one defect fixed on the way
**Sources:** base `e0f41b0b6529530c2de0c0acdaa3126c4ba03581` (main); candidate = this report's commit on `perf/prop-bridges-once`
**Related work:** `archive/perf/2026-12-26-test-check-store.fNPSvh/REPORT.md`

## Conclusion

A property whose parameter type has a custom `Arbitrary` impl runs through a
bridge, a declaration `medaka test` writes and has the typechecker judge. For
a file with imports the run elaborated its whole graph three times: once for
its gate, once more for the diagnostics the bridges are measured against, and
once more with the bridges in the entry. On `compiler/types/tc_unify_test.mdk`
the second and third were 2.7 s and 2.9 s of a 13 s run.

The gate's drive now records the modules before the entry when the target has
properties and some module declares an `Arbitrary` impl, and the bridges are
elaborated by that drive again over the entry alone. The diagnostics they are
measured against are the gate's own. Twelve test files of `compiler/types`
take this path: together 1,173.5 G instructions before and 884.5 G after
(-24.6%), each between -22% and -29%. A property file that needs no bridge
costs what it did, to 0.3%.

The bridges are now elaborated under the walk and the inputs of the gate.
Before, they were elaborated with no sibling view, so a test sibling's
property that both needed a bridge and read a name its subject keeps failed
under the interpreter with `unbound identifier`. The new acceptance test for
that case fails on the base and passes on the candidate.

## Method and controls

`perf stat -e instructions:u,task-clock`, children included, of
`./medaka test <file>` in two trees built by `make medaka`: the base and the
candidate, same builder, probes built by each tree's own emitter. `MEDAKA_PERF=1`
for the `test-gate` and `test-elab` rows, which also turns the check store off
in both arms. Six files three times each, the arms interleaved
(`ab-six-files.tsv`, script `ab.sh.txt`): instructions repeat to 0.1 G. The
other nine bridge files once each in the base (`base-nine-files.tsv`) and once
in the candidate. Shared box at load 10 to 15, so CPU seconds are indicative
and instructions carry the claim.

The six-file run measured the candidate before one refinement: it recorded for
every target with properties. That cost a file with no bridge 0.3 G
(`compiler/ir/dce_test.mdk` 12.4 G to 12.7 G), so the recording is now taken
only when a module of the graph declares an `Arbitrary` impl. The candidate
column below is the refined binary, one run each.

## Results

| Workload | Metric and unit | Before | After | Change |
|---|---|---:|---:|---:|
| `types/tc_unify_test` | instructions, G | 63.9 | 46.3 | -27.5% |
| `types/tc_mark_test` | instructions, G | 73.9 | 52.6 | -28.8% |
| `types/typecheck_test` | instructions, G | 179.8 | 141.0 | -21.6% |
| `types/tc_solve_givens_test` | instructions, G | 115.4 | 88.1 | -23.7% |
| `types/tc_solve_check_test` | instructions, G | 69.9 | 50.5 | -27.8% |
| `types/tc_mono_test` | instructions, G | 62.8 | 45.0 | -28.3% |
| `types/tc_infer_test` | instructions, G | 99.6 | 75.8 | -23.9% |
| `types/tc_groups_test` | instructions, G | 76.6 | 55.8 | -27.2% |
| `types/tc_global_test` | instructions, G | 99.0 | 74.9 | -24.3% |
| `types/tc_elab_test` | instructions, G | 133.1 | 103.0 | -22.6% |
| `types/tc_effects_test` | instructions, G | 72.1 | 51.9 | -28.0% |
| `types/tc_decls_types_test` | instructions, G | 127.4 | 99.6 | -21.8% |
| the twelve together | instructions, G | 1,173.5 | 884.5 | -24.6% |
| `types/tc_unify_test` | CPU seconds, three runs | 20.0, 17.9, 19.5 | 15.2, 13.2, 14.5 | about -25% |
| `types/tc_unify_test` | bridge elaborations, wall s | 2.73 + 2.85 | 0.64 to 0.79 | -87% |
| `types/tc_unify_test` | peak resident memory, MB | 1,219 | 1,180 | -3% |
| `types/tc_mark_test` | peak resident memory, MB | 1,382 | 1,241 | -10% |
| `ir/dce_test` (properties, no bridge), two runs | instructions, G | 12.447, 12.445 | 12.483, 12.484 | +0.3% |
| `frontend/desugar_test`, `support/ordmap_test` | instructions, G | 22.4, 3.6 | 22.4, 3.6 | 0 |

Of the 101 test files with a property under `compiler/`, `stdlib/` and `test/`,
thirteen elaborate bridges: the twelve above and `stdlib/core_test.mdk`, a
single file, which keeps its whole-graph drive (0.18 s).

## Evidence and validation

- `compiler/tools/native_props_acceptance_test.mdk`: three new tests over a
  program with imports, on both engines: a generator an import declares, a
  missing prerequisite of an imported generic generator, and a test sibling
  whose property reads what its subject keeps. The third fails on the base
  (interpreter: `unbound identifier: inside`).
- On the candidate: `test_trees_test`, `prop_runner_test`, `eval_props_test`,
  `native_props_test`, `native_props_acceptance_test`,
  `native_props_policy_test`, `prop_plan_test` and `test_cmd_test` pass, and
  the twelve files above pass with the counts they have on the base.
- `make check-self`, the lint baseline and the architecture ratchet pass.

## Limits and follow-up

- A file whose bridges are all of impls the prelude declares, with no
  `Arbitrary` impl in any module of its graph, elaborates the graph again for
  them as before. No file in the tree is in that case.
- The gate's own elaboration is now the largest part of such a run (about a
  fifth of its CPU for `tc_unify_test`), ahead of the probe's emission. It
  type-checks every module of the graph from source at every run.
- Found while probing, on the base too and not changed here: a native property
  over the prelude's `Ordering` in a file with imports fails to build its probe
  (`unknown type NpModule_….Ordering`); the interpreter runs it.
