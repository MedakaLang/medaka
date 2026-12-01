# Exact unary calls with an integer argument

The recursive Fibonacci workload calls a local function immediately after computing an integer argument on 9.5% of its instruction transitions. OCaml's bytecode interpreter has dedicated handlers for one-, two-, and three-argument applications. Medaka's linked object already identifies a local load, an integer constant, and a binary operation. When the following instruction calls an exact one-argument local function with one slot, the VM can compute its argument directly into the new frame. [OCaml 5.3 interpreter](https://github.com/ocaml/ocaml/blob/5.3.0/runtime/interp.c#L445-L496) · [Medaka comparison branch measurements](../2026-12-01-vm-integer-branches.mvdAsX/REPORT.md)

| Whole command | Control | Candidate | Native |
|---|---:|---:|---:|
| Fibonacci 25, median elapsed | 102.0 ms | 98.2 ms | 3.1 ms |
| Fibonacci 25, median user instructions | 412.26M | 387.99M | 11.07M |
| Fibonacci 35, median elapsed | 1.348 s | 0.908 s | 0.044 s |
| Fibonacci 35, median user instructions | 16.17B | 13.18B | 0.50B |

Build the control at `743cbf1d4` and the candidate with the same clang 21 toolchain. Run the argument-driven Fibonacci source with `medaka run --engine vm` from each checkout. Require linking and strict freshness, pin to one CPU, and set `GC_INITIAL_HEAP_SIZE=2147483648`. Alternate arm order and include the separately built native executable. Fibonacci 25 used nine elapsed samples and five hardware counter samples per arm. Fibonacci 35 used seven and three. These are fresh process times on a shared machine. [Fibonacci 25 samples](unary-call-cli25.log) · [Fibonacci 35 samples](unary-call-cli35.log)

| Standalone object | Host instructions executing the VM before | After |
|---|---:|---:|
| Fibonacci 25 | 123.58M | 101.01M |
| Tail recursion 8,000 | 3.80M | 3.85M |
| Non-tail recursion 8,000 | 5.57M | 4.82M |
| List build and walk 8,000 | 26.77M | 26.93M |

The runner is `test/vm/profile.c`, linked against each runtime at `-O2 -g -fno-lto`. Callgrind measured `mdk_vm_run` on identical objects. Fibonacci 35 returned 9,227,465 after 298,607,029 VM steps, using at most 36 frames and 74 words in both arms. With a 256 MiB initial heap the median runner time was 1.246 s before and 0.762 s after. Hardware counters fell from 15.26 to 12.48 billion user instructions and from 4.31 to 2.66 billion user cycles. The two workloads without a matching recursive call used 0.6% and 1.3% more simulated instructions. [Workload measurements and VM counters](runner-workloads.txt) · [Paired hardware and wall samples](unary-call-implemented-wall.tsv)

The loader marks only the first instruction. A caller entering at an interior bytecode instruction keeps its ordinary semantics. The fast path requires room for both original operand words and the call frame, a tagged scalar, and enough steps for the entire sequence. Otherwise execution resumes one instruction at a time. The ordinary and optimized runtimes agreed on all 34,560 combinations of integer operation, scalar or aggregate input, callee frame shape, word limit, frame limit and instruction limit. For a successful run the comparison covered the result, step count and both stack peaks. For a failure it covered function, byte offset, reason and stack-limit classification. The native VM tests also exercise configured limits at the argument, call and callee entry. Whole-command cases covered overflow, division or remainder by zero, closed-object JSON diagnostics and the refusal when JSON is forced onto the linked route.
