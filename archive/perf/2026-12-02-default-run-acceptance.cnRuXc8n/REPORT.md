# Default-run acceptance after the list-pattern change

The linked VM passed both survey workloads and both large-input checks. Two default criteria remain open. The four-import program took 162 ms against a 100 ms goal. The VM took 61.3 ms to run Fibonacci 25, or 16.9 times the native executable's 3.62 ms. The limit is ten times native. [Acceptance criteria](../../../docs/design/INTERPRETER-DESIGN.md#9-acceptance)

| Fresh process | Linked VM (ms) | Reference (ms) | Result |
|---|---:|---:|---|
| Regex survey | 163.57 | Python 22.59 | 7.24× Python |
| TOML survey | 192.77 | Python 35.74 | 5.39× Python |
| Four-import startup | 161.72 | | 61.72 ms above the goal |
| Fibonacci 25 | 61.32 | Native 3.62 | 16.9× native |
| Reverse one million distinct decimal strings | 264.51 | | Correct length and first element |
| Walk a directory of 100,000 files | 720.94 | | Counted all 100,000 files |

These are the minimum of the first three fresh processes after warmup, following the original acceptance protocol. The large inputs ran once each. The seven-run medians were 198.74 ms for startup and 69.78 ms for VM Fibonacci. Every VM invocation required package linking. Proof runs reported user-only lowering, and all programs matched the expected output. The executable came from pipeline 3140978173, revision `8002adef1ff6c82c10f9f009ff8afe33ad6a2b7d`, with SHA-256 `fd0e96641755661f201aa10706cdf8ac7566b8f071d33593c3da1136aab10fcc`. The host was the shared Debian x86-64 build machine. CPU affinity, initial GC heap, commands, inputs, and timing boundaries follow the earlier report. [Raw samples](acceptance.tsv), [original protocol and sources](../2026-12-02-linked-run-acceptance.xm1fvRlY/REPORT.md), [GitLab pipeline](https://gitlab.com/medakalang/medaka/-/pipelines/3140978173)

## Side-by-side comparison

The former acceptance build from pipeline 3140477546 and the newer build ran in shuffled order on CPU 7. Each binary used its own installed runtime and 59 fresh stdlib interfaces. Four-import startup used 43.2 million fewer instructions and its median elapsed time fell by 18.1 ms. The TOML and Fibonacci programs took longer in this set of timed samples even though they executed fewer instructions. Earlier runs at a different time on the shared machine give a less reliable estimate of a change between releases. [Paired samples](paired.tsv)

| Program | Earlier median ms | New median ms | Earlier million instructions | New million instructions |
|---|---:|---:|---:|---:|
| Four-import startup | 207.87 | 189.73 | 768.00 | 724.80 |
| Regex survey | 203.28 | 193.07 | 914.85 | 881.85 |
| TOML survey | 225.31 | 235.89 | 1,037.25 | 1,006.40 |
| Fibonacci 25 | 70.48 | 76.93 | 349.32 | 341.53 |

Run `taskset -c 7 python3 paired.py.txt EARLIER_INSTALL NEW_INSTALL CHECKOUT SCRATCH`. The benchmark performs two warmups, 21 timed rounds and seven hardware-counter rounds with a 2 GiB initial GC heap. [Benchmark](paired.py.txt)

## Where the four imports cost time

Sixteen otherwise identical source files printed `hi`, one for every subset of `fs`, `regex`, `json` and `map`. Five randomized fresh-process rounds per subset measured user instructions on CPU 11. The median rose from 233.2 million for the plain program to 725.0 million for all four imports. Each row averages the extra instructions for adding that import across all 24 possible orders. This accounts for shared dependencies such as `string` and `list`. These counts include the work of loading and checking the resulting graph. [Samples](imports.tsv)

| Added import | Added to plain program, million instructions | Added last, million | Average across orders, million |
|---|---:|---:|---:|
| fs | 192.5 | 114.6 | 135.9 |
| regex | 239.5 | 117.3 | 160.8 |
| json | 136.4 | 69.9 | 96.5 |
| map | 139.0 | 80.9 | 98.7 |

The four-import run opened 12 distinct `.mdki` files including `core`. It parsed and typechecked one module. Its stage counters also recorded twelve desugar, guard-exhaustiveness and resolve entries. No single import accounts for most of the additional 491.9 million instructions. Run `python3 import-subsets.py.txt NEW_INSTALL SCRATCH 11` to reproduce the measurements, interface-open traces and stage counts. [Benchmark](import-subsets.py.txt)
