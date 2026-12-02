# Cost of retaining the native package call site across a VM callback

A pattern failure in a predicate passed to `list.takeWhile` or `list.partition` now names the application inside `stdlib/list.mdk`. The evaluator, linked VM and closed VM agree on those positions. The linked implementation resolves the saved package file number only if the callback raises an unsited pattern or index error.

## Measured cost

Each list contained 24,000 elements. The predicate captured a threshold supplied on the command line and accepted every element. Both programs checked the resulting length. A fresh process ran each measurement with `MEDAKA_VM_LINK=require` and `MEDAKA_STRICT=1`. The link report confirmed linked lowering. The kernel timer covers the list operation. Hardware instruction counts cover the complete run, subtracting the median for a zero-length input to remove fixed setup costs.

| CPU | Workload | Kernel median, before → after (ms) | Input-dependent user instructions, before → after |
|---|---|---:|---:|
| 7 | takeWhile | 5.16 → 5.11 | 98,130,929 → 98,573,736 |
| 7 | partition | 6.62 → 6.40 | 100,110,903 → 100,602,327 |
| 9 | takeWhile | 5.44 → 5.25 | 98,116,317 → 98,583,993 |
| 9 | partition | 6.66 → 7.38 | 100,118,685 → 100,588,020 |

The range tracking added roughly 18–21 instructions per predicate invocation, or 0.45–0.49% of input-dependent instructions. The timing results varied across the two cores on this shared host. A separate five-round check of the prelude fold, direct list walk, list construction and Fibonacci found instruction count differences below 0.1% for each.

## Reproduction

The control was `9e42d2b249a10a3d756ee333bf8b538bec8b561b`. The candidate adds the native callback location changes in this report's commit. Both binaries were built with `make medaka`, Debian clang 21.1.8, the default optimized ThinLTO configuration and no GC environment overrides. The control binary SHA-256 was `484e596516405e2eba8b45ac6b4b4fa29f49485c4101dc3862a96f42aa181194`. The candidate was `aa2258669a0025810693f55650686bc07c3654b4d971c204d945162b2196157f`.

Copy a workload to a file ending in `.mdk` and run the following command for each binary with sizes 0 and 24000. The experiment shuffled both sizes, programs and binaries within each round, discarded two warmup rounds and kept 13 rounds per core.

```sh
MEDAKA_STRICT=1 MEDAKA_VM_LINK=require MEDAKA_VM_LINK_REPORT=route.txt \
  taskset -c 7 perf stat -e instructions:u ./medaka run --engine=vm takeWhile.mdk 24000 0
```

Workloads and samples are included here. [takeWhile](takeWhile.mdk.txt), [partition](partition.mdk.txt), [CPU 7 samples](cpu7.tsv), [CPU 9 samples](cpu9.tsv).
