# Share builtin and prelude type origins across a checked graph

The resolver starts each module's type-origin scope with the same builtin types, effects and exports of the prelude. Extending one immutable map per graph reduced typechecking allocation in a 96-declaration VM session. Whole-process startup timing for an installed CLI changed by less than one millisecond in these samples.

| Workload | Measurement | Parent | Shared map |
|---|---|---:|---:|
| VM session, last eight declarations | Median bytes allocated while typechecking | 51.50–51.51 million | 47.87 million |
| VM session, entire process | User instructions, two runs | 26.19–26.49 billion | 25.26–25.31 billion |
| Installed VM, four imports | Median user instructions | 876.50 million | 875.39 million |
| Installed VM, four imports | Median elapsed time | 207.53 ms | 207.06 ms |
| Installed VM, fib with argument zero | Median user instructions | 236.44 million | 236.28 million |
| Installed VM, fib with argument zero | Median elapsed time | 63.21 ms | 63.37 ms |

The session used the declaration worker described at commit
`a1d663bf371ccabbf39d9095877bfe88f6219e94`. Its standard library was linked and the worker held its checked prelude for the process lifetime. Each fresh process accepted `binding1 = 1` through `binding96 = 96`, followed by `binding1 + binding96`. Every run checked all acknowledgements and the final result of 97. The measuring command was `perf stat -e instructions:u,cycles:u -- taskset -c 6 WORKER`. The two workers differed in the scope construction in `compiler/frontend/resolve.mdk`. The order was candidate, parent, parent, candidate. [Raw session counters](session.tsv)

The separate CLI comparison used fresh native builds of GitLab main `8a31169e51978d179627c8bde703e397a24a5fbe` and that same revision with the resolver change in this commit. Each ran from its own installation with 59 generated stdlib interfaces. Both arms reported linked execution, lowered user code and checked one module. The inputs were `test/stage_count_fixtures/startup4.mdk` and the recursive Fibonacci fixture with argument zero, which exercises startup without a recursive call. The expected outputs were `hi` and `0`. Fifteen timed and seven hardware-counter runs used fresh processes pinned to CPU 6 on the shared Linux host, with alternating order within each pair. The four-import median cycle count rose from 547.2 to 559.9 million. These observations leave the 100 ms startup target open. [Raw installed measurements](installed.tsv)
