# A compiler built a unit at a time: why it was slower, and the fix

**Status:** CLOSED RECORD.
**Date:** 2026-12-23
**Outcome:** improvement, with one rejected attempt and one measured alternative
**Sources:** baseline `ff2d1f6ab50d` (the head of PR #5876 merged with `main`); candidate
that tree plus the change this report is filed with (`compiler/ir/core_ir_lower.mdk`,
`compiler/ir/core_opt_wrapper.mdk`).
**Related work:** PR #5876 (opt-in units), PR #5871 (the worker/wrapper passes),
[the report on separate compilation](../2026-12-23-separate-compilation.H9iKWP/REPORT.md),
whose open point this closes.

## Conclusion

A compiler linked from units (`MEDAKA_BUILD_UNITS=1`) did more work on `check` than the
default build because the worker/wrapper passes of PR #5871 ran for a whole program only:
`core_ir_lower.wrapsFunctions` asked for `pcWholeProgram`, and a unit lowers with that off.
Every wrapped function (the parser's combinators first) stayed a closure, and the inliner's
rules for wrappers (P9, P10) did not apply.

With the passes on in a unit, the unit-built compiler runs **0.4% to 0.6%** more
instructions than the whole build outside the collector, against **2.4% to 3.0%** before.
Allocation falls with it (7.64 G to 7.24 G of instructions in the allocator).

What is left is the link's import policy. The build links with `-import-instr-limit=0`, so
LLVM inlines nothing across modules, and a unit build has 453 modules where the default
build has a few partitions. `MEDAKA_LTO_IMPORT=full` on a unit build gives a compiler
**4.6% cheaper** outside the collector than the default build, and a cold ThinLTO link of
117 s in place of 39 to 82 s. The policy is left as it is: it is what keeps an edited unit
from re-running the back end of every unit that imports from it.

Total instruction counts are not a safe measure at this size. The collector is about a
quarter of `check` (14.2 G to 16.1 G here) and its share moves by more than 1 G with where
collections fall: against the whole build, the unit build with the change reads as +1.4%
on one tree (59.06 G, 58.22 G) and -2.1% on the next (59.21 G, 60.46 G). The figures above
split each count by symbol class and leave the collector out.

## Method and controls

- Workload: `check compiler/driver/medaka_cli.mdk` of the tree, one GC marker thread
  (`GC_MARKERS=1`), no stored interface read (`MEDAKA_NO_INTERFACE=1`), the stdlib of a
  private root. `perf stat -e instructions:u` for totals (`evidence/chk2.sh.txt`);
  `perf record -e instructions:u -c 2000003` and a sum by symbol class for the split
  (`evidence/prof2.sh.txt`, `evidence/profclass.py.txt`). Classes: generated code
  (`mdk.*`), the C runtime and libc, the allocator (`mdk_alloc*` and its lock), the
  collector (`GC_*`).
- Builds: `make medaka` with no build cache, under a 20 GB memory cap, through the box's
  build-slot wrapper. A whole build is two-stage; a unit build lowers every unit into an
  empty private store with 4 processes (`evidence/treepair.sh.txt`).
- Pairs compare builds of one tree over one workload. Totals repeat to 0.01 G between runs
  of one binary.
- A correction to the earlier report: its pair (54.44 G whole, 57.18 G units) was taken
  over a root that held interface files stored by earlier runs. A compiler built from
  other sources reads such a root at 60.13 G, so that pair depended on which compiler
  wrote the files. With no stored interface the same two binaries read 59.61 G and
  61.85 G.

## Results

Instructions in G, `check` of the CLI, by class (`evidence/instruction-classes.txt`).

| Tree | Build | Generated | Runtime, libc | Allocator | Outside the collector | Collector | Total |
|---|---|---:|---:|---:|---:|---:|---:|
| before the merge with `main` | whole | 32.24 | 4.85 | 7.18 | 44.63 | 14.97 | 59.60 |
| before the merge with `main` | units | 32.79 | 4.67 | 7.71 | 45.71 (+2.4%) | 16.13 | 61.83 |
| baseline | whole | 32.11 | 4.90 | 7.40 | 44.74 | 15.71 | 60.45 |
| baseline | units | 33.08 | 4.73 | 7.64 | 46.10 (+3.0%) | 15.94 | 62.05 |
| candidate | units | 32.51 | 4.58 | 7.24 | 44.93 (+0.4%) | 14.29 | 59.21 |
| candidate, earlier `main` | whole | 31.65 | 4.97 | 7.61 | 44.64 | 15.12 | 59.76 |
| candidate, earlier `main` | units | 32.30 | 4.68 | 7.32 | 44.91 (+0.6%) | 14.23 | 59.14 |
| candidate, earlier `main` | units, full import | 30.56 | 4.37 | 7.29 | 42.59 (-4.6%) | 14.71 | 57.30 |

"Outside the collector" includes a remainder of 0.3 G to 0.65 G of unresolved addresses.
The whole build of the candidate tree is the baseline's: the change does not alter a
whole program's lowering (totals 60.48 G and 60.46 G).

What was ruled out before the cause was found, one build each, totals with no stored
interface on the tree before the merge (whole 59.61 G, units 61.85 G):

| Variant | Total | Reading |
|---|---:|---|
| Units, `MEDAKA_UNIT_BODY_LIMIT=none` (every body handed on) | 57.18 G, as units, over the earlier report's root | the exposed-body limit is not the cause |
| Units, `occurrence_work.owOpen` forced off | 61.84 G | the open-world occurrence rule is not the cause |
| Whole, no function given `fastcc` | 59.78 G | the calling convention units lose is worth 0.3% |

Rejected: handing on the values rule R8 reads through (`core_opt_simplify.valueTable`), so
that a unit copies another unit's small wrapped value where it applies it. It worked on a
two-module program and changed nothing here: 59.07 G against 59.06 G, three runs each. It
would have put more bodies into every unit's key, so it was dropped.

Cold ThinLTO link of a unit build: 39 s, 48 s, 74 s and 82 s under the default policy
(four builds, the last two beside another build on the box), 117 s for the one build
under `MEDAKA_LTO_IMPORT=full`.

## Evidence and validation

- `evidence/symbol-diff-before.txt`: the symbol diff that pointed at the passes
  (`parse_engine.runPWith` as a function of its own, no `$worker$` symbol in the unit
  build, 1.4 G more in the allocator and the collector).
- `evidence/variant.sh.txt`, `evidence/variant_whole.sh.txt`: the ruled-out variants.
- `evidence/importvar.sh.txt`: the import-policy pair.
- A unit build of a two-module parser program calls `$worker$orElse` and
  `$worker$satisfy` from the importing unit and prints what the whole build and the
  interpreter print. `test/build_cmd_test.mdk` holds that as a test; a compiler without the
  change defines no worker in any unit, which is the test's first expectation.
- The scripts name machine-local paths and are kept as text.

## Limits and follow-up

- One workload (`check`), one box, instruction counts. Wall time was not compared: the
  box is shared and the differences are within its noise.
- The import policy is a build-time trade and is not changed here. A unit build that is
  meant to ship could take `MEDAKA_LTO_IMPORT=full`; nothing builds one today.
- The collector's share is the larger lever on `check` than anything in this report.
