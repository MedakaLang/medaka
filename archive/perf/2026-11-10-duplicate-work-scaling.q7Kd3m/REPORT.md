# Duplicated work in `check`: per-module rebuilds and linear table scans

**Status:** CLOSED RECORD.
**Date:** 2026-11-10 (UTC)
**Outcome:** improvement
**Sources:** baseline `085e63031` (clean checkout, `make medaka`); candidate = that commit plus
[candidate.patch](candidate.patch), rebuilt with `make medaka`.
**Related work:** the earlier [duplicate-work report](../2026-11-09-compiler-duplicate-work.hZWCms/REPORT.md)
(witness buckets, resolver inputs, parser offsets), which this one does not repeat.

## Conclusion

Six sites in the `check` path computed the same thing more than once, or answered a map lookup by
scanning a list. Removing them cuts whole-process instructions of `medaka check` by 5.7% on a
26-module graph and by 14.3% on a 109-module graph, with byte-identical output, because most of the
removed work grows with the number of modules. CPU time on the 109-module graph fell about 6%
(minimum of three runs, shared box), less than the instruction count, which is consistent with
`check` being GC-bound. Peak RSS rose about 3% from the two new indexes.

| Change | Where |
|---|---|
| `methodValueCollisions` built a whole `NameScope` (imports and prelude tables) to read the module's own clashes | `resolve.mdk`, `name_scope.mdk` (`ownCollisions`) |
| `nameScopeOf` rebuilt the prelude's method and binding tables for every module, in `buildEnvMM` and in `scopeClassesOf` | `name_scope.mdk` (`PreludeNames`, `nameScopeWith`), `resolve.mdk`, `tc_mark.mdk` |
| `entryExhaust` built constructor decls for all N modules and kept the last | `resolve.mdk` (`importedCtorDeclsLast`), `tools/check.mdk` |
| `dedupBy` built a key string for empty and one-element lists | `support/util.mdk` |
| `monoSlotNonCovariant` scanned the whole polarity assoc list (`tabKeyEq` 40M calls) on every `TApp` unification | `invocation_basis.mdk` and the three writers of `dataParamPolarityRef`: a name index |
| `checkModuleFullDiags` rebuilt the exhaustiveness oracle over all accumulated data decls for every module | `exhaust.mdk` (`OracleAcc`, `buildOracleOver`), `tc_state.mdk`, `tc_module.mdk` |

## Method and controls

Workloads, run from the repository root with the Boehm heap pinned
(`GC_MARKERS=1 GC_INITIAL_HEAP_SIZE=2147483648`):

- small: `medaka check compiler/frontend/lexer.mdk` (26 modules loaded)
- large: `medaka check compiler/types/typecheck.mdk` (109 modules loaded)

Instructions are `valgrind --tool=callgrind` "I refs" for the whole process, from a baseline binary
built in a clean checkout of `085e63031` and a candidate binary built in the working tree. Counts are
exactly reproducible (two repeats of the small workload agree to the instruction). Both trees had
their in-tree prelude caches (`stdlib/core.mdki` and siblings) built by their own `make medaka`: a
baseline run in a tree without them costs 3.49G on the small workload instead of 3.23G, so a cold
tree is not comparable. CPU time is `/usr/bin/time` user+sys of an uninstrumented run, three
alternating runs per binary.

## Results

Instructions, whole process:

| Workload | Before | After | Change |
|---|---:|---:|---:|
| small, 26 modules | 3,229,966,752 | 3,044,326,113 | −5.7% |
| large, 109 modules | 30,020,460,750 | 25,734,533,358 | −14.3% |

Cumulative, as the changes were added (large workload measured at two points):

| Candidate | small | large |
|---|---:|---:|
| baseline | 3,229.7 M | 30,028 M |
| + scope split, `ownCollisions`, `importedCtorDeclsLast` | 3,165.0 M | not measured |
| + `dedupBy` fast path, polarity index | 3,089.9 M | 26,461 M (−11.9%) |
| + layered oracle | 3,044.3 M | 25,731 M (−14.3%) |

CPU seconds, `check compiler/types/typecheck.mdk`, user+sys, three runs each:
baseline 11.02 / 11.40 / 12.67, candidate 10.41 / 10.38 / 10.95. Minimum 11.02 → 10.38 (−5.8%).
Peak RSS 541–547 MB → 548–565 MB.

## Evidence and validation

- `medaka check` output of the baseline and candidate is byte-identical on both workloads.
- `check --json` output and exit code agree on 313 inputs: stdlib modules, compiler front-end
  modules, `test/exhaust_fixtures`, `test/check_match_fixtures`, `test/check_json_fixtures`, the
  module fixtures and `test/eval_modules_fixtures` (`diffcheck.sh.txt`, a shell script kept as text so no gate picks it up; run it against both binaries).
  Several of these carry non-exhaustive-match and guard warnings, which exercise the oracle.
- `MEDAKA_STRICT=1 medaka check compiler/driver/medaka_cli.mdk` is clean, so the whole compiler
  type-checks (`make medaka` alone does not gate on type errors).
- `medaka test` passes for `exhaust_test.mdk` (20/20, including a new test that
  `buildOracleOver` over an accumulated prefix has the same five tables as `buildOracle` of the
  concatenation, with constructor names colliding across front and two prefix batches; no
  fixture collides with a builtin row, which no program constructor can) and
  `name_scope_test.mdk`. Further tests added on review: the polarity index agrees with the table
  list through every writer, `seedCheckRunOver` agrees with `seedCheckRun` as the accumulated list
  grows, repeats, shrinks and restarts, and `ownCollisions`/`nameScopeWith` agree with
  `nameScopeOf`. Breaking the index order and the cache's extend arm each turns its test red.
- `diff_compiler_selfproc.sh` passes (58 ok, 0 failing) after `capture_goldens.sh --frozen
  selfproc_legA`; the golden removals are the signatures this change replaces.
- Per-function inclusive costs in the callgrind profiles were used to find candidates but not to
  size them. They double-count through recursion and move between callers from run to run (the
  oracle build read as 9% inclusive; removing it was worth 2.4% of the whole process). Only
  whole-process totals are claimed above.
- Not run locally: the full gate suite (the diff touches `compiler/support`, which makes preflight
  the full suite, left to CI). `test/snapshots/compiler/*.md` were re-blessed for the changed
  source files.

## Limits and follow-up

- One command (`check`) on two graphs of this repository's own modules. `build`, `run`, the LSP and
  the wasm path were not measured, though the polarity index, `dedupBy` and the oracle sit in the
  shared typechecker.
- The accumulated-oracle cache assumes a drive's `accData` only grows by appending
  (`workModules` appends `publicDataDecls prog` for every module, including served ones) and
  validates only its length. A shorter list rebuilds from scratch; an unrelated list of the same
  length in the same `CrossRun` would be wrong. `CrossRun` is fresh per drive.
- Left alone, still superlinear in module count on the 109-module graph: `memberOverlayDecl`
  (about 2.0G inclusive, a documented scan of the whole pool per imported member),
  `dedupPredicateSlotsTable` and `setFunPredicateSlots` (the cross-module slot table is re-deduped
  and re-indexed whole for every module; 0.6G after the `dedupBy` fast path), and `buildEnvMM`.
- The oracle's `typeCtors` list is still copied per module (`++` of the accumulated rows) and
  searched linearly; only the four map tables are incremental.
- `checkGuardExhaustivenessWith` still builds its own oracle per module (0.16G); its decl set is
  not a prefix of anything the typechecker holds.
