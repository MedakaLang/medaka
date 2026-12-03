# Direct calls to linked native functions

The VM resolves a package function and checks its arity when it loads a bytecode object. The exact-call instructions now enter the selected native function using the argument words already on the stack. For the gzip project's CRC-32, this removed 60% of the instructions spent executing bytecode and halved the time to checksum 256 KiB. The checksum still takes much longer than native code. OCaml also uses an indexed entry for known C primitives. Medaka's entry can additionally transfer control to a callback on the VM stack. [OCaml bytecode interpreter](https://github.com/ocaml/ocaml/blob/5.3.0/runtime/interp.c#L981-L1025)

## Measurements

| Workload | CPU | Before | After | Native |
|---|---:|---:|---:|---:|
| CRC-32, 256 KiB | 11 | 360.90 ms | 181.86 ms | 0.71 ms |
| CRC-32, 256 KiB | 10 | 488.69 ms | 246.53 ms | 0.73 ms |
| CRC-32, 8 KiB | 11 | 11.06 ms | 5.23 ms | 0.022 ms |
| CRC-32, 8 KiB | 10 | 13.38 ms | 8.53 ms | 0.023 ms |
| SQLite, 128 scans | 8 | 637.17 ms | 423.75 ms | 26.52 ms |
| SQLite, 128 scans | 7 | 472.15 ms | 421.69 ms | 23.87 ms |

Each value is the median of seven fresh processes after warmup. The timer surrounded the workload inside the program. The CRC test read its input before starting the timer and compared every answer with Python's zlib. Each SQLite scan selected rows from a real database and checked the result against SQLite. The speedup for parsing alone varied by CPU. All samples include the whole-process time as a separate column. [CRC on CPU 11](crc-cpu11.tsv) · [CRC on CPU 10](crc-cpu10.tsv) · [SQLite on CPU 8](sqlite-cpu8.tsv) · [SQLite on CPU 7](sqlite-cpu7.tsv)

Callgrind on the installed CLI counted 147.62 million instructions inside `mdk_vm_run` for 8 KiB before the change and 59.42 million after. Empty input cost under 74,000 instructions on both builds. A separate runner using the same serialized bytecode and package across six builds showed that checking a closure's vector earlier during dynamic calls saved little once exact calls used the linked entry. The 8 KiB cost was 56.516 million instructions with direct calls and 56.515 million with both changes. The implementation specializes calls whose target the linker has checked. [Installed CLI instruction counts](callgrind.tsv)

Whole-process counters on two CPUs fell 16.4% on the 32,768-byte fallback parser, 15.2% on 100,000 binds, and 12.2% on the forwarding workload. Four-import startup had the same instruction count to one decimal place in millions. The direct list traversal added 1.2% and the list fold with a callback added 0.6%. Elapsed times for those two controls varied on the shared machine. [Controls on CPU 9](controls-cpu9.tsv) · [Controls on CPU 5](controls-cpu5.tsv)

## Reproduction and correctness

The baseline is `f551669e802d4c2f832752bff3c0ec7eb02cb7b6` with CLI SHA-256 `7bc6aa879eb2cb0fae18b3727d3b81b1cd8cc5aafee8ca429e6a2ee80a087b98`. The implementation is `f4aba06de12444f50d808e209f936568a477af2f` with measured CLI SHA-256 `7c19b0d213b361f9a676e59a81844a2818d850e190b62a3757ef9f8e8ff36fac`. Each binary was built before committing its matched sources. Their embedded version strings are `6e1f122f8-dirty` and `f551669e8-dirty`, respectively. Both Linux x86-64 builds used Clang 21.1.8, the normal ThinLTO configuration and 60 installed stdlib interfaces. The timer samples used one GC marker and a 256 MiB initial heap. Native and linked VM code ran against their respective installations. [CRC driver](measure.py.txt) · [Checksum program](checksum.mdk.txt) · [SQLite driver and fixture](../2026-12-02-resolved-native-frames.ub6z1S/REPORT.md) · [Parser and traversal driver](../2026-12-02-lifted-callback-stack.VVDXDk/REPORT.md)

```sh
taskset -c 11 python3 measure.py.txt "$BEFORE" "$AFTER" "$CHECKOUT" checksum.mdk.txt "$SCRATCH"
```

The CRC update performs six exact calls to package functions for each byte. The bytecode loader records the active image's adapter, including one registered under another name for the same closure. 20,736 combinations of word, frame and step limits agreed on returned values, exact faults and peak usage across ordinary, tail, located and unlocated instructions with zero, one or three arguments. Ignoring the alias adapter failed the expected-value control. Eleven callback fault cases agreed on diagnostics across eval, closed bytecode and linked bytecode. On the standalone CRC runner, Memcheck reported zero unsuppressed errors using the repository's Boehm suppressions.
