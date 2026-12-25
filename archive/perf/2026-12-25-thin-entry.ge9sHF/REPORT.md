# A thin entry module does not shorten a build after an edit to the command line

**Status:** CLOSED RECORD.
**Date:** 2026-12-25
**Outcome:** rejected attempt
**Sources:** `0c0da451d` (the head of PR #5967) with and without the patch described
below; the patch is not kept.
**Related work:** [imports and copies by use](../2026-12-25-imports-and-copies-by-use.eZFPyn/REPORT.md),
`docs/design/SEPARATE-COMPILATION-DESIGN.md` (the record path).

## Conclusion

`compiler/driver/medaka_cli.mdk` is the entry of the compiler's own build and its most
edited module (26 of the last 400 commits that touch compiler sources). An edit to the
entry emits the whole program, because the record path keeps the entry unchanged. The
attempt moved `main` into a module of three lines, so that the command line is an
ordinary unit and its edits take the record path.

They do take it, and the build is no shorter: 28.7 and 32.1 s with the thin entry
against 29.6 and 36.1 s without, the emission itself slightly longer (18 to 21 s into
the build against 14.5 to 17.4 s). The import closure of the command line is the whole
program, so the part's front end is the whole front end, and the record path adds its
own planning to it.

What an edit at the top of the import graph pays is therefore the front end over every
module whose result is already stored, not the number of units lowered. A profile of
that floor is in the results.

## Method and controls

One worktree on the shared box (load 7 to 11), default `make medaka` through the build
slots with three codegen jobs, wall time of the whole command.

- **Patch.** `driver.medaka_cli` exports `cliMain` and keeps `main = cliMain ()`; a new
  `driver/medaka_main.mdk` imports `cliMain` and defines `main`; `CLI=` in
  `test/build_native_medaka.sh` names the new file. A `main` in a module that is not the
  entry does not run.
- **Edits.** A body in `driver/medaka_cli.mdk` changed (`stageExit code` to
  `stageExit (code + 0)`, then other spellings never built before: the shared build
  cache serves a result for sources it has seen, whatever entry the script names).
- **Floor profile.** A comment added to the entry of a scratch copy of the tree, emitted
  over stores that hold every unit, one unit job, under
  `perf record --call-graph dwarf,32768 -F 299` (`evidence/floor_prof.sh.txt`). Plain
  `-g` gives no call chains: the binary keeps no frame pointers.

## Results

| Build after a body edit in `driver/medaka_cli.mdk` | Whole command | Emission done at | Path |
|---|---:|---:|---|
| entry `driver/medaka_cli.mdk` | 29.6 s, 36.1 s | 14.5 s, 17.4 s | whole: "the entry driver.medaka_cli changed" |
| entry `driver/medaka_main.mdk` | 28.7 s, 32.1 s | 21.3 s, 18.0 s | record: "driver.medaka_cli changed … no other unit is lowered again" |

Inclusive shares of the floor emission, 11.2 s with one unit job
(`evidence/floor-profile.txt`):

| Part | Share |
|---|---:|
| the front end's drive (`driver.diagnostics.drivenGraph`) | 33.8% |
| of it: seeding the module store, which decodes the stored tree of every module | 17.3% |
| desugaring every module, stored or not | 10.9% |
| resolving every module, stored or not | 8.1% |
| elaboration (`elaborateModulesKeyed`) | 13.4% |
| loading and parsing (`driver.loader.visitModChecked`) | 7.0% |
| `types.private_mangle.mangleUnitsEvFor` | 6.3% |
| keying every unit and lowering the entry (`tools.emit_units.emitFrom`) | 4.5% |

The collector is about a quarter of the samples across all of it.

## Evidence and validation

`evidence/build-th2.txt` and `build-th3.txt` are the thin entry's two builds,
`build-ol5.txt` and `build-ol6.txt` the two with the old entry.
`evidence/closure_hits.py.txt` counts, for a module, the recent commits that touch no
module of its import closure: 6 of 354 for `driver.medaka_cli`.

## Limits and follow-up

Two builds an arm on a loaded box: the claim is that the thin entry buys nothing that
shows, not that it costs. The floor is the place to look next: decoding a stored
module's tree only when a unit of it is lowered, and desugaring and resolving only the
modules whose stored result is not used.
