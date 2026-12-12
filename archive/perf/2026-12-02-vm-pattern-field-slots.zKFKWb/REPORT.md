# Store matched fields directly in their bound slots

A direct list walk over 100,000 elements took 13.0% and 12.0% less time on two cores. Constructing and summing a list improved by 6.5% and 7.6%. Both programs execute four fewer VM instructions per element because each of two named fields goes straight to its binding. The compiler keeps the original subject for nested tests and alternatives.

## Public command

The baseline was `9175ec32af060a388cf2691fff727e2759544d73`. The candidate adds the bytecode pattern emission change in this commit. Each arm ran its own rebuilt compiler, stdlib and native package on Linux x86-64. The programs timed their own kernels and printed their answers. Each sample required the expected answer, empty stderr and confirmation that the VM linked the installed package.

| Workload | CPU 8 before → after, ms | CPU 10 before → after, ms | Incremental user instructions before → after |
|---|---:|---:|---:|
| List walk | 9.03 → 7.86 | 8.96 → 7.89 | 262.96M → 240.55M |
| Construct and sum | 12.75 → 11.92 | 12.65 → 11.69 | 241.13M → 218.70M |
| Linked fold callback | 17.48 → 17.45 | 17.56 → 17.45 | 365.09M → 365.09M |
| Fibonacci 30 | 73.94 → 73.79 | 74.40 → 75.71 | 1,138.38M → 1,138.93M |

Run `MEDAKA_VM_LINK=require MEDAKA_STRICT=1 ./medaka run --engine=vm list-walk.mdk 100000 3` with the supplied program copied to a file ending in `.mdk`. Use the same arguments for the other list programs and `30` for Fibonacci. Each CPU had two warmup rounds and 17 measured rounds in randomized order. The table gives medians. Five randomized rounds with `perf stat -e instructions:u` on CPU 7 measured the full process at both sizes. Subtracting the zero-size median estimates incremental work. The fold uses the native list library, and Fibonacci has no list pattern in its kernel. Their timing variation bounds interpretation of the results. [CPU 8 samples](cpu8.tsv) · [CPU 10 samples](cpu10.tsv) · [Instruction counts](instructions.tsv)

## VM execution

The public closed-object builder compiled the 8,000-element programs for each arm. The same optimized C runtime ran both objects. Callgrind collected inside `mdk_vm_run`. The probe also read the VM result counters and the Boehm allocated-byte counter around that call. Both arms returned 32,028,000 for the walk and 32,004,000 for the sum.

| Workload | VM steps before → after | Callgrind instructions before → after | Peak VM words before → after | Allocated bytes on both arms |
|---|---:|---:|---:|---:|
| List walk | 272,042 → 240,042 | 20,700,416 → 18,900,412 | 13 → 11 | 262,816 |
| Construct and sum | 248,041 → 216,041 | 18,956,350 → 17,156,350 | 11 → 11 | 262,816 |
| Fibonacci 25 | 2,427,874 → 2,427,874 | 102,236,218 → 102,236,218 | 55 → 55 | 8,816 |

The list objects each shrank from 1,713 to 1,693 bytes. The Fibonacci objects were both 1,469 bytes. Measurements apply to named fields in the clause-pattern compiler. [Execution samples](execution.tsv)
