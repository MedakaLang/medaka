# Serving stdlib trees on interpreter startup

On the four-import program, the eval interpreter checked only the entry and finished in a median of 312 ms. Checking the same eleven stdlib dependencies from source took 521 ms. The 100 ms startup target in MedakaLang/medaka#4792 remains open.

| Whole-process measure | Source check | Served trees |
|---|---:|---:|
| Median elapsed time, ms | 520.6 | 311.5 |
| Callgrind instructions | 2,192,850,064 | 1,637,409,784 |
| Modules typechecked | 12 | 1 |
| Modules parsed | 12 | 12 |

## Reproduction

Use the compiler sources at `2e71408a39ab9ae472bc8eb145e098d7610a5aad` on x86-64 Linux. Build with the default native ThinLTO settings and Debian clang 21.1.8. Run `./medaka interface write --stdlib` and verify the generated files. Stage two temporary `MEDAKA_ROOT` directories containing only the stdlib sources and side files. Both arms include the three prelude files and all module facts. Include the non-core `.mdke` files only in the served arm. These 58 files occupied 8,754,001 bytes in this build.

Use `./medaka run test/stage_count_fixtures/startup4.mdk` in a fresh process with `MEDAKA_STRICT=1`, `GC_INITIAL_HEAP_SIZE=2147483648`, and CPU affinity set to one core. The experiment used CPU 9. Run both arms once with `MEDAKA_STAGE_COUNTS=1` and once under `valgrind --tool=callgrind --cache-sim=no --branch-sim=no`. Measure elapsed time in three alternating pairs with instrumentation off. Each timed run printed `hi` followed by a newline, exited successfully and had empty stderr. The figures include process startup and execution. Other work shared the machine, so the instruction count is the more reproducible comparison. See the [samples](samples.json).

The reader still reads, parses, resolves and desugars each imported module. This comparison measures eval with a shipped prelude in both arms. Build, test and linked VM startup have separate paths.
