# VM field reads and constructor branches

Both trials reduced the number of instructions spent inside the VM on the 137-case SQL parser. In the installed CLI, the field-read change increased the cost of generic arithmetic on both CPUs. Combining a constructor test and its branch did not speed up the standalone SQL parser on either CPU. We kept both changes experimental.

| Workload and boundary | Parent | Field read | Constructor branch |
|---|---:|---:|---:|
| SQL parser, millions of instructions inside the VM | 2,231.30 | 2,083.62 | 2,136.44 |
| Generic Fibonacci 20, millions inside the VM | 210.07 | 221.99 | 212.39 |
| SQL parser, standalone median ms, CPU 8 | 173.43 / 160.09 | 163.06 | 165.74 |
| SQL parser, standalone median ms, CPU 10 | 163.93 / 161.36 | 155.70 | 163.18 |
| Generic Fibonacci 25, installed median ms, CPU 8 / 10 | 208 / 217 | 230 / 228 | |
| SQL parser, installed median ms, CPU 8 / 10 | 1,172 / 1,313 | 1,191 / 1,303 | |

Each standalone wall-time experiment had its own interleaved parent. Those two parent times appear in field/branch order. Each comparison took nine shuffled rounds per workload on the same core. Callgrind counted only `mdk_vm_run`. The installed CLI included loading, checking, lowering and execution. Hardware counters for the installed SQL run fell from 7.09 to 6.91 billion instructions, while generic Fibonacci rose from 2.66 to 2.78 billion. Four-import startup stayed at 623 million. [Instruction counts](runtime-instructions.tsv) · [Installed CPU 8](installed-field-cpu8.tsv) · [Installed CPU 10](installed-field-cpu10.tsv) · [Standalone field timings on CPU 8](field-cpu8.tsv) and [CPU 10](field-cpu10.tsv) · [Standalone branch timings on CPU 8](branch-cpu8.tsv) and [CPU 10](branch-cpu10.tsv)

The field change checks the extent of the constructor allocation once when projecting a field. It still checks that the complete claimed constructor fits in that allocation. The independent matrix exercises 960 combinations of value, field index, and extent on both arms at two optimization levels and with the collector's interior-pointer option on and off. Removing the complete-extent check broke the regression test. The SQL parser and static-cell tests ran under Memcheck with no reported memory-access errors. [Field patch](field.patch.txt) · [Matrix](vm-field-matrix.c.txt) · [Driver](vm-field-matrix.py.txt)

The branch trial lets the loader recognize a slot load followed by a constructor test and branch. GHCi likewise combines a constructor comparison with a conditional branch in its bytecode interpreter. The Medaka loader retains all original instruction offsets, and the interpreter falls back to the original instructions when a step or stack limit could become observable. The standalone parser executed this sequence 1,124,261 times. Neither Fibonacci workload executed it. The parent and trial agreed on 64,512 combinations across 48 programs, including jumps into the sequence. Dropping the extra instruction charge changed results on 16 of the 48 programs. [GHC interpreter](https://github.com/ghc/ghc/blob/master/rts/Interpreter.c) · [Branch patch](tag-branch.patch.txt) · [Matrix](vm-tag-branch-matrix.c.txt) · [Object builder](vm_tag_branch_object.py.txt) · [Driver](vm-tag-branch-matrix.py.txt)

## Reproduction

Use `git apply --unidiff-zero` to apply each patch separately to a checkout of `9c443e671e6216703158894d38ba3d7038904ddf`. The field trial was built on its source parent `2dc76e603c5362af47ee9b853b61141ba48718a4`. For installed measurements build and install each CLI with its stdlib interfaces. Run `taskset -c 8 python3 vm-registry-installed.py.txt PARENT_INSTALL TRIAL_INSTALL CHECKOUT SCRATCH`, then repeat on CPU 10. The driver checks the output and linked route, times nine rounds and takes three hardware-counter and allocation samples. [Installed benchmark](vm-registry-installed.py.txt) · [Parent runtime measurements](../2026-12-03-vm-callable-headers.JKEfdESD/REPORT.md)

For the correctness matrices, copy the five matrix and object-builder files above into a scratch directory with their final `.txt` suffix removed. Run `python3 vm-field-matrix.py PARENT_CHECKOUT FIELD_CHECKOUT SCRATCH` and `python3 vm-tag-branch-matrix.py PARENT_CHECKOUT/runtime BRANCH_CHECKOUT/runtime SCRATCH`. Both require clang-21 and Boehm GC development headers.
