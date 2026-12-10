# The VM's per-instruction step count costs 2 to 5% of the dispatch loop's cycles

**Status:** CLOSED RECORD.
**Date:** 2026-12-10
**Outcome:** rejected attempt: the measured ceiling is too small to justify the change.
**Sources:** a working tree over `25a458bd523af95ba8b08286638f47865ec758f5` (branch `vm-ready`), whose `runtime/vm/` is that of `6e8dd7af1c326642dc3e3d569de164c62d1a03fb`. The experiment is not committed; it is described below.
**Related work:** GitLab MR !301 (`vm-ready`); earlier report [2026-12-10-vm-dispatch-latency-string-scans](../2026-12-10-vm-dispatch-latency-string-scans.e6YZHz/REPORT.md).

## Conclusion

The earlier report found the dispatch loop bound by store-to-load chains and named two candidates: the spilled program counter and the step counter that every instruction increments in memory (`mdk_vm_budget_tick` in `runtime/vm/budget.h`). This measurement takes the step counter out altogether, which is more than any register-held counter could save, and the three list programs lose 2 to 5% of their cycles. The step counter is therefore not what bounds the loop, and keeping the count in a register was not attempted.

## Method and controls

Builds, machine and the three list programs are those of the [slot-sequences report](../2026-12-10-vm-slot-sequences.E3Nvnu/REPORT.md). The experiment replaces the body of `mdk_vm_budget_tick` with `return 1`, so an execution neither counts its steps nor compares the count with its deadline. Such a VM has no step limit and cannot be interrupted, so it is a ceiling and not a candidate.

`perf stat -x, -e cycles:u,instructions:u` over one whole process, `taskset -c 7 ./medaka run --engine=vm FILE.mdk 2000000 3`, the two binaries interleaved; the table gives the minimum over the rounds.

## Results

| Workload | Metric and unit | Before | Without the count | Change |
|---|---|---:|---:|---:|
| list walk, 2,000,000 elements, 3 passes | user cycles, G | 0.562 | 0.535 | -4.8% |
| native fold with a bytecode callback | user cycles, G | 0.605 | 0.591 | -2.3% |
| cons and sum | user cycles, G | 0.497 | 0.482 | -3.0% |

## Evidence and validation

The measuring script and the three programs are machine-local and were not kept with this report; the programs are the ones the slot-sequences report links. No correctness check applies: the experimental binary was discarded and `runtime/vm/budget.h` restored from the commit.

## Limits and follow-up

The number of rounds was not recorded. The figures are whole-process cycles, so they include start-up, which is the same in both binaries. The other candidate of the earlier report, the program counter kept in memory across handlers, was not measured here; removing it needs handlers that keep interpreter state in registers (tail calls with a preserved-register convention, or one function with the state in locals that the compiler does not spill).
