# A new tree that edits the code generator builds in one stage, by the builder the box used last

**Status:** CLOSED RECORD.
**Date:** 2026-12-25
**Outcome:** improvement for one kind of tree (94-99 s to 23-29 s); no change measured for the others, one of which the change was first aimed at
**Sources:** base `48be31d90` (main); candidate is the branch `perf/builder-newest` on it. Both arms run the candidate's script, with `MEDAKA_BUILDER_LAST=0` for the base arm.
**Related work:** `archive/perf/2026-12-25-builder-from-kin.pBaEme/REPORT.md` (the builder of a worktree on the same line of work), `archive/perf/2026-12-23-new-worktree-builds.mlt9AS/REPORT.md` (the stored builder).

## Conclusion

A new worktree has no builder. Its first build that links takes the box's stored
builder when one has the tree's code generator (`compiler/backend`, `compiler/ir`,
`runtime/`), or a builder from a worktree on its own line of work, and builds in one
stage. A tree that had neither took two stages from a cold start: 17 such builds are
in the box's record of the last nine hours, median 108 s, 2,010 s in all.

With this change an edited tree in that position takes the stored builder the box
used last, whose code generator is another, and its build is held to the rule a tree
already lives under when its own code generator moves away from its builder's: one
stage stands if the builder and the binary it links print the same stdlib package,
and the build starts again with two stages if they do not.

What that buys depends on why the tree had no builder:

- **The tree edited the code generator itself, and the edit prints the same IR for
  the stdlib** (a refactor, a comment, a lowering the stdlib does not reach, a C
  change under `runtime/`). 94 and 99 s become 23 and 29 s; CPU 142 and 145 s become
  40 and 45 s.
- **The tree edited the code generator and the IR changed.** 202 s either way
  (CPU 359 and 366 s). The one-stage attempt is lost, 40 s of it, and the two stages
  that follow start from its work: stage A is the builder's units, 4 s, where a cold
  start compiles the emitter as one program in 42 s.
- **Main's code generator moved and nobody has stored a builder for it yet.** This is
  the case the change was first aimed at: six new trees took cold starts of 87 to
  188 s in the 71 minutes after PR #5988 merged this morning. It does not help
  there. Both real pairs tried (today's main built by the builder of an earlier
  main) printed another stdlib package and went on to two stages, 155 s and 62 s.
  The builder is a whole earlier compiler, and the merges between changed what its
  front end hands the code generator, so the two texts differ whether or not the
  code generators agree. In one pair the whole difference was the digest in the
  names of seven static-argument copies.

A tree whose sources are main's does not take the other builder. Its two stages are
what stores the builder of that code generator, with the record of its emission and
its `./medaka`, for every tree after it.

Later builds in a tree that keeps the other builder cost what they cost in a tree
with its own (12 to 15 s after a small edit outside the emitter's sources, in either
tree, whichever built first; the other then restores from the cache).

## Method and controls

Box: 12 cores, shared; load average 7 to 12 throughout. Every build went through
`/var/tmp/medaka-build-slots/run.sh make -C <tree> medaka` under `/usr/bin/time`,
with `MEDAKA_BUILDER_KIN=0` so that no neighbouring worktree handed over a builder.
Seconds of build are the script's own (`medaka-build-notes`); the wall time of the
command also holds the wait for a build slot, which is named where it is large.

Each tree is a new `git worktree` of the candidate. What makes its code generator
its own is one line appended to `compiler/backend/llvm_emit.mdk`:

- same IR: a comment, a different one in each tree, so that no tree finds another's
  binary in the build cache;
- other IR: the text of the `; tmc:` comment the emitter prints, a different
  spelling in each tree.

Real pairs: a new tree of the candidate with a function appended to
`compiler/tools/add_cmd.mdk` (so that its sources are not main's), and
`MEDAKA_BUILD_CACHE_DIR` naming a cache that holds one stored builder and nothing
else: `builder-g5-7f60fa0e…` (stored 03:31 PST, before PR #5988) and
`builder-g5-cf02f93c…` (stored 06:18). The unit, partition and module stores are
the box's own in every run.

The package texts were then printed outside a build, by each of the two builders
and by main's binary from main's stdlib, with the command `pkg_emit` runs.

## Results

| Tree | Rule | Build, s | CPU (user + sys), s | What the build said |
|---|---|---:|---:|---|
| wI, comment in the code generator | off | 99 | 142 | two stages: no builder; cold start by a stored builder |
| wK, the same | off | 94 | 145 | the same |
| wH, the same | on | 23 | 40 | one stage; the builder came from the cache, of another code generator |
| wJ, the same | on | 29 | 45 | the same |
| wE, the IR changes | off | 202 | 359 | two stages: no builder; cold start by a stored builder |
| wF, the IR changes | on | 202 | 366 | started again with two stages after 40s |
| today's main, builder 7f60 | on | 155 | 232 | started again with two stages after 83s |
| today's main, builder cf02 | on | 62 | 89 | started again with two stages after 33s |
| wG, sources are main's | on | 26 | 36 | the builder came from the cache (this code generator's; the rule does not apply) |

An earlier pair with the first version of the script gave 90 s against 37 s (wA,
wB), and the two `./medaka` were the same bytes.

Later builds, the same edit in both trees, three rounds with the tree of the other
builder first and two with it second: the tree that builds first takes 12 to 15 s
and writes the stdlib's interface files; the second takes 7 s, or 2 s when the
first stored the binary. Neither depends on which builder the tree keeps.

The package texts (`evidence/package-texts.txt`): 423,708 lines by builder 7f60
against 423,600 by main's binary, 284 lines differing, among them whole function
bodies. Builder cf02 against main's binary: 42 lines, and 12 once the digest in a
static-argument copy's name (`$static$<digest>$map`) is hidden, all 12 the `; tmc:`
comment that names a copy.

## Evidence and validation

- `evidence/build-lines.txt`: the build record's line for every measured build.
- `evidence/times.txt`: `/usr/bin/time` of each command.
- `evidence/*.log.txt`: the build logs, lines cut at 400 characters. Paths in them
  are machine-local scratch.
- `evidence/ef.sh.txt`, `final.sh.txt`, `real.sh.txt`, `second.sh.txt`: the scripts.
- `evidence/package-texts.txt`: the comparison of the package texts.

`test/diff_compiler_preflight_base.sh` has the rule's tests: which entry is chosen
(the one used last; this code generator's, another generation's and another link's
aside), and what a taken builder leaves in the tree. A builder of another code
generator is stamped with the code generator it was stored under and with no stamp
of its passes, and a key the tree keeps for its package is removed, so the first
build by it compares. Each of the two was checked by removing it from the script
and seeing the gate fail.

## Limits and follow-up

- One box, one day, one toolchain. The stand-or-restart split for real edits to the
  code generator is not measured: the two synthetic edits are its two ends.
- How often a tree is in the helped position is not known from the record, which
  does not say why a tree had no builder. Three builders were stored in the nine
  hours, so at most three of the 17 cold starts were trees at main's sources.
- The comparison is of whole package texts, so a builder from another commit of
  main fails it on differences that are not the code generator's. A comparison that
  told the two apart would let a new tree take one stage in the window after main's
  code generator moves. The names of static-argument copies are one such difference
  and not the only one.
- A builder taken this way is older than the tree it compiles, and nothing has
  shown that it can compile it. Until a one-stage build by it has stood, what it
  refuses, and a link that fails on what it printed, send the build on with two
  stages (see the review below). After that it is a kept builder like any other:
  what it refuses in a later edit is reported as the tree's error, with
  `MEDAKA_TWO_STAGE=1` named.

## Review

An attack review of the branch (a sonnet agent, given the diff and no conclusion)
found one build that failed where the script before this change succeeded, and no
way to a binary that skipped the package comparison.

The failing tree renames a C function of the runtime that only the compiler's own
program calls (`mdk_monotonic_sec`, in `runtime/medaka_rt.c`, the VM's table, the
preamble and the extern catalog). The taken builder prints a call to the old name,
so the one-stage link ends with `undefined symbol: mdk_monotonic_sec`. The first
version of the rule exited there, kept the builder, and failed the same way on the
next build, with `MEDAKA_BUILDER_LAST=0` set too. It also sent a refusal on to two
stages only in the build that took the builder, so a builder taken by a build whose
`./medaka` then came from the cache was never tried before a later edit met it.

The tree now keeps a marker (`.medaka/builder/untried`) beside a builder taken this
way until a one-stage build by it has stood, and while the marker is there a
refusal or a failed link starts the build again with two stages. Replayed on the
review's tree (`evidence/link.sh.txt`, a private cache holding main's two newest
builders, box load 20 to 25):

| build | what happened | wall |
|---|---|---:|
| 1, new tree | builder taken; link fails on `mdk_monotonic_sec`; starts again with two stages after 252 s; built | 663 s |
| 2, a function added | one stage, by the builder build 1 left | 38 s |
| 3, a comment added | one stage | 21 s |

Build 1 is a cold start with empty caches on a loaded box, and it pays for the
one-stage attempt first: such a tree is slower by that attempt than it was with no
rule. The marker's rules are tested in `test/diff_compiler_preflight_base.sh` (set
for another code generator's builder, cleared by a builder of the tree's own). A
refusal in a build after the one that took the builder was not replayed.
