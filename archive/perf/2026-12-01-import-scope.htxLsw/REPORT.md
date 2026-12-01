# Share a module's value declaration index across consumers

The name resolver used to build a table of every exported value when creating the scope for a bare import or an alias. Bare imports bring implementation declarations into scope and bind no value names. An alias needs its value table when a consumer asks for a qualified name. GHC's interface reader makes a related distinction between the names it needs immediately and the binding details it can load on demand. [GHC interface reader](https://downloads.haskell.org/ghc/10.0.0.20260917/docs/libraries/ghc-10.0.0.20260917/src/GHC.Iface.Syntax.html)

## First experiment

The [first prototype](per-alias.patch) built the table on first lookup and shared it between later queries in the same import scope.

The [scope probe](lazy-alias-reader.mdk.txt) constructs 45 scopes, each with a module exporting 128 values. Five alternating samples compared the patch against `b921b7f2b24cb9fcebcfbe1d9b0951188598e838`. In each tree, copy the probe into `compiler/entries/` with the `.mdk` extension, compile it with `medaka build`, and run it with the import kind and lookup count. The probe checks the same names in each arm and reports allocation between scope construction and the last query. Hardware user instructions cover the complete process.

| Import | Lookups per scope | Median allocated before | Median allocated after |
|---|---:|---:|---:|
| Bare | 0 | 2.67 MB | 0.061 MB |
| Aliased | 0 | 2.67 MB | 0.073 MB |
| Aliased | 1 | 2.71 MB | 2.72 MB |
| Aliased | 20 | 3.59 MB | 3.60 MB |

Each arm produced the same lookup count for every row. The largest saving applies to scopes whose alias is never queried. [All allocation and instruction samples](lazy-alias-reader.tsv)

The four-import VM command parsed and checked one module in both arms. With installed binaries, runtime and stdlib but no compiler sources, its median time was 292.7 ms before and 292.9 ms after. Median user instructions were 856.56 and 856.39 million. In checkouts the corresponding instruction counts were 899.86 and 903.11 million. Callgrind showed why deferral alone had little effect. The cost of building the name scope fell from 24.16 to 15.57 million instructions, while subsequent qualified lookups spent 8.30 million building the deferred tables. [Checkout samples](per-alias-checkout.json) · [Installed samples](per-alias-install.tsv)

## Sharing the index

The revised implementation attaches the index to the ordered declaration rows on each module surface. The resolver, re-export walker and name mangler can all use the same result. A test sibling's full view has its own surface and cache, distinct from the ordinary public view of the same module.

The [graph probe](resolve-and-stamp.mdk.txt) resolves and stamps the twelve stdlib modules used in the earlier [qualified-name study](https://gitlab.com/medakalang/medaka/-/blob/3caf1565f/archive/perf/2026-11-30-alias-stamp.DutJAB/REPORT.md). Compared with the original implementation, measured allocations fell from 41,442,976 to 40,086,816 bytes and process instructions from 645.68 to 637.46 million. The serialized declarations had identical SHA-256 digests in all five graphs, including the four synthetic graphs carried over from that study. [Graph samples](export-index-graph.tsv)

With one CPU and a 2 GiB initial heap, the shared index reduced four-import VM instructions from 856.56M to 836.82M in an installed layout and from 899.94M to 883.67M in a checkout. Installed wall medians were 205.1 and 210.1 ms. Checkout VM medians were 197.8 and 210.7 ms. The evaluator's checkout instruction count fell from 1,075.69M to 1,060.96M. [Installed samples](shared-index-installed.tsv) · [Checkout samples and stage counts](shared-index-checkout.json)

## Installed command with default runtime settings

These runs also exercised the production settings. The process inherited the host's twelve CPUs, used the CLI's baked 128 MiB initial heap and selected its normal link policy. An untimed report proved that each arm linked the package and lowered the user module. Eighteen fresh processes per case and arm measured elapsed time and peak resident memory with the same `time` wrapper. Six permutations balanced the order of the three arms. Six further runs per case and arm measured hardware counters. The independent reader change was measured against the same original installation. [Reader change](https://gitlab.com/medakalang/medaka/-/merge_requests/133) · [Individual measurements](installed-defaults.tsv)

| Case and median | Original | Shared index | Reader change |
|---|---:|---:|---:|
| Four imports, elapsed | 290.6 ms | 261.8 ms | 271.5 ms |
| Four imports, instructions | 885.54M | 868.03M | 883.69M |
| Four imports, cycles | 569.01M | 558.44M | 565.92M |
| Four imports, peak RSS | 149.6 MiB | 149.8 MiB | 149.8 MiB |
| Fibonacci 0, elapsed | 96.3 ms | 106.2 ms | 94.7 ms |
| Fibonacci 0, instructions | 233.00M | 232.50M | 231.34M |
| Fibonacci 0, cycles | 135.33M | 147.29M | 137.79M |

Instruction counts fell on the four-import case under both configurations. Elapsed time on the shared machine varied by configuration, and the tiny program had higher median cycles with the shared index.
