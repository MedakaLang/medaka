# A compiler test's probe emitted by the tree's builder, against the build's stores

**Status:** CLOSED RECORD.
**Date:** 2026-12-26 (UTC)
**Outcome:** dead end as measured: -14% to -32% CPU on two files, +11% on a third; nothing changed in the tree
**Sources:** `05d5de96f` (main), its one-stage `./medaka` and the builder under `.medaka/builder/`
**Related work:** `archive/perf/2026-12-26-test-probe-units.odQ6jL/REPORT.md`,
`archive/perf/2026-12-26-emit-bodies-forecast.z8gq8w/REPORT.md`

## Question

`make medaka` leaves a unit of every compiler module in the unit store, keyed
on the builder. A `medaka test` of one compiler file emits and compiles the
file's whole import closure again, by the tree's own emitter, whose identity
is new at every edit. Could the builder emit the probe as units, so that a
test links the units the build already made?

In a 30-minute sample of the box (19:56 to 20:26 UTC, 12 cores, 44.8% idle),
tests of compiler modules were the largest class of compiler CPU, about a
quarter of it, at 12 to 46 CPU-s a file.

## Method

No source change. `MEDAKA_EMITTER` named a wrapper (`bwrap.sh.txt`) that runs
`.medaka/builder/medaka_emitter` with the environment `builder_emit` of
`test/build_native_medaka.sh` gives it (the shared module store with its
cutoff, `MEDAKA_UNIT_COMPILER=`, no target profile, no prelude identity), and
`MEDAKA_BUILD_UNITS=1` with `MEDAKA_UNIT_STORE` naming the build's store had
`medaka test` link unit objects. The wrapper adds `site-root` to the probe's
scratch manifest, so stdlib trap sites are named `stdlib/<file>` as in the
build. `perf stat -e instructions:u,task-clock`, children included; the
default arm is `./medaka test <file>`. Shared box at load 10 to 11.

## Results

| File (units in the probe) | default | builder, first run | builder, again |
|---|---:|---:|---:|
| `compiler/frontend/resolve_test.mdk` (118) | 47.3 G / 13.8 s | 65.0 G / 19.5 s | 32.8 G / 9.4 s |
| `compiler/types/tc_unify_test.mdk` | 63.7 G / 17.5 s | 88.8 G / 25.2 s | 49.5 G / 15.1 s |
| `compiler/driver/interface_files_test.mdk` (252) | 104.6 G / 33.4 s | 133.0 G / 43.5 s | 115.4 G / 37.1 s |

Every run passed the tests the default run passes (117, 35 and 18). The first
run compiles each unit's object once at `-O0`; a later run of any file reuses
them (`unit-obj: 1 compiled, 251 reused`).

Where a repeated builder run of `resolve_test` spends its CPU (`perf record
-e task-clock`, by process): the builder's emission 47%, the `medaka check`
child 24%, the `medaka test` parent 11%, the link 4%, the probe's own run 3%,
clang 2%. Its phases for `interface_files_test`: the parent's elaboration
5.5 s, the emission 10.6 s, the link 1.2 s.

## Why it is not a win

An emission in which the store holds every unit still runs the front end over
every module: each is parsed, desugared, resolved, its stored tree decoded,
and its declarations rendered for its key. That costs about 40 ms a module,
as much as the whole-program emission it replaces once the closure is large.
The lowering and clang that the stored units save are the smaller part.

## What was learned about unit keys

- A probe's units and the build's differ in one input when the profile and the
  builder are the same: the trap-site path of a stdlib module, absolute for a
  probe and relative to `site-root` for the build. With `site-root` in the
  probe's manifest, 92 of the 118 units of `resolve_test` were the build's.
- The other 26: the entry and the scratch runtime module; each module whose
  test sibling the probe holds, which is keyed as read whole (`readWhole`) and
  hands on more rows, so every unit that sees it is keyed again; and two
  modules whose file ids differ, because `assignIds` resolves a collision by
  the set of names in the program.
- The type and file ids are hashed from names (`homeSlot`), not counted by
  position, so they are the same in two programs but for collisions.

## What would change the answer

A cheap emission for a program whose units are held: modules handed on as
heads before desugar, and a heads payload beside the stored tree (the steps
left in `archive/perf/2026-12-26-emit-bodies-forecast.z8gq8w/REPORT.md`), with
a forecast a probe can use (the record the build leaves in
`.medaka/base-record`). A subject's private rows kept beside its unit, outside
its interface digest, would stop a test sibling from re-keying what sees its
subject. Until the emission is cheap, the builder as a probe's emitter is not
worth a default.
