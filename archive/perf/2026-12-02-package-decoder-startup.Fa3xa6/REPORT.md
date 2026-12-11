# Reusing canonical package bytes during VM startup

The linked VM executed 6.8 million fewer instructions on the four-import program when the decoder hashed canonical input directly. Median startup fell from 171.4 to 168.9 ms. We deferred the change because the improvement to the command was small and the extra scanner must stay in sync with the canonical writer. The release acceptance target for this program is 100 ms.

| Fresh process | Earlier median ms | Prototype median ms | Earlier million instructions | Prototype million instructions |
|---|---:|---:|---:|---:|
| Four imports, linked | 171.37 | 168.86 | 627.07 | 620.26 |
| No imports, linked | 67.36 | 64.54 | 234.93 | 228.15 |
| Fibonacci 25, linked | 75.54 | 69.81 | 338.25 | 331.47 |
| Regex survey, linked | 193.67 | 189.28 | 859.57 | 852.86 |
| TOML survey, linked | 230.11 | 233.38 | 989.10 | 982.33 |
| Four imports, closed bytecode | 592.74 | 588.95 | 2062.28 | 2062.14 |
| No imports, eval | 46.26 | 43.62 | 144.86 | 144.87 |

The closed VM and eval also showed small wall-time shifts, with nearly identical instruction counts. The linked route saved roughly the same number of instructions on all five inputs. All stdout, stderr and exit checks passed. [Individual observations](samples.tsv)

## Method

The compiler and package sources were at `4b7e7bc05c8de140e3eee0de0ef04c851338b1b3`. For the second build run `git apply --unidiff-zero decoder.patch.txt` with the [prototype diff](decoder.patch.txt). Run `make medaka` in each tree, install its own executable, emitter, runtime and stdlib into a separate directory, and generate the installed interfaces with `medaka interface write --stdlib`. The two executable SHA-256 digests were `f5a5750ee977a341ca98956c1c0b568f5c2ebe55ce64092be1812079bb179edd` and `70acc07eebebfe6846e56a4cabcc907b5b91d556a96419500113ebdbcf56091b`. The command below uses CPU 7, a 2 GiB initial GC heap, two warmup rounds, 21 shuffled timing rounds and seven hardware-counter rounds. Each sample starts a fresh process. [Benchmark](paired.py.txt)

```sh
taskset -c 7 python3 paired.py.txt EARLIER_INSTALL PROTOTYPE_INSTALL CHECKOUT SCRATCH
```

The isolated decoder read the same 183,583-byte embedded package in each build. Its median over 15 rounds fell from 5.443 to 3.946 ms and allocated bytes fell from 8,117,392 to 5,348,928. A separate prototype that flattened generic rendering took 6.771 ms and allocated 9,466,784 bytes. The sample labels for the baseline, canonical scanner and flat renderer are `before`, `checked` and `flat-pinned`. The `after` label denotes an earlier version of the scanner. All returned digest `7dc722edbefbb5e1fe1eced045b8ae2fe802280c2a88b241e9749c69d31b4b1d`. Twenty additional comparisons exercised equivalent spellings and mismatched digests. Both decoders agreed on each outcome. [Decoder samples](decode.tsv) · [Probe source](decode.mdk.txt)
