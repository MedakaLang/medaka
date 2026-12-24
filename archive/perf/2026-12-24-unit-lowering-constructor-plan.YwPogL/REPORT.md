# What lowering a unit costs, and the constructor plan it made sixteen times

**Status:** CLOSED RECORD.
**Date:** 2026-12-24
**Outcome:** improvement
**Sources:** base `6450c6ce5` (branch `perf/stage-a-units`); candidate is the commit that adds this report
**Related work:** earlier reports [stage A after an edit to the code generator](../2026-12-24-stage-a-by-builder.RylMAM/REPORT.md),
[units by default](../2026-12-24-units-by-default.sjsdVF/REPORT.md)

## Conclusion

Lowering the compiler a unit at a time cost twice what lowering it whole does: 117 CPU-s
against 56, one process, an empty unit store. The cost is linear in the units lowered, about
0.18 CPU-s each over a fixed 28 s (the front end, and the entry's unit).

A unit's program holds the constructor lists of every module it sees, and each pass and
each backend plan that needs a constructor fact planned those lists itself
(`ir.constructor_facts.planConstructors`): five String-keyed maps, sixteen times a unit.
That was 36% of the instructions executed while lowering.

The plan now goes into the program's declaration facts once, in the pass that installs
them, and `planConstructors` answers with it when the program still holds the lists it was
planned from (it compares them). A program whose lists a pass changed gets a plan of its
own, as before.

| Lowering all 454 units and the entry, one process | Instructions | CPU |
|---|---:|---:|
| before | 361.0 G | 120.9 s |
| with the plan carried | 263.9 G | 96.6 s |

27% fewer instructions, 20% less CPU. Every file the run writes to the unit store (IR,
rows, emitter facts, interface digest, 1,816 files) is the same bytes.

## Method and controls

- The builder as the emitter (`MEDAKA_EMITTER_MODE=1 MEDAKA_EMIT_UNITS=1 MEDAKA_UNIT_JOBS=1`,
  no module store) over `compiler/driver/medaka_cli.mdk`, into an empty private
  `MEDAKA_UNIT_STORE`. Both binaries compile the same tree; `MEDAKA_UNIT_COMPILER` is given
  the same word for both, so a unit has the same key and file names from each and
  `diff -r` of the two stores compares everything a unit hands on.
- Instructions and task clock from `perf stat -e instructions:u,task-clock`, one run each.
  CPU time on this box moved by 10% between repeats of one binary (112.5 to 125.2 s for
  the base, load average 8 to 19 from other sessions); the instruction count is the
  figure to compare.
- Linearity: a full store with N units' files removed, N = 1, 12, 50, 150, 454:
  30.0, 29.7, 37.9, 55.6, 117.0 CPU-s.
- Where the instructions go: `valgrind --tool=callgrind --collect-atstart=no
  --toggle-collect=<the symbol of tools.emit_units.lowerOne>` over a run with 12 units
  missing from the store (11.08 G instructions inside the lowering before, 7.61 G after).

## Results

Before, of 11.08 G instructions for 12 units and the entry:

| Where | Share |
|---|---:|
| `planConstructors`, 208 calls | 36.0% |
| the passes, without their constructor plans | 20% |
| `emitUnit` (9% of it building the emitter's state) | 17.4% |
| reading other units back from the store | 9.4% |
| `addUnitFacts`, merging the emitter facts of every unit seen | 5.8% |
| `linkedRowsOf` and `exposeBodies`, the row tables of every unit seen | 3.9% |

String-keyed `omInsert` was 42% of the instructions in all.

## Limits and follow-up

- What is left that grows with the number of modules a unit sees, not with the unit:
  the merge of every seen unit's emitter facts (8% of what remains), the emitter's own
  tables over them (`buildEmitState`, 13%), the row tables (6%) and the identity plans
  (6%). Each is a map built again for each unit from the same rows as the unit before.
  A unit's tables could start from those of the largest unit it sees.
- Stage B of a two-stage build is the same lowering in several processes after a front
  end that takes about 28 CPU-s on its own, so its wall time moves less than the CPU.
- A whole-program emit plans its constructors once now too, which was not measured: it
  planned them sixteen times for the program, not for each module.
