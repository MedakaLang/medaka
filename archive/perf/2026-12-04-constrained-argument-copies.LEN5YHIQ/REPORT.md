# Reusing local arguments in constrained bytecode calls

Reusing an immutable local argument removed a load, a store and a temporary frame slot. In one VM executable, this saved 53.44 million instructions on generic Fibonacci at 25 (2.4%). In separately built distributions it cost 126.53 million whole-process instructions (4.5%) on the same program. Keep the compiler change experimental. The packaged result depends on the placement of the addresses used during method dispatch. [Compiler trial](trial.patch) · [Installed samples](installed.tsv) · [One-runtime replay](replay.tsv)

## Installed programs

The control was `ef0a924252971fbe59c6d9ef7ffc6465cb4b98cc`. The candidate added the trial patch. Both distributions had 60 standard library interfaces and ran the user’s bytecode against the native library package. Each entry below is a median of three hardware instruction counts or seven elapsed times per build and CPU. The CPU numbers identify two pinned logical CPUs on the shared Linux host.

| Workload | Whole-process instructions | CPU 8, ms before → after | CPU 10, ms before → after |
|---|---:|---:|---:|
| Generic Fibonacci 25 | +4.54% | 216.8 → 232.2 | 220.2 → 223.8 |
| Typed Fibonacci 25 | +0.01% | 67.8 → 64.8 | 68.8 → 66.5 |
| Dynamic gzip, 64 KiB | −3.65% | 1026.0 → 1050.7 | 1072.5 → 1039.5 |
| Stored gzip, 64 KiB | −0.99% | 661.1 → 641.5 | 670.5 → 683.4 |
| 137 SQL parser checks | −0.14% | 1288.3 → 1309.9 | 1357.8 → 1418.8 |
| Four imports | +0.00% | 177.4 → 181.1 | 183.4 → 179.5 |

## Where the difference came from

Generic Fibonacci executed 1,092,531 static registry lookups inside `mdk_vm_cell` in each distribution. The control missed the direct-mapped cache 242,788 times. The candidate missed it 728,356 times. The compiler and its bundled native package occupy the same executable. A change to compiler code can move the registered objects and code addresses that compete for a cache entry. Both binaries have the same lookup instructions, apart from relocations. The checks at runtime are identical. The additional searches cost 182.09 million instructions in this function, more than the saving in bytecode dispatch. Counts cover calls from the VM execution phase. [Lookup counts](lookups.tsv)

Replaying the two emitted objects with a single executable holds its code and package addresses fixed. Generic Fibonacci then fell from 2,204.52 to 2,151.08 million VM instructions. Dynamic gzip at 4 KiB fell from 553.09 to 552.13 million, and SQL from 2,243.71 to 2,240.70 million. Typed Fibonacci and the four-import program executed identical instruction counts in each arm. These counts exclude the source frontend. The runner used the runtime from `24336c6e88e23fcffb8c3ec4f58b4d87ab319a9a`, which includes prepared dictionaries. In an independent replay with another executable layout, generic Fibonacci saved 53.41 million instructions.

The emitter reads an immutable frame slot directly. It still saves values computed by callees, captures and recursive cells before evaluating dictionary evidence. The two example frames shrank from three slots to two and from two to one. The regression test failed on the parent. The candidate passed 118 emitter tests, 56 runtime tests, 12 parity tests and five linked application checks. A mutable-reference argument-order probe printed 3345 and a captured recursive example printed 18 in the evaluator, native executable and both VM versions.

## Reproduction

Build the control at the SHA above and a second checkout with `git apply trial.patch` using `make medaka`. Use `sh scripts/make_dist.sh OUTPUT` and extract each distribution into a separate directory. The control CLI SHA-256 was `7c9880308f1c4f9b57a56fe9ab804e744f71459d1cfd056ef50c21071930b010`. The candidate was `aca9e1a5234027bbc0d8695d82ee9bcb92a57924194a0be4692646a61133ec81`. The installed benchmark creates the inputs, validates program output and records the selected VM route. [Installed benchmark driver](../2026-12-03-prepared-vm-dictionaries.thy1svDk/measure.py.txt)

```sh
python3 "$MEASURE" "$CONTROL_CHECKOUT" "$CONTROL_INSTALL" "$CANDIDATE_INSTALL" "$FIXTURES" 8 10
CC=clang-21 python3 "$REPORT/replay.py.txt" "$RUNTIME_CHECKOUT" "$CONTROL_INSTALL" "$CANDIDATE_INSTALL" "$FIXTURES" "$REPLAY_OUTPUT"
```

Build the runtime checkout with `make medaka` first so its emitter is available. The replay driver builds its package and the repository’s `test/vm/split_run.c`, uses GDB to capture each installed compiler’s linked object and main index, and verifies stdout and decoded gzip bytes after replay. Capture uses the Linux x86-64 calling convention. The object sizes include different absolute source paths for the two installations. [Replay driver](replay.py.txt) · [Object capture](capture.py.txt)

For the packaged lookup counts, add `--dump-instr=yes --compress-pos=no --compress-strings=no` to the benchmark’s scoped Callgrind invocation for the generic case. Disassemble `mdk_vm_cell` with `objdump -d --disassemble=mdk_vm_cell` in each binary. In the recorded pair the lookup, full-search and cache-hit paths begin at offsets `0x4e`, `0x97` and `0x13a`. Check the disassembly again with another compiler or build. Hits and misses should add up to the number of lookups.
