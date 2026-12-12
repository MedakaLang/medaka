# Running the acceptance programs with the VM as the default

Bare `medaka run` chose the linked VM for all six programs in the draft default-switch build. Both survey scripts produced their expected output within ten times the Python time. The four-import and Fibonacci commands still exceed their latency budgets. [Acceptance criteria](../../../docs/design/INTERPRETER-DESIGN.md#9-acceptance).

| Fresh process | Default VM | Reference | Budget or expected result |
|---|---:|---:|---|
| Regex census | 161.13 ms | Python 23.84 ms | 6.76×, within 10× |
| TOML grouping | 191.13 ms | Python 37.34 ms | 5.12×, within 10× |
| Four-import startup | 150.53 ms | | Under 100 ms |
| Fibonacci 25 | 54.94 ms | Native 2.80 ms | 19.6×, target 10× |
| Reverse one million strings | 251.67 ms | | Length 1,000,000 and first string `1000000` |
| Walk 100,000 files | 307.11 ms | | 100,000 entries |

The four-import median over seven processes was 162.93 ms. Fibonacci medians were 64.10 ms for the VM and 3.93 ms for native. Timing varies on the shared machine. These measurements establish the draft's results against its budgets. A speedup between revisions needs a paired run. [Individual observations](samples.tsv).

## Reproduce

Build the [compiler source](https://gitlab.com/medakalang/medaka/-/tree/9e121202d09c039439a4a2ac2d2a76fe0dbcf951), package it with `sh scripts/make_dist.sh`, and unpack the archive outside the checkout. The measured executable's SHA-256 was `347c87b7635af8136eba00328290b2ab27842dd17bcdaf704c06ceab619f9993`. Its stdlib included 59 compiled interfaces. Set `MEDAKA_ROOT` to the unpacked installation, `MEDAKA_STRICT=1` and `GC_INITIAL_HEAP_SIZE=2147483648`. Leave `MEDAKA_VM_LINK` unset.

Use the archived Fibonacci and Python programs, survey inputs, and large-input programs from the [December 2 acceptance procedure](../2026-12-02-linked-run-acceptance.xm1fvRlY/REPORT.md#reproduce). Run the VM programs with `medaka run FILE ARGS` on CPU 7. A preliminary run with `MEDAKA_VM_LINK_REPORT` set must produce `path=linked` and `lowered=user`. Check stdout, empty stderr and successful exit on every invocation. Build the native Fibonacci reference once and populate the directory tree before timing the walk.

After one warmup, start a fresh process for each command in each of seven shuffled rounds. The table uses the minimum of the first three runs per command. The two large inputs run once each. The executable was built locally on the shared Debian x86-64 build host.
