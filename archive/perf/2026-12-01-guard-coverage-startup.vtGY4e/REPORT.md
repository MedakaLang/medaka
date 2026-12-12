# Guard coverage during VM startup

A function with one unguarded clause whose parameters are all variables or wildcards accepts every argument. The raw-tree warning pass can decide its coverage without constructing a pattern matrix. The pass continues into local functions. Records, constructors, guards and multi-clause groups still use the existing matrix. The constructor lookup tables now share a single pass selecting the data and newtype declarations that can contribute entries, preserving their source order.

## Pass measurements

The probe builds on revision `39097f1485` and on each change in sequence. It parses the same files and counts bytes allocated while checking guard coverage. The hardware counter covers the whole process, including parsing. The figures below are medians of seven rounds. The constructor filter saves instructions even in the two-clause case. Its intermediate list adds 8 KiB for the library inputs. [Probe](guard-probe.mdk.txt), [single-clause measurements](single-clause.tsv), [constructor-filter measurements](constructor-filter.tsv)

| Input | Baseline MB | Single-clause MB | Both MB | Baseline million instructions | Single-clause million instructions | Both million instructions |
|---|---:|---:|---:|---:|---:|---:|
| Eleven startup libraries | 3.27 | 2.60 | 2.61 | 283.9 | 281.5 | 279.3 |
| 2,048 unconditional definitions | 6.35 | 3.66 | 3.66 | 144.3 | 134.5 | 133.8 |
| 512 two-clause definitions | 2.20 | 2.20 | 2.20 | 83.1 | 83.1 | 82.7 |

## Diagnostic agreement

The probes agreed on 7,433 inputs across the compiler, stdlib, test fixtures and six programs exercising guards, local clauses, records and scale. On the 7,284 parsed inputs they emitted identical ordered warnings, including codes, text and spans. Another 148 inputs failed parsing in both arms. One invalid UTF-8 input produced identical process status and stderr. To repeat the run, build the probe as a compiler entry in each checkout and run `python3 compare.py.txt BASE_CHECKOUT BASE_PROBE CANDIDATE_PROBE`. The two native regression cases require a missing constructor warning for a partial record pattern and a missing Boolean case in a local function under a total outer clause. [Comparison runner](compare.py.txt), [corpus counts](agreement.tsv)

## Installed VM

Two installations built with the same toolchain generated their own 59 fresh interfaces. The four-import fixture printed `hi`, linked against the package, lowered only user code, and parsed and typechecked one module in both arms. On CPU 6 the median fell from 882.44 to 875.43 million user instructions across seven alternating rounds. The zero-recursion control fell from 242.36 to 242.03 million. Fifteen elapsed-time rounds on the busy shared host gave 470 and 448 ms for four imports. CPU contention makes the size of the elapsed-time change uncertain. Peak RSS stayed within 1 MiB. [Installed samples](installed.tsv)

Two more programs ran with their fixture arguments and matched their expected output. On CPU 9, median instructions fell from 1,029.53 to 1,025.51 million on port 02 and from 1,128.09 to 1,124.21 million on port 04. Elapsed medians increased from 416 to 430 ms and from 500 to 602 ms in this cohort. The installed measurements support a modest instruction saving across these workloads. Wall time varied in both directions. [Port samples](ports.tsv)
