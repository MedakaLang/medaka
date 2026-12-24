# A unit's tables over the modules it sees, built in bulk

**Status:** CLOSED RECORD.
**Date:** 2026-12-24
**Outcome:** improvement
**Sources:** base `f5d260625` (PR #5910); candidate is the commit that adds this report
**Related work:** [the constructor plan a unit made sixteen times](../2026-12-24-unit-lowering-constructor-plan.YwPogL/REPORT.md)

## Conclusion

Lowering a unit builds tables over every module it sees: the emitter facts of each (a
function's arity, signature and workers, a value's types, a symbol's prototype), the
emitter's own tables of them, and the row tables of the linked bindings and exposed
bodies. Each was built a name at a time, with a lookup in one map and an insert that
copies a path in another, for about eleven thousand names a unit.

They are now built whole: the facts of the units seen in one sort
(`mergedUnitFacts`), the emitter's tables as a map over the facts and a union with the
unit's own rows, the row tables from one list.

| Lowering all 454 units and the entry, one process | Instructions | CPU |
|---|---:|---:|
| before | 263.1 G | 97.8 s |
| after | 226.6 G | 85.4 s |

14% fewer instructions. Every file the run writes to the unit store (1,818 files) is the
same bytes. With the constructor plan of the report above, the same run was 361.0 G two
changes ago.

A second change of the same kind is in the commit after: Core lowering built a table of
every constructor's "does its type have another constructor" twice a unit, for the few
constructors a `let` pattern names. It now asks the constructor plan the program carries.
The same run: 226.7 G instructions before, 220.1 G after (83.1 CPU-s, 80.1), the store
again the same bytes.

## Method and controls

- As in the report above: the emitter over `compiler/driver/medaka_cli.mdk`, one process,
  an empty private unit store, `perf stat -e instructions:u,task-clock`, both binaries on
  one tree and under one `MEDAKA_UNIT_COMPILER` word, then `diff -r` of the two stores.
- Order: a name two units hold takes the later unit's row, before and after
  (`map.fromList` keeps the last pair of a key; the test in
  `compiler/backend/llvm_emit_test.mdk` holds it). In the compiler's own 454 units no
  top-level name is in two units' facts.
- A whole-program emit has no facts of other units, so each union there is with an empty
  map.

## Results

callgrind over 12 units and the entry, collection on inside `tools.emit_units.lowerOne`
(instructions, before and after):

| | Before | After |
|---|---:|---:|
| merging the facts of the units seen | 643 M | 220 M |
| `buildEmitState` | 1,022 M | 343 M |
| `linkedRowsOf` and `exposeBodies` | 432 M | 240 M |

The totals of those two callgrind runs (7.6 G and 8.1 G) are not comparable: the window
holds one or two whole collections of a heap the front end filled, about 2 G each, and
callgrind charges a collection to the allocation that started it. Compare functions that
do not allocate much, or the `perf stat` totals.

## Limits and follow-up

- What still grows with the modules a unit sees, of 8.1 G for 12 units: the constructor
  plan (231 M), the merge above (220 M), the row tables (240 M), `buildEmitState`
  (343 M), and a second emit plan made only for the description of what the unit hands on
  (`planPackage` reads four of its fields; about 350 M). None is above 4%.
- The rest is the unit's own passes and emission, and the collector.
- A hub edit at three jobs spends about as much wall in the front end, which runs in one
  process and typechecks every importer again, as in lowering. That is the larger
  remaining cost, and it needs a cutoff by what a module uses of another, in the module
  store and in the unit key.
