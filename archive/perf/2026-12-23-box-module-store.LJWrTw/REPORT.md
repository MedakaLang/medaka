# One module store for the box

**Status:** CLOSED RECORD.
**Date:** 2026-12-23
**Outcome:** improvement
**Sources:** base is the head of PR #5851 (`65492a99b`); candidate is `0ee109296`, the commit before this report
**Related work:** PR #5848 (module store), PR #5851 (a new worktree's first build); reports [module store](../2026-12-23-module-store.O1looO/REPORT.md), [new worktree builds](../2026-12-23-new-worktree-builds.mlt9AS/REPORT.md)

## Conclusion

The builder of a one-stage `make medaka` kept its per-module typecheck results in the
tree's own `.medaka/module-store`, in files named by the source's path. A new worktree
started with none and paid for filling one, and a tree could not be served what another
tree had already checked, although the keys of the two were equal.

Store entries are now named by their key, and the builder's default store is one
directory for the box, `$MEDAKA_SCRATCH/medaka-module-store`. The first build of a new
clone with one edited module and a taken builder, over a store that already holds the
modules of its commit, took **1:00 and 69 CPU-seconds** at 4 codegen jobs, twice, in two
clones with different edits. That is what a rebuild after a leaf edit costs inside a
long-lived tree. The same build was 1:57 to 2:06 and 128 to 138 CPU-seconds with a
store of its own (new worktree report), and 4:45 to 4:58 and 506 to 526 CPU-seconds
before PR #5851.

Only the first tree to build a given set of sources with a given builder fills the
store. In this tree that build, a one-line edit over an empty store, took 1:35 and 109
CPU-seconds.

The store grows where it used to be overwritten: 119 MB for one full set of the
compiler's 438 modules, 1 to 7 new entries for a leaf edit, and up to about 95 MB for
an edit to a module nearly everything imports. The build script deletes, once a day,
every file no build has read for more than two days.

## Method and controls

`raw/three-clones.txt`: three `git clone --shared` trees of the candidate commit, which
each clone's `origin/main` is pointed at so that tree A may store a builder. All three
share a private, initially empty build cache and a private, initially empty module store
named by `MEDAKA_MODULE_STORE`; the partition and ThinLTO caches are the box's and were
warm. Each build is `test/build_native_medaka.sh` under `/usr/bin/time -v`, one run, 4
codegen jobs, through the box's build queue, at a load of 8.6 to 9.6.

- A: unedited; a cold two-stage build that stores a builder. Because the variable was
  set for this build too, its emitter wrote the store. A two-stage build does not do
  that by default, and A's figures (4:49, 367 CPU-seconds) include two fills and are not
  a measurement of anything here. The entries it wrote serve the builder, because a
  tree's emitter and its `medaka` carry one build fingerprint.
- B: one expression edited in `compiler/tools/mcp.mdk`; takes the builder.
- C: one comment line added to `compiler/tools/fmt.mdk`; takes the builder.

`raw/default-path.txt`: this tree, with nothing set, after a two-stage build had
replaced its builder: the tests of the change, a one-stage build after a one-line edit
(the box's store did not exist yet), a build after reverting it, and the sweep, with a
file planted in the store and dated five days back.

## Results

| Build | Wall | CPU-s | Store after |
|---|---:|---:|---|
| B: new clone, one edit, taken builder, store holds its commit | 0:59.9 | 69.2 | 439 entries, 120 MB (1 new) |
| C: the same with another edit | 0:59.1 | 68.5 | 446 entries, 122 MB (7 new) |
| this tree, one edit, first build over the box's empty store | 1:35 | 109.1 | 438 entries, 119 MB |

The planted five-day-old file and its directory were gone after the next build; the
tree's old `.medaka/module-store` is removed by the same step.

## Evidence and validation

- `compiler/driver/module_store_test.mdk`, 8 of 8: among them, the same sources at two
  root directories over one store (the second drive writes nothing, is served, and
  emits the IR an emit without a store does), and a module in version A, then B, then A
  again (the third drive is served and both versions are kept). Against a binary from
  before the change these two fail.
- `compiler/driver/interface_files_test.mdk` 12 of 12, `test/arch_boundaries_test.mdk`
  135 of 135, `test/diff_compiler_partition_edits.sh` (emits over a store twice and
  compares the IR), `make snapshot-check`.
- Every build above was followed by `medaka run` of a small program and by
  `MEDAKA_STRICT=1 medaka --version`.

## Limits and follow-up

- A store key holds a module's id, its source, the sources of all it imports, the
  prelude and the compiler's fingerprint. It does not hold which project the module
  belongs to, whether that project may use internal externs, or whether the module is
  the stdlib's. Sharing is sound here because the build script's builder emit is the
  store's only writer and compiles one project. A second writer for another project
  would need those in the key first.
- The sweep relies on file access times. On a filesystem that does not keep them an
  entry is deleted two to three days after it was written and checked again when next
  needed.
- Not measured: how large the store gets over a week of the box's real builds. The
  bound is the bytes builds write in three days.
- An older builder pointed at the box's store keeps naming entries by path. It is
  served only its own tree's entries, as before, and the sweep removes them.
