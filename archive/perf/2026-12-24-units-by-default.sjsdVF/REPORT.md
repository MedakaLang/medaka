# Unit builds as the default of a compiler build outside CI

**Status:** CLOSED RECORD.
**Date:** 2026-12-24
**Outcome:** improvement
**Sources:** `6b78930e0e04` (`main` after PRs #5881 and #5882) for both arms; the two arms
differ in `MEDAKA_BUILD_UNITS` alone. The change this report is filed with makes the
unit arm what `make medaka` does with no switch set outside CI.
**Related work:** PR #5876 (opt-in units and the store cutoff), PR #5878,
[separate compilation](../2026-12-23-separate-compilation.H9iKWP/REPORT.md),
[the unit-built compiler's speed](../2026-12-23-unit-built-compiler-speed.3Qsc9x/REPORT.md),
[the build's tail](../2026-12-23-build-tail.YS4AdC/REPORT.md).

## Conclusion

With units and the store cutoff on, `make medaka` after a one-string edit to
`compiler/types/tc_unify.mdk` took **21.4 s and 23.4 s** against **52.9 s and 52.1 s** for
the whole-program build, and after a comment added to `compiler/support/util.mdk`, which 361
of the CLI's 455 modules reach through their imports, **20.2 s and 19.1 s** against
**54.5 s and 56.3 s**. With every cache empty the unit build is no slower (200 s against
208 s with the default two lowering processes, 184 s with four), so no build pays for the
default in time.

What it costs is memory in the one case where every unit is lowered: four lowering
processes peaked at 10.1 GB together, against 4.0 GB for the whole-program build. Two
processes peaked at 5.8 GB and took 16 s longer, so two is the build's default
(`MEDAKA_UNIT_JOBS`).

The binary differs from CI's: LLVM inlines nothing across units, which the earlier report
put at 0.4% to 0.6% more instructions on `check`. It prints the same IR for the compiler,
byte for byte; the check that compares them is written to run nightly and is filed apart
from this change.

A collector with more room does not shorten the emitter's run when nothing is to lower:
that run allocates about 8 GB and is bound by the work, not by collection.

## Method and controls

- Box: 12 cores, shared; load average between 3 and 6 for the edit pairs and between 9 and
  16 for the cold builds. Every build went through the box's build-slot wrapper with 2
  codegen jobs, under a 20 to 24 GB memory cap, and its output lines were stamped with the
  time since the command started (`evidence/tsrun.py.txt`). A build's time is from its
  first stamped line, which is when it left the slot queue, to `BUILT`.
- Edit pairs (`evidence/defpair.sh.txt`): from the unedited tree, edit, build with no
  switch set; restore; edit again with another marker, build with `MEDAKA_BUILD_UNITS=0`;
  restore. Each restore is followed by a build of the unedited tree, which the build cache
  serves. Two rounds, different markers, so no build of one round is served what the other
  stored. The box's stores and caches were warm for the unedited tree in both modes.
- Cold builds (`evidence/mempeak.sh.txt`): `MEDAKA_SCRATCH` set to a new directory, so the
  module store, the unit store, the partition object cache, lld's cache and the build cache
  were all empty; the builder was the tree's own. Peak memory is `memory.peak` of the
  build's cgroup. One run each.
- The emitter's run with nothing to lower (`evidence/gcfloor.sh.txt`): the builder over the
  CLI graph, warm stores, three settings of the collector, alternating.

## Results

`make medaka`, seconds from leaving the slot queue to `BUILT`.

| Build | Whole program | Units (default) | Change |
|---|---:|---:|---:|
| one-string edit in `types/tc_unify.mdk`, round 1 | 52.9 | 21.4 | -60% |
| the same, round 2 | 52.1 | 23.4 | -55% |
| comment in `support/util.mdk`, round 1 | 54.5 | 20.2 | -63% |
| the same, round 2 | 56.3 | 19.1 | -66% |
| no edit, build cache off (earlier that day, load 13 to 16) | 50.9 | 16.0 | -69% |
| every cache empty, 4 lowering processes | 208 | 184 | -12% |
| every cache empty, 2 lowering processes | 208 | 200 | -4% |

Peak memory of the whole build, MiB.

| Build | Whole program | Units, 4 processes | Units, 2 processes |
|---|---:|---:|---:|
| every cache empty | 3964 | 10078 | 5808 |
| no edit, stores warm | 3655 | 2709 | |

The emitter with nothing to lower, wall seconds and peak RSS: the build's settings 11.5,
10.8, 10.8 at 2.75 GB; a 4 GB initial heap with libgc's own threshold 9.4, 10.4 at 4.3 GB;
8 GB 10.8 at 7.9 GB. The entry's IR was the same in every run.

## Evidence and validation

- `evidence/edit-pairs-round1.txt`, `evidence/edit-pairs-round2.txt`,
  `evidence/cold-and-warm-builds.txt`: the builds' own lines.
- With no switch set the build takes the unit path, with `CI=true` and with
  `MEDAKA_BUILD_UNITS=0` the whole-program path (read from each build's `codegen:` line).
- A two-stage build with the default (the first build of the branch, whose code
  generator's sources had moved): stage A whole, stage B from units with every unit
  lowered, 267 s; the next build was served every unit it had stored.
- The unit-built compiler and the whole-program emitter each emitted the CLI graph as one
  program: the same 139,002,283 bytes (242 s for the build from units and both emits). The
  script that compares them exits 1, showing the difference, against a stand-in emitter
  that prints one line more.
- Not run: macOS (it has no lld path, so it builds the whole program as before), a CI
  runner under a unit build (CI builds no units).

## Limits and follow-up

- The edit pairs are one leaf module and one comment in a hub. An edit that changes what a
  hub hands on lowers every unit that reads it; the earlier report measures those.
- The emitter still loads, resolves, serves and mangles every module to lower one: 11 to
  14 s of a 21 s build. A front end that works only on the edited module's import closure
  (median 46 of 455 modules) is the next step.
