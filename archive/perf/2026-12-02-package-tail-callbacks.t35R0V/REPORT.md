# Tail calls from the compiled package to bytecode

The linked VM completed one million alternating calls through `option`, `optionOrElse` and `compose`. The previous build overflowed the native stack in all three. Every successful run printed 42 at even depth and 23 at odd depth, matching a separately compiled native executable. Both VM builds completed the direct mutual-recursion control.

## Stack use

Valgrind Massif sampled the native stack of the whole installed command at two depths. With the new bridge, increasing depth sixteenfold kept all four samples below 20 KiB. At 2,048 calls the previous bridge used about 4 MB for each of the three library functions. The absolute maxima depend on which snapshots Massif retains. [Raw stack and instruction counts](profile.tsv)

| Call path | Previous at 128 / 2,048, bytes | Revised at 128 / 2,048, bytes |
|---|---:|---:|
| Direct mutual recursion | 15,272 / 15,272 | 15,960 / 15,272 |
| `option` | 210,824 / 4,000,896 | 15,864 / 15,864 |
| `optionOrElse` with a captured value | 188,696 / 4,000,896 | 19,528 / 18,056 |
| `compose` | 233,944 / 4,034,336 | 9,304 / 13,800 |

## Execution cost

Each program timed its own 100,000-iteration loop. Callgrind separately counted instructions in `mdk_vm_run` at 10,000 iterations, subtracting its empty-input count. The three forwarding functions saved 12–15% of execution instructions. The compiled list fold took 5.7% longer on both CPUs despite comparable instruction counts. The direct list walk stayed within 1% in both timing runs. [CPU 7 samples](cpu7.tsv) · [CPU 9 samples](cpu9.tsv) · [Instruction counts](profile.tsv)

| Workload | CPU 7 before → after, ms | CPU 9 before → after, ms | Instruction change |
|---|---:|---:|---:|
| `option` | 52.84 → 44.31 | 54.70 → 45.48 | −13.1% |
| `optionOrElse` | 39.91 → 32.58 | 40.03 → 32.72 | −15.2% |
| `compose` | 59.36 → 52.11 | 59.76 → 57.02 | −11.9% |
| Compiled list fold with a bytecode callback | 16.08 → 17.00 | 15.73 → 16.63 | −0.1% |
| Direct list walk | 8.51 → 8.59 | 8.43 → 8.43 | −0.2% |

Whole-process medians varied by workload and CPU. Four-import startup took 190 → 174 ms on CPU 7 and 195 → 187 ms on CPU 9. Both arms exceeded the 100 ms target on this checkout.

## Reproduction

The baseline was `844d08a823491f69406fc90e61a2249620926b18` and the candidate adds the package callback changes in this commit. Each arm used its own rebuilt Linux x86-64 binary, runtime, native package and 59 installed stdlib interfaces. Clang 21.1.8 built with `-O2` and ThinLTO. The installed binary SHA-256 values were `82e72c3aa5079fdfe61462a71fc2bd93b8e75c8726450fd82cb656ef11594f39` (baseline) and `7ecd98d397a8bc45574619ddcb26b54585734dbed0d2872d57a4bbb13fe283f7` (candidate).

Copy each workload to a file ending in `.mdk` in a project directory and run `medaka run --engine=vm FILE N` with `MEDAKA_ROOT` pointing to the arm's installation, `MEDAKA_STRICT=1` and `MEDAKA_VM_LINK=require`. The four `depth-*` files accept recursion depth. The three `time-*` files accept iteration count. The two list controls take a length and an integer offset added for each element. Use `100000 1` for their timings. [List control sources](../2026-12-02-vm-pattern-field-slots.zKFKWb/REPORT.md)

Use Valgrind 3.24.0 with `GC_MARKERS=1`. Massif used `--stacks=yes --time-unit=i --max-snapshots=150`, taking the maximum `mem_stacks_B`. Callgrind used `--collect-atstart=no --toggle-collect=mdk_vm_run` and the output's instruction total. Wall times used nine fresh processes per arm and workload following one warm-up, a 256 MiB initial GC heap and randomized arm/workload order on each CPU. The warm-up checked the linked-package route, and every timed process checked the answer and empty stderr.
