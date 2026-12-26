# A module the check store serves takes its clause and guard warnings from its file

**Status:** CLOSED RECORD.
**Date:** 2026-12-26
**Outcome:** improvement
**Sources:** baseline `5ed3572d2` (the saved-syntax parts), candidate the pull request this report is filed with
**Related work:** [the check store](../2026-12-25-check-store.AP4sjE/REPORT.md); [saved syntax in three parts](../2026-12-26-saved-syntax-parts.dzqOKL/REPORT.md); `docs/design/IMPORT-COST-DESIGN.md`

## Conclusion

`check` of `compiler/driver/medaka_cli.mdk` loads 435 modules. With every module but the
entry served from the check store it still cost 21.15 G instructions, and 1.30 G of what
is not the collector's was the guard, clause, derive and prelude-shadow passes run over
the full tree of every module. Their rows were already in each module's file: a check
writes them (`persistChecked`), a later check decoded them (`fsCarried`) and no reader
took them.

The drive now names the modules it served (`DriveOutputs.doServed`, where it counted
them), and the diagnostics fold gives those modules the rows their file carries. A
module whose file was read and which the drive then checked has its rows computed: that
file was written by a check under other imports.

Warm check of the compiler: 21.151 G to 18.775 G instructions (-11.2%), 5.6 to 4.6
CPU-seconds, same output.

## Method and controls

- `./medaka check compiler/driver/medaka_cli.mdk` three times per arm, each arm with a
  store of its own (`MEDAKA_CACHE_DIR`); the first fills the store, the second and third
  are the measurement. `perf stat -e instructions:u,task-clock`, collector threads
  included. Both binaries are default builds by the same builder.
- The first check of each arm, which serves nothing, is the control: the change must
  leave it alone.
- Profile: `valgrind --tool=callgrind --toggle-collect=GC_collect_or_expand
  --collect-atstart=yes`, which leaves the collector out. Read it for what moved, not
  for the size of the win.

## Results

| Workload | Metric | Before | After | Change |
|---|---|---:|---:|---:|
| compiler check, store warm | G instructions | 21.151 | 18.775 | -11.2% |
| compiler check, store warm | CPU-seconds (two runs each) | 5.48, 5.84 | 4.60, 4.63 | -18% |
| compiler check, store empty | G instructions | 66.493 | 66.493 | 0 |
| `rawTreeDiags`, inclusive, collector excluded | G instructions | 1.30 | 0.01 | |

The native saving (2.38 G) is larger than the pass's own instructions (1.29 G): the rest
is collection of what the passes allocated.

What the warm check still does for modules it serves, collector excluded, of 18.2 G:
parse 5.56 G, read the modules' fact files 3.00 G, resolve 3.79 G (body checks 1.98 G of
it), compute each module's key from its desugared tree 1.84 G, desugar 1.14 G, the
drive 2.13 G. A served module's tree is read whole by each of these and its bodies by
none of the readers after resolve.

## Evidence and validation

- `compiler/driver/module_store_test.mdk`, "a served module's clause and guard warnings
  are its file's, and a module checked again has them computed": a served check runs the
  passes over one module (the entry) where it ran them over four, and says what a check
  with no store says; a constructor added two re-export hops away is reported.
  Run against the baseline binary it fails on the count of passes and nothing else.
- [seq.sh.txt](seq.sh.txt): eleven edits to a five-module project (entry, signed body,
  constructors added and removed through a re-export, guards fixed and broken), each
  followed by a check with no store and two over a store. Equal output at every step on
  both arms.
- An adversarial review ran some eighty further steps (aliases, wildcards, two roots on
  one store, test siblings, `deriving` over an imported field type, prelude shadows,
  modules with errors, a local file shadowing a stdlib module) and found no difference.
- `test/diff_compiler_selfproc.sh` 58 ok; `test/arch_boundaries_test.mdk` 136 passed;
  `types/typecheck.mdk` 1883 code lines before and after.

## Limits and follow-up

- `check --json`, the MCP check and the LSP have no check store; nothing changes there.
- The rest of the list above is one problem: a module the store will serve is still
  parsed, desugared and resolved whole. Whether it will be served can be known from its
  source digest, its imports and what its file recorded, before any of that; such a
  module can be handed on as its heads, as a stdlib module is. That is the next step.
