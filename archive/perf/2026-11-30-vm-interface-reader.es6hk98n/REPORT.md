# Reading saved stdlib interface lists

The four-import linked VM retired 14.9 million fewer user instructions when the S-expression reader tracked its open lists explicitly. Each completed child goes straight into its parent. The reader keeps the source text, byte block and byte length in one immutable input for the entire read.

## Four-import process

Both arms started from commit `5e3ab62c1`. The candidate changed only `compiler/support/sexp_value.mdk`. Each arm ran its own freshly built CLI and standard library. The fixture was `test/stage_count_fixtures/startup4.mdk`. Each process printed `hi`, parsed one module and typechecked one module.

| Engine | Parent instructions | Candidate instructions | Parent elapsed | Candidate elapsed |
|---|---:|---:|---:|---:|
| VM | 1,258,551,016 | 1,243,659,607 | 291.5 ms | 276.9 ms |
| Eval | 1,573,076,997 | 1,560,385,936 | 319.4 ms | 320.1 ms |

Run `./medaka run --engine vm test/stage_count_fixtures/startup4.mdk` and repeat with `--engine eval`. Set `MEDAKA_STRICT=1`, `MEDAKA_VM_LINK=require` and `GC_INITIAL_HEAP_SIZE=2147483648`. Pin both arms to one CPU and alternate their order. Elapsed times are medians of nine fresh processes. Five separate runs per arm supplied the median from `perf stat -e instructions:u`. Other builds shared this Linux x86-64 host. The four-import startup target remains 100 ms. [Individual measurements](samples.json)

## Reader controls

An isolated native reader decoded the interface files for string, io, list, path, fs, array, u8, bytes, regex, json and map. On these same eleven files, the original reader retired 187,205,526 instructions and allocated 49,614,416 bytes. The new reader retired 173,748,054 instructions and allocated 46,554,704 bytes.

A two-reader program enumerated every string of zero through five characters over the alphabet of parentheses, space, double quote, `a`, semicolon, `β`, backslash, newline and `t`. All 111,111 inputs agreed on the rendered tree or the error offset, path and explanation. The interface encoder and the cursor used to decode located syntax were unchanged in this experiment.
