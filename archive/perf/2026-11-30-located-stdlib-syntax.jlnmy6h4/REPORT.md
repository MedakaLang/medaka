# Loading located stdlib syntax on four-import startup

A fresh process parsing the four-import fixture visits twelve source modules. With the
located syntax files present it runs the lexer and parser once, for the entry file.
Both arms read twelve source files, desugar and resolve twelve modules, check one
module and print `hi`. Each syntax hit verifies the module identity, source SHA-256,
compiler stamp and syntax payload SHA-256 before decoding the tree.

| Engine | Library syntax | Median elapsed (ms) | Median user instructions |
|---|---|---:|---:|
| vm | Source parser | 305.60 | 1,319,160,995 |
| vm | Saved syntax | 252.33 | 1,262,038,534 |
| eval | Source parser | 302.81 | 1,633,664,358 |
| eval | Saved syntax | 285.77 | 1,576,517,829 |

The VM still exceeds the 100 ms target of MedakaLang/medaka#4792. This measurement
covers fresh process startup through exit, including the source fingerprint check and
execution. Five wall samples and three separate instruction-count samples per arm
alternate order on one CPU. Time varies with other work on the build host. [Raw samples](samples.json)

## Reproduction

Build the revision containing this report with `make medaka`. Prepare two temporary
roots with identical copies of its `compiler` and `stdlib` directories. In the source
arm omit each stdlib `.mdkd` except `core.mdkd`. Both arms keep the checked interfaces,
marked trees, prelude files and compiler sources. Use the same executable for both.

On the Linux build host, select CPU 9 and set `MEDAKA_ROOT` to the chosen root,
`MEDAKA_STRICT=1`, `MEDAKA_VM_LINK=require` and `GC_INITIAL_HEAP_SIZE=2147483648`.
Leave `MEDAKA_NO_INTERFACE` unset. Run the following for each engine, replacing
`vm` with `eval` in the second comparison.

```sh
./medaka run --engine vm test/stage_count_fixtures/startup4.mdk
perf stat -x, -e instructions:u ./medaka run --engine vm test/stage_count_fixtures/startup4.mdk
```

Both arms must exit successfully, print the same four-import result and leave
stderr empty without instrumentation. A separate run with `MEDAKA_STAGE_COUNTS=1`
and `MEDAKA_PERF=1` records the stage counts and timing.
