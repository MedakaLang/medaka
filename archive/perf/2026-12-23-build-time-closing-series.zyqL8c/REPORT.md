# Build times after the build-speed work: one series, and where the rest goes

**Status:** CLOSED RECORD.
**Date:** 2026-12-23
**Outcome:** measurement of the state after PRs #5831, #5836, #5848, #5851 and #5853
**Sources:** `804918b55` (PR #5853's head plus the commit that skips the interface write)
**Related work:** reports [build speed](../2026-12-22-build-speed.jWHS1Q/REPORT.md), [link import policy](../2026-12-23-link-import-policy.wsJy5Z/REPORT.md), [module store](../2026-12-23-module-store.O1looO/REPORT.md), [new worktree builds](../2026-12-23-new-worktree-builds.mlt9AS/REPORT.md), [box module store](../2026-12-23-box-module-store.LJWrTw/REPORT.md), [no-change build](../2026-12-23-no-change-build.Uj9NBm/REPORT.md)

## Conclusion

One series of `make medaka` in a long-lived tree, each build after one edit, against
the same series taken on `main` before the work began (first report above):

| Build | Before, wall / CPU-s | Now, wall / CPU-s | Target set |
|---|---:|---:|---:|
| edit in a leaf module (`tools/mcp.mdk`) | 4:47 / 699 | 1:10 / 78 | 1:30 / 150 |
| edit in a module nearly everything imports (`support/util.mdk`) | 6:05 / 871 | 2:04 / 167 | 2:15 / 350 |
| edit in the typechecker (`types/tc_unify.mdk`) | not taken | 1:40 / 112 | none |
| no source changed, build cache off, so it links again | 2:47 / 285 | 0:52 / 61 | 1:10 / 110 |
| no source changed, as a developer runs it | the same | 0:02 / 2 | the same |

The four targets set at the start are met. The fourth, a cold build, is in the new
worktree report: 4:45 to 4:58 and 506 to 526 CPU-seconds before, 1:00 and 69 now for a
new clone on a box that has built its commit, 4:02 and 288 from the seed.

What a build after an edit is made of now, from the stage lines of this series:

- The emit by the builder: 35 to 45 s for a leaf edit, single-threaded, 37 to 40
  CPU-seconds with every module served by the store. A call-stack profile of that
  emit: Core passes 34%, text emission 32%, serving stored modules and elaboration
  20%, the collector 38% across all of them. No one function is above 7%.
- Partition and link: 13 to 16 s, 26 s after the hub edit (ThinLTO link 18 s).
- After the link, when the edit is inside what the emitter imports (the typechecker
  and hub rows, about half of the compiler's modules): the new binary emits the
  stdlib package again, 24 to 25 s, to find it equal to the one linked.
- The stdlib's interface files: 9 s.

## Method and controls

`raw/series.sh.txt`, one run per row, in this tree with a private scratch directory
(build cache off, partition, ThinLTO and module stores empty at the start), 4 codegen
jobs, through the box's build queue. Load was 14 to 17 for the first three builds and 7
to 9 for the rest. Rows in order: a two-stage build (the emitter was already current,
so this is stage B alone with nothing cached: 3:15 and 511 CPU-seconds), the first
one-stage build after it (fills the module store: 1:38 and 114), the three edits, each
reverted after its build, the sources restored (1:28 and 98), and a build with no change
(0:52 and 61). Each build is followed by `medaka run` of a small program and by
`MEDAKA_STRICT=1 medaka --version`.

`raw/store-revisit.txt`: over the series' store, the builder's emit of the sources as
they are, with the hub edit applied again, and restored. Each serves all 439 modules,
writes nothing (2,331 files throughout) and takes 32 to 35 s; the first and third emit
the same IR.

## Limits and follow-up

- One run per row on a shared box. The before column is one run too.
- The restored-sources row is slower than the leaf row because it also emits the
  package again (`raw/stage-lines.txt`), not because the store missed.
- What could still be cut, with what was measured for each:
  - The package emit after an edit inside the emitter's imports, 24 s and about 25
    CPU-seconds on about half of edits. The step is needed: the package is the
    stdlib as the new compiler compiles it, and only the new binary can say that.
    Its cost was one quadratic constant, fixed after this series was taken: 7 to 8 s
    ([package emit report](../2026-12-23-package-emit.hNhXkT/REPORT.md)).
  - Early cutoff, an importer served when an import's interface did not change: 25
    CPU-seconds on a hub edit and 7 on a typechecker edit (module store report). It
    needs an audit of the ids a stored importer can hold of an import.
  - The interface write after an edit, 9 s. Keying the files on what the writer
    imports is not sound as it stands (no-change build report).
  - Emitting each module's code apart, so that an edit re-emits one module. The
    emitter's package mode serves only the bytecode VM, and the one native split
    there is, the prelude object, still lowers and walks the whole program and loses
    the Core passes across the boundary (`compiler/driver/build_cmd.mdk` records
    +52% to +300% run time on three small programs). It would be a new mechanism, and
    a slower `medaka` costs every test run more than a faster build saves.
