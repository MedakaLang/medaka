# A unit emission from the record of the last one

**Status:** CLOSED RECORD.
**Date:** 2026-12-24
**Outcome:** improvement
**Sources:** this change and the units-by-default change on `main` at `6b78930e0e04`, for
both arms of every pair; the arms differ in `MEDAKA_UNIT_PART` alone. The comparison
battery was run again on the commit this report is filed with, on `main` at `31a5ac4f1`
(`evidence/battery-final.txt`).
**Related work:** PR #5876 (units and the store cutoff),
[units by default](../2026-12-24-units-by-default.sjsdVF/REPORT.md),
[separate compilation](../2026-12-23-separate-compilation.H9iKWP/REPORT.md),
`docs/design/SEPARATE-COMPILATION-DESIGN.md` §7.

## Conclusion

A unit build after an edit to function bodies spent about 10 of its 11 emitter seconds in
the front end, over every module, to learn that one unit's key had changed. With a record
of the last emission in the unit store the emitter lowers the edited unit from a front end
run over that module's import closure, and writes the rest of the manifest from the
record.

The emitter alone, over the compiler's own source with warm stores: **2.6 s against
10.3 s** after a one-string edit in `compiler/types/tc_unify.mdk`, **1.4 s against 10.4 s**
after a comment in `compiler/support/util.mdk`, and **0.8 s** when no module changed. Peak
memory fell from 2.8 GB to 1.6 GB and 0.8 GB.

`make medaka`, on a box busier than for the earlier reports (load 8 to 10): **15.9 s and
18.5 s against 26.7 s and 28.8 s** after the leaf edit, **13.2 s and 16.1 s against 23.4 s
and 23.7 s** after the comment. That is 10 s a build, a little under 40% of it.

An edit that changes what a module declares (a new top-level name, a signature, a type, an
import) takes the whole emission as before, at no cost: the emitter sees the change in the
parsed module and does not try. An edit to a body small enough to be exposed is tried,
fails on the interface digest and falls back; the attempt costs the front end over one
closure, 1 to 3 s.

For twelve edits of the compiler's source the emission from the record left the same
manifest, the same bytes in every unit file with a new key, the same entry IR, the same
exit status and the same diagnostics as an emission of the whole program that lowered
those units itself.

## Method and controls

- Box: 12 cores, shared; load average 5 to 8 during the battery and 8 to 10 during the
  edit pairs. Every `make medaka` went through the box's build-slot wrapper with 2 codegen
  jobs under a 20 GB memory cap, its lines stamped with the time since the command started
  (`evidence/tsrun.py.txt`). A build's time is from its first stamped line, when it left
  the slot queue, to `BUILT`.
- The battery (`evidence/narrowbat.sh.txt`): the builder as the emitter over the CLI
  graph, the box's unit and module stores. For each edit: emit with no switch; move every
  unit file whose key the base manifest does not hold out of the store; emit with
  `MEDAKA_UNIT_PART=0`, which lowers those units in the whole pipeline; compare the
  manifests, the moved files with the new ones (`.ll`, `.rows`, `.facts`, `.iface`), the
  entry IR, the exit status and, for a refused program, the diagnostics. Then restore the
  source and emit once more. Wall time and peak RSS are `/usr/bin/time`'s, one run each.
- Edit pairs (`evidence/npair.sh.txt`): from the unedited tree, edit, build with no switch;
  restore; edit with another marker, build with `MEDAKA_UNIT_PART=0`; restore. Each restore
  is followed by a build of the unedited tree. Three rounds with different markers. Round 1
  ran straight after a two-stage build, when the builder's module store held nothing for
  it; rounds 2 and 3 are the warm case.
- Both arms use units and the store cutoff; the binary each build links is the same.

## Results

The emitter alone, seconds and peak RSS (`evidence/battery.txt`). "Whole" is the emission
with `MEDAKA_UNIT_PART=0`.

| Edit | From the record | Whole | Path taken |
|---|---:|---:|---|
| none | 0.8 s, 0.5 GB | 10.3 s, 2.8 GB | record |
| a string in a body, `types/tc_unify.mdk` | 2.6 s, 1.6 GB | 10.3 s, 2.8 GB | part |
| a comment, `support/util.mdk` (361 modules reach it) | 1.4 s, 0.8 GB | 10.4 s, 2.8 GB | part |
| a line added on top, `types/tc_unify.mdk` | 3.4 s, 1.6 GB | 12.0 s, 2.7 GB | part |
| a new private function, `tools/fmt.mdk` | 13.8 s | 14.3 s | whole (surface) |
| a new private function, `driver/build_cmd.mdk` | 17.9 s | 16.6 s | whole (surface) |
| a new exported function, `support/util.mdk` | 61.3 s | 47.9 s | whole (surface) |
| a new data type, `types/tc_unify.mdk` | 45.0 s | 38.8 s | whole (surface) |
| a new import, `tools/lint.mdk` | 13.8 s | 15.3 s | whole (surface) |
| a body edit and a new function, two modules | 10.2 s | 14.4 s | whole (surface) |
| a new function that traps | 13.7 s | 14.4 s | whole (surface) |
| a body that does not check | 8.7 s, exit 3 | 7.6 s, exit 3 | whole (surface) |

In the rows marked whole both arms ran the same pipeline, so their difference is the box's
noise and the order of the two runs. With no module changed, the first runs after the
builder was built took 1.7 to 2.0 s: its module store was empty and the loader parsed every
module.

`make medaka`, seconds from leaving the slot queue to `BUILT` (`evidence/edit-pairs.txt`).

| Build | Round | `MEDAKA_UNIT_PART=0` | Default | Change |
|---|---|---:|---:|---:|
| one string in `types/tc_unify.mdk` | 2 | 28.8 | 18.5 | -10.3 |
| | 3 | 26.7 | 15.9 | -10.8 |
| a comment in `support/util.mdk` | 2 | 23.7 | 16.1 | -7.6 |
| | 3 | 23.4 | 13.2 | -10.2 |
| one string, module store empty | 1 | 45.2 | 28.5 | -16.7 |
| a comment, module store empty for the leaf alone | 1 | 25.6 | 16.0 | -9.6 |

Where a build's time went, rounds 2 and 3, seconds:

| Step | `MEDAKA_UNIT_PART=0` | Default |
|---|---:|---:|
| to the emitter's start | 1.3 to 1.6 | 1.2 to 1.5 |
| the emitter | 11.8 to 14.3 | 2.6 to 4.1 |
| compile and link | 1.8 to 4.0 | 1.6 to 3.8 |
| the new binary emits the stdlib package | 5.3 to 6.4 | 5.5 to 7.0 |
| interface files, build cache | 2.6 to 2.9 | 1.3 to 2.8 |

## Evidence and validation

- `evidence/battery.txt`: every case ends `=> SAME`, compared byte for byte.
- `test/build_cmd_test.mdk`, "unit emit: an emission from the record leaves what an
  emission of the whole leaves": a three-module program, eight edits, the same comparison,
  and which path each edit takes. It passes, and fails when a row's expected path is
  changed.
- A unit's IR used to declare the foreign functions of every module of the program, which
  the first battery run showed as ten `declare` lines of difference between a unit lowered
  in a part and the same unit lowered in the whole. A unit's facts now hold the externs of
  the modules it sees, and the files are equal.
- The unit-built compiler still prints the compiler's own IR byte for byte as the
  whole-program emitter does (139,391,026 bytes; the comparison script of the
  units-by-default change, run on this tree).
- `test/build_cmd_test.mdk`: 13 of 13 pass.
- `evidence/timelines.txt`: the stamped output of one build of each arm.
- Not run: macOS, which builds no units. A comparison over the compiler's source in CI:
  the battery edits the tree it reads and was run by hand.

## Limits and follow-up

- The part is tried only when every changed module declares what it did. A new private
  function changes what its module hands on, so its importers are lowered again; making
  private names invisible to importers would bring those edits to the body edit's cost.
- Straight after a two-stage build the builder's module store is empty, and the first
  attempt checks its closure from source (13.9 s in round 1). The first stage's emitter
  cannot fill the store: it carries no build fingerprint to file the entries under.
- The new binary's emit of the stdlib package and the interface files are now over half of
  a build after a body edit (7 to 9 s of 13 to 18).
- `medaka build` with units does not read the record: its emitter runs behind the
  front-end gate.
- At most six changed modules are tried, and a record belongs to one entry path.
