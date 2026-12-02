# Rechecking the source graph before replaying VM bytecode

A fresh process used Medaka's module loader to re-resolve the four-import program, hash its sources and compare the resulting graph with the graph recorded at compilation. A second process executed the saved object. Together they took 16–17 ms. Ordinary execution from source took 173–186 ms. The SQL parser workload took 201–208 ms with the same check and replay. It took 1.31–1.36 s from source. [CPU 8 samples](cpu8.tsv) · [CPU 10 samples](cpu10.tsv)

| Workload | Resolved modules | From source | Recheck graph using saved imports | Recheck graph parsing full sources | Saved object alone | Recheck using saved imports and execute |
|---|---:|---:|---:|---:|---:|---:|
| Four imports | 12 | 186 / 173 ms | 6.8 / 6.3 ms | 64 / 61 ms | 9.1 / 11.2 ms | 17.1 / 16.3 ms |
| Fibonacci 25, signed as `Int -> Int` | 1 | 72 / 74 ms | 4.1 / 4.7 ms | 4.1 / 3.8 ms | 17.3 / 21.2 ms | 19.3 / 19.8 ms |
| Fibonacci 25, inferred numeric type | 1 | 293 / 300 ms | 3.6 / 3.8 ms | 3.7 / 3.9 ms | 246 / 249 ms | 241 / 249 ms |
| SQL parser, 137 checks | 33 | 1,365 / 1,308 ms | 15.2 / 14.6 ms | 101 / 101 ms | 194 / 189 ms | 201 / 208 ms |

Values are separate medians of 11 interleaved rounds on CPUs 8 and 10, in that order. The measurement of the combined arm spans both processes and the comparison. The four-import and SQL sources came from the rehearsal checkout. The two Fibonacci programs read the same runtime input from an environment variable. Adding the integer signature changes the bytecode from dictionary calls to integer opcodes. All commands required their expected stdout, successful exit and empty stderr. The machine was shared. [Driver](measure.py.txt)

The native measurement tool calls `loadProgramFilesLocatedCachedSourcesJudgedE` with the roots `medaka run` would use. During recording it saves the top-level import declarations for each SHA-256 source digest. During validation it hashes the current source, reads those declarations and lets the loader resolve them again. Full parsing and saved imports produced the same graph for all four workloads. The comparison includes module identities and resolved import declarations, source digests, resolved paths and real paths, roots, stdlib ownership, trusted module names, the two prelude sources and reached manifests. Re-reading a list of old paths would miss changes to resolution. [Probe source](validation_probe.mdk.txt)

Seven controls changed the files after recording. Validation distinguished an equal-length edit with the old nanosecond mtime, a dependency replaced with identical source in another package, a manifest enabling internal calls, a nearer manifest and a symlink retargeted within its package. The loader refused a symlink into an undeclared package and a missing module. [Controls](controls.py.txt)

A production cache also needs the compiler and package identities, target and execution policies, diagnostics and the binding between graph, object and entry. The prototype uses private, freshly recorded import files and compares human-readable graph output. It reopens manifests after the loader reads them. It does not establish a concurrent snapshot or measure the cost of checking compiler side files. The first run still checks and compiles the source. [Rehearsal acceptance criteria](../../../docs/design/INTERPRETER-DESIGN.md#9-acceptance)

## Reproduction

Use the checkout and extracted distribution built from `6b9c47e7ca49ce24b60c3b4ee23c7a09e709e8b5`. Its CLI SHA-256 was `a42e495f2b2b844a3b038447920e8c1353c361e4add3d649bdabe14b8db7d314`. Run the following in the report directory with a fresh writable scratch directory.

```sh
cp -R "$CHECKOUT/compiler" "$SCRATCH/compiler"
cp validation_probe.mdk.txt "$SCRATCH/compiler/entries/validation_probe.mdk"
MEDAKA_ROOT="$DISTRIBUTION" "$DISTRIBUTION/medaka" build "$SCRATCH/compiler/entries/validation_probe.mdk" -o "$SCRATCH/validate"
python3 controls.py.txt "$SCRATCH/validate" "$DISTRIBUTION/stdlib" "$SCRATCH"
taskset -c 8 python3 measure.py.txt "$CHECKOUT" "$DISTRIBUTION" "$SCRATCH/validate" "$SCRATCH"
taskset -c 10 python3 measure.py.txt "$CHECKOUT" "$DISTRIBUTION" "$SCRATCH/validate" "$SCRATCH"
```
