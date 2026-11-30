# Binding bytecode parameters in their incoming slots

A simple parameter already has its incoming value in a frame slot. The
bytecode planner binds its name to that slot, including under a type
annotation. The emitter matches structured parameters from their incoming
slots and allocates separate locals for their nested binders. A clause can
fall through with its original arguments intact.

## Compiled objects

The control compiler is `a9b6cf103`. For the candidate, rebuild
`compiler/entries/vm_object_main.mdk` with the frame and pattern changes.
Both emitters used the same runtime, prelude and input files. One
[VM harness](../../../test/vm/profile.c) linked with the control C runtime ran
both sets of objects. Callgrind counted inclusive instructions in `mdk_vm_run`.
[Counts, values and object sizes](execution.tsv)

| Program | VM steps before → after | Peak words before → after | Machine instructions before → after |
|---|---:|---:|---:|
| Fibonacci 25 | 3,034,812 → 2,549,242 | 79 → 54 | 259,063,058 → 231,138,166 |
| Tail recursion 8000 | 120,015 → 88,011 | 9 → 7 | 9,536,727 → 7,520,499 |
| Non-tail depth 8000 | 104,012 → 88,010 | 32,006 → 24,005 | 9,996,969 → 9,068,854 |
| List traversal 8000 | 440,037 → 392,031 | 17 → 15 | 34,976,445 → 32,112,059 |

Use `EVAL_VM_ONLY=1 JOBS=1 sh test/diff_compiler_eval_scaling.sh` for the tail,
depth and list programs. Compile the same integer Fibonacci definition with
`main = fib 25` for the fourth object. Build the harness with clang
`-O2 -fno-lto`. Run it with
`GC_INITIAL_HEAP_SIZE=268435456 valgrind --tool=callgrind --collect-atstart=no --toggle-collect=mdk_vm_run`,
passing the BCO and entry index printed by its emitter.

For a longer execution in the same harness, Fibonacci 35 returned `9227465`
with 373,258,787 steps before and 313,537,381 after. Seven alternating runs
on CPU 9 gave medians of 2.5115 and 2.3985 seconds.

## Linked CLI

The runtime-argument [Fibonacci 35 workload](../2026-11-30-vm-dispatch.03GJJk/REPORT.md)
also ran through both native-built CLIs with `MEDAKA_VM_LINK=require` and
`MEDAKA_STRICT=1`. Each printed `9227465`. Seven alternating wall-time rounds
and three separate `perf stat -x, -e instructions:u` rounds used CPU 9.
Elapsed time includes startup and varied with other builds on the shared host.
[Individual samples](samples.tsv)

| Engine | Median seconds | Median user instructions |
|---|---:|---:|
| VM control | 3.4610 | 32,364,943,584 |
| VM with parameter slots | 3.1437 | 28,964,177,272 |
| Native | 0.0526 | 493,463,669 |

The change reduced whole-process instructions by 10.5% on this program.
MedakaLang/medaka#5208 retains the ten-times-native target.
