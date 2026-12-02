# Stack use when publishing a wide module

The final typecheck report visits every published binding to find weak variables and invalid live cells. Building the result with a recursive append kept one stack frame per binding, even when those bindings had no cells to report. The traversal now accumulates findings and reverses the result once. Module order, binding order and the order of findings within each scheme are observable.

The probe inserts clean bindings between two schemes that have findings and checks every returned name, kind and id. Compile [the probe](size-graph.mdk.txt) as a compiler entry in each checkout. The default argument makes 1,000 clean rows, `wide` makes 20,000, and `many` makes 100,000. The baseline uses the traversal from `88d073000e`. Both versions used the same compiler, instrumented neither runtime and used the ordinary collector. The table shows medians of nine randomized fresh processes pinned to CPU 9 after one warmup. Maximum resident set size comes from GNU time, instructions from Linux perf, and the allocation counter surrounds the call to `graphCells`. [Raw samples](wide-rows.tsv)

| Clean bindings | Peak RSS before, KiB | Peak RSS after, KiB | Instructions before, millions | Instructions after, millions |
|---:|---:|---:|---:|---:|
| 1,000 | 3,836 | 3,676 | 1.52 | 1.46 |
| 20,000 | 11,380 | 6,008 | 18.54 | 17.66 |
| 100,000 | 39,968 | 14,500 | 217.54 | 94.38 |

Both arms allocated about 19.2 MB during the largest traversal. The long-lived stack changed the peak resident set and the amount of work the runtime did during that traversal.

An installed CLI comparison checked whether this also fixed the [packed reader’s startup regression](../2026-12-01-packed-fact-syntax.O1balc/REPORT.md). With ordinary interfaces, the four-import VM command retired 866.77 million user instructions before and 866.73 million after. With packed interfaces, it retired 909.91 and 910.67 million. This change saves memory on wide graphs. The experiment found no four-import startup gain. [Five workloads, four configurations](installed-four-arms.tsv)
