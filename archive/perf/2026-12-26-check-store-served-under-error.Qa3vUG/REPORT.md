# An error in a module no longer has every importer checked again

**Status:** CLOSED RECORD.
**Date:** 2026-12-26
**Outcome:** improvement, with one dead end (serving on the key alone)
**Sources:** baseline `6ff7dfd4d2a96d0cbb7edb6d43299e5f4be0fa46` (main); candidate the pull request this report is filed with, on that commit
**Related work:** [a module's facts and drive order](../2026-12-26-check-store-drive-order.KmtZs2/REPORT.md); [stored heads](../2026-12-26-check-store-heads.DpPCvA/REPORT.md); [the check store](../2026-12-25-check-store.AP4sjE/REPORT.md); `docs/design/IMPORT-COST-DESIGN.md`

## Conclusion

A type error in a module made the next `check` over a store typecheck every module
that reaches it: 26.89 G instructions and 166 modules for an error in a private body
of `frontend/parser.mdk`, where the same edit without the error costs 13.8 G and
checks 2. It now costs 13.74 G and checks 2, and prints the same text.

The cause: every type error is a row of the interface its module records (the
"sticky" diagnostics, which arm error recovery in the modules checked after it), so a
module with an error never had the identity its importers' files were recorded
against, and none of them was served.

A module whose check gives errors is now compared without them. The store's seed
passes on, for a module it has no file for, the identity its importers' files were
recorded against (`SeedState.sdExpected`, `compiler/driver/interface_files.mdk`).
When the module's check ends in errors and its interface without its own error rows
has that identity, the rest of the drive knows it by that identity
(`knownIdentity`, `compiler/types/serve_policy.mdk`) and its importers are served.
When the interface moved, they are checked under the error as before.

## Method and controls

- [errs.sh.txt](errs.sh.txt): a copy of the compiler's sources is checked from its
  driver's entry into an empty store and checked again; then, in each of four modules
  in turn, a private signed function with two errors is appended (checked twice), then
  one with one error, then the module is restored. `MEDAKA_STAGE_COUNTS=1` gives the
  modules typechecked. What each check prints is kept and compared between the arms.
- `perf stat -e instructions:u`, collector threads included. Both arms are default
  builds by the same builder, each with a store of its own. Instructions repeat to
  four digits between runs.

## Results

G instructions, modules typechecked:

| Workload | Before | After | Change |
|---|---:|---:|---:|
| store empty | 65.74, 442 | 65.75, 442 | 0.0% |
| store warm | 8.79, 1 | 8.80, 1 | +0.1% |
| error in a private body of `frontend/parser` | 26.89, 166 | 13.74, 2 | -48.9% |
| error in a private body of `frontend/ast` | 57.02, 374 | 19.70, 2 | -65.5% |
| error in a private body of `types/repr` | 44.36, 272 | 17.72, 2 | -60.1% |
| error in a private body of `tools/fmt` | 10.52, 9 | 9.69, 2 | -7.9% |
| the source restored | 8.79, 1 | 8.80, 1 | +0.1% |

All 18 checks print the same text in both arms.

## Dead end: serving on the key alone

The first version gave a module with errors the expected identity without looking at
its interface, on the argument that its importers' files were found under a key that
holds what importers read of it, and that a check ending in an error accepts nothing.
It measured the same (the third block of [measure.log](measure.log)) and an attack
review broke it with three counterexamples in eleven scenarios.

A module's key does not hold all an importer reads of it. In
[counterexample/](counterexample/) `peek` has no signature and its type is the
element type of a private `r = Ref []`, which the body of `ground`, a function with a
signature, fixes. That body is in no importer's key. With `ground` changed from
`setRef r [1]` to `setRef r ["a"]` and an unrelated error beside it, that version
served `link` with `peek : Unit -> List Int`, and the check printed an error in
`main.mdk` that is false of the files on disk; in the mirror case it left a real error
in `link.mdk` unsaid. A check with no store, and the baseline with one, print
neither mistake.

Only a module's check says what its interface is. The confirming comparison costs one
more rendering of the interface of a module that has errors, and all the review's
scenarios then print what a check with no store prints.

## Evidence and validation

- [measure.log](measure.log): the script's output for the baseline, the candidate and
  the dead end.
- `compiler/driver/module_store_test.mdk`: "a module with an error leaves its
  importers served, when what they read of it stands" fails on the baseline binary (3
  modules typechecked where 2 are right); "a module with an error and an interface its
  importers did not read has them checked" is the counterexample above.
- Two attack reviews by a second model, the second against the confirming rule; the
  pull request gives their results.

## Limits and follow-up

- The argument that a served importer says what its check under the error would say
  rests on what the armed flag does in a module that has no error of its own: it
  reports less of what follows from an error and nothing else
  (`typeErrorsArmed`, `headsMayBeMalformed`, `goalIsIllKinded`,
  `recoveredWrittenType`, `liveLocsOf`). A new reader of that flag that changes a
  warning, or a verdict in a module with no error, would break it.
- A module the drive checks and does not record (an open row a later module grounds,
  a C symbol claimed) has no interface to compare, and its importers are checked.
- An edited module's importers are still parsed whole whether or not it has an error
  (13 to 20 G where the warm check is 8.8 G).
