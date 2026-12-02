# Reusing the resolved target when native code enters a VM callback

A linked standard-library fold over 100,000 items took 12.8–14.7% less time in its measured loop on two CPUs. The native entry already validates the callback to identify its owning VM program and establish its argument scope. Passing that program and target to the VM removes a second lookup of the same closure. Bytecode application still checks program readiness and processes partial and excess arguments through the usual continuation.

## Public runs

The control was `a96340596a6c46f508b60caf65b48954ce292dcb`. Each arm had its own `make medaka` build and used `MEDAKA_STRICT=1` and `MEDAKA_VM_LINK=require`. Each run produced the expected result and a linked report. The programs timed their own loops with `wallTimeSec`. The table gives median milliseconds across 17 fresh processes per cell after two warmup rounds. Arm and workload order varied each round. [CPU 7 samples](cpu7.tsv), [CPU 9 samples](cpu9.tsv).

| Workload | CPU 7 control | CPU 7 revised | CPU 9 control | CPU 9 revised |
|---|---:|---:|---:|---:|
| Linked fold, 100,000 callbacks | 20.55 | 17.53 | 20.02 | 17.45 |
| Direct list walk, 100,000 items | 8.82 | 8.94 | 8.83 | 8.74 |
| Construct and sum, 100,000 items | 13.26 | 12.84 | 12.93 | 12.77 |
| Fibonacci 30 | 75.75 | 74.67 | 75.01 | 73.36 |

Use the [four workload sources](../2026-12-02-vm-callback-buffers.aTPLoYQ6/REPORT.md). Pass `100000 3` to the list programs and `30` to Fibonacci. For example, copy the fold source to `fold.mdk` and run `taskset -c 7 ./medaka run --engine=vm fold.mdk 100000 3`. Its first output line is `5000350000`, followed by elapsed seconds. The loop excludes startup and construction of the input list.

## Instructions at callback entry

On the public CLI, five `perf stat -e instructions:u` runs per arm and input size measured the work that grew with the input. Subtracting each arm's median for size zero from its median for 100,000 gave 414,563,007 instructions for the original fold and 365,022,552 for the revision, a reduction of 12.0%. The corresponding counts for the direct list walk, construct-and-sum and Fibonacci controls changed by less than 0.04%. [Instruction samples](instructions.tsv).

A native caller invoked the same bytecode closure 16,000 times, alternating integer arguments zero and one. The closure ran the two base cases of Fibonacci and the caller accumulated 8,000. Callgrind counted 46,583,541 instructions inside `mdk_vm_enter_closure` with the previous runtime and 39,255,541 with the revision. That saves 458 instructions per application. The comparison used identical bytecode, clang 21 with `-O2 -flto=thin`, a 256 MiB initial GC heap and `--collect-atstart=no --toggle-collect=mdk_vm_enter_closure`.
