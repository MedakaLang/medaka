# Repeated native calls into the bytecode interpreter

Three changes reduced heap allocation during callbacks and sped up the native fold. All three also made a direct bytecode list traversal slower on both measured CPUs. The production runtime keeps its existing stack allocation.

## Workloads and controls

The checkout for each callback experiment starts at `1a6337aed6fdead571bddf7523a4a1d9a40099c2`. The control CLI includes a later test-only commit `2e1b1437a8f5d7faf38c54b2b49555de49abb2df` with identical runtime and compiler sources. Each CLI was built in its own tree with `make medaka` and Debian Clang 21.1.8 on x86-64. The VM used the ordinary GC settings. Each arm ran with its own `MEDAKA_ROOT` and `MEDAKA_STRICT=1`. Every workload produced the same checksum on every invocation, and a separate link report on each binary confirmed execution on the linked path.

For the three list programs, copy the corresponding `.mdk.txt` to a `.mdk` file and run `taskset -c 5 ./medaka run --engine=vm FILE.mdk 100000 3`. Both traversal programs construct their list before starting the timer and add a runtime-supplied bias to each element. The fold uses the native stdlib and enters the VM once per element through a captured closure. The direct walk stays in bytecode. The construction-and-sum program builds its list inside the measured interval. The controls print 5000350000 for the two biased traversals, 5000050000 for construction plus sum, and 832040 for Fibonacci with argument 30. The second output line reports elapsed seconds around the computation. [Fold](linked-fold-callback.mdk.txt), [direct traversal](list-walk.mdk.txt), [construction plus sum](cons-and-sum.mdk.txt) and [Fibonacci](fib.mdk.txt).

On the shared build host, CPU 5 ran two warm-up rounds followed by 21 measured rounds. CPU 9 ran three warm-up rounds followed by 31 measured rounds. Each round runs the control and candidate on every workload in seeded random order, each in a fresh process. For allocation, replace both `wallTimeSec ()` readings with `allocBytes ()` and add `--allow-internal`. Boehm's counter measures heap allocation during the inner loop. For Callgrind, time the same sources at N=0 and N=8000 (25 for Fibonacci) using `--tool=callgrind --collect-atstart=no --toggle-collect=mdk_vm_run --cache-sim=no --branch-sim=no`. Subtract N=0 instructions from the nonzero case. Unlike the inner timer, Callgrind includes list preparation within VM execution.

## Earlier experiments

Both C-stack buffers eliminated the 51,200,000 GC bytes allocated by 100,000 callback entries. The measurements below are median changes in elapsed kernel time. Each experiment used its own interleaved control. Both versions slowed the direct traversal on both CPUs.

| Candidate | Fold, CPU 5 / CPU 9 | Direct traversal, CPU 5 / CPU 9 |
|---|---:|---:|
| Eight words and one frame embedded in every VM stack | −43.1% / −41.3% | +7.7% / +6.0% |
| Eight words and one frame attached only on callback entry | −38.6% / −41.5% | +12.1% / +5.0% |

The callback-only version also increased the direct traversal’s Callgrind count by 6.3%. Neither version was submitted for merge. Source diffs, wall-time samples, allocations and instruction counts are in the [embedded buffer](embedded/) and [callback-only buffer](callback-only/) directories.

## Stack limits and release

A nested execution can borrow one empty pair of ordinary buffers when both capacities fit its remaining limits. Returning the buffers clears their live words. The outermost VM return releases the pair. A focused test ran eight callbacks per VM entry over 1,000 entries, alternating normal and fault-style exits. The control made and released 8,000 word buffers and 8,000 frame buffers. The candidate made and released 1,000 of each. Counts balanced at every outer return. To reproduce on Linux, save the probe as `count_buffers.c` and link it with `runtime/vm/budget.c` and `runtime/vm/stack.c` using `clang -O2 -Iruntime -lgc` and the linker options `-Wl,--wrap=GC_malloc_uncollectable,--wrap=GC_free,--wrap=realloc,--wrap=free`, placing the library after the sources. [Allocation and release probe](count_buffers.c.txt).

For the execution-only scaling probes, both runtimes executed the same serialized objects at N=8,000 under the scaling gate’s Clang `-O2 -g -fno-lto` build and 256 MiB initial heap. The change added 17 machine instructions per entire invocation on each shape. Results, bytecode steps, peak frames and peak words agreed. Non-tail recursion reached 8,002 frames. Both tail-recursive workloads peaked at two. [Instructions and peak stack usage](scaling.tsv).

## Reusing buffers between sibling callbacks

Across 100,000 fold callbacks the existing runtime allocated 51,200,000 GC bytes. Reusing the first pair of buffers reduced this to 512 bytes and shortened the fold by 36% on each CPU. The direct walk allocated zero in both arms and slowed by 6–12%. [Raw samples, instruction counts, allocations and prototype](sibling-reuse/).

| Workload | CPU 5 control → reuse (ms) | CPU 9 control → reuse (ms) |
|---|---:|---:|
| Fold with native callbacks | 20.279 → 12.974 | 20.691 → 13.302 |
| Direct list traversal | 9.134 → 10.219 | 9.252 → 9.853 |
| List construction and sum | 13.576 → 14.192 | 13.520 → 14.306 |
| Fibonacci 30 | 77.991 → 75.969 | 78.173 → 75.194 |

The production CLI uses ThinLTO. In this build the direct list workload at N=8,000 increased from 20.97M to 21.95M Callgrind instructions after subtracting N=0. A standalone runner built with the production link options reproduced the increase on the same serialized bytecode, from 27.50M to 28.80M total instructions. Moving buffer transfer into out-of-line helpers recovered part of that cost at 27.95M. The non-LTO runner described above missed the regression. The measurement distinguishes a change in generated code from shared-host timing noise. The particular optimization decisions responsible remain unconfirmed.
