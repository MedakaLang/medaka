# Clause runs and method collisions in name resolution

The resolver now checks clause adjacency using the previous declaration position for each name. Both resolver entry points use the method/value collisions already recorded when constructing the module scope. Every declaration and body still goes through resolution. On the four-import VM workload this saved 1,034,560 bytes inside the resolver and about four million instructions across the installed command. The elapsed medians were within one millisecond of the parent on both cores.

## Resolver measurements

Compare against commit `0474b38737ef4e01eb5b22ce398ab96a35b838b6`. Copy the [entry](probe.mdk.txt) into each checkout’s `compiler/entries/` directory under the name `measure_resolver_inputs_test.mdk` and build it with `medaka build`. Give the executable the entry directory, entry path and stdlib path. The probe counts allocations and time around `resolveGraph`. The user instruction counter covers the process, including loading and desugaring. Each arm ran seven times with a 256 MiB initial heap. Generated inputs define N distinct identity functions followed by `main = fun0 5`. [Stage samples](samples.tsv)

| Input | Bytes allocated by resolver, parent → change | Process instructions, millions, parent → change |
|---|---:|---:|
| Four imports | 18,068,880 → 17,034,320 | 414.59 → 409.69 |
| 1,000 functions | 8,346,000 → 6,908,608 | 125.54 → 118.80 |
| 4,000 functions | 34,025,296 → 27,116,912 | 318.52 → 285.85 |

The two probes emitted byte-identical ordered resolver results, including the module id and source span of each error, on 133 inputs from the resolver and multi-module fixtures. One other fixture failed to load identically on both arms. A focused test checks the order of three reopened bindings in one declaration group across a transparent signature. [Comparison](agreement.tsv)

## Installed VM

Build both binaries with their matching emitter, runtime and stdlib. Place each in its own installation without a compiler source directory and run `medaka interface write --stdlib`. Fresh processes alternated arms, pinned to the same core, using ordinary collector settings and `MEDAKA_STRICT=1`. Each arm printed the expected output and used the linked VM, lowering only user code. The stage counters agreed on both arms. Medians use 15 clock pairs and seven separate hardware-counter pairs. [Core 6](cpu6.tsv) · [Core 9](cpu9.tsv)

| Core and input | Elapsed, ms | User instructions, millions |
|---|---:|---:|
| 6, four imports | 200.47 → 199.55 | 882.60 → 878.56 |
| 9, four imports | 212.98 → 213.02 | 882.59 → 878.57 |
| 6, Fibonacci at zero | 63.55 → 63.54 | 242.28 → 242.37 |
| 9, Fibonacci at zero | 64.79 → 66.04 | 242.28 → 242.38 |

Run the four-import case with `medaka run --engine=vm test/stage_count_fixtures/startup4.mdk` using an absolute fixture path. It prints `hi`, parses and typechecks one module, and imports fs, regex, json and map. The larger source cases exercise the resolver independently of the VM's standard-library startup path.
