# A unit's key holds the bodies its lowering read

**Status:** CLOSED RECORD.
**Date:** 2026-12-24
**Outcome:** improvement
**Sources:** baseline `1a4db802e` (branch `perf/unit-inputs`, PR #5912); candidate: the
commit this report is filed with, on top of it. Both arms lower the same scratch copy of
the compiler's source at that commit.
**Related work:** PR #5912 (unit tables in bulk),
[emission from the record](../2026-12-24-emit-from-record.yAQYjq/REPORT.md),
[units by default](../2026-12-24-units-by-default.sjsdVF/REPORT.md),
`docs/design/SEPARATE-COMPILATION-DESIGN.md` §2.1 and §2.5.

## Conclusion

A unit's key held the interface digest of every unit it sees, and an interface digest
covered every body the unit exposes. A one-token edit to a function small enough to
expose therefore lowered every unit that saw its module, whether or not it had read the
body. After such an edit to `editRow`, a private function of `compiler/support/util.mdk`,
the emitter lowered 363 of the compiler's 454 units and 362 of them came out byte for
byte as they were.

The key now holds the digest of each body the unit's lowering asked for, and the
interface digest covers the rest. Measured on the compiler's own source:

- That edit: **5.2 G instructions against 172.6 G** at the emitter (1.5 CPU-s against 54),
  one unit lowered. `make medaka`: **14.8 s against 41.0 s and 50.6 s**.
- An edit to the body of `maxI`, which five units read: 44.8 G, five units lowered. The
  emission is of the whole program (the front end over every module), since a unit that
  is not edited has to be lowered again.
- An emission from an empty store: 265.6 G against 262.0 G, **1.4% more**, for the
  digests and the notes.

Twelve edits were each emitted over a warm store and from nothing, and the two left the
same units under the same keys, byte for byte, and the same IR for the entry.

Leaving bodies out of dev builds altogether was measured first and rejected: the compiler
built with `MEDAKA_UNIT_BODIES=0` ran a `check` of itself in 77.5 G instructions against
65.5 G (+18.5%) and an emission in 249.1 G against 220.0 G (+13.2%, warm module store).

## Method and controls

The workload is the unit emitter over a scratch copy of `compiler/` and `stdlib/`, with
one edit applied to the copy, so the tree that built the compiler is never edited. The
emitter runs as the compiler build runs it, with stores private to the run:

```sh
MEDAKA_EMITTER_MODE=1 MEDAKA_EMIT_UNITS=1 MEDAKA_UNIT_JOBS=1 MEDAKA_STORE_CUTOFF=1 \
MEDAKA_CORE_LINT=0 MEDAKA_EMIT_AUDIT=0 MEDAKA_UNIT_COMPILER=ab-compare \
MEDAKA_UNIT_STORE=<store> MEDAKA_MODULE_STORE=<store> MEDAKA_UNIT_DIR=<dir> \
perf stat -e instructions:u,task-clock ./medaka stdlib/runtime.mdk stdlib/core.mdk \
  compiler/driver/medaka_cli.mdk compiler stdlib
```

Before each measured run the stores are restored from a snapshot taken after a warm
emission of the unedited copy (`evidence/bu_run.sh.txt`, mode `stat`). Instructions are
the metric: the box was shared, at a load of 9 to 13 throughout, and CPU seconds are
given beside them as a guide only. Each figure is one run; the baseline figures for the
first table are from the census taken on the baseline compiler earlier the same day,
with the same commands.

`make medaka` was timed with the same edit in two worktrees, one at each commit, each
after a build with nothing to do (`evidence/mk_ab.sh.txt`); the time is the build's own,
without the wait for a build slot. Two edits, one after the other, in each tree. The
candidate's first edit followed a change to a second module and is left out.

The comparison with an emission from nothing (`evidence/bu_case.sh.txt`) runs the
edited copy twice, over the snapshot stores with one process and over empty stores with
three, and compares the manifests by key, every listed unit's IR by bytes, and the
entry's IR.

## Results

| After this edit to the compiler's source | Instructions, before | After | Units lowered, before | After |
|---|---:|---:|---:|---:|
| none | 3.73 G | 3.77 G | 0 | 0 |
| a comment in `support/util.mdk` | 5.08 G | 5.10 G | 1 | 1 |
| a body in a leaf, `tools/fmt.mdk` | 8.05 G | 8.12 G | 1 | 1 |
| one token in `editRow`, private to `support/util.mdk` | 172.6 G | 5.16 G | 363 | 1 |
| the body of `maxI` in `support/util.mdk`, read by five units | not measured | 44.75 G | not measured | 5 |
| the body of `deferMap` of an instance in `frontend/parse_engine.mdk` | not measured | 45.92 G | not measured | 2 |
| a new exported function in `support/util.mdk` | 223.5 G | 225.4 G | 363 | 363 |
| everything, from empty stores | 261.98 G | 265.58 G | 454 | 454 |

| `make medaka` after the `editRow` edit | Before | After |
|---|---:|---:|
| first edit | 41.0 s | left out, see above |
| second edit | 50.6 s | 14.8 s |

The other cases of the comparison, each the same as an emission from nothing:

| Edit | Units lowered | Instructions |
|---|---:|---:|
| `maxI` grows past the size a body is exposed at | 5 | 45.15 G |
| `maxI` comes to call a new private function | 363 | 239.8 G |
| `maxI` and `minI` change places | 363 | 225.4 G |
| `list.reverse` with its parameter renamed | 170 | 119.0 G |
| `list.singleton` written another way | 1 | 4.71 G |
| `editDistance` becomes one line, small enough to expose | 363 | 241.4 G |
| the `maxI` edit, then the base again over the same stores | 0 going back | 40.99 G |

Going back lowers nothing because a weak key keeps the last eight keys a unit was stored
under.

## Evidence and validation

- `evidence/rounds-final.txt`: both rounds of the comparison on the commit this report is
  filed with. `evidence/bu_all.sh.txt` and `evidence/bu_round2.sh.txt` are the rounds.
- `evidence/rounds-merged.txt`: the same two rounds on the branch after `main` was merged
  into it (460 units). Every case again leaves what an emission from nothing leaves. Its
  figures are above the table's (a private body edit 5.41 G, a new export 246.76 G,
  everything from empty stores 292.55 G) and are not comparable with it: the tree and the
  compiler are `main`'s of a day later, and no baseline was taken on that tree.
- `test/build_cmd_test.mdk`, "unit build: a stored unit is reused exactly when what it
  reads is unchanged" and "unit emit: an emission from the record leaves what an emission
  of the whole leaves", carry the cases at the size of a three-module program: a body the
  importer reads, one the entry alone reads, one nothing reads, and a body that becomes
  small enough to be exposed.
- A compiler built with a key that ignores the answers to its reads fails the first of
  those tests on the row "the body of a small function the importer calls", printing the
  stale program's output (`820` where the edit gives `821`). An earlier form of that row
  edited `plain n = n`, which passed under the same broken compiler: a trivial body has
  an unfolding row, so the edit moved the interface digest and tested nothing of the
  reads.
- Two faults were found by reading the change and fixed before this report: a pass that
  skipped its reads when no unit exposed a body left those names out of the key
  (`ir.core_ir.exposesNothing`), and a process waiting on a unit another process claimed
  found it through a file that a build of another tree may rewrite (`claimedKey`).

Not run: the nightly unit gate `test/selfcompile_unit_build.sh`, and anything on macOS.

## Limits and follow-up

- A new export, a changed signature, a reordered declaration and a body that crosses the
  exposure size still lower every unit that sees the module: rows, emitter facts and
  declarations are keyed as a whole. Keying those by use is the same mechanism applied to
  more readers, and the front end needs its own cutoff beside it.
- An edit to a body that other units read gives up the emission from the record for the
  whole program, about 40 G of front end for five units' lowering. Lowering the readers
  inside the part would need their typed trees there.
- A body's digest covers the names of its binders, so renaming a parameter of a small
  function lowers its readers again (the `list.reverse` row).
