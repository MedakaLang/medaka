# A new worktree's first build after an edit emits from a record

**Status:** CLOSED RECORD.
**Date:** 2026-12-25
**Outcome:** improvement
**Sources:** baseline: `8b49cef1c` (main after PR #5972) and `c2e717fe9` (main after
PR #5973) for the measurements of main as it is; candidate: the commit this report is
filed with, measured in a private clone whose `origin/main` is that commit and whose
build cache is its own.
**Related work:** [emitting from the program record](../2026-12-24-emit-from-record.yAQYjq/REPORT.md),
[a tree linked again keeps its interface files](../2026-12-25-interface-files-kept.Rf8Tyw/REPORT.md),
`docs/design/SEPARATE-COMPILATION-DESIGN.md` §7.1.

## Conclusion

A program record is filed under the absolute path of the program's entry, so a worktree
that has emitted nothing has none. A new worktree gets its binary from the build cache
in 2 to 3 s and emits nothing for it. Its first build after an edit therefore emitted
the whole program: the front end over all 468 modules to compute keys that, but for one,
the store already held.

An emission now leaves its record and the entry's IR in its unit directory under a name
without a path, the build keeps that pair in the build cache with the binary, and a
build that restores the binary restores the pair. The emitter plans from the pair when
the store holds no record of the tree's own.

| first build after a one-line body edit, new worktree | emission | `make medaka` |
|---|---|---|
| no pair (whole program) | 16 s | 33.2 s, 32.5 s |
| with the pair | 3 s | 20.4 s |

Both arms ran at a load of 16 to 18 on 12 cores, one after the other, so the seconds are
high for both; the difference is the 13 s of front end the record path does not run. The
two arms' binaries are the same bytes.

## Method and controls

- `edit_time.sh` (evidence) runs one `make medaka` through the box's build slots and
  stamps each line with its second. The wall is from the build's first line to its last
  and leaves out the wait for a slot.
- The candidate's builder is shared only from sources on `main`
  (`builder_sources_on_main`), so a branch cannot be measured in the real repository as
  it will behave once merged. The emulation: a clone whose `refs/remotes/origin/main` is
  the candidate commit, with `MEDAKA_BUILD_CACHE_DIR` set to an empty directory of its
  own. The unit store and the module store stay the box's, which is what a real tree
  shares.
- In that clone: `emuX` is the first worktree to build the commit (builder from the
  cache, binary not there: one stage, whole emission, 0 units lowered; it stores the
  binary and the pair). `emuW`, `emuZ` and `emuV` are new worktrees whose first build
  restores builder, binary and pair in 3 to 4 s. Each then gets the same kind of edit
  (one string in a function body of `compiler/frontend/exhaust.mdk`, inside the
  emitter's import closure) and builds again: `emuW` as restored, `emuZ` and `emuV`
  with `.medaka/base-record` removed first.
- Same bytes: `emuV` was given the edit `emuW` had and built with the build cache off
  (`MEDAKA_BUILD_CACHE_DIR=`), so it could not take `emuW`'s binary; `cmp` of the two
  `medaka` files reports no difference.
- `test/build_cmd_test.mdk` ("unit emit: a tree with no record plans from the pair
  another tree's emission left") holds the same on a three-module program: the emission
  from the pair leaves the manifest and the entry's IR of a whole emission of the same
  sources, and the emission after it plans from the tree's own record.

## What a new worktree's builds cost on main today

Measured on main as it is, while sizing this change. The first row is not changed by
it.

| build | time | why |
|---|---|---|
| first worktree at a commit whose merge moved `compiler/backend` (`fresh4`) | 126.4 s | no builder under the new `BUILDER_KEY`: two stages |
| second worktree at that commit (`fresh5`) | 2.2 s | builder and binary from the cache |
| its first build after an edit (`fresh5`) | 39.7 s | one stage, whole emission (28 s), 1 unit lowered |

A worktree of a branch whose sources are not a main commit's takes no shared builder. If
its binary came from the build cache it keeps that binary as its builder and has no kept
stdlib package, so its first build after an edit takes the two-stage path:

| first build after an edit, branch worktree with a cached binary | time |
|---|---|
| edit outside the emitter's import closure (`fresh2`) | 28.4 s (the emitter is current; whole emission) |
| edit inside it (`fresh3`) | 106.0 s (stage A, then every unit lowered under the new emitter's identity) |

That path is not changed here. How often it is taken was not known: the build notes held
a line only for an emission by the builder, and none for an emission by the tree's own
emitter. The build cache's entries suggest it is common (some 90 to 200 emitters stored
a day against some 600 binaries). Every build now ends with a `build:` line in the notes
that says how many stages it took and why, and an emission by the tree's own emitter
leaves its `units:` lines there as the builder's does, so the next census can count it.

## What a pull of main costs a tree

One worktree was stepped through eleven of main's merges of 2026-12-24 and 25 that touch
the code generator's sources (`compiler/backend`, `compiler/ir`, `runtime/`), with a
`make medaka` at each (`evidence/walk.sh.txt`, `evidence/walk.txt`). Main had 26 such
merges among its last 60, about one an hour. The box's stored builders for the older
commits had been evicted, so each step shows a tree that is first to meet its commit.

| step | build | what happened |
|---|---|---|
| `3267da994` | 151.4 s | one stage tried with the earlier code generator; other IR after 80 s; two stages |
| `044e041d8` | 80.7 s | one stage, same code generator (the whole program emitted: new modules) |
| `b896c424b` | 103.6 s | two stages for a builder generation |
| `3c093ef61` | 124.8 s | two stages for a builder generation |
| `e144ea06c` | 119.5 s | one stage tried; other IR after 75 s; two stages |
| `7c862d999` | 83.7 s | one stage tried; other IR after 40 s; two stages |
| `ec77c8965` | 26.8 s | one stage tried and stood |
| `18eeb31d5` | 85.8 s | two stages for a builder generation |
| `8b49cef1c` | 70.9 s | two stages for a builder generation |
| `c2e717fe9` | 117.3 s | one stage tried; other IR after 82 s; two stages |

Two things follow. A one-stage build with an earlier code generator stood once in five
tries on main's merges, and a try that fails is not all lost: the units it lowered and
the partitions it compiled serve the two stages after it, whose stage A then takes 5 to
8 s. And a raise of `BUILDER_GENERATION` costs every tree a two-stage build. This change
was first written with a raise and is filed without one: only a tree with no builder of
its own gains from it, and such a tree takes the box's builder, which the next merge
that moves the code generator's sources replaces.

## Reach

A pair is of one compiler identity: the tree's builder has to be the binary, or one of
the same emitter sources, that lowered the cached binary's units. On main that holds in
the common case, where the first tree to build a commit and the trees after it take the
same shared builder. A tree with another builder finds no pair under its name and emits
the whole program as before.

## Evidence

- `evidence/emuX-first.log.txt`, `emuW-first.log.txt`, `emuW-edit.log.txt`,
  `emuZ-edit.log.txt`, `emuV-edit.log.txt`: the candidate.
- `evidence/fresh4-first.log.txt`, `fresh5-first.log.txt`, `fresh5-edit.log.txt`: main
  at `c2e717fe9`.
- `evidence/fresh2-edit.log.txt`, `fresh3-edit.log.txt`: a branch worktree with a
  cached binary.
- `evidence/edit_time.sh.txt`: the timing script.
- `evidence/walk.sh.txt`, `evidence/walk.txt`: the walk through main's merges, the stage
  lines of each step.
