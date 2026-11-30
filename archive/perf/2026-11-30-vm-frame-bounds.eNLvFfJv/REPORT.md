# VM frame bounds and stack resizing

At each instruction the VM now checks the number of live operands with one comparison. A frame starts inside the word buffer, so its offset plus the bytecode instruction's 32-bit operand count fits in the unsigned 64-bit comparison. The stack limit bounds capacity at allocation time. An exact call can only grow the stack and an ordinary return can only shrink it. Shrinking still clears every vacated Boehm root.

## Fixed bytecode

The A/B harness executed identical objects with the direct-return encoding and compared the runtime from parent `6ab04737bf769f48261754ed383696991b1a6cce`, the bounds change alone, and both changes. Callgrind counted instructions inside execution. The result, VM steps and peak stack usage agreed for every arm. [Bounds trials](bounds.txt) and [resize trials](resize.txt)

| Workload | Steps | Peak frames / words | Parent instructions | Bounds only | Final |
|---|---:|---:|---:|---:|---:|
| fib 25 | 2,427,849 | 26 / 54 | 194,356,164 | 183,795,021 | 176,268,688 |
| tail recursion 8,000 | 88,010 | 2 / 7 | 6,616,267 | 6,288,224 | 6,256,195 |
| nested recursion 8,000 | 88,009 | 8,002 / 24,005 | 7,932,648 | 7,556,646 | 7,308,617 |
| list walk 8,000 | 392,030 | 2 / 15 | 29,260,982 | 28,052,871 | 27,988,812 |

A special case clearing two words increased instruction counts on every workload. The ordinary clear remains. Building the candidate's VM object oracle and running `EVAL_VM_ONLY=1 sh test/diff_compiler_eval_scaling.sh` also passed all three workload shapes at 2,000, 4,000 and 8,000 elements. [Scaling samples](scaling.txt)

## Production CLI

Build each checkout with `make medaka`, build the [fib program](fib.mdk.txt) with `medaka build`, then compare `medaka run --engine vm fib.mdk 25` and `35` with the native executable. Each arm used its own checkout, strict source freshness, required linking, CPU 9, a 2 GiB initial GC heap and a single codegen worker. The two checked-out compilers emit their ordinary bytecode. Nine alternating rounds at 25 and seven at 35 measured process elapsed time. Five and three additional rounds respectively measured process-wide user instructions with `perf stat`. All programs printed 75025 or 9227465, as appropriate. [fib 25 samples](cli-fib25.txt) and [fib 35 samples](cli-fib35.txt)

| Input | Parent seconds | Candidate seconds | Native seconds | Parent instructions | Candidate instructions | Native instructions |
|---|---:|---:|---:|---:|---:|---:|
| 25 | 0.0936 | 0.0939 | 0.0028 | 494,476,315 | 473,599,955 | 11,069,707 |
| 35 | 1.8986 | 1.8206 | 0.0466 | 25,521,628,276 | 22,953,607,178 | 499,765,166 |

The end-to-end fib 25 median was about 34 times native, above the tenfold target. Fib 35 used 10% fewer process instructions and took 4% less elapsed time on this host. The native VM suite passed all 52 tests. The C runtime self-checks passed at both optimization levels and both Boehm interior-pointer settings. [MedakaLang/medaka#5208](https://github.com/MedakaLang/medaka/issues/5208)
