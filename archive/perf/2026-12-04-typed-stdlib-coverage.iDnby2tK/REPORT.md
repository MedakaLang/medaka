# Typed startup data across the installed standard library

The compiler can construct the checked module interfaces for all 59 shipped modules directly in Medaka. Both target profiles for every module round-tripped through the ordinary encoder. Four imports took 145 ms with this path and 183 ms with the ordinary reader in the same executable. Expanding the catalog from twelve modules to 59 added 11.8 MB to the experimental executable. The two PDS workloads showed little benefit from this expansion. These results favor keeping the compact data representation for full-library work. [Previous build-time producer](../2026-12-04-typed-library-producer.59YHKqKx/REPORT.md) · [Startup target](../../../docs/design/INTERPRETER-DESIGN.md#9-acceptance)

## Whole source commands

The experiment used the installed compiler and library at `a974364e88381eb34dc62271873993b2e5662e20`. Both arms below used the same monolithic x86-64 executable, clang 21, ordinary heap settings and fresh processes. The controls checked program output and a link receipt with zero library frames. The sampling harness verified full and representative PDS output against native transcripts. A trace warmup recorded the modules supplied by the catalog. The table gives medians of five shuffled CPU 8 rounds after warmup. [Workload samples and module traces](workloads.tsv) · [Driver](workloads.py.txt)

| Workload | Ordinary reader, ms | Typed catalog, ms |
|---|---:|---:|
| Four imports | 183.79 | 142.31 |
| Regex census | 199.61 | 174.78 |
| TOML grouping | 203.99 | 202.14 |
| Fibonacci 25 | 69.16 | 73.74 |
| SQL parser probe | 1,359.58 | 1,311.22 |
| PDS representative | 5,248.65 | 5,457.17 |
| PDS full | 10,577.45 | 10,523.46 |

Four imports used twelve prepared modules. PDS used thirty and Fibonacci used zero. A second four-import input, with a new top-level declaration, ran in a median 183.47 ms and 145.17 ms over nine CPU 4 rounds. Five CPU 6 counter rounds with one GC marker gave 832.07 million and 603.81 million retired user instructions, a 27.4% reduction. The no-import control used 266.24 million and 266.25 million instructions. The executable SHA-256 was `bf0c12ef129d93aa42baf37f2a1b1038438b6221d4ea9cbdd8ce37fe13c919a2`. [Counter samples](all-counters.tsv) · [Short commands](all-wall.tsv)

## Coverage and cost

Each module has one typed constructor function. The generator aligns the two profiles structurally, renumbers mutable cells per section and uses a profile argument where values differ. Two independent calls produce independent mutable cells. The ordinary codec verifies the complete section digest before the reader selects a constructor function by module and digest. The decoded section must still pass the ordinary target join check. A valid section with a different spelling used the ordinary reader for that module. A damaged interface also affected its dependent. Both target profiles, restoration and an unrelated program passed the installed controls. [Verified codec](verified-codec.patch.txt) · [Controls](all-controls.tsv) · [Section generator](generate.py.txt)

| Coverage and selection | Monolithic executable bytes | Four imports, M instructions off/on |
|---|---:|---:|
| 12 modules, separate profile functions and text keys | 29,698,416 | 827.26 / 600.17 |
| 12 modules, shared profile functions and text keys | 28,485,776 | 826.83 / 598.68 |
| 12 modules, shared profile functions and verified digest keys | 27,199,368 | 826.87 / 598.61 |
| 59 modules, shared profile functions and verified digest keys | 38,986,648 | 832.07 / 603.81 |

The full catalog adds 2,839,654 bytes of generated source. The build regenerated all 59 files byte-for-byte, and all 118 re-encoded sections matched the ordinary reader. These sizes apply to executables built by the same monolithic harness. The previous report separately measures a release-partitioned executable that uses compact records for syntax, prelude, package and module facts. [Per-module sizes](coverage.tsv) · [Round-trip modules](roundtrip.txt) · [Shared-profile counters](joined-counters.tsv) · [Digest-key counters](digest-counters.tsv)

## Reproduction on Linux x86-64

Use the previous report to produce the installation, logical values and ordinary runtime objects at the pinned revision. Set SRC, DIST, GENERATED and OBJECTS to those absolute paths. Set OUT to a fresh directory, REPORT to this report and PRIOR to the build-time producer report. The build driver checks the CLI, compares both profiles for all modules, checks mutable identity and links the experimental CLI. Its generator uses Python 3.12 or later. [Build driver](build.py.txt) · [Generated lookup](prepared_module_facts.mdk.txt)

~~~sh
python3 "$REPORT/build.py.txt" "$SRC" "$DIST" "$GENERATED" "$OBJECTS" "$OUT"
taskset -c 4 python3 "$PRIOR/factory-trial.py.txt" "$OUT" "$SRC" "$DIST" "$OUT/medaka"
taskset -c 6 python3 "$PRIOR/factory-counts.py.txt" "$OUT" "$OUT/medaka"
taskset -c 8 python3 "$REPORT/workloads.py.txt" "$SRC" "$DIST" "$OUT/medaka" "$FIXTURES" "$OUT/workloads"
~~~

For FIXTURES, copy the [Fibonacci input](../2026-12-02-linked-run-acceptance.xm1fvRlY/fib.mdk.txt) to `fib.mdk`. Compile `pds/test/repo_vectors_main.mdk` with the installed compiler. Run the native binary on `pds/test/vectors/repo_reference_corpus.txt` and save stdout as `full-native.out`. Repeat with `--representative` before the corpus path for `representative-native.out`. Wall comparisons include checking, preparing and executing the program on a shared host. The all-module source catalog remains an experiment.
