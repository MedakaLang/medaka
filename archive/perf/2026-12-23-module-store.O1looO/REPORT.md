# The one-stage builder keeps a per-module store of its typecheck results

**Status:** CLOSED RECORD.
**Date:** 2026-12-23
**Outcome:** improvement, with a measured cost on the first build over an empty store
**Sources:** base `4378fb730` (`main` after PR #5836); candidate is the commit that adds this report
**Related work:** PR #5831 (one-stage build), PR #5836 (link import policy); earlier reports [compiler build time](../2026-12-22-build-speed.jWHS1Q/REPORT.md), [link import policy](../2026-12-23-link-import-policy.wsJy5Z/REPORT.md)

## Conclusion

A one-stage `make medaka` now runs its builder with `MEDAKA_MODULE_STORE` set to the
tree's `.medaka/module-store`. The builder writes each module's checked interface, its
checked tree and its parsed declarations there, and on the next build reads them back
for every module whose source, import closure, prelude and builder are unchanged.

On this box, at 4 codegen jobs and a load of 4 to 11, a rebuild falls by 14 to 28
CPU-seconds and by 9 to 17 seconds of wall time:

- no change: 96 to 68 CPU-seconds, 1:18 to 1:01;
- a one-line edit of a leaf module: 99 to 73 CPU-seconds, 1:20 to 1:04;
- a one-line edit inside the typechecker: 105 to 91 CPU-seconds, 1:29 to 1:20.

The emit of the compiler's own graph executes 121.9 G instructions over a warm store
against 159.6 G with none (−23.6%). The first emit over an empty store executes 193.0 G
(+20.9%, 19.5 CPU-seconds at one marker thread): it writes 118 MB. A store is empty in a
new worktree and after every build that replaces the builder, which is a two-stage build.
Two-stage builds do not use the store, so work in `compiler/backend`, `compiler/ir` or
`runtime/` neither pays for it nor gains from it.

The emitted IR is byte-identical with and without the store in every state measured.

A store entry is valid for one builder. An edit still rechecks every module that imports
the edited one, however small the edit: the key holds the import closure's sources, not
what an importer reads of them. The typechecker edit above rechecked 155 of 441 modules.

## Method and controls

One tree at the candidate commit. The builder was pinned by a two-stage build of that
tree, so it has the store. Each build is `test/build_native_medaka.sh` under
`/usr/bin/time -v`, one run each, with a private `MEDAKA_SCRATCH` whose ThinLTO and
partition caches were warm, `MEDAKA_BUILD_CACHE_DIR=` (no whole-binary cache) and
`MEDAKA_CODEGEN_JOBS=4`. Debian clang 21.1.8 and lld from the same release. The box is
shared; the load average at the end of each build is in the raw file.

[`raw/builds.sh.txt`](raw/builds.sh.txt) ran, with the store on and starting from an
empty one: a first build, a build after no change, after a one-line body edit of
`compiler/tools/mcp.mdk` (a leaf), of the restored tree, after a one-line body edit of
`compiler/types/tc_unify.mdk` (inside the typechecker), and of the restored tree. Then the
same without the first build and with `MEDAKA_MODULE_STORE=` (off). After every build it
ran and built a three-element program and compared the output.

Emit figures are `perf stat -e instructions:u` with `GC_MARKERS=1` of the tree's own
emitter over the CLI graph (`MEDAKA_EMITTER_MODE=1 MEDAKA_CORE_LINT=0`), under a 12 GB
memory cap: with no store, over an empty store, and twice over the store the second run
filled ([`raw/emit-count.sh.txt`](raw/emit-count.sh.txt)).

## Results

Builds, wall time / CPU-seconds (user + system) of the whole script:

| Workload | Store off | Store on | Change |
|---|---:|---:|---:|
| First build, empty store | n/a | 1:24 / 102 | +6 CPU-s against "no change, off" |
| No change | 1:18 / 96 | 1:01 / 68 | −28 CPU-s |
| Leaf edit | 1:20 / 99 | 1:04 / 73 | −26 CPU-s |
| Leaf edit reverted | 1:14 / 91 | 0:59 / 68 | −23 CPU-s |
| Typechecker edit | 1:29 / 105 | 1:20 / 91 | −14 CPU-s |
| Typechecker edit reverted | 1:31 / 106 | 1:17 / 87 | −19 CPU-s |

Peak resident memory was 3.4 to 4.0 GB with the store and 3.7 GB without.

The typechecker rows include 19 s in which the new binary re-emits the stdlib package
after the link, as every edit in the emitter's import closure does; the store does not
serve that emit.

Emit of the CLI graph, one marker thread:

| Store | Instructions (G) | CPU-s | IR |
|---|---:|---:|---|
| none | 159.62 | 53.5 | 131,423,922 bytes |
| empty (records all 441 modules) | 192.98 | 73.0 | the same bytes |
| warm | 121.91, 121.92 | 43.6, 44.2 | the same bytes |

The store-off count is within 0.3% of `main`'s 159.20 G
([link import policy report](../2026-12-23-link-import-policy.wsJy5Z/REPORT.md)), so the
change costs nothing when the store is off.

The store is 118 MB for the compiler's graph: checked trees 65 MB, parsed declarations
32 MB, interfaces 23 MB.

## Evidence and validation

- [`raw/builds.txt`](raw/builds.txt): the eleven builds, each followed by the smoke
  result `[2, 3, 4]` from `medaka run` and from a built binary.
- [`raw/emit-count.txt`](raw/emit-count.txt): the four `perf stat` records. The four IR
  files had one SHA-256.
- A type error in `compiler/support/util.mdk`
  ([`raw/type-error.sh.txt`](raw/type-error.sh.txt)): exit code 3 and the same 181 bytes
  of diagnostics with no store, over a warm store, and over it a second time; the restored
  tree then emitted the same IR as above over that store.
- `test/diff_compiler_partition_edits.sh` now makes every emit of its fixture a second
  time over one store carried through its seven scripted edits and compares the bytes,
  and fails if the store was not written by the first emit and read by the second.
- An earlier run on this branch (before the merge of PR #5836) carried one store through
  an empty store, no change, a leaf edit, a typechecker edit, an edit of
  `compiler/support/util.mdk` and its revert, with 441, 1, 2, 155, 351 and 351 modules
  checked: the IR was byte-identical to the store-off emit in all six.

- A store that cannot be written (a path below `/dev/null`, on the gate's fixture): the
  emit names the failed write on stderr, for the prelude and for the first module, writes
  nothing more, exits 0 and prints the same IR as with no store.

Not measured: a store shared by two builds running at once (each tree has its own by
default), and macOS.

## Limits and follow-up

- Build figures are single runs on a shared box. Between two runs of one configuration
  the CPU figure moved by up to 9 CPU-seconds in the earlier reports.
- The store's first-build cost is per tree and per builder. A store shared across
  worktrees, addressed by key, would make the first build of a new worktree a warm one
  whenever another tree has built with the same builder; stored files hold no absolute
  path. Not done here.
- An edit that leaves what importers read of a module unchanged still rechecks its
  importers. Keying each import by a digest of its interface instead of its source closure
  would stop that; the digest has to be taken over a rendering that renumbers
  type-variable ids, which are absolute in the stored files.
- Over a warm store the emit still spends about 70% of its instructions lowering,
  optimising and printing every module, with the collections those cause.
