# Starting a fully applied VM callback in its own frame

The linked library fold took 10.9–14.3% less time to call a Medaka closure 100,000 times across four CPUs. This is an incremental gain over the [previous callback entry change](../2026-12-02-vm-callback-entry.zdIjW6/REPORT.md), commit `01a0cb9a39b50acf7b09070e0ef043e1e8cc25a3`. Once a native caller has resolved a bytecode closure and supplied its exact arity, the arguments already occupy the callee’s slots. The runtime can grow the locals and set the frame directly. Partial applications, excess arguments and native closures use the general application path.

## Effect on the dispatch loop

Both builds ran the same [four programs](../2026-12-02-vm-callback-buffers.aTPLoYQ6/REPORT.md) through `medaka run --engine=vm` with `MEDAKA_STRICT=1` and `MEDAKA_VM_LINK=require`. Each process reported a linked run and produced the expected result. The list programs used arguments `100000 3` and Fibonacci used `30`. The table shows median in-program milliseconds, control → revised, from 17 processes per cell after two warmup rounds. Arm and workload order varied each round. The shared host makes small wall-time differences hard to interpret. [CPU 6](cpu6.tsv), [CPU 7](cpu7.tsv), [CPU 8](cpu8.tsv), [CPU 9](cpu9.tsv).

| Workload | CPU 6 | CPU 7 | CPU 8 | CPU 9 |
|---|---:|---:|---:|---:|
| Linked fold | 17.88 → 15.42 | 17.62 → 15.70 | 18.28 → 15.68 | 17.88 → 15.69 |
| Direct list walk | 9.06 → 9.20 | 9.14 → 8.93 | 9.08 → 9.11 | 8.98 → 9.06 |
| Construct and sum | 13.20 → 12.88 | 12.96 → 12.63 | 13.46 → 13.15 | 13.52 → 13.08 |
| Fibonacci | 75.15 → 71.63 | 74.92 → 71.90 | 81.17 → 75.98 | 75.15 → 73.46 |

An earlier version put entry preparation inside the main interpreter function. It sped up the fold, but slowed the direct list walk on all four CPUs by 3.6–13.5%. Keeping entry preparation in a separate non-inlined function removed that consistent slowdown.

On CPU 7, five fresh processes per arm and size ran under `perf stat -e instructions:u`. Subtracting the median zero-input count from the full-size median gave the following counts. [Instruction samples](instructions.tsv).

| Workload | Control | Revised | Change |
|---|---:|---:|---:|
| Linked fold | 365,800,144 | 297,971,588 | −18.5% |
| Direct list walk | 262,950,342 | 251,858,242 | −4.2% |
| Construct and sum | 241,099,332 | 231,716,325 | −3.9% |
| Fibonacci | 1,138,989,472 | 1,124,142,932 | −1.3% |

With the same 16,000-call Callgrind probe as the previous report, instructions within `mdk_vm_enter_closure` fell from 39,255,541 to 29,942,737. Both runs returned 8,000.

## Resource limits

The synthetic application consumes one step before allocating the callee’s locals. All 28,224 combinations of eight inputs, 24 word limits, seven frame limits and 21 instruction limits agreed with the control on the outcome, reported resource use and fault location. A regression test applies a captured zero-argument closure with two extra local slots. It checks the success boundary and four failure boundaries. Removing the application’s instruction charge made the test fail.
