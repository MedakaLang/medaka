# A new worktree builds with the builder of the tree it came from

**Status:** CLOSED RECORD.
**Date:** 2026-12-25
**Outcome:** improvement
**Sources:** baseline and candidate are the commit this report is filed with, the
baseline with `MEDAKA_BUILDER_KIN=0`, on a branch commit that adds one comment to
`compiler/backend/llvm_preamble.mdk` so that no stored builder has its code generator.
**Related work:** [a new worktree's first build emits from a record](../2026-12-25-record-for-fresh-trees.BNyeKX/REPORT.md),
[the record goes with the box's builder](../2026-12-25-record-with-builder.6peJt9/REPORT.md).

## Conclusion

A third of the box's builds take two stages. The build cache's keys name how a binary
was built: of the binaries stored on 2026-12-24, 248 were two-stage and 462 one-stage,
and 79 of the 248 were of a tree with no edit (`evidence/cache-keys.txt`). A two-stage
build takes 85 to 140 s where a one-stage build takes 6 to 30.

One cause is a worktree with no builder. The box's shared builder is one a build of
`main`'s sources stored, for one code generator, so a new worktree of a branch whose
code generator is not a stored one finds none: it rebuilds the emitter as one program
and then emits every unit again. The tree the worktree was made from has a builder for
exactly that code generator, and a record of an emission of nearly those sources.

A tree with no builder for its code generator now takes the one of a worktree on its
line of work (`builder_kin` in `test/lib/builder_share.sh`): the builder, the package
that tree keeps and the pair of its last emission, which every build now leaves in
`.medaka/base-record`.

| a new worktree of the branch | without | with the other tree's builder |
|---|---|---|
| first build, no edit (binary in the cache) | 2.4 s | 2.4 s |
| first build after one body edit | 84.9 s, 83.8 s | 19.7 s, 14.3 s |

Two runs of each edit build, at a load of 6 to 14. The binary of the 19.7 s build and
the binary of a two-stage build of the same sources are the same bytes (`cmp`).

How often: the build line this change's predecessors added had counted nine builds of
other sessions when this was written, one of them this case (103 s). The cache holds
about 110 emitters a day, and only a stage A rebuilt as one program stores one, so the
case is common; `python3 scripts/build_census.py` will give the count from the lines
`two stages: no builder` and `the builder came from a worktree`.

## Who may hand a builder to whom

A builder compiles trees it was not built from. The box's shared one is held to sources
the merge queue tested, because any tree may take it. A worktree's builder is of that
worktree's own earlier state, edits included, and is handed on only where taking it
leaves the taker in the state the giver is already in:

- the two HEADs are the same commit, or one is an ancestor of the other, and
- the older of the two is in the history of no `main` the repository knows, so both
  trees are on one branch that has not merged; or the builder is stamped `main` (its
  sources were a main commit's when it was built, or the box's cache gave it), and
- the builder is of the build script's generation and has the taker's code generator,
  so the build that takes it is one stage with no comparison to make.

A commit of main, or of a branch that has merged, is in the history of every tree made
after it, so two trees related through one may be unrelated work, and a builder one of
them built from its own edits is not handed to the other. What the rule lets through is
what it is for: the trees of one unmerged branch, several of them perhaps made from the
same commit, each of which may have built its builder from edits it has not committed.
The tree that gives such a builder is itself compiled by it.

The other tree may be building, or may have moved, while its files are copied, so the
take judges what it copied (`builder_from_kin`): the stamps must name the taker's code
generator and generation and read the same before and after the copy, the other tree's
HEAD is asked again, and a `main` stamp holds the digest of the builder it speaks of
and counts only for that binary. The pair is held by the emitter to the digest in its
record. A builder taken in a build and refusing the tree in that same build sends it to
two stages, which is where it would have gone.

An adversarial review of the first version found that a worktree left at a commit of a
merged branch counted as "on one unmerged branch" (this repository merges with merge
commits, so its commits are off the first-parent line and in main's history), that the
stamps read around the copy were compared with each other and not with what the taker
needs, that the `main` stamp was read after the copy and would outlive a builder
replaced by an earlier script, and that `main` was decided at the end of a build whose
sources a checkout could have replaced during the link. Each is closed and has a case
in `test/diff_compiler_preflight_base.sh` (26 for the rule, 22 for the take; breaking
the three tightened checks fails twelve).

## Method and controls

`evidence/kin.sh.txt`, on the box's shared build cache.

1. `P`, a new worktree of the branch commit, builds: two stages, 96.9 s. Its sources are
   not main's, so its builder is not stored for the box.
2. `A` and `B`, new worktrees of the same commit with no edit, build without and with:
   both take the binary from the cache in 2.4 s; `B` takes the builder as well.
3. `C` and `E` (without) and `D` and `F` (with) are new worktrees with one string edited
   in a function body of `compiler/frontend/exhaust.mdk`. `D` and `E` have the same
   edit, and their binaries are compared.

`F` took its builder from `B`, which had taken it from `P`.

After the review's changes the two builds were run once more on a second such branch
commit: the parent 107.1 s in two stages, a new worktree's build after one edit 19.5 s
with the parent's builder (`evidence/kin2-*.log.txt`). A new worktree of this change's
own branch, whose sources are main's, took the box's builder and its stamp reads `main`
and that builder's digest.

## Not done

- A tree whose code generator is main's and has no stored builder (the first tree to
  build after a merge that moves the code generator, when it is a branch tree) still
  takes two stages, and so does each branch tree after it until a tree of main's
  sources builds. Building that main commit once for the box, on demand, would serve
  them all; not started.
- A worktree with a builder of another code generator is not taken: the one-stage
  build by it is a trial that the walk in the first related report lost four times in
  five.

## Evidence

- `evidence/kin-*.log.txt`, `evidence/kin2-*.log.txt`: the stamped logs of the builds.
- `evidence/build-lines.txt`: the lines those builds left in the build notes.
- `evidence/cache-keys.txt`: the two-stage and one-stage counts.
- `evidence/kin.sh.txt`: the script.
