# Branch directly on a local integer comparison

The Medaka VM spends 9.5% of the opcode transitions in recursive Fibonacci on a comparison followed by a conditional branch. OCaml's bytecode interpreter compares an integer with an immediate operand and jumps directly. Medaka can apply the same idea while linking an existing bytecode object. [OCaml 5.3 interpreter](https://github.com/ocaml/ocaml/blob/5.3.0/runtime/interp.c#L1098-L1112)

The control is `39ebad44b`. Both runtimes execute identical objects and use the same compiler, clang 21 at `-O2 -g -fno-lto`. The loader already recognized a local load, constant, and integer operation. When the operation compares and the following instruction branches, it now marks the first load for direct dispatch. Each of the four original instructions remains a valid destination. A tight budget, stack growth or non-scalar operand uses ordinary execution. The original maximum operand stack height and step count are observable through the VM API.

| Workload | Control execution instructions | Candidate | Reduction |
|---|---:|---:|---:|
| Fibonacci 25 | 140,336,546 | 123,584,381 | 11.9% |
| Tail recursion 8,000 | 4,376,137 | 3,800,068 | 13.2% |
| Non-tail recursion 8,000 | 6,125,382 | 5,573,743 | 9.0% |
| List build and walk 8,000 | 27,012,811 | 26,764,766 | 0.9% |

On Fibonacci 35, the median standalone runner time fell from 1.692 s to 1.481 s over nine runs per arm. Three hardware counter runs per arm gave 17.32 to 15.26 billion user instructions and 4.78 to 4.28 billion user cycles. Both runners returned 9,227,465 after 298,607,029 steps, with 36 frames and 74 words at peak. Wall times are sensitive to load on this shared Linux host.

| Whole command | Control | Candidate | Native executable |
|---|---:|---:|---:|
| Fibonacci 25, median elapsed | 104.1 ms | 102.0 ms | 3.2 ms |
| Fibonacci 25, median user instructions | 436.10M | 412.16M | 11.07M |
| Fibonacci 35, median elapsed | 1.643 s | 1.547 s | 0.047 s |
| Fibonacci 35, median user instructions | 18.64B | 16.17B | 0.50B |

Build both CLIs and run the argument-driven Fibonacci source with `medaka run --engine vm` from its source checkout, under `MEDAKA_STRICT=1`, `MEDAKA_VM_LINK=require`, and `GC_INITIAL_HEAP_SIZE=2147483648`. The native arm runs the same prebuilt program. The smaller input used nine alternating wall samples and five counter samples per arm, the larger seven and three. The four-instruction branch reduced whole-command instructions by 5.5% and 13.2% respectively. At Fibonacci 25, the VM command still took about 32 times as long as native. Across 72 source runs both linked and closed VM paths agreed with the six integer comparisons for lesser, equal, and greater operands. [Fibonacci 25 samples](cli-fib25.txt) · [Fibonacci 35 samples](cli-fib35.txt)

The [preceding experiment](../2026-11-30-vm-integer-sequences.Vnztew/REPORT.md) gives the source, compiler invocation, and standalone runner commands. Reuse its four object workloads with this control and candidate. For each object, measure `mdk_vm_run` with Callgrind. For Fibonacci 35, pin to one CPU, alternate arm order, and run `perf stat -e instructions:u,cycles:u` on the standalone `test/vm/profile.c` runner with `GC_INITIAL_HEAP_SIZE=268435456`. [Callgrind results and VM counters](compare-branch-study.tsv) · [Hardware and wall samples](integer-branch-wall.tsv)
