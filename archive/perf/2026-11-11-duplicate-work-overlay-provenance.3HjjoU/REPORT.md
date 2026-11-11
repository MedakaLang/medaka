# Duplicated work in `check`: the import-overlay pool scan, import provenance, alias mangle prefixes

**Status:** CLOSED RECORD.
**Date:** 2026-11-11 (UTC)
**Outcome:** improvement
**Sources:** baseline `e009ada06153c5578382ba20ac2068ad8f13419d` (`make medaka`); candidate = that
commit plus branch `perf/duplicate-work-3`, rebuilt with `make medaka`.
**Related work:** follows the [2026-11-10 report](../2026-11-10-duplicate-work-scaling.q7Kd3m/REPORT.md),
whose candidate patch is in the baseline; this report profiles what that one left.

## Conclusion

Three sites in the `check` path repeated work that grows with module count. Removing them cuts
whole-process instructions of `medaka check` by 20.1% on a 109-module graph and 3.8% on a 26-module
graph, with byte-identical output.

| Change | Where | Removed (large workload, profile) |
|---|---|---:|
| Each named import member scanned the whole declaration pool for its overlay decl, and each module did that twice (first-wins and last-wins consumers). Replaced by `deOverlayIdx`, a name → declaring-decls index built once per drive; a member folds only the decls spelled like it. | `tc_decls.mdk` (`declEnvOverlayIndex`), `tc_module.mdk` (`findOverlayDecl`, `overlayHits`) | 1.97G → 0.02G |
| `importNameOrigins` ran about 8.7 times per import: twice per provenance build (unmerged and merged pass), and the constructor namespace built provenance twice more (`ctorAmbiguousSet`, `strippedCtorAmbiguity`) plus a separate `importNamesIn`. Each import's origins are now computed once per namespace and shared. | `resolve.mdk` (`pathNameOrigins`, `provenanceOver`) | `buildEnvMM` 2.28G → 1.53G |
| `aliasSchemes` re-encoded `mangledName m ""` for every (scheme key, loaded module) pair of every alias import. The prefixes are now computed once per call. | `typecheck.mdk` (`aliasSchemes`) | `importFormSchemes` 0.50G → 0.05G |

About 2.0G of the large-workload drop is one fewer full collection (3 → 2) under the pinned 2 GiB
initial heap, plus cheaper allocation. That share is a heap-threshold effect of this workload and
heap setting, not a saving that scales with module count; the directly removed work is about 3.2G.

## Method and controls

Workloads, run from the repository root with `GC_MARKERS=1 GC_INITIAL_HEAP_SIZE=2147483648`:

- small: `medaka check compiler/frontend/lexer.mdk` (26 modules)
- large: `medaka check compiler/types/typecheck.mdk` (109 modules)

Instructions are `valgrind --tool=callgrind` "I refs", whole process
([callgrind.sh.txt](callgrind.sh.txt)). Each binary runs against a root whose prelude interface
(`stdlib/core.mdki`, `.mdke`, `.mdkd`) it wrote itself ([mkroot.sh.txt](mkroot.sh.txt)): a baseline
binary reading the candidate tree's interface takes the stale-prelude path and measured 3.31G
instead of 3.03G on the small workload, so a shared root is not a fair baseline. CPU time is
`/usr/bin/time` user+sys of an uninstrumented run, three alternating runs per binary on the shared
box.

## Results

| Workload | Metric | Before | After | Change |
|---|---|---:|---:|---:|
| small, 26 modules | instructions | 3,026,263,866 | 2,910,771,569 | −3.8% |
| large, 109 modules | instructions | 25,673,525,882 | 20,509,278,685 | −20.1% |
| large, 109 modules | CPU s (user+sys), min of 3 | 5.79 | 4.60 | −20.6% |

Cumulative (large): baseline 25.67G; + overlay index 23.73G (−7.6%); + shared provenance and
alias prefixes 20.51G (−20.1%). CPU runs: baseline 5.79 / 6.03 / 6.06, candidate 4.60 / 5.22 /
5.78; the spread is the shared box, and the minimum is the figure compared. Peak RSS is 2.28 GB in
both, set by the initial heap.

## Evidence and validation

- `check --json` stdout and exit code agree between baseline and candidate on 271 inputs (stdlib
  modules, compiler front-end modules, `test/exhaust_fixtures`, `test/check_match_fixtures`,
  `test/check_json_fixtures`, every `main.mdk` under `test/eval_modules_fixtures` and
  `test/llvm_fixtures_modules`, which hold the `ctor_scope_*` overlay pins):
  [inputs.sh.txt](inputs.sh.txt), [diffcheck.sh.txt](diffcheck.sh.txt). Checked after the overlay
  index alone and again after all three changes. Plain `check` stdout of both workloads is also
  byte-identical.
- `compiler/types/tc_module_test.mdk` gains a test comparing `findOverlayDecl` against a walk of
  every visible decl of every row (`overlayScanOne` over `declEnvRowVisible`) for 4 importers ×
  20 names × both member spellings × 5 reader ordinals. The fixture has same-named types in two
  modules, a type whose name is another type's constructor, a private type, an abstract export, a
  sole constructor named after its type, an `@noinline`-wrapped public type with a repeated
  constructor name, and exported and private newtypes. Dropping the publicity conjunct from
  `overlayHitVisible`, or not unwrapping `DAttrib` in the index, each turns it red.
- An independent review of the diff found no input on which the new code answers differently.
  `deOverlayIdx` is entered in `test/registry_keying_ratchet.sh`'s `DeclEnvs` allowlist with its
  key-scope argument.
- The provenance change shares values only: `importNameOrigins` maps over `importNamesIn` in the
  same order, and both return `[]` for `core` and for a module absent from `known`.
- Sibling tests pass on a `MEDAKA_STRICT=1`-fresh binary: `resolve_test`, `tc_decls_test`,
  `tc_state_test`, `typecheck_test` (189), `tc_module_test`, `name_scope_test`.
- `diff_compiler_selfproc.sh`: 58 ok, 0 failing, after `capture_goldens.sh --frozen selfproc_legA`.
  The LEG A golden changes are the signatures of the functions this change adds, removes or
  re-types. Snapshots re-blessed for the six changed sources.
- Not run locally: the full gate suite (left to CI).
- The scripts are kept as text so no gate picks them up; their paths name a machine-local scratch
  directory.

## Limits and follow-up

- One command (`check`) on two graphs of this repository's own modules. `build`, `run` and the LSP
  reach the same typechecker and resolver code, but were not measured.
- Still per-module whole-table work on the large workload: the cross-module predicate-slot tables
  (`dedupPredicateSlotsTable`, `setFunPredicateSlots`, `selfDeclArities` and the filters beside
  them in `checkBodyImpl`, about 1.6G inclusive). They were not made incremental here: the bare
  accumulator's rows are argument-stripped, so a later module's dedup can merge two predicates the
  defining module kept apart (same interface, same lead type variable, different arguments), and
  the module right after the definer reads the unmerged row. An incremental index has to choose
  one of those two views, which is a semantic decision, not a speedup.
- `buildSurface` runs four times per module across resolve, `check.mdk`'s `entryExhaust` and
  `private_mangle` (about 0.14G removable); sharing it needs the export map passed between phases.
- `nameScopeWith` runs in resolve and again in `tc_mark`'s `scopeClassesOf`, but on different inputs
  (marking's prelude carries no values, and it reads only written imports), so it is not repeated
  work.
- `importNameOrigins` still rebuilds the exporting module's name set and origin map once per
  importer and namespace; both are functions of the exporter alone and could be cached on the
  module's exports.
