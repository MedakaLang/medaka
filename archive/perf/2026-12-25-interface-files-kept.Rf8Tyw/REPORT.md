# A tree linked again from the same sources keeps its stdlib interface files

**Status:** CLOSED RECORD.
**Date:** 2026-12-25
**Outcome:** improvement
**Sources:** baseline: `5db4c7cc7` (main after PR #5967); candidate: the commit this
report is filed with. One tree, one builder, the same sources in both arms.
**Related work:** [a build with nothing to do](../2026-12-23-no-change-build.Uj9NBm/REPORT.md),
[imports and copies by use](../2026-12-25-imports-and-copies-by-use.eZFPyn/REPORT.md),
`compiler/BOOTSTRAP.md` (the paragraph on `.medaka/stdlib-interfaces.stamp`).

## Conclusion

`make medaka` ends by writing the stdlib's interface files with the binary it built
(`medaka interface write --stdlib`). That write costs 30.4 G instructions and 10 to 12
CPU-seconds, more than the unit emission of an ordinary edit, and it ran whenever the
binary's bytes were not those of the binary that wrote the files.

A binary's bytes hold the commit and the date of its link. So a tree whose sources had
already been built was written again in full after a commit, on a new day, and whenever
the build cache had evicted its binary, and each time the 279 files came out byte for
byte as they were. On this box that is the most common build there is: of the 24
emissions other sessions' builds recorded in the build notes, 11 said "no module changed
since the last emission".

The stamp and the kept sets now name what made the binary in place of its bytes: its
name in the build cache less the commit and the date (`iface_maker`). A build after a
commit goes from 16.7 to 20.0 s down to 6.0 to 7.5 s.

## Method and controls

One worktree on the shared box (12 cores, load 11 to 16 during the runs), default
`make medaka` (one stage, units) through the build slots with three codegen jobs.
Wall time of the whole command, with the build's own stage times
(`evidence/edit_time.sh.txt`).

- **Is the write needed after a commit?** The tree at `5db4c7cc7` was built, its 279
  interface files copied aside, an empty commit made, the tree built again (the cache has
  no binary under the new commit, so it links and writes), and the two sets compared
  with `diff -rq`: no file differs. The binaries differ (`--version` prints the other
  commit).
- **The cost of the write.** `perf stat -e instructions:u,task-clock` around
  `medaka interface write --stdlib` on a copy of the stdlib (`evidence/ifw_time.sh.txt`),
  and a profile with `perf record --call-graph dwarf`.
- **Before and after.** The candidate script's first build finds a stamp of the old kind
  and writes, which is what the baseline does after every commit (`build-mk0.txt`); two
  further builds, each after an empty commit, find the stamp of the new kind
  (`build-mk1.txt`, `build-mk2.txt`). `build-ik0.txt` is the baseline script on the same
  tree after a `git reset` to a commit with the same sources.

## Results

| Build | Before | After |
|---|---:|---:|
| after a commit, no source changed: whole command | 16.7 s, 20.0 s | 6.0 s, 7.5 s |
| of which the interface files | 10.0 to 10.6 s (written) | 0.3 s (kept) |
| the write alone, 1 GiB starting heap | 28.6 G instructions, 10.8 CPU-s | not run |
| the write alone, default heap | 30.4 G instructions, 12.5 CPU-s | not run |

Where the write's time goes, by inclusive share of samples
(`evidence/interface-write-profile.txt`): the two drives of the stdlib, one for each
target profile it writes sections for, 37%; `placeSection`, which encodes every section
once more to tell equal ones apart, 14%; encoding the files, 11%; the collector about
30% across all of it.

## Evidence and validation

- `evidence/build-*.txt`: the stage lines of each build named above. `build-ik3.txt` is
  the baseline build after the empty commit whose files were compared; its emission is
  the whole program for a reason of the probe sequence, not of the commit.
- `evidence/build-notes.txt`: the box's build notes at the time of the measurement, one
  line an emission.
- After a build that kept the files, `medaka interface verify --stdlib` reports every
  module fresh and exits 0.
- `test/diff_compiler_preflight_base.sh` holds the cases of the stamp and of the kept
  sets: a binary made another way, other sources, a file gone, added or rewritten, a
  binary with no maker; it passes.

A binary the build cache has no name for keeps the old rule and is named by its bytes:
one whose sources moved during the build, one built under a switch no cache name holds,
and one linked in another mode than the one asked for.

## Limits and follow-up

- A build that changes a compiler source still writes all the files, and for those
  builds it is the largest stage after the link: 10 s of a 20 to 30 s build on a loaded
  box. The compiler identity an interface file carries is the digest of every compiler
  source, and it is mixed into the keys throughout a file (170 of 279 files differ in
  more than their first line after an edit to `driver/medaka_cli.mdk` alone), so a file
  cannot be handed to a binary whose front end is the same. A narrower identity is a
  design change and is not made here.
- The build after a commit still emits (nothing, by the record) and links: 6 s for a
  binary that differs in the commit it prints.
- `placeSection`'s second encoding is 14% of the write and could be saved by keeping the
  first.
