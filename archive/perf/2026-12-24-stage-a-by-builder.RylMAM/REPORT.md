# Stage A after an edit to the code generator

**Status:** CLOSED RECORD.
**Date:** 2026-12-24
**Outcome:** improvement
**Sources:** base `2b2589a33` (the branch of PR #5902); candidate is the commit that adds this report
**Related work:** earlier reports [what the link compiles again](../2026-12-24-link-invalidation.5pEtVt/REPORT.md),
[units by default](../2026-12-24-units-by-default.sjsdVF/REPORT.md)

## Conclusion

An edit to `compiler/backend` or `compiler/ir` takes two stages. Stage A's product is the
tree's source as an earlier `medaka` compiled it. The emitter got there by printing its
whole graph, which the partitioner cut up and the link compiled. The builder now gets
there a unit at a time, as it compiles any other edit: it lowers the units its store does
not hold and the link compiles those. Stage B is unchanged, and `./medaka` is the same
bytes either way.

| Build of one edit to `compiler/backend/llvm_emit.mdk` | Whole command | Stage A | Stage B |
|---|---:|---:|---:|
| the emitter compiles itself | 151.7 s, 161.2 s | 52 s, 60 s | 89 s, 88 s |
| the builder compiles it, a unit at a time | 112.1 s, 115.4 s | 32 s, 35 s | 69 s, 70 s |

About 27% of the command. Stage B is faster too: stage A's link compiled the edited unit
and put it in the link cache, and stage B, whose emitter printed the same IR for it, found
it there. That part depends on the edit. One that changes the IR of every unit has stage B
compile every unit whichever way stage A went.

## Method and controls

- Four different edits to one function of `compiler/backend/llvm_emit.mdk`, each changing
  its body and no output, built one after another in one tree: new way, old way
  (`MEDAKA_STAGE_A_UNITS=0`), old way, new way. Each build started from the state the
  build before it left, as an edit loop does.
- Whole commands: `make medaka` through the box's build slots, 3 codegen jobs under `nice`,
  timed from the build's first line to its last. Load average 13 to 20 from other
  sessions throughout.
- Same bytes: after the first old-way build, `./medaka` was kept aside, the emitter's stamp
  removed, and the tree built again the new way with the build cache off
  (`MEDAKA_BUILD_CACHE_DIR=`, `MEDAKA_TWO_STAGE=1`). `cmp` of the two: the same 25,451,816
  bytes.

## Limits and follow-up

- Stage B is now most of the command: 454 units lowered again because the compiler
  changed, 65 to 70 s at 3 jobs on a loaded box.
- A builder far behind the tree lowers many units in stage A, and was not timed here.
  `MEDAKA_STAGE_A_UNITS=0` gives the other way.
- CI, `FORCE_EMITTER_REBUILD=1` and a build with `EMITTER_OPT` set keep the emitter
  compiling itself, so the fixpoint, the seed and an emitter benchmark are unchanged.
