# Stateless list decoding in stdlib interfaces

For the four-import startup fixture, decoding stateless lists directly saves 2,035,968 allocated bytes on the linked VM and 2,328,096 on the evaluator. Both still print `hi` and perform one source prescan and one module typecheck. Wall time varied on the shared build host. The measurements do not establish a latency improvement. [MedakaLang/medaka#4792](https://github.com/MedakaLang/medaka/issues/4792)

## Installed interfaces

The parent is `7cb4af45d4105435d2c8e1d94812bfb7d10061f4`. Build the [probe](profile_reader.mdk.txt) as a compiler entry using the same host emitter for all arms. Pass it the installed `.mdki` files for string, io, list, path, fs, array, u8, bytes, regex, json and map in that order. On x86-64 Linux with a 256 MiB initial GC heap, measure allocations around those eleven reads and run `taskset -c 7 perf stat -e instructions:u` three times per arm. The probe requires a decoded facts section in each file. [Samples](reader.tsv)

| Reader | Bytes allocated | Median instructions |
|---|---:|---:|
| Original | 46,550,672 | 162,755,203 |
| Tail-recursive stateful loop | 45,604,496 | 160,852,286 |
| Direct stateless loop | 44,721,744 | 158,425,791 |
| Both | 44,693,072 | 158,476,502 |

The direct stateless loop carries the decoded elements in reverse order and returns the first refusal at its original index. The implementation uses this arm.

## Whole CLI

Build each checkout with `make medaka`. Run `medaka run --engine vm test/stage_count_fixtures/startup4.mdk` using its own `MEDAKA_ROOT`, strict freshness and required VM linking. Repeat for eval. On CPU 7 alternate the arms for nine timed rounds with a 2 GiB initial heap, thirteen with the default heap, and five separate instruction rounds per heap setting. [Stage counts and samples](startup.json)

| Heap | Engine | Median ms before | Median ms after | Median instructions before | Median instructions after |
|---|---|---:|---:|---:|---:|
| 2 GiB | VM | 338.474 | 350.021 | 1,022,613,065 | 1,021,481,396 |
| 2 GiB | eval | 477.127 | 474.021 | 1,204,307,161 | 1,202,561,675 |
| Default | VM | 309.153 | 313.341 | 1,041,753,479 | 1,042,065,636 |
| Default | eval | 322.728 | 338.268 | 1,338,231,102 | 1,337,559,330 |

In three further alternating rounds per engine with the 2 GiB heap, read Boehm's `GC_get_total_bytes()` under GDB after `mdk_main_thread` returned, then let the process exit normally. The VM allocated 228,014,832 bytes before and 225,978,864 after. Eval allocated 261,674,528 before and 259,346,432 after. [Allocation samples](cli-allocation.tsv)
