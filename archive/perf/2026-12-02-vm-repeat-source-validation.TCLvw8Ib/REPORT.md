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

## Installed package and interface inputs

The four-import run opens 25 distinct side files in the release installation. These are the compiled interface, syntax and elaborated prelude for core, plus the interface and syntax for each of 11 imported stdlib modules. The release checks the source fingerprint of the entire native package. A second validator included these bytes, reached manifests, the selected profile, the internal-call flag, trust classifications, test sibling pairs and package override notices. It compared all 25 side-file paths with a system-call trace of the ordinary CLI. [Validation source](validation_inputs.mdk.txt) · [Controls](input-controls.py.txt)

| Workload | From source | Source graph alone | With installed inputs | Installed-input check and execution |
|---|---:|---:|---:|---:|
| Four imports | 192 / 167 ms | 6.2 / 6.3 ms | 16.5 / 16.0 ms | 26.7 / 25.1 ms |
| SQL parser, 137 checks | 1,439 / 1,476 ms | 14.7 / 14.7 ms | 24.5 / 22.3 ms | 232.9 / 232.5 ms |

Times are medians of 11 interleaved rounds on CPUs 8 and 10. Each combined timing spans comparison with the recorded input data and running the prepared program in a second process. Both installed arms use the same release CLI. [CPU 8 samples](inputs-cpu8.tsv) · [CPU 10 samples](inputs-cpu10.tsv) · [Benchmark](measure-inputs.py.txt)

Changing the body of a side file while retaining its size and timestamp invalidated the recording in each of five cases, and the strict CLI refused the program. Editing an unimported standard library module also invalidated it and the CLI refused the native package under required linking. Removing the saved syntax of an imported module invalidated it while the ordinary CLI successfully parsed the source. Changing the selected target or the internal-call flag changed the comparison. The prototype still needs to associate the actual checked inputs and diagnostics with the object produced in that compilation.

To reproduce the extended comparison, build the second native probe and use both validators from this report. Use the same extracted CLI for the source checks and bytecode preparation.

~~~sh
cp validation_inputs.mdk.txt "$SCRATCH/compiler/entries/validation_inputs.mdk"
MEDAKA_ROOT="$DISTRIBUTION" "$DISTRIBUTION/medaka" build "$SCRATCH/compiler/entries/validation_inputs.mdk" -o "$SCRATCH/validate-inputs"
strace -f -s 512 -qq -e trace=open,openat -o "$SCRATCH/opens.log" "$DISTRIBUTION/medaka" run "$CHECKOUT/test/stage_count_fixtures/startup4.mdk"
python3 input-controls.py.txt "$DISTRIBUTION" "$SCRATCH/validate-inputs" "$CHECKOUT" "$SCRATCH/opens.log" "$SCRATCH"
taskset -c 8 python3 measure-inputs.py.txt "$CHECKOUT" "$DISTRIBUTION" "$SCRATCH/validate" "$SCRATCH/validate-inputs" "$SCRATCH"
~~~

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
