# A module's recorded facts no longer depend on which module was checked first

**Status:** CLOSED RECORD.
**Date:** 2026-12-26
**Outcome:** improvement (a regression on main, removed)
**Sources:** baseline `203434efe6a787b41fefd25be8dc131b19f580cf` (main); candidate the pull request this report is filed with, on that commit
**Related work:** [stored heads](../2026-12-26-check-store-heads.DpPCvA/REPORT.md), whose body-edit figure this restores; [the check store](../2026-12-25-check-store.AP4sjE/REPORT.md); `docs/design/IMPORT-COST-DESIGN.md`

## Conclusion

On main, the first edit of a module after a check of the whole program had the next
`check` typecheck every module that reaches it, where the edited module and the entry
are right. A comment appended to `frontend/ast.mdk` cost 60.35 G instructions and
checked 374 modules; with this change it costs 19.81 G and checks 2. For some modules
(the parser, the lexer, the loader, the formatter) it happened on every edit, not only
the first.

The cause is one table. Since `a7381d1a9` a module's check builds the method rows of
every interface no module before it read in the drive (`growMethodRows`,
`compiler/types/tc_module.mdk`), and the slots of those rows were left in the table a
module's recorded interface takes its new rows from. So the first module checked in a
drive recorded three rows of the prelude's (`Traversable.sequence`,
`Traversable.traverse`, `Foldable.foldMap`), and a module checked alone, with everything
before it served, recorded them where its earlier recording did not. Its identity
moved, and every importer was checked again.

A module now leaves in that table the rows of the interfaces it declares, and no
other (`ownMethodSlotRows`). The rows it built for other modules' interfaces are
answered by the drive's row universe, which every later check reads before the table.

## Method and controls

- [touch.sh.txt](touch.sh.txt): a copy of the compiler's sources is checked from its
  driver's entry into an empty store, checked again, and then a comment is appended to
  one module at a time, with a check after each; then a second comment to each.
  `MEDAKA_STAGE_COUNTS=1` gives the modules typechecked.
- [edits.sh.txt](edits.sh.txt): the same copy through a private binding added in the
  parser and an export added in three modules.
- `perf stat -e instructions:u`, collector threads included. Both arms are default
  builds of the same commit by the same builder, each with a store of its own.
  Instructions repeat to four digits between runs.

## Results

A comment appended to one module, after a check of everything (G instructions, modules
typechecked):

| Module edited | Before | After | Change |
|---|---:|---:|---:|
| `frontend/parser` | 27.59, 166 | 13.81, 2 | -49.9% |
| `frontend/lexer` | 28.02, 172 | 13.19, 2 | -52.9% |
| `frontend/ast` | 60.35, 374 | 19.81, 2 | -67.2% |
| `support/ordmap` | 59.61, 368 | 19.50, 2 | -67.3% |
| `types/repr` | 45.68, 272 | 17.79, 2 | -61.1% |
| `types/tc_scope` | 27.85, 154 | 13.46, 2 | -51.7% |
| `driver/loader` | 25.89, 149 | 13.24, 2 | -48.9% |
| `ir/core_ir_lower` | 20.44, 53 | 12.67, 2 | -38.0% |
| `frontend/resolve` | 32.21, 171 | 14.57, 2 | -54.8% |
| `tools/fmt` | 10.57, 9 | 9.69, 2 | -8.3% |

A second comment to the same module was served before for six of the ten (the module
was again the first one checked) and checked everything above it again for the
parser, the lexer, the loader and the formatter, whose recordings had moved back when
a later edit checked them behind another module. After the change all ten check 2
modules both times.

| Other workloads | Before | After |
|---|---:|---:|
| store empty | 65.75 G, 442 checked | 65.76 G, 442 |
| store warm | 8.79 G, 1 | 8.79 G, 1 |
| private binding added in the parser | 27.59 G, 166 | 13.79 G, 2 |
| export added in `types/chain_key` | 24.35 G, 142 | 24.35 G, 142 |
| export added in `support/util` | 60.70 G, 390 | 60.72 G, 390 |

The private binding in the parser is the workload the stored-heads report measured at
13.91 G before `a7381d1a9` reached main.

## Evidence and validation

- [measure.log](measure.log): both scripts' output, both arms.
- `compiler/driver/module_store_test.mdk`, "a module checked alone, where an earlier
  check read a module before it, leaves its importers served": four modules in a
  chain, the second edited. It fails on the baseline binary (3 modules typechecked
  where 2 are right) and passes here.
- A three-module program whose second module calls a method with a constraint of its
  own, declared in the first, and `traverse`: the same output on the VM, the tree
  evaluator and a native build, and from unit builds over a module store through a
  body edit of the second module and an edit of the entry, both arms.
- `compiler/types/{drive_independence,tc_module,module_interface,serve_policy,prelude_interface}_test.mdk`
  pass; `test/diff_compiler_selfproc.sh` 58 ok, the frozen scheme golden of
  `types.tc_module` gains the one new binding.

## Limits and follow-up

- An export added to a module still has every module that reaches it checked again
  (142 for one with four direct importers): a module's key holds each import's key
  whole, whatever the importer uses of it. That is the next step of
  `docs/design/IMPORT-COST-DESIGN.md`.
- An edited module's importers are served but parsed whole (13 to 20 G where the warm
  check is 8.8 G), as the stored-heads report says.
- Nothing pinned this before: the store's tests edit the lowest module of their
  program, which is the first one checked in every drive.
