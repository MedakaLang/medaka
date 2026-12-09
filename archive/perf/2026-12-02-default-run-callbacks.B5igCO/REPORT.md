# Default VM acceptance with compiled package callbacks

Bare `medaka run` used the linked VM for all six workloads. The regex and TOML programs met their 10× Python budgets. The four-import and Fibonacci commands still exceed theirs. The same build passed 16 local acceptance checks, including the 405-case parity corpus and 268 comparisons of bounds diagnostics. [Acceptance criteria](../../../docs/design/INTERPRETER-DESIGN.md#9-acceptance)

| Workload | Default VM | Reference | Budget or result |
|---|---:|---:|---|
| Regex census | 180.39 ms | Python 24.60 ms | 7.33× |
| TOML grouping | 220.14 ms | Python 37.97 ms | 5.80× |
| Four-import startup | 156.01 ms | | Target under 100 ms |
| Fibonacci 25 | 69.90 ms | Native 2.76 ms | 25.3×, target 10× |
| Reverse one million strings | 251.80 ms | | Length 1,000,000 and first string `1000000` |
| Walk 100,000 files | 289.62 ms | | 100,000 entries |

The table follows the existing procedure on CPU 7. The first four rows use the minimum of the first three fresh processes after warmup. The seven-run medians for startup and Fibonacci were 190.69 ms and 80.50 ms. The two large inputs ran once each. Other builds were active on this shared host. Comparing these timings to an earlier run would confound code changes with host load. [All samples](samples.tsv)

## Startup and the collector

A separate run on CPU 9 compared the same executable with its ordinary collector settings and with the acceptance procedure's 2 GiB initial heap. Each cell below is the median of 15 fresh processes after warmup. For both settings, running Fibonacci with input zero accounted for most of the elapsed time at input 25. [Collector control samples](collector-control.tsv)

| Workload | Ordinary collector settings | 2 GiB initial heap |
|---|---:|---:|
| Four-import startup | 176.84 ms | 162.06 ms |
| Fibonacci 0 | 63.99 ms | 66.39 ms |
| Fibonacci 25 | 69.45 ms | 71.11 ms |
| Native Fibonacci 25 | 3.19 ms | 3.44 ms |

## Reproduce

Build revision `a4a30f065c6d6bca4a4e911db33fd370889b648c`, run `sh scripts/make_dist.sh`, and unpack its archive outside the checkout. The measured executable had SHA-256 `339122f00249f5647e76b045ce4d53bc92887bcb19763d8de447cacbdc43f1ed` and 60 installed stdlib interfaces. Use the existing commands and inputs with `MEDAKA_ROOT` pointing to the unpacked installation and `MEDAKA_STRICT=1`. Every VM command omits the engine flag and package policy. A warmup per workload verifies `path=linked`, `libraryFrames=0`, and `lowered=user`. Check the expected stdout, empty stderr and successful exit on every invocation. [Default-run procedure](../2026-12-02-default-vm-rehearsal.1btrpm6o/REPORT.md#reproduce) · [Sources and inputs](../2026-12-02-linked-run-acceptance.xm1fvRlY/REPORT.md#reproduce)

For the collector control, shuffle the two settings and four workloads together each round. Leave every `GC_*` environment variable unset for the ordinary arm. In the other arm set `GC_INITIAL_HEAP_SIZE=2147483648`. Both arms use the same prebuilt native executable.
