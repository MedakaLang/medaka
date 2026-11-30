# Returning into the caller's operand slot

A returning bytecode frame stores the result in its first word and clears
the remaining words as it shrinks. The caller resumes with its result already
on top. Stack growth can expose existing cleared words. Boehm clears newly
allocated scanned blocks, and pop and shrink clear each vacated slot.

## Execution counts

The control is `a9b6cf103`. The candidate includes the two runtime changes
above. Both ran identical encoded objects through the same
[profile harness](../../../test/vm/profile.c) on x86-64 Linux. Callgrind counted
inclusive instructions in `mdk_vm_run` with clang `-O2 -fno-lto` and
`GC_INITIAL_HEAP_SIZE=268435456`. Values, VM step counts and peak stack sizes
agreed on each object. The table gives machine instructions per VM step.
[Raw counts](execution.tsv)

| Program | Control | Return and shrink | Also inline frame push |
|---|---:|---:|---:|
| Fibonacci 25 | 85.36 | 82.32 | 83.00 |
| Tail recursion 8000 | 79.46 | 78.93 | 80.20 |
| Non-tail depth 8000 | 96.11 | 93.27 | 93.88 |
| List traversal 8000 | 79.48 | 78.92 | 80.34 |

Inlining the frame push added instructions on all four workloads compared
with the smaller change. The implementation retains the existing frame push.

## Linked CLI

Seven alternating rounds ran the runtime-argument Fibonacci 35 program
on CPU 9 of the shared build host. Each fresh CLI process set
`MEDAKA_STRICT=1` and `MEDAKA_VM_LINK=require`. Three separate rounds
used `perf stat -x, -e instructions:u`. Every execution printed `9227465`.
[Individual samples](samples.tsv)

| Engine | Median seconds | Median user instructions |
|---|---:|---:|
| VM control | 3.2909 | 32,364,939,468 |
| VM with return and shrink | 3.0267 | 31,528,847,001 |
| Native | 0.0601 | 493,465,127 |

The candidate reduced whole-process user instructions by 2.6%. Other builds
ran during this comparison, and elapsed times varied across rounds. The
ten-times-native target of MedakaLang/medaka#5208 remains open.

For reproduction, use the [cursor and layout procedure](../2026-11-30-vm-instruction-layout.x6kcsw96/REPORT.md)
with these revisions. The scaling gate generates the three size-8000 objects.
The recursion control uses the same Fibonacci definition with `main = fib 25`.
