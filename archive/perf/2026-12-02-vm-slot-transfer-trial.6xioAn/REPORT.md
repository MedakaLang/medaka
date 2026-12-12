# Combining slot transfers in the VM dispatch loop

We rejected this prototype. Combining a slot load with a store or return, alongside direct entry into a reserved callee frame, made Fibonacci 14.6–16.3% faster but a direct list walk 18.8–20.8% slower. Both effects repeated on two pinned CPUs. The 28,224 input and execution-limit comparisons agreed on values, faults, steps and peaks.

The base was `1b86125e6230eb84e088b7fc92f4de3c104f13d8`. The prototype diff applies on that base. Each arm ran its own rebuilt public CLI and required the linked stdlib package. Workloads, inputs, repeat counts and counter method match the named-field experiment. [Prototype](prototype.diff.txt) · [Benchmark method and fixtures](../2026-12-02-vm-pattern-field-slots.zKFKWb/REPORT.md)

| Kernel | CPU 8 time change | CPU 10 time change | Incremental instructions change |
|---|---:|---:|---:|
| Direct list walk, 100,000 elements | +20.83% | +18.75% | −1.24% |
| Construct and sum, 100,000 elements | −6.23% | +10.67% | −1.70% |
| Linked fold, 100,000 elements | +7.32% | −2.03% | +0.81% |
| Fibonacci 30 | −16.25% | −14.59% | −5.51% |

Every public sample checked the numeric answer, diagnostic output and linked execution route. The results describe the two changes together. [CPU 8 samples](cpu8.tsv) · [CPU 10 samples](cpu10.tsv) · [Instruction counts](instructions.tsv)
