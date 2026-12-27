# A part reads its unchanged modules as heads; a plain link takes lld

**Status:** CLOSED RECORD.
**Date:** 2026-12-27
**Outcome:** improvement
**Sources:** base `26a70cc49` (main); candidate the pull request this report is filed with, merged with that commit
**Related work:** [`docs/design/IMPORT-COST-DESIGN.md`](../../../docs/design/IMPORT-COST-DESIGN.md) §10.1; [the report on the whole emission](../2026-12-27-emit-heads-first.rRQ0ic/REPORT.md)

## Conclusion

Two changes to what a development build and a test run cost, measured apart.

**A part of the program.** When a few modules changed since the last emission, the
emitter lowers those units alone, from a front end run over their import closures. That
front end read every module of the closure whole: parsed bodies desugared and resolved,
and each unchanged module seeded from its checked tree. It now reads an unchanged
module as its heads and seeds it from its facts file, as an emission of the whole
program has done since the report above. One module changed, one lowering process:

| changed module | modules in the part | read as heads | every body | heads | |
|---|---|---|---|---|---|
| `types.tc_unify` | 71 | 67 | 13.11 G | 10.51 G | -20% |
| `backend.llvm_emit` | 142 | 138 | 21.24 G | 17.11 G | -19% |
| `tools.fmt` | 49 | 45 | 9.51 G | 7.99 G | -16% |
| `types.tc_unify` and `frontend.desugar` | 72 | 67 | 14.35 G | 12.55 G | -13% |
| `frontend.parser` | 44 | 40 | 13.66 G | 12.69 G | -7% |
| `string` (stdlib) | 6 | 2 | 6.16 G | 6.14 G | 0% |

Instructions, user code. CPU time follows (4.0 to 3.2 s for the first row). In every row
the two emissions leave the same bytes: the entry's IR, the manifest, every new file of
the unit store, and standard error.

The day's build notes of this box (2026-12-26) hold 381 such builds of 1,020, so this
is the most frequent emission.

**A link that is not ThinLTO's.** `medaka build` took the lld beside clang for a ThinLTO
link and the system's linker for any other, which is what links the probe of every
`medaka test` run. The probe of a compiler test is some 190 objects:

| linker | CPU-s, three runs | instructions |
|---|---|---|
| GNU ld 2.44 | 0.43 to 0.54 | 0.97 G |
| lld 21.1.8 | 0.12 to 0.17 | 0.24 G |

Such a link now takes the lld beside clang too. A whole test run costs 0.5 to 0.7 G
fewer instructions: 23.20 G to 22.47 G for `compiler/ir/core_ir_lower_test.mdk` (-3.1%),
32.03 G to 31.50 G for `compiler/types/tc_unify_test.mdk` (-1.7%), 3.78 G to 3.72 G for
`compiler/support/ordmap_test.mdk` (-1.6%). `MEDAKA_NO_LLD=1` keeps the system's
linker; macOS links with its own either way.

## Method and controls

**The part.** [`pa_emit.sh.txt`](pa_emit.sh.txt) is the build's own emission of the
compiler by hand: the tree's builder as the emitter, a private module store and unit
store, one lowering process, `MEDAKA_STORE_CUTOFF=1`. One run fills the two stores
(308 G). [`pa_round.sh.txt`](pa_round.sh.txt) then appends a private function to the
module named, copies the two stores twice, and emits over each copy: arm A with
`MEDAKA_HEADS_FIRST=0`, arm B without (`PROBE` gives another text to append, `EDIT` a
substitution to make in place of it). It compares standard output, the manifest with
the store's path removed, the two unit stores file by file, and standard error less
the stage counts, and restores the tree. Arm B must count `emit.heads` above zero, or
the comparison proves nothing. [`rounds.txt`](rounds.txt) is the log of the six rounds.

The tree was built with two stages before the rounds, so the builder is this tree's
emitter.

**The link.** The linker's arguments and the two temporary objects of one probe link
were saved through a wrapper named `ld` on `PATH`, and the link was replayed three
times under each linker with `perf stat`. The test runs were three of each arm in turn,
`MEDAKA_NO_LLD=1` against the default, on the commit before the part's change.

The box was shared, under a load average of 8 to 9, so instruction counts are the
figure to read.

## Results

Beyond the six rounds, with the same comparison:

- A function added to `types.tc_unify` and exported: 13.14 G to 10.55 G, same bytes.
- `types.tc_unify` and `types.typecheck` changed, 22 unchanged modules between them in
  the import graph. With a private function added to each, 21.24 G to 17.90 G; with an
  exported one, which has the 22 checked again, 26.12 G to 21.61 G. A module is read as
  its heads only when each of its imports is, so the 22 keep their bodies in both
  cases (112 of 136 are read as heads) and no attempt ends for a module the store does
  not serve. Same bytes.
- A body other units read (`nothingChanged` of `tools.emit_units`, to which
  `tools.emitter_cmd` is then added and the part emitted a second time): 55.52 G to
  31.68 G, same bytes.
- `support.ordmap`, near the bottom of the import graph: 5.87 G to 5.70 G, same bytes.
- A type error in the changed module: the attempt on the part ends, and the whole
  program is emitted to report it, in both arms; the two print the same five lines and
  end with the same status (55.0 G with every body, 38.5 G with heads, which is the
  whole emission's own difference).

## Evidence and validation

`test/build_cmd_test.mdk` holds a small program to the same comparison: a part over
three modules read as their heads and one that keeps its bodies for the interface it
declares, and a part whose module store lost a facts file, which starts the run again
with every body. A third test builds one program under `MEDAKA_NO_LTO` with and without
`MEDAKA_NO_LLD` and compares what the two print.

## Limits and follow-up

- What is left of a one-module emission is first of all the load: the source of every
  module of the program is read and its saved syntax decoded before the part is
  planned (about 3.7 G of the 10.5 G left for `types.tc_unify`).
- A build whose changed module has a type error emits the whole program to report it
  (38.5 G here, against 10.5 G for a part that succeeds).
- After a one-module build links, the stdlib package is emitted (16.7 G) and the
  stdlib's interface files are written (21.5 G) by the new binary whenever the edit is
  in the emitter's own sources: together more than the emission and the link. Both are
  bound by the front end over the stdlib, which the interface write runs once a target
  profile.
- lld was measured on Linux x86-64 alone.
