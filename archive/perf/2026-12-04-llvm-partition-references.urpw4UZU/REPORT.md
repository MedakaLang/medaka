# Partitioning LLVM IR with large static cell tables

The standard build of the compact stdlib reader produced a single 8,201,493-byte LLVM global with 56,337 symbol occurrences. The awk partitioner copied the rest of the line after each occurrence. Scanning pieces between at-signs once preserves the order of the external declarations.

GNU awk took **7.98 seconds** to partition the complete 120 MiB CLI. The original build spent at least **945 seconds** between creating its first partition and finishing its last write. That lower bound excludes the first input pass. Both runs used one CPU. They ran on different cores on a shared Linux host.

All **1,510** original and revised output files matched byte-for-byte, totaling **147,816,292 bytes**. The revised output also matched under mawk and BusyBox awk. Explicit and derived partition counts, markerless input, and adjacent or repeated at-signs produced identical outputs across all three implementations in 48 comparisons. The partition-stability gate pins first-reference order for a multi-reference initializer.

| References on one line | Previous seconds | Revised seconds |
|---:|---:|---:|
| 2,000 | 0.382 | 0.026 |
| 4,000 | 1.694 | 0.074 |
| 8,000 | 7.188 | 0.085 |
| 16,000 | 30.612 | 0.172 |

Each synthetic input contains one module defining an i64 constant and a program module with an array that refers to that constant repeatedly. Doubling the line length roughly quadrupled the original runtime. Timings cover process launch, both input passes and partition writes. [Samples](scaling.tsv)

To compare another compiler build, retain the CLI LLVM IR. In each checkout, source `test/lib/pcg_partition.sh` and call `pcg_partition INPUT.ll EMPTY_OUTPUT_DIR ""`. Compare the output directories recursively. For the measured image, the SHA-256 of the tab-separated partition name, byte length and digest, in ascending numeric partition order with one newline per row, was `f203eb525bcefa47e04c9dd547c5642847e6b217f876d38de9baf9053320d4e8`.
