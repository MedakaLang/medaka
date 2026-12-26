# A module the check store serves is loaded as the heads the store keeps

**Status:** CLOSED RECORD.
**Date:** 2026-12-26
**Outcome:** improvement, with a cost on a first check
**Sources:** baseline `5d822d899` (main, with the store's carried rows), candidate the pull request this report is filed with as it stood on that commit; it was rebased onto a later main after these numbers were taken
**Related work:** [the check store](../2026-12-25-check-store.AP4sjE/REPORT.md); [carried rows](../2026-12-26-check-store-carried-rows.LrUn4G/REPORT.md); [saved syntax in three parts](../2026-12-26-saved-syntax-parts.dzqOKL/REPORT.md); `docs/design/IMPORT-COST-DESIGN.md`

## Conclusion

A check that served 437 of 438 modules from its store still parsed, desugared and
resolved all of them whole. It now keeps a module's heads (its declarations without
their bodies) by the module's text, loads those in place of a parse, and hands the
module on so when the drive will serve it and resolve has already read its bodies
against the same imports.

Check of the compiler's driver with the store warm: 19.05 G to 8.63 G instructions
(-54.7%), about 6.3 to 2.8 CPU-seconds. A private binding added in the parser, which
some 160 modules reach: 19.85 G
to 13.91 G (-29.9%). Two costs: a first check over an empty store is 65.51 G to 69.23 G
(+5.7%), and a check after an export is added to a module 386 others import is 62.52 G
to 64.76 G (+3.6%).

Three adversarial reviews ran against it. The first two each found a stale accept that
needed a change of the answer on internal primitives; the third found none in this
change and one that is on main today, in what a test sibling reads. All three are fixed
here and pinned by tests.

## Method and controls

- [measure.sh.txt](measure.sh.txt): a copy of the compiler's sources is checked from its
  driver's entry by the two binaries, each with a store of its own, through a sequence
  of edits to the copy. `perf stat -e instructions:u,task-clock`, collector threads
  included; `MEDAKA_STAGE_COUNTS=1` gives the modules checked and parsed. Both binaries
  are default builds by the same builder, and both check the same copy.
- The whole sequence was run once and its first six lines again:
  [measure.log](measure.log). Instructions repeat to four digits; CPU-seconds vary by a
  second with the box's load and are given as a range.
- A baseline tree whose sources moved under its binary serves no stdlib module from the
  files beside it and reads 20 G where 19 G is right. The `parsed=` column shows it
  (441 where 438 is right); the arm was rebuilt before these numbers were taken.

## Results

| Workload | Metric | Before | After | Change |
|---|---|---:|---:|---:|
| store warm | G instructions | 19.052 | 8.626 | -54.7% |
| store warm | CPU-seconds, five runs each | 5.99 to 7.19 | 2.65 to 3.02 | about -55% |
| store warm | modules parsed | 438 | 1 | |
| entry edited | G instructions | 19.049 | 8.628 | -54.7% |
| private binding added in `frontend/parser.mdk` | G instructions | 19.854 | 13.909 | -29.9% |
| the same | modules parsed | 438 | 165 | |
| export added in `support/util.mdk` (387 modules checked) | G instructions | 62.524 | 64.759 | +3.6% |
| store empty | G instructions | 65.514 | 69.228 | +5.7% |

Where the costs come from:

- **Store empty.** The heads of 437 modules are 15.8 MB of text (the sources are 14.1 MB)
  and are written once per text. By a per-function comparison of the two arms
  (`perf record`), about 1.5 G is the s-expression renderer and the string and byte
  primitives under it, and 1.8 G is marking: the check collects 16 times where it
  collected 14. Writing the heads when each module is parsed and not when the check
  ends was tried and moved the total by 0.2 G.
- **An export added below everything.** The load reads 437 kept heads, the seed then
  finds 386 modules without facts under their new keys, and those are read again whole.
  The 2.2 G is read as the cost of the heads loaded and then dropped; it was not
  profiled apart.
- **A body edit.** A module is handed on as heads only when every module it imports is,
  because a module handed on so may not be checked (`refuseHeads` is an internal error).
  So the modules above the edited one are parsed (165 in all) although the drive then
  serves them. A fallback in place of that error would put this case near the warm one.

What the warm check still does (8.6 G): the collector 1.5 G, reading s-expressions 1.2 G
with 0.8 G of byte access under it, SHA-256 0.4 G. It reads 42 MB of text: 15.6 MB of
heads and 26 MB of facts.

## What says a module's bodies were read

A module handed on as heads is not seen by resolve's checks of bodies: unbound names and
the guard on internal primitives. So the store has to hold that resolve read them, and
that fact is not the facts file's:

- It depends on whether the module may name an internal primitive (`--allow-internal`,
  `allow-internal = true`), which no key of the store holds. A module stored under a
  grant was served to a check without one (first review).
- It depends on what each import exports. The file is now beside the facts, by trust
  (`m.mdkr0`, `m.mdkr1`), and holds a mark of the identities the facts record; it counts
  only while the facts record the same ones (`interface_files.recordedNow`). Keyed by
  the module's key alone it outlived a change the key does not see (second review).

The key did not see that change because `frontend/observed_decls.mdk` dropped the
definition of a signed function whole, and `export` may be written on the definition
and not on the signature. Its head is now kept when the definition carries the word.
The third review's finding is in the same module: a test sibling reads every name its
subject imports, and the names an import lists were cut to those a declaration writes
even then. A sibling that is not the entry was served after its subject took a name
from another module, and the check said `ok` where it has a type error. That one
reproduces on main.

## Evidence and validation

- `compiler/driver/module_store_test.mdk` (38 tests, 7 new): a served module is read as
  kept and not parsed, one checked again is parsed; damaged and missing heads; a module
  kept under a grant and checked without it; the two reproductions of the first and
  second review; a marker of other recorded imports; a served test sibling whose subject
  takes a name from another module.
- `compiler/frontend/observed_decls_test.mdk` (13, 2 new): a function exported where it
  is defined; what a sibling reads of its subject's imports.
- `compiler/driver/interface_files_test.mdk` (18, 1 new): heads from a keeper, and the
  load after it. `compiler/frontend/resolve_test.mdk` (115, 1 new): a stored check
  stands for a module's bodies, never for the entry's.
- [seq2.sh.txt](seq2.sh.txt): 29 steps over a five-module project, each a check with no
  store beside two over a store: body, signature and constructor edits at each layer, a
  type error that reaches an importer, other entries, kept files removed and damaged, a
  test sibling, a local module named as a stdlib one, the grant on and off. Equal at
  every step.
- The three reviews compared, by their own count, about 220, 430 and 420 further steps.
  Their reproductions
  are beside this report: [the first](repro_import_supplies_name.sh.txt),
  [the second](repro_clause_export.sh.txt), [the third](repro_sibling.sh.txt).
- `test/diff_compiler_selfproc.sh` 58 ok after `frontend.resolve`'s golden was captured
  again (two signatures changed, one binding added); `test/arch_boundaries_test.mdk` 136;
  `sh test/arch_ratchet.sh` no rise; lint counts of the touched files as before.

## Reproduction

`sh measure.sh.txt` with its paths changed to two built trees and a scratch directory;
`sh seq2.sh.txt <tree>` for the sequence.

## Not done

- `check --json` and the MCP check do not read the store.
- The stdlib's own modules are served from a store whole: the checker claims their C
  symbols as it reads them.
- A surface smaller than heads, and facts read by declaration (the design's steps 4 and
  5), which is where the warm check's remaining text goes.
