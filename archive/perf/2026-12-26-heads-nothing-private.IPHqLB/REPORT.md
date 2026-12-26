# The heads of a served module hold nothing private

**Status:** CLOSED RECORD.
**Date:** 2026-12-26
**Outcome:** improvement
**Sources:** baseline `248b7bc6122e73fda84056b2f022b1bde730bb31` (main); candidate the pull request this report is filed with, on that commit
**Related work:** [stored heads](../2026-12-26-check-store-heads.DpPCvA/REPORT.md), which this continues; [saved syntax in three parts](../2026-12-26-saved-syntax-parts.dzqOKL/REPORT.md); [an error leaves importers served](../2026-12-26-check-store-served-under-error.Qa3vUG/REPORT.md); `docs/design/IMPORT-COST-DESIGN.md` §3

## Conclusion

A check of the compiler's driver with every module served cost 8.80 G instructions,
of which the entry's own typecheck is 0.3 G: the rest is what 441 imported modules
cost to bring in. Most of that was their heads. A module handed on as its heads
still held every private function, clause by clause with its patterns and source
spans, every private signature, every `test` and every `prop`: 18 MB of text for
the 441 modules, decoded, desugared, resolved and stamped on every check.

No stage reads a body of such a module, and the one thing another module reads of
its private functions is their names, to say of an import of one that it is declared
without `export`. Heads now leave the private functions out (`moduleHeads`,
`compiler/frontend/decl_heads.mdk`) and keep those names as text in one place. The
warm check is 6.56 G (-25.5%), the stored heads 7.2 MB, and every check that serves
modules gains: a body edit 6 to 24%, a check of one module as the entry, as the edit
hook runs it, 7 to 21%, a first check 5.1% (the stdlib's modules are served so from
the first).

## Method and controls

- [heads.sh.txt](heads.sh.txt): a copy of the compiler's sources is checked from its
  driver's entry into an empty store and checked again; a comment is appended to one
  module at a time with a check after each; an error is put in a private body of the
  parser and taken out; then three modules are checked as the entry, before and after
  an edit to each. `MEDAKA_STAGE_COUNTS=1` gives the modules typechecked and the heads
  read. What each check prints is kept and compared between the arms.
- `perf stat -e instructions:u,task-clock`, collector threads included. Both arms are
  default builds by the same builder, each with a store of its own, checking the same
  copy of the sources. Instructions repeat to four digits; the seconds are CPU time on
  a shared box and are given for scale.
- The profile is `perf record -e instructions:u` of the warm check, and a callgrind
  run for the call tree (`--toggle-collect=GC_collect_or_expand --collect-atstart=yes`).
  Callgrind counts SHA-256 seven times too high: valgrind hides the hardware
  instructions the runtime uses, so the fallback runs.

## Results

G instructions (CPU seconds):

| Workload | Before | After | Change |
|---|---:|---:|---:|
| store empty, 442 modules checked | 65.77 (23.3) | 62.41 (20.5) | -5.1% |
| warm, every module served | 8.80 (2.59) | 6.56 (1.92) | -25.5% |
| comment in `frontend/parser` | 13.81 (4.39) | 11.44 (3.77) | -17.2% |
| comment in `frontend/ast` | 19.82 (6.04) | 18.72 (6.57) | -5.5% |
| comment in `types/repr` | 17.81 (6.01) | 15.07 (6.02) | -15.4% |
| comment in `tools/fmt` | 9.70 (3.00) | 7.38 (2.79) | -23.9% |
| error in a private body of the parser | 13.74 (4.39) | 11.36 (4.35) | -17.3% |
| entry `types/tc_infer`, 84 modules served | 3.01 (0.85) | 2.39 (0.77) | -20.6% |
| entry `frontend/parser`, 21 served | 1.67 (0.45) | 1.55 (0.50) | -7.2% |
| entry `tools/fmt`, edited, 26 served | 0.99 (0.25) | 0.78 (0.23) | -21.2% |

All 14 checks print the same text in both arms.

Where the warm check's 8.8 G went before, by the call tree (callgrind's figures with
SHA-256 put back to what `perf` measures):

| Part | G | |
|---|---:|---|
| heads decoded from the store | 1.3 | 18 MB of text |
| module facts read | 1.8 | 20.3 MB, most of it stepped over byte by byte |
| typechecker set-up over every module's declarations | 1.4 | `stampGraphDecls` 0.75, `buildDeclEnvs` 0.44 |
| resolve | 0.85 | scope and imports of 483 modules |
| desugar | 0.3 | |
| SHA-256 of sources, heads and sections | 0.4 | |
| the entry's own check | 0.3 | |
| serving 482 modules | 0.14 | |
| collector, loader walk, the rest | 2.3 | |

## Two variants measured and not taken

**One clause for each private function**, with no pattern, so the module's scope
holds the same names: 7.16 G warm. 18,389 such clauses cost about 40,000 instructions
each, spread over the decode, the maps of every stage and the collector, with no one
place to fix.

**No trace of the private functions**: 6.42 G warm, and wrong. An attack review found
that an import of a private function lost its message: `resolve` asks the module's
exports for its unexported names to say "declared there without `export`", and with
the names gone it said the module has no such export, or suggested a near spelling,
or said the name is the prelude's. The text was wrong for a stdlib module on a first
check with no store, since those are read as heads too. Nothing was accepted or
rejected differently.

What is taken keeps one private function per module as a clause with no pattern,
whose replaced body lists the names of the others; `frontend.visibility` reads the
list into the module's unexported names. That costs 0.14 G of the 2.38 G. A second
attack review of it, over what else reads a private name (suggestions, ambiguity, a
name both imported and declared, attributes, names equal to the prelude's, every
private name of every stdlib module, edit sequences that add, rename, export and
unexport, `run`, `test` and `build` over one store), found no difference in 490
scenarios.

## Evidence and validation

- [measure.log](measure.log), [profile.txt](profile.txt).
- `compiler/frontend/decl_heads_test.mdk`: five tests of the cut (what is left out,
  the one declaration that stays, a declaration under an attribute and a pinned
  function kept, a module with nothing private unchanged, the names read back).
- `compiler/driver/module_store_test.mdk`: an import of a served module's second
  private function, bare, misspelt and through an alias, says what a check with no
  store says.
- `compiler/driver/interface_files_test.mdk` holds the saved heads of every stdlib
  module equal to the driver's heads of its saved whole.

## Limits and follow-up

- An exported function still keeps every clause with its patterns (9,400 clauses,
  4,900 of them later clauses of a function already there). What reads a served
  module's patterns is not yet established; one clause for each function would be the
  next cut.
- A store's facts file held two fields its only reader steps over, the schemes of
  the module's row and its binder rows: 14 MB of 21 MB. The next commit stops writing
  them ([report](../2026-12-26-store-facts-unread-fields.Wqcvf6/REPORT.md)).
- After an edit, the edited module's importers are read as heads and then again
  whole (11.4 G where the warm check is 6.6 G), because whether they will be served is
  known only after the edited module's check.
