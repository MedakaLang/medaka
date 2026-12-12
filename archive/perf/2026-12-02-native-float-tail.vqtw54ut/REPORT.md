# A native Float tail cycle through a selected closure

The VM and native compiler both return 999,999.0 on the million-step program. The native control builds a new continuation each time it leaves the unboxed worker, because it must box the final result before returning from the ordinary function. A callback can re-enter that ordinary function. The candidate keeps the ordinary word-returning body when the loop has a tail call outside itself. A pure self-recursive Float accumulator still takes its unboxed worker. Both of its emitted definitions were byte-identical across builds and printed 500,000.0 at one million steps. [Callback program](callback.mdk.txt), [pure accumulator](pure-loop.mdk.txt).

## Stack measurements

Build each program with `medaka build --keep-ir FILE.mdk -o probe`. Run `valgrind --tool=massif --stacks=yes --time-unit=i --massif-out-file=stack.out ./probe N` and take the largest `mem_stacks_B` sample. These totals include runtime startup and worker threads. Small sample-to-sample differences are expected. The Float and Int controls used `6ddc84777a56f22c952be8eb1cca44d6760074e7`. The candidate and the separate raw integer controls start at `3654fc856e42ff30d007e01597a37a19ecf7eb17`. The native emitter module was identical at these two revisions. The candidate used two forced emitter generations with the same Debian Clang 21 toolchain on x86-64 Linux. [All samples](stack.tsv).

| Depth | Float control | Float candidate | Int control |
|---:|---:|---:|---:|
| 128 | 734,344 B | 730,880 B | 729,184 B |
| 2,048 | 863,216 B | 728,128 B | 728,744 B |
| 8,192 | 1,251,224 B | 748,560 B | 728,472 B |

At ten million iterations the previous compiler's regression test ended with `E-STACK-OVERFLOW`. The candidate passed the same test. In the emitted LLVM the ordinary function has a `musttail` path to itself and a `musttail` path to the callback dispatcher. The old ordinary function called its double-returning worker and boxed the result after that call.

The raw integer worker uses a different eligibility check. At 8,192 steps the U64, U32 and I32 controls all used more stack than at 128 steps. The U64 control grew by 510,536 bytes. These paths remain open under MedakaLang/medaka#4789. [U64 control](integer-callback.mdk.txt).
