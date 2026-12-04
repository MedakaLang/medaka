# Carrying a U64 result across a loaded operand

On full PDS, the VM allocated 66,275,487 U64 boxes after this change, down from 81,994,905. On representative PDS it allocated 24,763,551, down from 30,787,055. Both applications produced the native transcript. The baseline already reused boxed zero and one. [Allocation counts](allocations.tsv) · [Baseline and counting driver](../2026-12-04-vm-small-u64.QYvi69aC/REPORT.md)

The linker recognizes a U64 binary result followed by a constant or local load and another arithmetic operation. The interpreter keeps the first result in a machine word while it loads the right operand. It charges every instruction and preserves the stack high-water mark, including the slot occupied by the loaded operand. A jump to the load or directly to the consumer still takes that instruction's ordinary entry. [Runtime and regression test](https://gitlab.com/medakalang/medaka/-/commit/851ea1c93ab7a09e855e680d5891d5ff03abe27b)

## Isolated execution

Both split-package runners executed the same saved bytecode and native library. Five shuffled pairs measured 3.17% fewer user instructions on full PDS and 3.18% fewer on the representative subset. Cycles fell by 0.94% and 3.37% respectively. Full PDS took 5.64% longer in this cohort, while representative PDS took 10.42% less time. Gzip used 1.87% fewer instructions and SQL was within 0.02%. These runs include loading the bytecode and exclude checking the source. [Execution samples](execution-counters.tsv)

## Installed commands against the landed baseline

The two GitLab builds contain the same compiler and standard library. Their only runtime source differences are the interpreter and linker changes in this report. Both installations regenerated 60 interfaces. Seven shuffled pairs used ordinary collector settings on CPU 8. Five separate hardware-counter pairs used one collector marker on CPU 6. Every warmup confirmed that the VM lowered only user code, and every measured process checked its output. [Baseline build](https://gitlab.com/medakalang/medaka/-/pipelines/3152952020) · [Candidate build](https://gitlab.com/medakalang/medaka/-/pipelines/3153089374) · [Wall samples](installed-wall.tsv) · [Counter samples](installed-counters.tsv)

| Workload | Median ms before | Median ms after | Change in retired instructions |
|---|---:|---:|---:|
| Full PDS | 9,194 | 9,098 | −3.94% |
| Representative PDS | 4,763 | 4,730 | −3.42% |
| Gzip | 1,073 | 1,052 | −0.60% |
| SQL | 1,445 | 1,463 | −0.02% |
| Four imports | 182.3 | 181.8 | −0.01% |
| Typed Fibonacci 25 | 69.8 | 72.0 | <0.01% |

The full PDS command took 1.04% less wall time here. Its allocation and instruction reductions also repeated in the saved-bytecode comparison. Elapsed times varied more across cohorts.

## Installed commands with both U64 changes

The installed control and candidate shared the same compiler and standard library source. The candidate included both the zero-and-one reuse and the loaded-operand change. Seven shuffled pairs on CPU 7 measured medians of 9.94 to 9.28 seconds for full PDS and 5.32 to 4.72 seconds for representative PDS. Gzip moved from 1,097 to 1,038 ms, SQL from 1,422 to 1,435 ms, four imports from 198 to 201 ms and typed Fibonacci 25 from 79.4 to 78.6 ms. These measurements include source checking and use ordinary collector settings. The driver checked output, exit status, clean stderr and the linked, user-only route. It compared the decoded gzip bytes with zlib. [Installed samples](combined-installed-wall.tsv) · [Control build](https://gitlab.com/medakalang/medaka/-/pipelines/3152775284) · [Candidate build](https://gitlab.com/medakalang/medaka/-/pipelines/3152993044)

## Correctness

A differential replay exercised 48,384 combinations of entry point, loaded operand, shift direction, count, input type, instruction allowance and stack limit. The result or fault, function, offset, steps and peak matched the parent in every case. The object suite also exercises subtraction using a loaded local between two shifts. The object and integer suites passed at O0 and O2 in five collector configurations, and on emulated ARM64 in three. Memcheck reported zero address errors in the native O2 suites with undefined-value checks disabled. [Replay fixture](limits.c.txt) · [Comparison](compare-limits.py.txt)

The installed candidate passed all 944 field and 1,028 scalar arithmetic vectors, preserved twelve SQLite rowids, and passed eighteen public arithmetic controls across native, evaluator, closed VM and linked VM routes. [Arithmetic and SQLite driver](../2026-12-04-vm-u64-intermediates.XvScYv3R/vectors.py.txt) · [Public controls](../2026-12-04-guarded-forwarding.am1PqM5I/controls.py.txt)

To reproduce the limit comparison, copy `limits.c.txt` to `$SCRATCH/limits.c` and run `python3 compare-limits.py.txt "$BASE_SOURCE" "$SOURCE" "$SCRATCH"`. For the installed comparison use the [integer benchmark driver](../2026-12-04-vm-integer-externs.GAxsNgHp/measure.py.txt) with the two installation directories, the [PDS and gzip fixture setup](../2026-12-04-vm-u64-intermediates.XvScYv3R/REPORT.md), and `--mode wall --cpu 7 --rounds 7`.

For the isolated comparison, use the [split runner builder and saved bytecode recipe](../2026-12-04-vm-shift-results.9dXQx2h4/REPORT.md). Name the two runners `base` and `bridge` in a fresh directory, then run `python3 measure-execution.py.txt "$SOURCE" "$INSTALL" "$RUNNERS" "$INPUTS" "$GENERIC" 6 "$OBJECTS"`. The [measurement driver](measure-execution.py.txt) reads the same six saved entries for both runtimes and checks all seven workloads.
