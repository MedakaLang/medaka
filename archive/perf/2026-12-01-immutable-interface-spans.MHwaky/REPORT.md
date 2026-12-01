# Sharing immutable syntax while reading module interfaces

Keep the existing reader. Caching repeated S-expression lists saved 5.80 MB when decoding the eleven library interfaces in isolation. Fresh installed VM processes retired 70 million more instructions and took 8–10 ms longer on the four-import program. Both cores showed the regression.

The prototype keeps up to 512 lists per parse, only for inputs at least 4 KiB. Four bytes pick a slot, and all bytes must match before the reader reuses a list of 11–128 bytes. Only the immutable syntax is shared. Each occurrence still passes through the typed decoder, which owns its inference cells. The file format stays the same. [Reader and tests](reader.diff.txt) · [Repeated subtree sizes](coverage.txt)

## Isolated decode

On `0474b38737ef4e01eb5b22ce398ab96a35b838b6`, build the [native probe](decoder.mdk.txt) as a compiler entry in the parent and in a disposable checkout with the reader patch. Pass the eleven module files for string, io, list, path, fs, array, u8, bytes, regex, json and map in that order. Compare seven alternating fresh processes on one CPU with a 256 MiB initial heap. The probe brackets allocation around decoding. User instructions and cycles cover the process. [Raw samples](decoder.tsv)

| Input | Allocation | Instructions | Cycles |
|---|---:|---:|---:|
| Typed interfaces | 42.92 → 37.13 MB | 127.86 → 118.70 M | 49.92 → 44.80 M |
| Saved raw syntax | 10.84 → 10.84 MB | 66.45 → 66.45 M | 20.58 → 20.58 M |

For a further 116 complete interface sections both typed readers produced the same 3,745,327 bytes on re-encoding (SHA-256 `dd52e0f655e07acf6738c19599ac4496e44cdee5519c15b672dd877cf230696e`). They also returned identical diagnostics on 622 malformed fields, including 423 distinct diagnostics. A general reader comparison returned the same canonical output for 450 valid inputs and the same offsets and messages for 750 malformed inputs. Inputs included the 4 KiB threshold, matching prefixes, escaped quotes, Unicode and truncated lists.

## Installed VM

Build and install each arm separately with its emitter, runtime and stdlib. Run `medaka interface write --stdlib` and check for 59 generated interfaces. Run `medaka run --engine=vm` against `test/stage_count_fixtures/startup4.mdk` with strict source checking, ordinary collector settings and a warm filesystem cache. Both arms parsed and typechecked one module, lowered only user code, and printed `hi`. Elapsed medians use 15 alternating pairs per core. Instructions use seven separate counter pairs. [Core 6](cpu6.tsv) · [Core 9](cpu9.tsv)

| Input | Core | Elapsed | User instructions |
|---|---:|---:|---:|
| Four imports | 6 | 229.08 → 239.25 ms | 882.58 → 953.03 M |
| Four imports | 9 | 217.80 → 225.93 ms | 882.59 → 952.91 M |
| Fibonacci at zero | 6 | 70.14 → 70.05 ms | 242.37 → 242.93 M |
| Fibonacci at zero | 9 | 68.14 → 68.54 ms | 242.37 → 242.93 M |

The result rejects this cache for the production VM. The control changed by under a millisecond on both cores. These counters do not isolate the cause of the additional work in the four-import process.
