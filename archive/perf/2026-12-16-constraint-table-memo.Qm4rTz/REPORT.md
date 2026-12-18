# Memoising the two constraint tables read once per occurrence

**Status:** CLOSED RECORD.
**Date:** 2026-12-16
**Outcome:** improvement. The self-check (`medaka check
compiler/driver/medaka_cli.mdk`) runs 1.07% fewer instructions at an 8 GiB
heap and 0.72% fewer at the default heap; its `check --json` output is
byte-identical.
**Sources:** base `ec84aa56ed` (worktree build); the change is the commit after
it on the branch `perf/tracking-20261214`.
**Related work:** [the lambda-to-loop chain](../2026-12-15-lambda-to-loop-chain.EBYnV1/REPORT.md),
whose profile found it.

## Conclusion

`support.util.lookupAssoc` was 2.3% of the self-check's samples. A DWARF
call-graph profile put 86 of its 116 samples under two callers:
`tc_shadow.declaredConstraintFor` (once per variable occurrence, through
`inferDictAtFound`), which scanned `funConstraintDeclaredRef`, and
`tc_occurrence.recordMethodDicts` (once per method occurrence), which scanned
`methodPredicateSlotsRef`. Both are lists read by first match and seeded with
the whole cross-module table, so every occurrence walked a list as long as the
program's constrained functions or method slots: a `List` used as a map, the
compiler's usual quadratic.

Each table now has a memo (`OrdMap (Option v)`) of the answers given. A
whole-table write empties it, and a row added in front records itself, so a
lookup answers what the first-match scan answered. Writers go through
`setFunConstraintDeclared`/`addFunConstraintDeclared` and
`setMethodPredicateSlots`/`addMethodPredicateSlots`, readers through
`funConstraintDeclaredFor` and `methodPredicateSlotsFor`. Both memo cells are
in the run class of `moduleCellsFrom`, as their lists are, so a carried
record never pairs one table with the other's memo. This follows
`funPredicateSlotsIdxRef`, the first-wins index the third table already had.

## Method and controls

Each arm is its own worktree build. `perf stat -e instructions:u` with
`GC_MARKERS=1`, rounds interleaved after one discarded warm-up, no source
edits during the runs.

## Results

| Heap | Rounds | Base | Change | Instructions |
|---|---:|---:|---:|---:|
| default | 4 | 79.517 G | 78.943 G | −0.72% |
| 8 GiB | 3 | 57.156 G | 56.547 G | −1.07% |

CPU at 8 GiB: 16.85 s base mean, 15.85 s; at the default heap 26.11 s,
25.76 s (round-to-round spread of the same arm is up to 2 s).

## Evidence and validation

- `check --json` of `compiler/driver/medaka_cli.mdk` (27,599 bytes) and of
  `stdlib/json.mdk` is identical between the arms.
- Module tests: `tc_shadow` 3, `tc_occurrence` 35, `tc_decls` 53, `tc_solve`
  29, `tc_module` 29, `tc_elab` 72, `tc_state` 18, `tc_types` 18, all pass.
- Rounds: `selfcheck-default-heap-4x.txt`, `selfcheck-8gib-3x.txt`.

## Limits and follow-up

- `lookupAssoc` keeps about 0.6% of the self-check in its other callers
  (`seedExplicitOverWild`'s map, `resolveMemberRows`, resolve's constructor
  checks).
- `tc_decls`'s and `tc_solve`'s other `lookupAssoc` calls read other tables,
  not measured here.
