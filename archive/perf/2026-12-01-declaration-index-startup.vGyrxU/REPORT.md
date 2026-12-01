# Building declaration indexes on first lookup

The typechecker's occurrence marker answers whether a value, constructor or method belongs to a particular module. A query about a built-in can be answered immediately. A query about a library needs the binders in that library. The old implementation indexed the binders in every module before any calls. The new implementation collects declaration lists by module, then builds and retains an index on its first lookup.

The probe uses 13 stdlib modules from the installation at `e0b23690cb`, including core, runtime, fs, regex, json and map. Both arms use the same native compiler. To reproduce, export the private `declaredIn` in a temporary checkout and compile [the entry](probe.mdk.txt) under `compiler/entries/`. Each process parses the same files, constructs the selected queries, takes an allocation reading, builds the lookup and answers the queries, then takes a second reading. The program reports the count and SHA-256 digest of the ordered answers. Each of seven randomized rounds returned equal counts and digests for every workload across both arms. Instruction counts include process startup, parsing and constructing the questions. They use `perf stat -e instructions:u` with `GC_INITIAL_HEAP_SIZE=268435456` and `GC_MARKERS=1` for both arms. [Raw samples](samples.tsv)

| Queries | Answers | Lookup allocation before, bytes | After, bytes | Whole process instructions before, millions | After, millions |
|---|---:|---:|---:|---:|---:|
| Built-in only | 1 | 1,332,656 | 4,080 | 285.65 | 280.33 |
| One module | 193 | 1,344,928 | 175,680 | 286.81 | 282.21 |
| Same module fifty times | 9,650 | 1,795,488 | 626,240 | 299.54 | 295.31 |
| Every module | 1,366 | 1,398,192 | 1,278,736 | 293.93 | 293.75 |
| Every module, core supplied twice | 1,559 | 1,581,856 | 1,466,496 | 346.47 | 346.30 |

## Installed VM startup

Build both revisions in independent checkouts, install the resulting CLI, runtime and stdlib together, and run `medaka interface write --stdlib` in each installation. Each arm generated 59 interfaces. The four-import fixture printed `hi`, parsed and typechecked one user module, and reported linked user-only lowering. The Fibonacci control printed zero in both arms. Every sample starts a fresh process with a warm filesystem cache and the default collector.

On CPU 10 the four-import command retired 855.70 million user instructions at the parent and 852.30 million with on-demand indexes. Elapsed time in 15 alternating pairs went from 192.17 to 196.07 ms. The Fibonacci control went from 58.77 to 56.63 ms and from 242.29 to 242.24 million instructions. Seven additional pairs used hardware counters. [CPU 10 samples](installed.tsv)

In a second run with 25 randomized pairs after two warmup rounds per CPU, four-import medians fell from 178.12 to 175.77 ms on CPU 6 and from 178.78 to 175.68 ms on CPU 9. Fibonacci medians were 53.12 and 53.08 ms on CPU 6 and 51.45 and 50.38 ms on CPU 9. Elapsed time varied on the shared machine. [Repeated samples](repeat.tsv)
