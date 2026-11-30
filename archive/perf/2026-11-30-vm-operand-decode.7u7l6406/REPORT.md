# Reading VM operands at their instruction handlers

Decoding operands at their point of use saved 5.2% of retired instructions on
the linked VM running recursive `fib 35`. On a second CPU, eleven alternating
pairs used 4.1% fewer active cycles and 14.1% fewer branches. Mispredictions
rose from 14.5 to 15.5 million. On the shared host the first timing series had a
1.5% higher median elapsed time. [Individual measurements](samples.json).

| Whole process | Parent | Direct operand reads | Native |
|---|---:|---:|---:|
| Fib 35, median instructions | 31,528,857,494 | 29,901,445,302 | 493,466,326 |
| Fib 35, median elapsed | 2.621 s | 2.661 s | 0.068 s |
| Fib 25, median instructions | 592,937,926 | 579,705,926 | 4,767,198 |
| Fib 25, median elapsed | 113.2 ms | 108.8 ms | 2.6 ms |

The 10× native target for `fib 25` in MedakaLang/medaka#5208 remains open.
Startup is included. A second measurement on CPU 6 took the median of eleven
`fib 35` processes per arm, using a 256 MiB initial heap. Active cycles fell
from 7.385 to 7.082 billion and CPU time from 2.423 s to 2.290 s.

## VM loop

Callgrind counted only `mdk_vm_run` on identical precompiled objects. Each
pair returned the same value with identical bytecode step and peak-stack
counts. The objects use the argument-slot emitter from `eeba0a922`.

| Workload | Steps | Prior instructions | Direct operand reads |
|---|---:|---:|---:|
| Recursive Fibonacci, N=25 | 2,549,242 | 221,912,253 | 209,408,837 |
| Tail recursion, N=8,000 | 88,011 | 7,488,378 | 6,992,333 |
| Deep return, N=8,000 | 88,010 | 8,772,743 | 8,324,712 |
| List traversal, N=8,000 | 392,031 | 31,911,890 | 30,247,783 |

## Reproduction

Build `b64f6ae460442b6b7d578ddf3aa973bcb0e6257a` and the commit containing
this report in separate worktrees using `make medaka`. Both public CLIs use
the parent's bytecode emitter. Use the runtime-argument source from the
[dispatch report](../2026-11-30-vm-dispatch.03GJJk/REPORT.md), and compile the
native control once with `medaka build`. Pin processes to CPU 9, set
`MEDAKA_STRICT=1` and `MEDAKA_VM_LINK=require`, and run each worktree's CLI
on the same source file. Alternate arm order every lap. Take seven wall and
three instruction samples for `fib 35`, nine and five for `fib 25`.

```sh
./medaka run --engine vm fib.mdk 35
perf stat -x, -e instructions:u ./medaka run --engine vm fib.mdk 35
```

For the isolated measurement, generate the four objects with `vm_object_main`
as in `test/diff_compiler_eval_scaling.sh`. Compile `test/vm/profile.c` against
each revision's VM sources, `medaka_rt.c` and `medaka_process.c` with Clang,
`-std=c11 -O2 -g -fno-lto -pthread`, Boehm GC and libm. Run each object with its
entry index under `valgrind --tool=callgrind --collect-atstart=no
--toggle-collect=mdk_vm_run`, pinning CPU 8 with a 256 MiB initial heap.
