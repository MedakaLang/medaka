# Installed default VM on the survey ports and PDS repository

The packaged default-switch draft produced the expected results across the application checks. It missed both short-command performance targets. Four imports took 159 ms with a fixed initial GC heap and 186 ms with the normal heap settings. The acceptance target is under 100 ms. Fibonacci 25 took 20.8 times native under the fixed-heap protocol and 21.3 times native under ordinary settings. The target is at most ten times native. [Acceptance criteria](../../../docs/design/INTERPRETER-DESIGN.md#9-acceptance)

## Public command

The measurements use `medaka run FILE [ARGS...]` on revision `bc85c23715a48970a0944254b00b25e0e99232da`. The freshly linked release contains 60 stdlib interfaces. Its installed executable has SHA-256 `3665acb362537e144cb64d8d73636e7df83b34ab5f7e884798cf4d1fc3ecbe4a`. The comparison release uses revision `0f53298ece21d92d58f792e0d36cb6e9c27b8862` and SHA-256 `1bb5affa75e991b377d083f1eb6442efd735880bcc13210ddc58a01307d194e7`. Each executable loaded its own installed runtime and stdlib. Route reports confirmed native library calls, zero bytecode library frames and bytecode lowering of the user program. [Draft merge request](https://gitlab.com/medakalang/medaka/-/merge_requests/211)

| Fixed initial heap, CPU 10 | VM | Reference | Criterion |
|---|---:|---:|---|
| Regex census | 189.50 ms | 24.01 ms Python | 7.89×, passes |
| TOML grouping | 219.89 ms | 38.68 ms Python | 5.68×, passes |
| Four-import startup | 159.26 ms | | <100 ms, open |
| Fibonacci 25 | 58.76 ms | 2.82 ms native | ≤10×, open |
| Reverse one million strings | 235.03 ms | | Exact output |
| Walk 100,000 files | 290.71 ms | | Exact count |

Timings include a fresh process, loading, checking, linking and execution. Each short workload uses the minimum of the first three runs after warmup. The two large inputs ran once each. Native compilation and fixture generation were outside the timed interval. The fixed-heap runs used `GC_INITIAL_HEAP_SIZE=2147483648`. The comparison used ordinary initial-heap and collector settings on CPU 8. The machine was shared. [Original protocol and fixture sources](../2026-12-02-linked-run-acceptance.xm1fvRlY/REPORT.md) · [Fixed-heap samples](fixed-heap.tsv) · [Paired measurement driver](paired.py.txt)

| Ordinary heap, median of seven fresh processes | Previous draft | Refreshed draft |
|---|---:|---:|
| Four imports | 172.78 ms | 189.10 ms |
| Fibonacci 0 | 64.72 ms | 66.34 ms |
| Fibonacci 25 | 68.90 ms | 68.02 ms |
| Fibonacci 25 native | 3.93 ms | 3.81 ms |
| Fibonacci 35 | 732.42 ms | 728.13 ms |
| Fibonacci 35 native | 49.87 ms | 48.10 ms |

The zero-input and 25-input Fibonacci commands have nearly the same elapsed time on the refreshed draft. CPU availability and collector settings affect latency. On one CPU, using one marker thread reduced median four-import time from 166 to 162 ms. With all CPUs available, it reduced the median from 177 to 166 ms and increased the SQL parser median from 1.07 to 1.25 s. [Paired samples](paired.tsv) · [Affinity controls](affinity.tsv) · [Affinity driver](affinity.py.txt)

## Application results

The million-byte parser, SQLite aggregate, 137 SQL parser checks, gzip byte comparison and compiler typechecker probe passed. PDS passed the tree vectors and 100- and 1,000-record insertions against native results. The HTTP protocol and read-route commands matched their independently specified transcripts, including 81 read-route cases. The did:key command passed 16 official rows and rejected all 14 named malformed inputs. The native-only SQLite3 demo returned its expected foreign-call diagnostic before creating a database. [PDS tree results](pds-tree.tsv) · [Transcript checks](transcripts.py.txt)

The full PDS repository transcript matched the compiled result byte for byte, including all 15 official create, update, delete and export checks and all 19 named rejection cases. The representative set also matched. Five ordinary fresh processes per arm gave a median 13.609 s for the full VM command and 0.052 s for the already-built native command. The representative medians were 6.341 s and 0.022 s. These workloads include source preparation on the VM. They are additional application measurements outside the published short-command acceptance criteria. [Transcript hashes and route proofs](repositories.tsv) · [Validation driver](repositories.py.txt) · [Paired costs](repository-cost.tsv) · [Cost driver](repository-cost.py.txt)

On one phase-instrumented full run, loading took 0.19 s, checking 1.01 s and the remaining evaluation phase 12.52 s. That last phase includes bytecode preparation as well as execution. A separate hardware profile of the same installed command placed 85% of sampled user cycles under `mdk_vm_run`. The numerical binary-operation handler accounted for 19% inclusive and `GC_base` for 13% exclusive. Costs in an enclosing function overlap with its callees. This workload motivates measuring numerical boxing and validation in addition to fresh-command startup.

## Comparison with the current tree evaluator

Both engines ran from the same package on CPU 9 with the default collector. Five measured fresh processes followed a warmup. The median for four imports was 160 ms on the VM and 216 ms on the tree evaluator. For Fibonacci 0 the medians were 54 and 42 ms, and for Fibonacci 25 they were 60 and 361 ms. Each completed run matched the expected output. The representative PDS repository transcript took a median 6.53 s across three VM runs. Its tree-evaluator run reached the 120 s cutoff with no completed transcript, so there is no elapsed-time estimate for that engine. [Samples](tree-walker.tsv) · [Comparison driver](tree-walker.py.txt)

## Cross-engine CI

All three engine comparison partitions passed on this head. The separate in-language suite failed one of 56 bytecode VM tests at `-O2`. After releasing a program, the dictionary lifetime test still observed its method child through a weak link. The release rehearsal is held on that result. The proposed isolated-process test receives independent CI on !263. [Partitions 1 and 2](https://gitlab.com/medakalang/medaka/-/jobs/18633424790) · [Partition 3](https://gitlab.com/medakalang/medaka/-/jobs/18633424783) · [Failing lifetime test](https://gitlab.com/medakalang/medaka/-/jobs/18633424792) · [Lifetime fixture change](https://gitlab.com/medakalang/medaka/-/merge_requests/263)
