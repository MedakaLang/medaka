# Allocations when reading compiled interfaces and checking package sources

This patch reduces two startup costs measured against `b921b7f2b24cb9fcebcfbe1d9b0951188598e838`. The S-expression reader keeps each open list in one record and recognizes the literal empty list before allocating a stack frame. The package source fingerprint reads the UTF-8 byte length from the string and joins each original module text with its header and trailing newline once.

| Workload | Median allocation before | After | Median user instructions before | After |
|---|---:|---:|---:|---:|
| Read eleven compiled stdlib interfaces | 44,726,384 B | 42,166,384 B | 131,552,473 | 125,669,325 |
| Fingerprint all stdlib sources | 5,217,792 B | 4,044,000 B | 14,278,236 | 14,044,279 |

Read the `.mdki` files for string, io, list, path, fs, array, u8, bytes, regex, json and map in that order. The [interface probe](interface-reader.mdk.txt) verifies acceptance of each file. With only the empty-list change the reader used 128,468,891 instructions. With only the stack change it used 127,883,296. The two together also produced identical parse trees or error positions and messages over 111,111 short inputs.

The [fingerprint probe](digest-reader.mdk.txt) accepts a stdlib root and includes the runtime and core modules. With no arguments it exercises an embedded NUL, Unicode and an empty module id. An independent SHA-256 calculation over module id, newline, decimal UTF-8 byte count, newline, original bytes and newline agreed for both inputs and both implementations.

For each tree, build the probes as entries in the compiler project using `medaka build`. Run seven alternating samples on a single CPU with `GC_INITIAL_HEAP_SIZE=268435456` and `perf stat -e instructions:u`. Allocation covers the reader call, while instructions cover the process. [Interface samples](empty-sexps-matrix.tsv) · [Fingerprint samples](stdlib-digest-matrix.tsv)

## End-to-end startup

| Layout and command | Median user instructions before → after | Median elapsed before → after |
|---|---:|---:|
| Installed, four imports, VM | 856.56M → 849.48M | 227.1 ms → 217.1 ms |
| Installed, Fibonacci 0, VM | 239.25M → 237.53M | 64.9 ms → 61.5 ms |
| Source checkout, four imports, VM | 899.96M → 896.78M | 256.4 ms → 274.2 ms |
| Source checkout, four imports, evaluator | 1,075.70M → 1,072.43M | 288.5 ms → 300.3 ms |

Each measurement starts a fresh process. For the installed layout, copy the two binaries, `stdlib/` and `runtime/` beside each other and set `MEDAKA_ROOT` to that directory. Run `medaka run --engine=vm test/stage_count_fixtures/startup4.mdk` with an absolute fixture path, `MEDAKA_STRICT=1`, `MEDAKA_VM_LINK=require`, and `GC_INITIAL_HEAP_SIZE=2147483648`. A separate untimed run verified the link report's `path=linked` and `lowered=user` fields in each installation. The checkout parsed and typechecked one user module in each arm. Nine alternating wall samples and five hardware counter samples per arm used a pinned CPU for each layout. The instruction counts fell in both layouts. Wall times moved in opposite directions on this shared machine. [Installed samples](readers-installed-samples.tsv) · [Checkout samples and stage counts](readers-checkout-samples.json)
