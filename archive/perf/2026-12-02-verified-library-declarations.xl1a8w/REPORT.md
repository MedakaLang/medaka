# Reusing a verified library's declaration checks

The linked VM saved 16.6 million user instructions (2.34%) on four-import startup by reusing the resolver's import-independent declaration checks for verified stdlib modules. The median time fell from 199.4 to 195.8 ms on this run. The measured improvement covers a small fraction of the remaining startup budget. A program with no imports executed almost exactly the same number of instructions on both builds.

| Installed command | Parent median ms | Candidate median ms | Parent million instructions | Candidate million instructions |
|---|---:|---:|---:|---:|
| Four-import startup | 199.44 | 195.85 | 710.32 | 693.71 |
| Regex survey | 206.65 | 205.12 | 870.05 | 859.46 |
| TOML survey | 248.80 | 233.32 | 998.04 | 989.01 |
| Fibonacci 25 | 74.23 | 77.59 | 338.12 | 338.14 |

Both installed compilers executed all four programs with the expected output and empty stderr. Compare the instruction counts when interpreting small elapsed differences on this shared machine. These are development builds and paired medians. The [release acceptance measurements](../2026-12-02-default-run-acceptance.cnRuXc8n/REPORT.md) use a different timing protocol. [Raw pairs](paired.tsv)

The four-import program allocated 170,910,816 bytes up to entering its main expression on the parent and 166,944,208 on the candidate. A no-import program allocated 53,819,296 and 53,823,872 bytes respectively. Each figure was identical across five fresh processes. The probes replaced the main expression in either import graph with `println (floatToString (allocBytes ()))`. [Allocation samples](allocation.tsv)

## Reproduce

Build revision `0385d071a126af07c3c04d6d0d07a61d832510ba` and that revision with the resolver change in this report. For each installation copy its CLI, emitter, runtime and stdlib outside the source checkout. Generate the 59 interfaces with `medaka interface write --stdlib` and verify that the startup program produces `path=linked` and `lowered=user` in the link report.

Run `taskset -c 9 python3 paired.py.txt PARENT_INSTALL CANDIDATE_INSTALL CHECKOUT SCRATCH` with the [existing paired harness](../2026-12-02-default-run-acceptance.cnRuXc8n/paired.py.txt). It shuffles both arms and workloads across two warmups, 21 elapsed and seven hardware-counter rounds with a 2 GiB initial GC heap. The allocation probes used the same heap, strict freshness and required linking on CPU 6.

Both installations ran the same five controls through the evaluator and the VM. They accepted a valid import, rejected an orphan signature in the entry and in a project dependency, rejected a missing export from a verified library, and rejected an orphan signature appended to the installed library source after generating its interface.
