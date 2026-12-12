# Two interface-reader experiments on VM startup

Both readers allocated less while decoding the eleven library interfaces in the four-import startup fixture. Neither improved median elapsed time for the installed VM command. The compiler retains its existing reader. Refs MedakaLang/medaka#4804.

Each experiment starts independently at `1ff201df58f41e8a4ff016174b9a5ccd1bf38305`. The [atom patch](atoms.diff.txt) reuses short bare atoms within a single parse and checks their bytes before reuse. The [leaf patch](leaves.diff.txt) recognizes common builtin type constructors and closed pure effect rows at the start of their respective decoders.

| Experiment | Decode allocation, MB | Decode instructions, millions | Installed instructions, millions | Installed median, ms |
|---|---:|---:|---:|---:|
| Short atoms | 37.01 → 34.30 | 114.41 → 111.08 | 883.98 → 885.14 | 209.76 → 213.15 |
| Type and effect leaves | 37.01 → 34.21 | 114.41 → 108.32 | 883.43 → 880.01 | 249.47 → 259.39 |

The reader probe loaded the facts sections for array, bytes, fs, io, json, list, map, path, regex, string and u8. It measured allocation between reading the input and finishing the typed decode. The instruction counts cover the entire probe process. Re-encoding every result produced the same 584,701 canonical bytes, SHA-256 `d0e992a144d8b7a921f12ff6a33461e54d194eab2d5105829d9e8421b29fdefc`. Both reader runs used a 256 MiB initial GC heap and seven alternating fresh processes per arm. [Atom samples](atoms-reader.tsv) · [Leaf samples](leaves-reader.tsv)

For the installed measurement, each arm ran its own rebuilt compiler, emitter, runtime and stdlib, with the compiler source tree absent. The process environment used default GC settings and strict source checking. The link report confirmed user-only lowering, and the fixture printed `hi`. The leaf comparison also verified all 59 interface files and identical stage counts, including exactly one checked module. Wall times are medians of 15 alternating runs per arm, and hardware counts are medians of seven `perf stat -e instructions:u,cycles:u` runs. The shared Debian x86-64 host had different load during the two comparisons. Compare each candidate with its own control. [Atom samples](atoms-cli.tsv) · [Leaf samples](leaves-cli.tsv)

To repeat the installed measurement, create two worktrees at the pinned revision and apply the corresponding patch in the candidate with `git apply`. Run `make medaka` through completion in both, then copy each arm's medaka, medaka_emitter, runtime and stdlib into its own installation directory. Run the following in each installation, alternating their order each round. FIXTURE is the absolute checkout path of `test/stage_count_fixtures/startup4.mdk`.

```sh
MEDAKA_STRICT=1 MEDAKA_ROOT="$PWD" MEDAKA_STAGE_COUNTS=1 MEDAKA_VM_LINK_REPORT=link.log ./medaka run --engine=vm "$FIXTURE"
MEDAKA_STRICT=1 MEDAKA_ROOT="$PWD" /usr/bin/time -f '%e %M' ./medaka run --engine=vm "$FIXTURE"
MEDAKA_STRICT=1 MEDAKA_ROOT="$PWD" perf stat -e instructions:u,cycles:u ./medaka run --engine=vm "$FIXTURE"
```
