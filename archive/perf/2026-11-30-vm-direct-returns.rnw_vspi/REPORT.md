# Returning directly from bytecode branches

On the recursive Fibonacci program, returning from a conditional arm removed
one jump on every base-case call. At argument 25 the VM executed 121,393 fewer
bytecodes, with the same result and peak stack use. The linked CLI at argument
35 ran in 2.185 seconds, 39.1 times the native binary. The ten-times-native
target remains open. [MedakaLang/medaka#5208](https://github.com/MedakaLang/medaka/issues/5208)

## Emitted bytecode

The control is `38d23a068`. The candidate replaces an unconditional forward
jump with an existing return instruction when its target consists of a return,
possibly through intervening labels or other forward jumps. The reverse walk
that puts the function's code into assembly order records those targets.
A conditional whose value feeds a later call still branches to that call.

Both revisions built their own `vm_object_main`. One harness, built from
`bd2d69c06` with clang `-O2 -fno-lto`, executed all eight objects. Run the
[profile harness](../../../test/vm/profile.c) under Callgrind with
`--collect-atstart=no --toggle-collect=mdk_vm_run` and a 256 MiB initial GC
heap. Use the recursion and list fixtures from the scaling gate and a
`main = fib 25` entry for the standard two-recursive-call Fibonacci.
The object writer takes the runtime, prelude, source and output BCO as
arguments and prints the entry index for the harness. [Execution counts](execution.tsv)

| Program | Steps before | Steps after | Machine instructions before | Machine instructions after |
|---|---:|---:|---:|---:|
| Fibonacci 25 | 2,549,242 | 2,427,849 | 198,969,098 | 194,356,164 |
| Tail recursion 8000 | 88,011 | 88,010 | 6,616,305 | 6,616,267 |
| Non-tail depth 8000 | 88,010 | 88,009 | 7,932,686 | 7,932,648 |
| List traversal 8000 | 392,031 | 392,030 | 29,263,713 | 29,261,853 |

All four objects shrank, by four to eight bytes. Running
`EVAL_VM_ONLY=1 JOBS=1 sh test/diff_compiler_eval_scaling.sh` passed the
three standard sizes of each shape. At 8000 the tail-recursion case on the two builds' own runtimes took
85.08 and 85.09 machine instructions per step respectively.
[Parent scaling gate](scaling-parent.txt), [candidate scaling gate](scaling.txt)

## Whole process

On CPU 9, run the [runtime-argument Fibonacci program](../2026-11-30-vm-dispatch.03GJJk/REPORT.md)
through `medaka run --engine vm` with `MEDAKA_STRICT=1`,
`MEDAKA_VM_LINK=require` and `GC_INITIAL_HEAP_SIZE=2147483648`. The native
arm executes a prebuilt native binary. The comparison alternated arm order.
At argument 25 it used nine time and five instruction samples per arm.
At argument 35 it used seven and three. All processes printed the expected
75025 or 9227465. [Individual samples](samples.tsv)

| Argument | Engine | Median seconds | Median user instructions |
|---|---|---:|---:|
| 25 | VM parent | 0.1156 | 556,315,435 |
| 25 | VM candidate | 0.1167 | 554,346,449 |
| 25 | Native | 0.0029 | 11,070,286 |
| 35 | VM parent | 2.2311 | 28,026,940,210 |
| 35 | VM candidate | 2.1852 | 27,373,371,017 |
| 35 | Native | 0.0559 | 499,764,047 |

The short run showed no elapsed-time improvement. On the four-import startup
probe the linked VM's instructions rose 0.29% (1,195,407,817 to 1,198,822,020).
Both runs printed `hi` with one parsed and typechecked module. Wall times on
this shared host varied between rounds. [Startup samples](startup.json)
