# Interpreter costs before and after the first instruction

Medaka took 158 ms to run a source client that calls one function from each of four libraries defining 128 functions apiece. A fresh process executing the same program's prepared bytecode took 7.5 ms. A separate recursive benchmark, timed inside the computation, took 253 ms in OCaml and 843 ms in Medaka.

## Starting a user program

| Functions defined in each of four libraries | Medaka source | Medaka prepared object | Source, million user instructions | Object, million user instructions |
|---|---:|---:|---:|---:|
| 1 | 66.66 ms | 7.78 ms | 263.33 | 20.68 |
| 128 | 157.59 ms | 7.52 ms | 705.23 | 20.68 |

Each library exports integer functions that add one. The client calls the first function in each library and prints four. The ordinary source route was `medaka run --engine=vm`. The prebuilt route used the private VM test worker to prepare the entry and object before measurement and execute them in another process. Preparing the larger object took 155 ms in the separate build step and produced 8,758 bytes. The two paths have different startup responsibilities. A persistent source-command cache would also need to determine whether the object is current.

The [OCaml library experiment](../2026-12-01-ocaml-user-libraries.o7vsg1re/REPORT.md) measured the intermediate case where a small client is still source and its four library implementations are compiled. With 128 functions per library, OCaml's source-module directive took 245 ms and its compiled-object directive took 42 ms. Those measurements used a separate CPU and cohort.

Reproduce the Medaka comparison with `taskset -c 4 python3 applications.py.txt INSTALL SCRATCH`. The installation used the `131de622d1` source, runtime and 59 fresh interfaces. The benchmark requires package linking and checks every exit status, stdout and stderr. It uses 15 fresh-process elapsed samples and seven separate instruction-count samples per arm in seeded random order, following one warmup, with the ordinary collector and warm filesystem caches. [Benchmark](applications.py.txt) · [Samples](applications.tsv)

## Executing a recursive function

| Median | OCaml bytecode | Medaka VM |
|---|---:|---:|
| Inside `fib 35` | 253.4 ms | 843.4 ms |
| User machine instructions per additional invocation | 117.00 | 423.00 |
| User cycles per additional invocation | 30.05 | 98.45 |
| Retired branches per additional invocation | 14.00 | 72.00 |
| Mispredicted branches per additional invocation | 0.045 | 0.317 |

Each program reads its argument at runtime, times the computation internally and prints its answer. Both returned 9,227,465. The counters cover each whole process. Subtracting the median for argument zero from the median for argument 35 removes the fixed startup cost to first order. Dividing by the 29,860,702 additional invocations counts the average work across base and recursive cases. The benchmark identifies a difference in execution cost. Isolating a single handler would require changing it and repeating the comparison.

Use Debian OCaml 5.3.0 and run `taskset -c 4 python3 recursion.py.txt INSTALL SOURCES SCRATCH`. SOURCES is the directory of the [earlier interpreter comparison](../2026-12-01-interpreter-startup-comparison.yuyE73/REPORT.md). The measured Medaka installation used the checked-library-body change on top of `d41751b2ff`. The benchmark used one warmup, then nine fresh processes per interpreter and input, with seeded random ordering and four Linux perf events scheduled for at least 98% of each sample. [Benchmark](recursion.py.txt) · [Samples](recursion.tsv)
