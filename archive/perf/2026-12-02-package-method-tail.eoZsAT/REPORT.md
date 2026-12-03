# Proper tail calls through compiled interface methods

The installed VM returned the same integers as native and closed bytecode for five programs at 3, 1,000,000 and 1,000,001 calls. They exercised `Option.fold`, `Option.andThen`, `Result.andThen`, `Option.orElseWith`, and `flatMap` forwarding to a method. All linked runs reported zero library bytecode frames. The baseline overflowed the native stack at a million calls. A split-module test also covered inherited methods, instance requirements, a method witness, and a dictionary supplied by user bytecode.

## Stack and execution

Valgrind Massif sampled the whole native stack at depths 128 and 2,048. With `Option.andThen` the previous peaks were 224,456 and 3,994,992 bytes. The revision measured 39,432 bytes at both depths. For `flatMap` those peaks were 151,304 and 4,010,736 bytes before, and 21,320 and 15,896 bytes after. [Deep andThen](depth-optionbind.mdk.txt) · [Deep flatMap](depth-flatmap.mdk.txt) · [Valgrind samples](profile.tsv)

The programs below timed their own loops for 100,000 iterations. The last column subtracts the zero-input Callgrind instruction count from the 10,000-iteration count in each arm. The forwarding path adds a VM transfer through the selected slot. Its instruction count rose even though both hardware timing runs were faster. [CPU 7 observations](cpu7.tsv) · [CPU 9 observations](cpu9.tsv) · [Callgrind observations](profile.tsv)

| Workload | CPU 7 before → after, ms | CPU 9 before → after, ms | Incremental instructions |
|---|---:|---:|---:|
| `Option.andThen` | 133.88 → 88.55 | 140.37 → 95.77 | −14.9% |
| `flatMap` over `Option` | 145.82 → 117.38 | 150.03 → 118.80 | +9.2% |
| `Option.fold` | 75.99 → 58.63 | 74.69 → 64.78 | −12.1% |
| Compiled list fold | 16.62 → 16.78 | 16.96 → 16.45 | <0.1% |
| Direct list walk | 9.39 → 10.81 | 9.34 → 11.84 | <0.1% |

### Direct list control

The slower direct traversal repeated in a longer control. Twelve walks over the same list took 106 → 125 ms and 142 → 168 ms on the two CPUs. A separate seven-round `perf stat` comparison on CPU 7 found a smaller gap. The incremental linked kernel took 107 → 114 ms, with 2.018 billion user instructions on both builds and 384 → 379 million cycles for the process after subtracting the empty-input run. The closed VM took 107 → 112 ms and 372 → 392 million cycles. The interpreter loop contained the same 2,669 disassembled instructions after normalizing relocation targets. The cause of the wall-time difference remains open. [Repeated walk](walk12.mdk.txt) · [CPU 7](walk12-cpu7.tsv) · [CPU 9](walk12-cpu9.tsv) · [Hardware counters](walk12-perf.tsv)

## Reproduction

The baseline was `5209bf59263b6d9c57ec0f3b097adb76ce1aa1d4`. The measured revision adds the interface-method and forwarding changes in this commit. To reproduce the measured compiler exactly, replace the predicate `isNonEmptyL instances` in the final bridge-declaration guard with `not (isEmptyL instances)`. The recorded measurements preceded that lint edit. The installed executables had SHA-256 `7ecd98d397a8bc45574619ddcb26b54585734dbed0d2872d57a4bbb13fe283f7` and `91a43647300d1a6ea73f119ae13b0de533c9cefbfc554ec90256ce32a8afeee9`, respectively. Both used 59 installed interfaces, clang 21.1.8 and Linux x86-64.

Copy a workload to a `.mdk` file in a project and use `medaka run --engine=vm FILE N` with `MEDAKA_ROOT` pointing to its own installation, `MEDAKA_STRICT=1` and `MEDAKA_VM_LINK=require`. The list controls take length and offset (`100000 1`). The timing runs used nine randomized paired rounds per CPU after one warm-up, checked each answer and used a 256 MiB initial heap. The twelve-walk control used 15 paired rounds and one GC marker. Massif sampled `mem_stacks_B` with `--stacks=yes --time-unit=i --max-snapshots=150`. Callgrind used `--collect-atstart=no --toggle-collect=mdk_vm_run`. [Timed andThen](time-bind.mdk.txt) · [Timed flatMap](time-forward.mdk.txt) · [Timed Option fold](time-optfold.mdk.txt) · [List controls and profiling procedure](../2026-12-02-package-tail-callbacks.t35R0V/REPORT.md)
