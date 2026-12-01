# Fewer syntax-tree walks before VM execution

Combining adjacent desugaring passes saved 9.8–9.9 million user instructions when starting the installed four-import VM. Its elapsed time moved in opposite directions on two CPUs. The regex and TOML workloads also retired fewer instructions. The four-import goal remains under 100 ms. [Interpreter acceptance](../../../docs/design/INTERPRETER-DESIGN.md#9-acceptance)

| Workload | CPU | Median elapsed before → after | Median user instructions before → after |
|---|---:|---:|---:|
| Four imports | 6 | 176.22 → 178.84 ms | 882.55 → 872.77 M |
| Four imports | 9 | 201.87 → 198.69 ms | 882.57 → 872.70 M |
| Fibonacci at zero | 6 | 54.80 → 54.81 ms | 242.37 → 242.34 M |
| Fibonacci at zero | 9 | 61.68 → 61.91 ms | 242.37 → 242.33 M |
| Regex census | 9 | 187.14 → 186.75 ms | 1,029.70 → 1,021.94 M |
| TOML grouping | 9 | 179.48 → 179.80 ms | 1,128.79 → 1,121.51 M |

Build parent `0474b38737ef4e01eb5b22ce398ab96a35b838b6` and this change with `make medaka`. For each arm, copy the two binaries, runtime and stdlib into an installation directory, set `MEDAKA_ROOT` to it and run `medaka interface write --stdlib`. Each arm had 59 interface files. Run `medaka run --engine=vm` with strict freshness, default collector settings and an absolute fixture path. Alternate arms on the same CPU for 15 elapsed-time pairs and seven separate hardware-counter pairs. Each sample starts a fresh process. Four-import startup printed `hi`, parsed and typechecked one user module and reported linked user-only lowering. The survey ports ran with required linking and matched their expected stdout. The host was shared. [CPU 6](cpu6.tsv) · [CPU 9](cpu9.tsv) · [Survey samples](ports.tsv) · [Programs and arguments](../2026-11-30-linked-vm-acceptance.Ik3BNp/REPORT.md)

## Desugared trees

Record-pun recognition examines the fields as written. Container literals and do blocks then lower from the children up. A second walk recognizes an indexed assignment before rewriting its left-hand side and applies ordinary sugar to rewritten children. Desugaring and type elaboration use the same declaration traversal to reach test bodies, properties, method defaults and implementations.

Build the probe as a compiler entry in each checkout with the same host. Give the two probes the same ordered batches of paths so their binder counters start at the same ordinal. It parses located declarations and hashes the complete serialized lowered tree, which includes locations and binder IDs. Across every tracked Medaka input in the compiler, stdlib and tests plus seven small interactions, 7,282 successful parses had identical digests, 151 inputs failed to parse in both arms and one non-UTF-8 input failed to read with identical stderr. A native sibling test also distinguishes a written record pun from a do block that reduces to the same bare name. [Probe](probe.mdk.txt) · [Corpus totals and digests](corpus.tsv)

Allocation snapshots around desugaring the eleven startup dependencies totaled 9,271,392 bytes before and 6,358,544 after. Across 437 compiler source files they totaled 272,674,016 and 184,243,344 bytes. The corpus totals sum the allocation counters from batches and can vary with allocator granularity.
