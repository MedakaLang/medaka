# The first build of a new worktree: shared link cache, a taken builder, no seed

**Status:** CLOSED RECORD.
**Date:** 2026-12-23
**Outcome:** improvement
**Sources:** bases `b3bb7f09e`, `a4ccd91fc` and `335030f46` (the head of PR #5848 and two commits of `main`; each row of the results table names its own); candidate is the build script of the commit that adds this report, copied into clones of those commits
**Related work:** PR #5831 (one-stage build), PR #5836 (link import policy), PR #5848 (module store); earlier reports [compiler build time](../2026-12-22-build-speed.jWHS1Q/REPORT.md), [link import policy](../2026-12-23-link-import-policy.wsJy5Z/REPORT.md), [module store](../2026-12-23-module-store.O1looO/REPORT.md)

## Conclusion

The earlier reports measured rebuilds inside one tree. This one measures the first
`make medaka` of a new worktree whose sources the box has not built, which is what an
agent's worktree runs after its first edit. Before the change it bootstrapped an emitter
from the seed and took two stages: 4:45 to 4:58 and 506 to 526 CPU-seconds at 4 codegen
jobs, although every partition's object was already in the partition cache.

Three changes to `test/build_native_medaka.sh` cut it. Each is measured in a new clone:

| First build of a new clone | Wall | CPU-seconds |
|---|---:|---:|
| before | 4:45 to 4:58 | 506 to 526 |
| the link cache shared between trees, still from the seed | 3:47 to 4:06 | 280 to 327 |
| the same, with a stored builder as the first emitter in place of the seed | 2:16 | 163 |
| a builder with the tree's code generator taken from the build cache (one stage) | 1:57 to 2:06 | 128 to 138 |

Which of the last two rows a tree gets depends on what the build cache holds. A tree
whose `compiler/backend`, `compiler/ir` and `runtime/` match a stored builder's builds
in one stage (last row). A tree with another code generator, which includes every tree
that edits those directories, takes two stages with a stored builder as its first
emitter (third row). A tree on a box with no stored builder at all starts from the seed
(second row).

**The link cache.** The ThinLTO link compiles the C runtime to bitcode, and bitcode
carries the name its source was given. A partition that imports from the runtime is
keyed in lld's cache by the runtime's bytes. The runtime was named by its absolute path,
so no worktree ever hit an entry another worktree had made. The link now names it through
a symbolic link in the partition directory. The two links of a cold build fell from 21 to
23 s and 40 to 50 s to 4 to 5 s each.

**The stored builder.** A two-stage build outside CI stores its `./medaka`, the stdlib
package it was linked with and that package's key as one entry of the build cache, keyed
by the code generator's fingerprint, when the tree's `compiler/`, `stdlib/` and `runtime/`
are those of a first-parent commit of `origin/main`. A tree with no builder for its code
generator takes the entry and builds in one stage.

**The first emitter.** A cold start outside CI installs the newest stored builder, of any
code generator, as `./medaka_emitter` with no stamp, where it used to compile the seed
and re-emit the emitter with it. Stage A then rebuilds the emitter from the tree's source
exactly as it does after a seed bootstrap. The `./medaka` built this way is byte-identical
to the two built from the seed in clones with the same sources.

## Method and controls

Every build is `test/build_native_medaka.sh` under `/usr/bin/time -v`, one run each, at
`MEDAKA_CODEGEN_JOBS=4`, through the box's two-slot build queue (`nice -n 10`). The box
is shared and its one-minute load during the series was 6 to 19; the load at the end of
each build is in the raw files. CPU-seconds are user plus system and move little with
load; wall times move with it.

Each tree is a `git clone --shared` of this repository checked out at a commit of `main`,
with the candidate build script copied in. Each run has a private, initially empty
`MEDAKA_BUILD_CACHE_DIR`, so no whole binary is served, except where a row says the cache
holds a stored builder. The partition cache and the ThinLTO cache are the box's own and
were warm for the partitions of `main`, as they are for an agent's new worktree.

- *before*: three clones of `main` (`raw/fresh-tree-baseline.txt`, tree A of
  `raw/two-clones-1-before-link-fix.txt`, tree A of `raw/two-clones-2-link-fix.txt`).
  Tree A of the second file ran the fixed link, but as the first link under the new
  runtime name it found nothing in the cache, so it is a before measurement.
- *link cache shared*: `raw/cold-third-clone.txt` (a third clone of `a4ccd91fc` after
  tree A had filled the cache) and trees G1 and G3 of `raw/first-emitter.txt`.
- *stored builder as first emitter*: tree G2 of `raw/first-emitter.txt`. G1, G2 and G3
  are clones of `335030f46` with one comment line appended to `compiler/ir/dce.mdk`, so
  no stored builder has their code generator and all three take two stages. G1 and G3
  have an empty build cache; G2's holds the builder that tree A stored.
- *taken builder*: tree B of the three `raw/two-clones-*.txt` files: a clone of `main`
  with one expression edited in `compiler/tools/mcp.mdk`, whose build cache holds the
  builder tree A stored.

The scripts are `raw/*.sh.txt`. They name machine-local scratch paths.

## Results

| Tree | What differs | Wall | CPU-s | Stage A link | Stage B link |
|---|---|---:|---:|---:|---:|
| fresh-tree (`b3bb7f09e`) | cold, before | 4:58 | 526 | 23 s | 40 s |
| A, run 1 (`a4ccd91fc`) | cold, before | 4:45 | 506 | 21 s | 40 s |
| A, run 2 (`a4ccd91fc`) | cold, first link under the new name | 4:48 | 512 | 21 s | 50 s |
| E (`a4ccd91fc`) | cold, link cache shared | 4:02 | 288 | 5 s | 5 s |
| G1 (`335030f46`) | cold from the seed, link cache shared | 4:06 | 327 | 5 s | 5 s |
| G3 (`335030f46`) | cold from the seed, link cache shared | 3:47 | 280 | 4 s | 6 s |
| G2 (`335030f46`) | cold, stored builder as first emitter | 2:16 | 163 | 4 s | 5 s |
| B, run 1 (`a4ccd91fc`) | taken builder, link cache not shared | 2:22 | 262 | none | 43 s |
| B, run 2 (`a4ccd91fc`) | taken builder, link cache shared | 2:06 | 138 | none | 6 s |
| B, run 3 (`335030f46`) | the same, package taken with its key | 1:57 | 128 | none | 8 s |

Run 3 is at another commit of `main` than runs 1 and 2 and at a higher load (19 against
14 and 10). Its package step printed `package: kept`, where run 2 emitted the package
again (23 s) and found the same object.

In tree B the builder's emit ran over an empty module store, which costs about 29
CPU-seconds more than over a warm one (module store report). A second build of tree B
with nothing changed took 0:11 to 0:13 and 11 to 12 CPU-seconds.

`./medaka` of G1, G2 and G3 has one SHA-256 (`36d0ef9dd846…`).

### The builder's emit without the emitter's self-checks

The same change set gives the emitter a switch, `MEDAKA_EMIT_AUDIT` (on unless `0`), and
has the builder of a one-stage build run with it off. Off, the emitter checks its Core
only for externs the backend does not lower and prints its text without auditing every
call and symbol in it. Both checks fail only on a compiler defect, and CI's two-stage
build runs them over the same program with the tree's own compiler.

Emit of the compiler's CLI graph by this tree's emitter, `GC_MARKERS=1`, one process
each under `perf stat` (`raw/emit-audit.txt`, at the merge of `335030f46`):

| Module store | Audit on | Audit off | Change |
|---|---:|---:|---:|
| none | 156.58 G instructions, 61.3 CPU-s | 139.26 G, 59.7 CPU-s | −11.1% instructions |
| warm | 124.68 and 124.66 G, 51.6 and 48.0 CPU-s | 103.20 and 103.19 G, 40.9 and 39.8 CPU-s | −17.2% instructions |

All seven emits printed the same 130,816,886 bytes of IR and nothing on standard error.
A warm-store emit is what a rebuild in an existing tree runs, so that row is the gain of
an ordinary edit: about 9 CPU-seconds.

## Evidence and validation

- Raw output of every build above is in [`raw/`](raw/). Each build was followed by
  `medaka run` of a three-element `map` and `MEDAKA_STRICT=1 medaka --version`; both
  lines are in the raw files.
- The rule for which tree may store a builder is `test/lib/builder_share.sh`. Its cases
  are in `test/diff_compiler_preflight_base.sh` (a checkout of main, an earlier commit,
  an edit outside the three directories, an ignored build output, an uncommitted edit, a
  new untracked file, a committed edit on a branch, a commit that reached main only
  inside a merged branch, a repository with no `origin/main`). Removing any one line of
  the rule fails at least one case.
- The two refusal paths were run by hand with a builder replaced by a script that exits
  with the type-error code (tree B of run 1, cases D and C): an edited tree fails in
  1.5 s with the builder's message, and a tree whose sources are a commit of `main` goes
  on to a two-stage build that succeeds.
- That the runtime's bitcode is the cause was checked apart from any build: `clang -O2
  -flto=thin -c` of `runtime/medaka_rt.c` in two clones with identical source gives two
  different objects under absolute names and one under the relative name. Under the
  relative name each of the 20 runtime C files gives one object in both clones.

Not run: a build on macOS. The link change is a symbolic link and relative file names and
should behave the same there, but Apple's linker has its own cache and nothing here
measures it.

## Limits and follow-up

- A builder is stored only by a tree whose sources are main's. An agent that edits
  before its first build never stores one, so after a commit that changes the code
  generator, trees build from a first emitter (2:16 / 163 CPU-s) until some unedited
  tree is built. Of 43 recent commits of `main`, 15 changed the code generator's
  fingerprint.
- A taken builder can be a few commits older than the tree it compiles. Its front end
  then judges the tree's source. A tree it wrongly refuses needs `MEDAKA_TWO_STAGE=1`,
  as a tree with its own old builder already did.
- The first emit of a tree with a taken builder still runs over an empty module store.
  Store entries are named by source path, so one tree's entries cannot serve another;
  naming them by key would remove about 29 CPU-seconds from the last row.
- CI is unchanged: it keeps no builder and always starts from the seed.
