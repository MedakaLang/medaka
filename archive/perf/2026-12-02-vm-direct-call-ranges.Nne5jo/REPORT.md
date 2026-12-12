# Resolving the origin of a direct VM call

The evaluator attributes an unmatched callback in `apply p None` to the application. An inlined forwarding function retains the application in its body. The VM needs both positions for the same source and JSON diagnostics. Resolving a non-tail call only when the runtime needs a position adds under 1% to Fibonacci 25's VM instruction cost. Saving the position on every direct call added 50%.

## Interpreter costs

Both compilers built closed objects through `medaka test --vm-probe build SOURCE OUT SOURCE`. We counted the opcodes to verify that the candidate objects contained located instructions. Identical candidate objects ran on both experimental runtimes. Each runner was compiled from `test/vm/profile.c` with clang 21, `-O2 -flto=thin`, the respective C runtime and Boehm GC. Callgrind collected inside `mdk_vm_run` with a 256 MiB initial heap. Every arm returned the same answer, counted steps and peak frame and word counts.

| Program | Baseline instructions | Eager lookup | Lookup on error with repeated tail site cached |
|---|---:|---:|---:|
| Fibonacci 25 | 102,000,909 | 153,110,394 | 102,966,021 |
| Non-tail depth 8,000 | 4,906,170 | 7,216,744 | 4,938,154 |
| Tail loop 8,000 | 3,991,630 | 4,327,805 | 4,071,729 |
| List walk 8,000 | 21,113,597 | 21,825,898 | 21,193,696 |

The non-tail lookup uses the caller's saved return PC and its instruction boundary map. The arithmetic-and-call fast path also retains the correct return PC for the longer instruction. A tail transfer overwrites its frame, so it saves its origin immediately. A repeated transfer from the same instruction at the same depth reuses that origin. The VM discards the cached entry when another site supersedes it or the owning frame or program changes.

## Public command

The baseline was `9e42d2b249a10a3d756ee333bf8b538bec8b561b`. The candidate adds the direct-call and unfolding changes in this branch. Both arms used freshly built worktree binaries and their own packaged stdlib, with `MEDAKA_STRICT=1` and `MEDAKA_VM_LINK=require`. The measurements include startup, preparation and execution on a shared Linux x86-64 build host. A warmup checked the linked route. Each subsequent sample checked exit status, stdout and stderr. On CPU 9 we shuffled the arms and six programs within each round, using 11 rounds for wall time and five for `perf stat -e instructions:u`.

| Program | Median time before → after, ms | Median instructions before → after |
|---|---:|---:|
| Hello | 97.5 → 95.9 | 274.37M → 274.68M |
| Four-import startup | 220.2 → 233.7 | 820.15M → 820.09M |
| Fibonacci 0 | 94.2 → 91.9 | 280.57M → 280.79M |
| Fibonacci 25 | 103.6 → 101.0 | 383.02M → 384.32M |
| Regex survey | 232.2 → 230.1 | 1,011.62M → 1,013.61M |
| TOML survey | 255.4 → 262.5 | 1,117.54M → 1,118.45M |

The whole-command instruction change was below 0.4% on all six programs. Latency varied in both directions. The four-import and TOML rows took longer on this run. [Public command samples](samples.tsv)

## Reproduction and checks

The four kernel sources are included alongside this report. For the public programs use the four-import fixture under `test/stage_count_fixtures`, the two survey directories under `test/vm_split_fixtures` with their checked-in arguments and expected outputs, and the argument-taking Fibonacci and hello programs included here. The interpreter tests check direct, tail and surplus applications, invalid source indices and arities, successful return, and selection of positions across bytecode objects. Two nested forwarding functions exercise the real CLI and location-preserving package metadata.
