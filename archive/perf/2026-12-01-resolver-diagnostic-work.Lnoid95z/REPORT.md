# Work behind resolver diagnostics

A successful clause used to search its body for the location of a possible duplicate. When a diagnostic did need a location, some expressions searched every child even after finding the first located one. The resolver now seeks that location when reporting the duplicate and stops at the first located expression in source order. A singleton local function clause goes directly through the clause check. The extern-with-body check indexes the extern names once per module and returns immediately for a module with none.

| Resolver workload | Allocated MB before → after | Milliseconds in resolve before → after | Whole-probe user instructions, millions |
|---|---:|---:|---:|
| fs, regex, json and map | 17.03 → 16.58 | 23.85 → 23.05 | 392.36 → 390.30 |
| Regex port | 12.03 → 11.76 | 15.06 → 14.86 | 278.93 → 277.72 |
| TOML port | 10.45 → 10.15 | 13.79 → 13.08 | 261.58 → 260.23 |
| 2,000 externs and 2,000 definitions | 24.28 → 25.54 | 22.52 → 17.26 | 345.45 → 274.49 |

The map adds allocation on a module with many externs and removes a name scan for each function. With 100 externs the two probes retired 73.63 and 73.64 million instructions. Across 747 repository fixtures, the ordered resolver verdicts, including messages and spans, agreed. [Inputs and counters](resolve.tsv) · [Per-fixture agreement](agreement.tsv)

The installed four-import VM command retired 849.26 → 847.76 million user instructions across seven alternating pairs on CPU 10. Its median over 15 alternating elapsed pairs was 209.60 → 198.03 ms. In a separate randomized repetition with 25 timed samples per arm, CPU 6 gave 229.44 → 227.87 ms and CPU 9 gave 256.10 → 248.60 ms. Fibonacci at zero moved from 71.44 to 75.43 ms on CPU 6 and 78.15 to 78.14 ms on CPU 9. Wall-clock times vary on the shared machine. All installed runs selected linked user-only lowering, checked one user module and returned the expected output. [Installed samples](installed.tsv) · [Repetition](repeat.tsv)

Build GitLab revision `cf55a7a5a76c87d676154823ea2caad2ea2b7154` and that revision with the resolver change. Build the [probe](probe.mdk.txt) as a compiler entry in each source tree with the same host compiler. Pass the entry's directory, its absolute path and the stdlib directory. The probe reads, parses and desugars the graph, times resolution, and prints its ordered verdicts. The instruction counts cover the complete process. The isolated comparisons used seven pairs on CPU 7 with a 256 MiB initial heap. Generate the mixed scaling input with `extern nativeN : Int -> Int` rows, the same number of `userN x = x` definitions and `main = user0 0`.

For installed runs, put each rebuilt CLI and emitter beside its runtime and stdlib without compiler sources. Generate interfaces with `medaka interface write --stdlib` there and point `MEDAKA_ROOT` at that installation. Run `medaka run --engine=vm` with strict freshness, ordinary collector settings and the absolute path of `test/stage_count_fixtures/startup4.mdk`. The control uses the argument-driven Fibonacci source and argument zero. [Fibonacci workload](../2026-11-30-linked-vm-acceptance.Ik3BNp/REPORT.md)
