# Building interface error paths on demand

The four-import linked VM showed no elapsed-time gain in either set of 15 alternating pairs. Keep the existing decoder. Constructing the full path only after a nested field failed saved 4,945,888 bytes while decoding eleven library interfaces, but the complete command retired only 0.26% fewer user instructions. [Experimental change](reader.diff.txt)

| Input and CPU | Median elapsed before → after | Median instructions before → after |
|---|---:|---:|
| Four imports, CPU 6 | 131.99 → 136.16 ms | 882.54 → 880.23 M |
| Four imports, CPU 9 | 188.22 → 190.19 ms | 882.57 → 880.24 M |
| Fibonacci at zero, CPU 6 | 38.97 → 37.39 ms | 242.36 → 241.27 M |
| Fibonacci at zero, CPU 9 | 60.32 → 59.04 ms | 242.37 → 241.28 M |

Build two copies of GitLab main at `0474b38737ef4e01eb5b22ce398ab96a35b838b6` with `make medaka`, applying the patch to one with `git apply --unidiff-zero`. In each installed layout place the binaries beside their own runtime and stdlib, set `MEDAKA_ROOT` to the installation and run `medaka interface write --stdlib`. Each installation had 59 interfaces. Run `medaka run --engine=vm test/stage_count_fixtures/startup4.mdk` with the fixture's absolute path and strict freshness. Use default collector settings and a fresh process for every sample. Each arm printed `hi`, parsed and checked one user module and reported linked user-only lowering. Repeat with the Fibonacci source from the linked VM acceptance report and argument zero. Counter runs used seven alternating pairs per CPU, separate from wall measurements. [CPU 6](cpu6.tsv) · [CPU 9](cpu9.tsv) · [Fibonacci workload](../2026-11-30-linked-vm-acceptance.Ik3BNp/REPORT.md)

Build the reader as a compiler entry in each checkout. Give it the installed interface files for string, io, list, path, fs, array, u8, bytes, regex, json and map in that order. Pin CPU 6 and a 256 MiB initial heap. Across seven alternating pairs, median user instructions fell from 127.84 M to 119.86 M. Allocation fell from 42,924,176 to 37,978,288 bytes. Arm 1 is the parent and arm 0 the experiment. [Probe](reader.mdk.txt) · [Samples](reader.tsv)

Both decoders produced identical canonical bytes across 116 sections and identical error messages and paths for 622 malformed fields, including nested function and quantifier fields. The native interface codec, codec properties, module-file and VM runner tests passed (24, 12, 19 and 81 cases). [Round-trip probe](roundtrip.mdk.txt) · [Comparison digests](agreement.txt)
