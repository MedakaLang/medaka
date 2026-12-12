# Tagged Int operations and ordinary VM frame returns

The linked VM retired 4.0% fewer instructions on recursive Fibonacci at depth 35.
The median elapsed time was 2.234 s in both builds. At depth 25 the median
rose from 114.5 to 118.6 ms, while the native executable took 3.1 ms. The
10× native target in MedakaLang/medaka#5208 remains open.
[Individual process measurements](samples.json).

| Execution only | Parent instructions | Candidate instructions | Steps |
|---|---:|---:|---:|
| Fibonacci, 25 | 209,408,837 | 198,969,098 | 2,549,242 |
| Tail recursion, 8,000 | 6,992,333 | 6,616,305 | 88,011 |
| Deep returns, 8,000 | 8,324,712 | 7,932,686 | 88,010 |
| List traversal, 8,000 | 30,247,783 | 29,263,713 | 392,031 |

The VM and native polymorphic arithmetic now share the checked tagged-word
implementations for addition, subtraction and multiplication. Bytecode frames
resume at the next instruction. Native and synthetic frames still charge a
continuation step. Both runtimes executed identical objects with identical
results, bytecode steps and peak stack counts.

## Reproduction

Build the parent `7b99c8de6` and this change in separate worktrees with
`make medaka`. Reuse the source and native control from the
[Fibonacci dispatch report](../2026-11-30-vm-dispatch.03GJJk/REPORT.md).
Pin both CLIs and the native binary to CPU 9 and alternate order on each lap.
Set `MEDAKA_STRICT=1` and `MEDAKA_VM_LINK=require`. At 35 take seven elapsed
time and three `perf stat -e instructions:u` measurements per binary with
the process default heap. At 25 use nine elapsed and five instruction runs
and a 2 GiB initial heap across all arms. Every VM and native run printed
the expected Fibonacci number. These wall measurements were taken on a shared host.

Eleven more alternating pairs on CPU 6 with a 2 GiB initial heap counted user
cycles, instructions, branches, branch misses and task-clock. Median cycles
were 7.029 and 7.051 billion. Median instructions fell from 29.908 to 28.713
billion. Elapsed time and cycles do not show a consistent improvement in this
workload.

For execution alone, compile `test/vm/profile.c` against each runtime with
Clang at `-O2 -g -fno-lto -pthread` and link Boehm GC and libm. Generate each
object once using the parameter-slot emitter at `eeba0a922`. The scaling
workloads come from `test/diff_compiler_eval_scaling.sh`. Run each probe on
CPU 8 with a 256 MiB initial heap and use Callgrind with
`--collect-atstart=no --toggle-collect=mdk_vm_run`.

The runtime self-tests passed with Clang at O0 and O2 under both Boehm interior
pointer settings. The 52-case bytecode integration suite passed. Linked, closed
and closed JSON runs matched on all 57 combinations of 19 existing arithmetic
and string-comparison fixtures, including the original overflow operands and
source locations. Separate checked arithmetic controls used a 128-bit integer
reference on 300,675 inputs in each of three C builds.
