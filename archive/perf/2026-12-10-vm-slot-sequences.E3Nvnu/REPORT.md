# VM calls and dispatch: buffer reuse, a size memo, word moves, fused slot sequences

**Status:** CLOSED RECORD.
**Date:** 2026-12-10
**Outcome:** improvement, with one rejected attempt (a per-page size memo).
**Sources:** baseline `a18ef20a59c2e3d7fdbe358a948ead66f66a2469`; candidates `941065250618c6ec08168ad7e6a9faaa1e0c1949` (per-thread stack, frame and root spares), `238d1130da132a76b0a38f3bd3b932f3079bdb21` (inline call sites, measured-size memo, word moves) and `0fe8791269a97637072d54077f936bf93048ed42` (fused slot sequences).
**Related work:** GitLab MR !301 (`vm-ready`); earlier report [2026-12-02-vm-callback-buffers](../2026-12-02-vm-callback-buffers.aTPLoYQ6/REPORT.md).

## Conclusion

Against the baseline, a bytecode list walk takes 38% less time, building and summing a list 33% less, and a native fold with a bytecode callback 62% less. No workload measured here got slower at any of the three commits.

The earlier report tried three ways of reusing stack buffers between callbacks. Each sped up the fold and slowed the direct walk by 6 to 12%, so the runtime kept allocating. The first commit here reuses the buffers per thread and does not slow the walk: it is 8% faster in time and unchanged in instructions. That conclusion of the earlier report is superseded for this design.

The largest single change is the last. In a pattern-matching loop about half of the dispatched instructions were slot loads, and each dispatch costs about 33 machine instructions before its handler runs. The loader now rewrites a slot load and the one or two instructions that consume it into one dispatched instruction. The walk's loop body goes from 20 dispatches to 9.

Programs that spend most of their time in the native standard library gain less from the last commit. A JSON report over 45,000 records went from 4.5 s to about 3.7 s over the last two commits, most of it from the second.

## Method and controls

Each binary was built in its own worktree with `make medaka` (Debian clang 21.1.8, ThinLTO, the tree's default flags) on Linux 6.12 x86_64, AMD EPYC 9645. The collector is Boehm 8.2.8 with the CLI's default heap configuration.

The three list programs are the earlier report's: copy [list-walk](../2026-12-02-vm-callback-buffers.aTPLoYQ6/list-walk.mdk.txt), [cons-and-sum](../2026-12-02-vm-callback-buffers.aTPLoYQ6/cons-and-sum.mdk.txt) and [linked-fold-callback](../2026-12-02-vm-callback-buffers.aTPLoYQ6/linked-fold-callback.mdk.txt) to `.mdk` files and run `taskset -c 5 ./medaka run --engine=vm FILE.mdk 2000000 3`. Each program times its own traversal with `wallTimeSec` and prints the seconds; list construction is outside the interval except in cons-and-sum. Each round runs every binary on every program, one fresh process each; the table gives the median of 11 rounds. Instruction counts are `perf stat -e instructions:u` over one whole process, so they include start-up and list construction.

The script ports are machine-local and are not checked in: a callback micro-benchmark, a census of a source tree, a normaliser of compiler output (one regex per line over two trees) and the JSON report. They are timed as user CPU of the whole process, minimum of five interleaved runs. They are listed because they are the programs the work was aimed at, and are not reproducible from this directory.

The opcode shares come from `perf record -e instructions:u --user-regs` sampled inside the dispatch prologue, after the opcode byte is loaded, reading the opcode, the code pointer and the program counter from their registers.

## Results

| Workload | Metric and unit | Before (`a18ef20a5`) | Spares (`941065250`) | After (`0fe879126`) | Change |
|---|---|---:|---:|---:|---:|
| list-walk, N=2,000,000 | traversal, median ms | 172.85 | 158.80 | 107.13 | −38% |
| cons-and-sum, N=2,000,000 | build and sum, median ms | 222.61 | 211.35 | 148.42 | −33% |
| linked-fold-callback, N=2,000,000 | fold, median ms | 316.80 | 138.81 | 118.80 | −62% |
| list-walk, N=2,000,000 | user instructions, G | 4.677 | 4.669 | 3.229 | −31% |
| linked-fold-callback, N=2,000,000 | user instructions, G | 6.043 | 4.131 | 3.419 | −43% |

The middle commit, measured in two earlier builds against the same two controls (9 and 7 rounds; the box was busier, so compare within a row only):

| Build | list-walk ms, before / spares / candidate | fold ms, before / spares / candidate | list-walk G | fold G |
|---|---:|---:|---:|---:|
| inline call sites and size memo | 176.9 / 163.7 / 158.6 | 332.1 / 147.2 / 132.4 | 4.533 | 3.951 |
| the same with word moves (`238d1130d`) | 169.8 / 159.5 / 151.0 | 314.9 / 140.5 / 126.7 | 4.543 | 3.935 |

Word moves change time and not instructions. Before them, the hottest instructions in the walk's profile were wide loads of words that had been stored one at a time a few instructions earlier: a tail call copying its arguments, a cons cell copying its two fields, and an execution reading its stack's two peaks. Such a load waits for the stores to leave the store buffer.

Script ports, user CPU seconds, minimum of five:

| Program | Before (`a18ef20a5`) | After (`0fe879126`) |
|---|---:|---:|
| callback micro-benchmark | 1.95 | 0.75 |
| source-tree census | 0.49 | 0.34 |
| output normaliser | 2.42 | 1.77 |
| JSON report, 45,000 records | not runnable (needs `--policy`); 4.5 at `941065250` | 3.54 to 3.89 |

The normaliser's figure includes the regex change of `517e85503` (a search first looks for the literals every match must contain), which is not a VM change.

Dispatch, before the last commit: the walk and the list builder together ran about 34 dispatches per element at about 66 instructions each, of which about 33 are the shared prologue (step budget, opcode check, operand decode, stack-height check). By opcode: slot load 43%, slot store 12%, branch 10%, checked add 7%, field read 6%. The JSON report had the same two at the top (38% and 20%).

### Rejected: a size memo per page

The memo in `238d1130d` remembers the size of the collector block at one address. A walk over fresh cells misses it once per cell. Two builds remembered instead what a 4 KiB page holds, from one measured block and the collector's own arithmetic for block starts.

| Build | list-walk G | fold G | JSON report s |
|---|---:|---:|---:|
| per-address memo (`238d1130d`) | 4.543 | 3.935 | 3.86 |
| per-page, 64 rows of 256-bit start maps | 4.527 | 4.098 | 4.1 to 4.4 |
| per-page, 512 rows of size, phase and reciprocal | 4.561 | 4.153 | 3.57 to 3.80 |

In the first, the memo took 16% of the JSON report's samples: a miss rebuilds a 256-bit map, and a heap of 150 MB evicts rows constantly. The second helped the JSON report by about 4% and cost the callback path 5% more instructions, because its hit is longer than one comparison and a callback validates the same few cells many times. Neither was kept.

## Evidence and validation

[measurements.tsv](measurements.tsv) holds the figures above by run.

Bytecode and its meaning are unchanged; only the runtime's private image of the code changes. The VM's C tests (`./medaka test compiler/backend/bc_vm_test.mdk`) cover each change: call sites past the budget's own rows, word moves over overlapping ranges, the memo against the collector's answer for every word of 600 cells of nine sizes across a collection, and for each fused sequence its value, step count, peak, every step limit and the tight stack limit. Changing one fused sequence to count one step too few makes that test fail. The engine parity, split, REPL, guide-script and `run` tests pass at `0fe879126`, and the script ports print the same bytes and exit codes as before.

## Limits and follow-up

One CPU model and one collector build. The timing rows come from a shared box; the instruction counts are the stable figures.

The 33-instruction prologue is unchanged. A dispatch that the loader has proved cannot underflow or name an unknown opcode still checks both.

Sequences that begin with a slot store, a capture load or a call are not fused; `store slot; load slot` was 13% of the JSON report's adjacent pairs before this change, most of them followed by a sequence that is now fused.

A callback from native code still enters a new execution per call. In the fold's profile before the last commit, starting the frame, entering and leaving the budget, and reserving and releasing the stack together took about a fifth of the samples.
