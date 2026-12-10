# VM dispatch is bound by latency, not instruction count; `split` and JSON strings scan bytes

**Status:** CLOSED RECORD.
**Date:** 2026-12-10
**Outcome:** one improvement (two standard-library scans) and one rejected attempt (three changes to the VM's dispatch loop).
**Sources:** baseline `0fe8791269a97637072d54077f936bf93048ed42`; candidate `8f1a5ccca7492cc40a8316e3ded56b431056626f` (library). The rejected dispatch changes were measured in a working tree over the baseline and are not committed; they are described below.
**Related work:** GitLab MR !301 (`vm-ready`); earlier report [2026-12-10-vm-slot-sequences](../2026-12-10-vm-slot-sequences.E3Nvnu/REPORT.md).

## Conclusion

Three changes to the bytecode VM's dispatch loop each removed machine instructions and together made every measured program slower, by 3 to 5% in cycles. They were reverted. The loop retires about 5.5 instructions per cycle, and its time is set by two chains of a store followed by a load of the same word, one through the program counter and one through the step counter, which every dispatch extends. Removing instructions that are not on those chains does not shorten them, and it moved the code enough to lengthen them. A further gain in dispatch needs the loop's state held in registers across handlers, which is a change of structure and not of detail.

`string.split`, `string.replaceAll` and the string reader of `json.parse` no longer decode their input into an array of characters. A JSON report over 45,000 records takes a third less time built natively (1.5 s to 1.0 s) and about a tenth less under `medaka run` (3.5 s to 3.1 s).

## Method and controls

Builds, machine and the three list programs are those of the [earlier report](../2026-12-10-vm-slot-sequences.E3Nvnu/REPORT.md): `make medaka` with the tree's default flags (Debian clang 21.1.8, ThinLTO), Linux 6.12 x86_64, AMD EPYC 9645, Boehm 8.2.8.

Dispatch: `perf stat -x, -e cycles:u` and `-e instructions:u` over one whole process, `taskset -c 7 ./medaka run --engine=vm FILE.mdk 2000000 3`, the two binaries interleaved; the table gives the minimum of 10 runs. The control after the revert is the same command over the baseline binary and the candidate binary, whose VM runtime sources are identical; minimum and median of 6.

Store forwarding: [stlf.c](stlf.c.txt), built twice with `clang -O2`, once with the tree's baseline x86-64 target and once with `-march=native`. It zeroes an 88-byte block, then reads four of its words, with the value read feeding the next iteration.

Library: [split-bench.mdk](split-bench.mdk.txt), run as `./medaka run FILE.mdk` with each binary; each line is five calls over a string of about 1 MB, one process per binary. The JSON report is the machine-local port of the earlier report, timed as wall and user seconds of the whole process over three runs.

## Results

Dispatch changes, working tree over `0fe879126`:

| Workload | Cycles, G, before | Cycles, G, with the changes | Change | Instructions, G, before | Instructions, G, with the changes | Change |
|---|---:|---:|---:|---:|---:|---:|
| list-walk, N=2,000,000 | 0.5464 | 0.5656 | +3.5% | 3.229 | 3.033 | −6.1% |
| linked-fold-callback, N=2,000,000 | 0.5824 | 0.6104 | +4.8% | 3.418 | 3.341 | −2.3% |
| cons-and-sum, N=2,000,000 | 0.4878 | 0.5008 | +2.7% | not recorded | not recorded | |

The three changes were: a frame is started from its fields, not from a frame record passed by value; a frame record is zeroed one word at a time; and the dispatch table is dense, 256 entries with the unused ones routed to the unsupported-instruction handler, which removes the opcode range check.

Control after the revert, `0fe879126` against `69be3d9dc` (same VM runtime sources):

| Workload | Cycles, G, min of 6, `0fe879126` | `69be3d9dc` | Median of 6, `0fe879126` | `69be3d9dc` |
|---|---:|---:|---:|---:|
| list-walk | 0.5441 | 0.5462 | 0.5648 | 0.5715 |
| linked-fold-callback | 0.5810 | 0.5929 | 0.6019 | 0.6073 |

Store forwarding, ns per iteration, middle of three rounds:

| Zeroing store | ns |
|---|---:|
| word by word (either build) | 1.8 |
| 16-byte vector stores (the tree's target) | 1.5 |
| 64-byte vector stores (`-march=native`) | 4.7 |

`split` and `replaceAll`, ms for five calls, under `medaka run`:

| Input, about 1 MB | Before (`0fe879126`) | After (`8f1a5ccca`) |
|---|---:|---:|
| `split ","`, ten-byte pieces | 64.9 | 45.3 |
| `split "\n"`, 540-byte lines | 40.1 | 30.8 |
| `split "、"`, multibyte text | 28.0 | 28.3 |
| `split ", "`, two-character separator | 53.5 | 34.2 |
| `replaceAll "," ";"` | 77.2 | 61.3 |

JSON report over 45,000 records:

| Engine | Before | After |
|---|---:|---:|
| built natively, wall s | 1.5 | 0.97, 0.99, 1.00 |
| `medaka run`, user s | 3.5 | 3.12, 3.15, 3.41 |

Profile of the report under `medaka run` after the change, share of samples: the interpreter loop itself 31%, validating that a value is a cell of the expected shape 13%, allocation and collection 12%, `json.parseTop` 12%, entering a bytecode callback from native code 9%, `string.splitFrom` 7.5%.

## Dead ends and falsified hypotheses

- **Fewer instructions per dispatch means less time per dispatch.** False here. The dense table alone removed 6% of the walk's instructions and added 2 to 5% to its cycles. At 5.5 instructions per cycle the loop is not limited by how many instructions it retires.
- **The first frame's wide zeroing store blocks the loads that follow it.** True for one site and not worth acting on. The profile showed a load of the first frame's base waiting on a 16-byte store plus a 4-byte store that together covered it. Zeroing word by word removed that wait, and a new one appeared where the frame record was copied by value with wide loads. Passing fields removed that too, and total cycles still rose.
- **A narrow load cannot forward from a vector store.** False for 16-byte stores on this CPU, true for 64-byte ones. The tree's own zeroing uses 16-byte stores and forwards. The lesson for the runtime is to keep `memset` of a small record away from code that reads it at once, since the C library's version uses 64-byte stores.
- **`split` is slow because of its search.** Half true. The old version found each separator by scanning an array of characters, which is fast, and paid for building that array and for building each piece through a per-character closure. The new search costs one runtime call per codepoint, which is why long lines gain less than short pieces and multibyte text gains nothing. A byte search in the runtime, in the style of `memchr`, would remove that cost; it is a new internal primitive on every engine and was not done.

## Limits

- The dispatch figures are whole-process counts, so they include start-up and list construction, as in the earlier report.
- The control after the revert shows the two binaries within 2% of each other in the minimum and 1% in the median, on a box that other work was using. Differences of that size in this report carry no information.
- The split table is one process per binary, not a median, and the JSON report's "before" figures are single earlier measurements. The direction is beyond the run-to-run spread seen in the three "after" runs; the percentages are approximate.
- The JSON report and its input are machine-local and cannot be reproduced from this directory.
- Nothing here was measured on macOS or on another CPU. The store-forwarding result is specific to this one.
