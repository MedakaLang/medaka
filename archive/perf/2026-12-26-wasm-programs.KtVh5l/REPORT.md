# WasmGC output against native on 40 programs: 55% of the CPU time, 86% of the bytes

**Status:** CLOSED RECORD.
**Date:** 2026-12-26
**Outcome:** improvement
**Sources:** baseline `506ccf42d`; candidate: the commit that adds this report.
**Related work:** #2360 (Int boxing on WasmGC), #2378 (string literals),
[the 40 programs](../2026-12-26-programs-against-ocaml.6NTbFg/REPORT.md),
[one inline round](../2026-12-17-wasm-second-inline-round.YLkWxi/REPORT.md).

## Conclusion

On the 40 programs the emitted code takes 0.546 of the CPU time it took (geometric
mean, best of six runs an arm). Against native that is 2.68 times before and 1.46
after; 9 of the 37 that run to the end are now faster on V8. The modules are 13.6%
smaller, and the emitter executes 1.6% fewer instructions. Every program got
faster (0.25 to 0.81). The worst five after the change are `c08_dp` (11.2 times
native, from 33.1), `c05_spectral` (10.4, from 21.6), `12_eventstore` (3.7, from
5.8), `c07_queens` (3.4, from 4.7) and `c01_words` (2.7, from 4.5).

The causes that were fixed, in the order they were found:

1. **Boxed scalars between two raw operations.** An `Int`, `Float` or `Bool`
   expression was built as a `(ref eq)` and taken apart again by the operation
   around it. Operands, conditions and array indexes are now emitted raw where
   the operation that reads them is raw; a literal divisor other than 0 and -1
   needs no check.
2. **Text crossed to the host a byte at a time.** Standard output now leaves
   sixteen bytes to a call and a host result arrives four bytes to a word.
3. **Every closure took an argument array.** Closures of up to four parameters
   take them as Wasm parameters and have a cell type of their own, so one type
   test finds both the arity and the code. A module carries only the helpers its
   own closures and applications reach.
4. **A self tail call was a call.** It is now a jump to a loop at the top of the
   function.
5. **String literals were rebuilt at each use.** Each distinct literal is one
   global, a constant up to eight bytes and filled by `$__init` past that.
6. **A constructor test read the tag through a checked cast.** A match of up to
   four branches tests each constructor's own final struct type; larger ones
   keep the `br_table`.
7. **Every module was entered through JSPI.** Only one that imports a waiting
   host function is, which spares each host call of the others a stack switch.
8. **The host copied standard input once a chunk.** Reading N bytes copied
   N²/65,536 bytes; the buffer now doubles.

## Method and controls

- node 24.22.2, wasm-tools 1.219.1; native is `medaka build` of the baseline.
- `benchx.mjs.txt`: one compiled module, two fresh instances in one process,
  the process's user CPU around the run alone, so compile and start-up are
  outside it. Native is the user CPU of the process, whose own start is under
  2 ms.
- `final.sh.txt`: three rounds; each round runs native, baseline and candidate of
  one program back to back, and the table holds the best of each arm (six runs
  of each Wasm arm). The box was shared (load 11 to 20 on 12 cores), so a single
  program's ratio carries about 5% noise.
- Each arm runs under its own host (`medaka_host.mjs` of the same commit).
- Stdout was compared by hash in every run; `21_perf` prints its own times, so its
  hash differs from run to run in every arm.

## Results

User CPU in ms.

```text
program          native  before   after  b/nat  a/nat    a/b B before  B after
01_ml              1720    5423    3259   3.15   1.89   0.60    90487    77213
02_sheet           1376    2503    1402   1.82   1.02   0.56    64231    54169
03_adventure       1421    9385    2382   6.60   1.68   0.25    77837    67876
04_sched           1308    3245    1760   2.48   1.35   0.54    77659    66676
05_merge           1387    5130    3438   3.70   2.48   0.67    23695    21431
06_store           1261    4837    2057   3.84   1.63   0.43    48286    42222
07_regex           1778    3753    1875   2.11   1.05   0.50    38433    33354
08_schema          1374    5195    2252   3.78   1.64   0.43    90955    81625
09_ledger          1254    5623    1926   4.48   1.54   0.34    52527    44947
10_unicode         1761    2486    1575   1.41   0.89   0.63    30300    26243
11_algebra         1209    2602    1415   2.15   1.17   0.54    51372    43722
12_eventstore       765    4419    2803   5.78   3.66   0.63    98324    84363
13_cli             1918    4841    3643   2.52   1.90   0.75    68452    60558
14_graph            862     910     567   1.06   0.66   0.62    61497    52581
15_layout          1143    1492     798   1.31   0.70   0.53    29112    25273
16_mutable          779    3388    1235   4.35   1.59   0.36    41663    36535
17_nested          1002    1043     654   1.04   0.65   0.63    41695    34911
18_units           1784    2129    1475   1.19   0.83   0.69    36195    30890
19_state           1189    2514     968   2.11   0.81   0.39    34097    29780
20_effects         1481    6182    2926   4.17   1.98   0.47    30634    27224
21_perf            1558    3292    2410   2.11   1.55   0.73   127045   109777
22_calendar        1333    3233    1749   2.43   1.31   0.54    52623    44423
23_search           916    1206     980   1.32   1.07   0.81    63078    52241
24_huffman          663    1565     844   2.36   1.27   0.54    49430    44511
25_report          1349    4427    2055   3.28   1.52   0.46    85787    74822
26_lru             1294    3764    1528   2.91   1.18   0.41    38154    33197
c01_words          2778   12601    7466   4.54   2.69   0.59    22967    21005
c02_json           4119    9076    5620   2.20   1.36   0.62    33443    30108
c03_csv             803    2697    1443   3.36   1.80   0.54    16935    15852
c04_nbody           334     353     215   1.06   0.64   0.61     9998     6218
c05_spectral        266    5737    2778  21.57  10.44   0.48    12152     8456
c06_bintrees        474     675     392   1.42   0.83   0.58     6792     5533
c07_queens          615    2873    2079   4.67   3.38   0.72    22837    19381
c08_dp              402   13321    4487  33.14  11.16   0.34    10334     6819
c09_dijkstra       1482    1919    1318   1.29   0.89   0.69    20264    16848
c10_lang            302     813     375   2.69   1.24   0.46    25926    22794
c11_strings        1124    2091    1552   1.86   1.38   0.74    32653    30562
c12_sort           6269   14184    8335   2.26   1.33   0.59    17818    15720
c13_state           224     738     553   3.29   2.47   0.75    13606    11283
c14_monad           454     328     236   0.72   0.52   0.72    19169    16158
geomean over 40: before/native 2.675 after/native 1.461 after/before 0.546 bytes 1768462 1527301 0.864
```

`14_graph`, `21_perf` and `c10_lang` recurse deeper than V8's stack allows, before
and after, and end in `E-STACK-OVERFLOW`; native runs them. Their Wasm times stop
at that point and are not comparable with native (without the three:
2.76 times native before, 1.50 after).

Steps, each measured against the baseline or the step before it when it was
built, on the programs named by their number:

| Step | Programs | Ratio |
|---|---:|---:|
| causes 1 to 3 | 40 | 0.759 against the baseline |
| cause 6 | 10 | 0.853 against the step before |
| causes 1 to 7 | 40 | 0.618 against the baseline |
| cause 8, `c01_words` | 1 | about 0.67 against the step before |

`test/bench_fixtures/strlit.mdk` (#2378) went from 418 to 35 ms; native takes about 3.

Fixture corpora of `test/wasm/diff_wasm_emitted_size.sh`: modules 647,651 to
514,378 bytes, plain 448,931 to 407,871, typed 30,350 to 23,996.

`playground.wasm`, the compiler itself, went from 3,686,946 to 2,804,213 bytes
(`wasm-opt -Os` in both). One cold compile in node took 1.93 s of user CPU before and
1.74 s after (mean of three), most of it V8 compiling the module.

Emitter instructions (user, `perf stat`) on seven of the programs: 0.984 of the
baseline (0.970 to 1.003).

## Rejected and inconclusive

- `call_ref` written at the call site instead of a call of `$mdk_apN`: no gain
  over five programs, larger modules. V8 inlines the helper.
- A direct-dispatch helper for every arity in every module: 27% more bytes on the
  plain corpus and 40% on the typed one, so the helpers follow use.
- Final struct types and the removal of a null check before a cast that traps
  anyway: no measurable time, 0.5% of the bytes. Kept for the bytes.

## Evidence and validation

- `final.txt` holds every measurement; `gen.mjs.txt` and `one.sh.txt` generate
  and compare the random programs.
- `final.txt` columns: arm, program, user ms, hash of stdout, how it ended.
- 1,600 generated programs (1,000 before the per-module closure helpers, 600
  after): the same stdout, exit code and error line on the VM and Wasm, and on
  native for each fifth, but for three overflow errors where the VM adds the
  source position and native and Wasm do not.
- `test/engine_fixtures`: 381 fixtures the same on native and Wasm.
- Passed on the candidate: `test/wasm/` `diff_wasm`, `diff_wasm_modules`,
  `diff_wasm_typed`, `diff_wasm_emitted_size`, `diff_wasm_ffi_wall`, `w1`,
  `diff_playground_input`; `playground/medaka_host_test.mjs`; the
  `compiler/backend/wasm_*_test.mdk` modules; `test/arch_boundaries_test.mdk` and
  `test/diff_compiler_tmc_parity_test.mdk`. The full suite was left to CI.

## Limits and follow-up

- What is left has no single cause: the garbage collector is 19% of the mean
  profile, `$mdk_append` 2.3%, `$mdk_unbox_int` 1.8%, `$mdk_box_int` 0.9%,
  partial applications 0.8%. An `Int` in a data structure or an array is still
  an `i31` or a boxed `i64`, which is most of `c08_dp`, `c05_spectral` and
  `c12_sort`.
- Depth: 11,000 to 15,000 frames of a small function on V8's default stack.
- A function of 10,000 `let`s takes V8 2.7 s to compile and one of 20,000 over
  60 s; the time is quadratic in the locals, before and after.
