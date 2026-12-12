# Prepare the linked package tables once per VM session

A VM session compiles each input against the same standard library. Holding the package's linked rows and extending their binding counts for each input lowered median bytecode allocation over the final eight of 96 declarations from 20.0 MB to 14.2 MB. Two complete candidate runs retired 23.26 billion user instructions, compared with 26.09 and 26.40 billion for the parent.

| Whole session or final eight inputs | Parent | Shared package tables |
|---|---:|---:|
| Whole-process instructions | 26.09–26.40 billion | 23.26 billion |
| Whole-process cycles | 16.89–17.79 billion | 14.41–14.92 billion |
| Median typecheck allocation per late input | 51.46–51.47 MB | 51.46 MB |
| Median bytecode compilation allocation per late input | 20.04–20.05 MB | 14.20–14.21 MB |

The control used `ef1a3aa4845e138446dc7065e10c928bdcaed9f9`. The candidate used this commit's changes to `compiler/ir/core_ir.mdk` and `compiler/tools/vm_run.mdk`. Both workers partially applied `compileSessionObject` to the verified standard library root and link verdict at startup, then called the resulting function with each input's linked bindings and checked program. Both loaded the same prebuilt library and held its checked prelude. Each process accepted 96 distinct declarations and evaluated `binding1 + binding96` to 97. Allocations come from `allocBytes` around checking and bytecode generation. CPU 6 on the shared Linux host ran the workers under `perf stat -e instructions:u,cycles:u` in candidate, parent, parent, candidate order. [Commands and sample worker](../2026-12-01-repl-consecutive-results.cASD5X/REPORT.md) · [Hardware and allocation samples](samples.tsv)

A separate check compared the SHA-256 of every encoded object and the session's output on three sequences. All 15 objects in the captured-closure and unknown-name sequence, 66 in the distinct-name sequence, and 35 in the shadowing sequence were byte-identical. The shadowing sequence also printed its side effect exactly once on both arms. These measurements cover the linked VM worker. Cold CLI startup and the tree-walking public REPL use different paths.

The 200-distinct-name scaling target remains open. In one additional session per arm pinned to CPU 7, the median over the last eight declarations at inputs 16, 128 and 200 was 26.9, 113.1 and 251.4 ms on the parent and 23.1, 97.8 and 261.3 ms on the candidate. Both returned 201 from `binding1 + binding200`. The cost of the accumulated names still dominates late-session latency. [Per-input timings and resident memory](scaling.tsv)
