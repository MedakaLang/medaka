# String split on unqualified names

The four-import VM startup profile spent 33.5 million instructions converting strings to character arrays while stripping constructor aliases. Most names in that walk contain no separator. Searching for the first match lets `split` return the original string on a miss. On a hit the search supplies a codepoint index, so the character-array splitter resumes after the first complete separator. It still visits the remaining string in order. [MedakaLang/medaka#4792](https://github.com/MedakaLang/medaka/issues/4792)

## Split workloads

Using parent `6ab04737bf769f48261754ed383696991b1a6cce` and the corresponding stdlib in each checkout, build the [probe](probe.mdk.txt) with `medaka build`. It runs 1,200 passes and consumes every returned piece. The counts below are process-wide user instructions measured with `perf stat` on CPU 7. The collector snapshots bracket the 1,200 passes. Three alternating rounds per arm used a 256 MiB initial heap and produced identical checksums. [Samples](split.tsv)

| Input | Bytes before | Bytes after | Median instructions before | Median instructions after |
|---|---:|---:|---:|---:|
| unqualified | 1,673,232 | 266,240 | 9,053,664 | 3,026,997 |
| qualified | 2,429,472 | 2,429,472 | 10,648,068 | 10,779,947 |
| dense | 44,184,656 | 44,184,656 | 132,563,025 | 132,655,518 |
| absent-long | 11,672,752 | 151,552 | 82,950,511 | 6,212,944 |
| unicode | 1,864,816 | 1,595,392 | 9,055,561 | 8,006,677 |

Qualified names used slightly more instructions. Dense splitting kept the same allocation and nearly identical instruction count. Absent separators account for the largest improvement.

## Four-import startup

Build both checkouts with `make medaka` and run `medaka run --engine vm test/stage_count_fixtures/startup4.mdk` using each checkout's `MEDAKA_ROOT`, strict freshness and required VM linking. Repeat for eval. Both printed `hi`, with one source prescan and one module typecheck. The samples alternated on CPU 7 with a 2 GiB initial heap. Nine pairs measured elapsed time and five separate pairs counted instructions. Three additional pairs per engine read Boehm's total allocated bytes as the CLI's main worker returned. [Startup samples](startup.json) and [allocation totals](allocation.tsv)

| Engine | Median ms before | Median ms after | Instructions before | Instructions after | Bytes before | Bytes after |
|---|---:|---:|---:|---:|---:|---:|
| VM | 247.463 | 253.331 | 987,768,715 | 973,183,200 | 217,634,224 | 214,067,408 |
| Eval | 285.002 | 270.250 | 1,177,765,998 | 1,162,650,784 | 253,525,248 | 249,941,536 |

Shared-host elapsed time varied. The linked VM still exceeds the 100 ms target. For correctness, 5,796 text and separator pairs matched Python on native, eval, linked VM, closed VM and WasmGC, with the language's specified single-piece outcome for an empty separator. The corpus included embedded NUL, multibyte codepoints, consecutive and trailing separators, missing separators and overlapping matches.
