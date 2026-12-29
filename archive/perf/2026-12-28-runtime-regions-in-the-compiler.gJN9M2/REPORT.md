# Run-time regions around the compiler's passes, as merged

**Status:** CLOSED RECORD.
**Date:** 2026-12-28
**Outcome:** improvement, behind a switch that is off by default
**Sources:** base `115d8f5b9d236297293b83ef539a5a478972145e`; candidate, that base with
the change this report is filed with (branch `runtime/regions`)
**Related work:** the prototype,
[2026-12-28-runtime-region-prototype.gTsh43](../2026-12-28-runtime-region-prototype.gTsh43/REPORT.md);
the design, [RUNTIME-REGIONS-DESIGN.md](../../../docs/design/RUNTIME-REGIONS-DESIGN.md)

## Conclusion

With `MEDAKA_REGIONS=1` a `check` of the compiler takes 26% less CPU time and 15%
less peak memory, and the emitter over the compiler takes 10% less CPU time at the
same peak memory. Both print the same bytes as with regions off.

With the variable unset the tree is not distinguishable from the base in CPU time,
and a `check` of the compiler executes 0.13% more user instructions.

Regions and the generational mode remove the same cost. On `check`, regions alone
are faster than the two together (15.6 against 16.7 CPU-s), and faster than the
generational mode alone (18.4). Ten rounds on a later tree do not show the first of
those differences:
[2026-12-29-regions-with-generational-on-check.7BPK0B](../2026-12-29-regions-with-generational-on-check.7BPK0B/REPORT.md).
On the emitter the two together are as fast as
regions alone, with 8% less peak memory.

These are whole-compiler results. They are the prototype's sites 1 to 4 and 8, with
the exit made exact; the prototype measured 31% on `check` on a quieter box.

## Method and controls

- **Workloads.** `medaka check compiler/driver/medaka_cli.mdk` (520 modules), and the
  emitter over the compiler's own source
  (`MEDAKA_EMITTER_MODE=1 medaka stdlib/runtime.mdk stdlib/core.mdk compiler/driver/medaka_cli.mdk compiler stdlib`).
- **Configurations.** `base`: the base commit's `./medaka`. `off`: the candidate's,
  no variable. `on`: `MEDAKA_REGIONS=1`. Each also with `MEDAKA_GC_GENERATIONAL=64`
  (`-gen`).
- **Builds.** Both trees by `make medaka` (clang 21.1.8, ThinLTO, units). Each
  build's log says the builder prints the same IR for the tree as the tree's own
  emitter, so each binary's machine code is its own code generator's.
- **Runs.** [measure.sh.txt](measure.sh.txt): one process a run, the six
  configurations in turn inside each round, `nice`, memory capped by `systemd-run`,
  `MEDAKA_NO_CHECK_STORE=1`. Six rounds of `check`, three of the emitter. Its paths
  are machine-local scratch.
- **Metric.** CPU seconds, user plus system, from `/usr/bin/time`; the mean of the
  rounds, with the range. Peak memory is the largest resident set of any round.
- **Machine.** AMD EPYC 9645, 12 cores, Linux 6.12, shared: the load average was 2.2
  to 2.9 during the runs, which is the spread in the ranges.
- **Instructions.** One `perf stat -e instructions:u,cycles:u` run of `check` in each
  of `base`, `off` and `on`: [instructions.txt](instructions.txt).

## Results

`check` of the compiler, six rounds ([check.tsv](check.tsv)):

| Configuration | CPU-s, mean (range) | Against `off` | Peak memory |
|---|---:|---:|---:|
| `base` | 21.63 (20.97 to 22.22) | +2.5% | 2,277 MiB |
| `off` | 21.10 (19.17 to 22.85) | | 2,276 MiB |
| `on` | 15.59 (13.89 to 16.93) | -26.1% | 1,923 MiB |
| `base-gen` | 17.75 (15.76 to 18.97) | -15.9% | 1,657 MiB |
| `off-gen` | 18.38 (15.19 to 20.15) | -12.9% | 1,670 MiB |
| `on-gen` | 16.65 (15.28 to 18.25) | -21.1% | 1,595 MiB |

The emitter over the compiler, three rounds ([emit.tsv](emit.tsv)):

| Configuration | CPU-s, mean (range) | Against `off` | Peak memory |
|---|---:|---:|---:|
| `base` | 67.86 (65.74 to 71.24) | +1.1% | 4,457 MiB |
| `off` | 67.09 (65.69 to 69.34) | | 4,460 MiB |
| `on` | 60.21 (58.28 to 61.48) | -10.3% | 4,477 MiB |
| `base-gen` | 65.91 (64.21 to 66.77) | -1.8% | 4,964 MiB |
| `off-gen` | 65.00 (62.36 to 69.25) | -3.1% | 4,970 MiB |
| `on-gen` | 60.00 (58.03 to 62.20) | -10.6% | 4,106 MiB |

`base` and `off` differ by less than the spread of either, in both workloads.

One `check`, user mode ([instructions.txt](instructions.txt)):

| Configuration | Instructions | Cycles |
|---|---:|---:|
| `base` | 54.17 × 10⁹ | 63.84 × 10⁹ |
| `off` | 54.24 × 10⁹ (+0.13%) | 60.45 × 10⁹ |
| `on` | 53.63 × 10⁹ (-1.0%) | 46.57 × 10⁹ |

Regions execute about as many instructions and far fewer cycles: what they remove
is the collector's marking, which waits on memory.

A first form of the allocator tested for an open region before its free list, and
`off` then executed 54.92 × 10⁹ instructions (+1.4%). The merged form sets the
thread's free-list table aside while a region is open, so the test the allocator
already made of the table is the only one.

The exits ([exits.txt](exits.txt)):

| Workload | Regions | Arena bytes | Copied out | Time in exits |
|---|---:|---:|---:|---:|
| `check` | 1,519 | 7.00 GB | 0.53 GB (7.6%) | 2.1 s |
| emitter | 36,229 | 9.72 GB | 1.00 GB (10.3%) | 3.8 s |

In `check` the typechecker's site (`CheckModuleBody`) has 4.83 GB of the arena bytes,
0.39 GB of the copies and 1.8 s of the exit time; its largest arena is 186 MB.

## Evidence and validation

- Every round's stdout has one hash per workload across `off`, `on`, `off-gen` and
  `on-gen` (the seventh column of the `.tsv` files). `base` has the same hash on
  `check` and another on the emitter, whose output is the IR of a different source.
- The emitter also ran once with `MEDAKA_REGIONS_VERIFY=1`, which makes a region's
  pages unreadable when it is left: same output, exit 0, 4,297 MiB peak
  ([exits.txt](exits.txt)).
- `test/regions_test.mdk` holds the correctness claims: the same output in each
  mode, and each `MEDAKA_REGIONS_BREAK` value stopped by the check.

## Limits and follow-up

- One machine, Linux x86-64, shared; the ranges are wide. The claim is the direction
  and rough size, not the second decimal.
- The exits are 2.1 s of a 15.6 CPU-s `check`. A design that proves a pass's result
  holds none of its temporaries could skip the copy; that is not measured here.
- Which of regions and the generational mode the compiler's verbs should run by
  default is not decided by this report. Nothing turns either on.
- Programs other than the compiler open no region, and were not measured.
