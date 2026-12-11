# The on-disk run cache makes a repeated `medaka run` start in 12 to 19 ms

**Status:** CLOSED RECORD.
**Date:** 2026-12-09
**Outcome:** improvement
**Sources:** candidate `aafc0f56a5420b3365a73a151fe610a6d01a7785` (branch `vm-ready`); the cache
landed in `f615e8d90769d56936d5ea5651f73d62f85f80b6`. The baseline is the same binary with
`MEDAKA_NO_RUN_CACHE=1`, which takes the path every run took before the cache.
**Related work:** MedakaLang/medaka#4805 (VM run startup), MedakaLang/medaka#4810 (acceptance),
MedakaLang/medaka#4811 (interpreter epic); design `docs/design/INTERPRETER-DESIGN.md` §3.7 (D5).

## Conclusion

A second `medaka run` of an unchanged program executes the bytecode the first run kept, and
skips load, check and lowering. On the three workloads below the fresh-process wall time falls
from 40 to 12 ms (`hello`), from 117 to 19 ms (a program importing `fs`, `regex`, `json` and
`map`) and from 46 to 18 ms (`fib 25`). A hit costs 2 to 10 ms more than `medaka --version`
(10 ms), which is the process floor: staleness check, cache lookup, link, run. For scale, CPython
prints `hi` in 11 ms on the same machine.

The claim is about startup. The cache does not change how fast bytecode executes: `fib 32` on a
hit takes 171 ms, nearly all of it the interpreter loop.

The store on a miss is two small files (5 to 9 kB of bytecode and an 82-byte key record). Its
cost was not measured separately.

## Method and controls

- Machine: the project's Debian 13 x86_64 box, 12 cores. A compiler build with 8 codegen jobs
  was running on the box during the measurement, so every arm is pinned to one core
  (`taskset -c 7`) and the headline statistic is the **minimum** of 21 fresh processes per arm,
  with the arms interleaved. The median is given beside it; on the miss arms it is up to 35%
  above the minimum, which is the load and not the workload.
- Binary: `./medaka` built by `make medaka` at the candidate commit, `MEDAKA_STRICT=1` so a stale
  binary cannot answer.
- Interval: one whole process, `fork` to exit, stdout captured. Nothing is set up inside it.
- Miss: `MEDAKA_NO_RUN_CACHE=1 medaka run <program>`.
- Hit: `MEDAKA_CACHE_DIR=<empty scratch dir> medaka run <program>` once to store, then measured.
- The tree evaluator (`medaka run --engine eval`) is measured on the same workloads for context.
  It has no cache.
- Harness and workloads: [`bench.py`](bench.py), [`hello.mdk`](hello.mdk), [`fib.mdk`](fib.mdk)
  and the checked-in `test/stage_count_fixtures/startup4.mdk`. From the repository root, with
  `M=$PWD/medaka` and `C` an empty directory:

```sh
MEDAKA_NO_RUN_CACHE=1 BENCH_CPU=7 python3 bench.py 21 \
  -- $M run hello.mdk -- $M run test/stage_count_fixtures/startup4.mdk -- $M run fib.mdk 25
MEDAKA_CACHE_DIR=$C $M run hello.mdk      # once per program, to store
MEDAKA_CACHE_DIR=$C BENCH_CPU=7 python3 bench.py 21 \
  -- $M run hello.mdk -- $M run test/stage_count_fixtures/startup4.mdk -- $M run fib.mdk 25 \
  -- $M run fib.mdk 32 -- ./fib-native 25 -- $M --version -- python3 -c 'print("hi")'
```

  `fib-native` is `medaka build fib.mdk`. The recorded run spelled the engine out
  (`--engine=vm`), which is the default.

## Results

| Workload | Metric and unit | Before (miss) | After (hit) | Change in min |
|---|---|---:|---:|---:|
| `hello.mdk` | wall ms, min (median) | 39.6 (54.8) | 11.7 (12.9) | -70% |
| `startup4.mdk` (four stdlib imports) | wall ms, min (median) | 117.3 (158.7) | 19.4 (25.3) | -83% |
| `fib.mdk 25` | wall ms, min (median) | 45.7 (62.4) | 17.5 (18.7) | -62% |

Context, same machine and pinning:

| Arm | wall ms, min (median) |
|---|---:|
| `medaka --version` | 9.9 (10.9) |
| `python3 -c 'print("hi")'` | 11.1 (11.6) |
| `fib.mdk 32`, hit | 171.0 (176.4) |
| `fib 25` built natively | 3.2 (3.6) |
| `medaka run --engine eval hello.mdk` | 36.5 (39.0) |
| `medaka run --engine eval startup4.mdk` | 195.7 (207.2) |
| `medaka run --engine eval fib.mdk 25` | 348.1 (356.0) |

The tree evaluator starts `hello` 3 ms sooner than a VM miss, because a miss also lowers and
emits bytecode. It is slower on everything that imports or computes.

## Evidence and validation

- Raw output of the run: [`results.txt`](results.txt).
- A hit and a miss print the same bytes on stdout and stderr with the same exit code for
  `hello.mdk` and `startup4.mdk` (the `outputs equal?` block of `results.txt`).
- `compiler/tools/run_cache_test.mdk` (15 tests) covers what a hit may reuse: an edit to the
  entry or to a module it imports is seen, a kept run takes the current run's arguments and exit
  code and prints the warnings of the run that prepared it, a rejected program keeps nothing, a
  damaged entry is replaced, and the link policy is part of the key.
- The full local suite (`make ci`) passed on `491352e3f` with the cache in the tree: 110 gates,
  0 failed. `make` and `test/run_gates.sh` export `MEDAKA_NO_RUN_CACHE=1`, so gates measure the
  uncached path; the cache's own tests are the coverage of the cached one.

## Limits and follow-up

- One machine, under load, wall clock. An earlier run of the same script on the same binary,
  under lighter load, gave medians of 13.5, 21.5 and 19.4 ms on a hit and 40.2, 118.4 and
  47.6 ms on a miss; its raw output is not kept here.
- No instruction counts were taken. The claim is latency of a repeated run, not CPU work per run
  of a changed program.
- A hit still pays the staleness check and the link against the stdlib package. No issue is
  filed for bringing a hit closer to the `--version` floor.
- A VM miss is 3 ms slower than the tree evaluator on a program with no imports.
