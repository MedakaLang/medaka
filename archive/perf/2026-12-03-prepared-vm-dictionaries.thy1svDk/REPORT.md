# Reusing immutable dictionaries in the bytecode VM

A 4 KiB dynamic DEFLATE block constructed 115,003 typeclass dictionaries. Preparing closed dictionaries during linking reduced that to 54 allocations, including the ones made during preparation. For generic Fibonacci, the larger cost was looking up methods. The control made five dictionaries and performed 1,092,532 layout checks. The candidate answered all of those checks by exact pointer identity in the instrumented run. [Allocation and lookup counts](allocations.tsv)

The control is `ef0a924252971fbe59c6d9ef7ffc6465cb4b98cc`. The candidate is `24336c6e88e23fcffb8c3ec4f58b4d87ab319a9a`. The loader prepares at most one value per template with zero or one known witness. At a control-flow join, the incoming witness determines whether the construction can reuse that value. A small index of prepared values speeds up dictionary validation and field access. It adds 256 bytes per program. On x86-64, template metadata grows from 64 to 88 bytes. The interpreter retains the same bytecode operations, instruction limits and stack accounting.

## Installed CLI

Each row shows the median of seven fresh linked VM processes per arm and CPU. The instruction column shows the change in median whole-process user instructions from three additional runs. Both installed trees contained 60 compiled interfaces. [Installed samples](installed.tsv)

| Program | CPU 8, control → candidate (ms) | CPU 10, control → candidate (ms) | User instructions |
|---|---:|---:|---:|
| 64 KiB dynamic gzip | 1,196 → 1,051 | 1,343 → 1,263 | −9.2% |
| 64 KiB stored gzip | 738 → 722 | 754 → 800 | −4.4% |
| Generic Fibonacci 25 | 242 → 203 | 259 → 229 | −18.4% |
| Typed Fibonacci 25 | 77 → 74 | 80 → 103 | −0.2% |
| SQL parser, 137 cases | 1,476 → 1,441 | 1,474 → 1,533 | −0.02% |
| Four imports | 193 → 195 | 204 → 197 | −0.1% |
| Regex | 219 → 212 | 218 → 224 | −0.02% |
| TOML | 226 → 241 | 242 → 302 | −0.06% |

Dynamic gzip and generic Fibonacci ran faster on both CPUs. A 25-pair repeat for the shorter commands put typed Fibonacci at 84 → 80 ms and 77 → 77 ms. TOML took 269 → 286 ms and 248 → 247 ms. Four imports took 224 → 230 ms and 203 → 201 ms. The repeated CPU 8 TOML slowdown is a cost to keep visible. These runs give no consistent startup improvement. [Short-program repeat](short-repeat.tsv) · [Checkout measurements](checkout.tsv)

In a separate 13-pair repeat on CPUs 7 and 9 with one GC marker, TOML used 3.4% and 0.9% more user cycles. Four imports changed by +0.02% and −0.5%. These runs used Linux perf with user cycles, instructions, branch misses, cache misses and minor faults collected together. [Hardware counters](short-counters.tsv)

Callgrind isolated execution inside `mdk_vm_run`. Generic Fibonacci fell from 2,559 to 2,047 million instructions. The typed version used 95.2 million on both arms. With 4 KiB inputs, stored-block gzip fell from 215.3 to 192.4 million and dynamic-block gzip from 631.1 to 555.4 million. The outputs were checked byte for byte. [Execution samples](installed.tsv)

## Reproduction and checks

Build each revision with `make medaka`, package it with `sh scripts/make_dist.sh OUTPUT`, and extract the two archives into separate directories. Run the following on Linux with two available CPU IDs. Supply the control checkout for SOURCE. The first run uses Callgrind and Linux perf. Each pair launches one process per arm on identical inputs, in seeded random order. Wall samples use the ordinary collector settings. Instruction samples use one GC marker. [Benchmark driver](measure.py.txt)

```sh
python3 measure.py.txt SOURCE CONTROL_INSTALL CANDIDATE_INSTALL OUTPUT 8 10
python3 measure.py.txt SOURCE CONTROL_INSTALL CANDIDATE_INSTALL REPEAT_OUTPUT 8 10 --repeat
```

The measured checkout builds used Debian clang 21.1.8, the repository's ThinLTO configuration and a statically linked Boehm collector. The control binary SHA-256 was `7c9880308f1c4f9b57a56fe9ab804e744f71459d1cfd056ef50c21071930b010`. The candidate was built before committing the measured source and had SHA-256 `3a0d03cb7cce3eed25f52a39abe9b272956f7a11a64abe624ffff0ed9d5e1996`. Each proof run required user-only lowering, the linked execution route and zero bytecode library frames.

The separate allocation experiment linked both runtimes with the same CLI and package objects from the installed-library experiment. The counts include each dictionary's private prefix and header and exclude allocator rounding. To collect the counters in a fresh source checkout, run `python3 count.py.txt CHECKOUT`, rebuild, and set `VM_DICT_STATS` to an output file for one process at a time. The prepared-layout hit count can vary with address layout. [Counter instrumentation](count.py.txt) · [Installed-library experiment](../2026-12-03-installed-library-environment.0jteqh2r/REPORT.md)

The normal CLI passed the million-byte parser, SQLite aggregate, 137-case SQL probe, gzip decoder and self-hosted typechecker. The 56 bytecode tests and 12 VM parity tests passed. A limit sweep compared 1,728 combinations of witness, instruction budget, word budget and frame budget across the two runtimes. Values, fault locations, steps and peaks agreed. Removing either exact identity comparison made the branch regression fail in both collector modes. Memcheck found zero address errors in the isolated join test with undefined-value checks disabled. With forced GC and arbitrary interior pointers enabled, both arms reported the same collector stack scan during `GC_gcollect`.
