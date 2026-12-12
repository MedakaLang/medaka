# Executing checked bytecode after validating the installed inputs

A native prototype validated a previously compiled four-import program and ran it in one fresh process in 19.5–23.1 ms. Preparing, recording and running it for the first time took 285–376 ms. Ordinary execution from source took 176–218 ms. A second invocation recovered the extra preparation time on both CPUs. These measurements use an experimental worker. [CPU 8 samples](cpu8.tsv) · [CPU 10 samples](cpu10.tsv)

| Workload | Ordinary source run | First preparation and execution | Validated repeat |
|---|---:|---:|---:|
| Four imports | 176 / 218 ms | 285 / 376 ms | 19.5 / 23.1 ms |
| Integer Fibonacci 25 | 81 / 87 ms | 97 / 125 ms | 17.8 / 16.9 ms |
| Regex survey | 196 / 244 ms | 279 / 319 ms | 60 / 67 ms |
| TOML grouping | 238 / 289 ms | 346 / 329 ms | 119 / 129 ms |

Values are separate medians of nine randomized rounds on CPUs 8 and 10. Every run used its real command-line arguments and matched the reference stdout, stderr and exit status. CPU 10 was repeated after the release benchmark ended to avoid scheduling two timing jobs on that CPU. The first preparation uses three processes. They prepare the object through the ordinary user's frontend, record its inputs, then validate and execute. The largest first-run overhead is therefore a property of this prototype. [Benchmark driver](benchmark.py.txt)

On repeat, the worker hashes the current source, looks up the import declarations recorded for that source, and reruns the module loader. It checks paths, resolved imports, trust, target, sibling information, package sources, interface bytes, compiler identity and native package identity. It binds those inputs to the bytecode digest, entry index and compile warnings using length-prefixed fields. It calls the VM with the actual arguments and writes the recorded compile warnings once. The proof uses a private image directory. [Worker source](validated_worker.mdk.txt) · [Installed-input validation](../2026-12-02-vm-repeat-source-validation.TCLvw8Ib/REPORT.md)

The native worker agreed with ordinary execution on changed arguments, stdin and runtime environment, an exit of 2 after a file write, and a runtime abort with its source location. It rejected changed source bytes with an unchanged timestamp, an altered entry index, a damaged object, changed warnings, a changed target, and a change to the internal-call flag. A damaged installed syntax file produced the same single compile warning on repeat. Restoring it or enabling strict mode invalidated the recording. [Native controls](controls.py.txt)

The producer and worker still take separate observations of the files. A production writer must derive the inputs from the compilation that produced the object before it publishes them together. The prototype covers plain file execution. The ordinary driver still owns structured diagnostics, stdin programs and instrumentation. A run that has already started must propagate the program's exit status directly, including exit 2.

## Reproduction

Use a private checkout of `3acf524e52edec153b4a3fba637286a958ec9fce` for the producer. Apply the [experimental preparation patch](prepare-user.patch.txt) with `git apply --unidiff-zero`, build with `make medaka`, and install the CLI, emitter, runtime and stdlib together under `$INSTALL`. Generate the installed interfaces using `medaka interface write --stdlib`. The patch adds a private worker mode solely for the experiment. It goes through the file, roots, flags, target and trust choices used for an ordinary user program when emitting the object. Its execution mode passes program arguments to the VM.

Copy the compiler tree from `6b9c47e7ca49ce24b60c3b4ee23c7a09e709e8b5` into `$SCRATCH/compiler`, then copy the linked worker source into its `entries` directory as `validated_worker.mdk`. The measured worker embeds the producing CLI's SHA-256. Replace that literal with the SHA-256 of your own producer before building the worker. Use that same producer to generate its native stdlib object. These commands produce and run the standalone worker. The two benchmark commands should run sequentially.

~~~sh
MEDAKA_ROOT="$INSTALL" "$INSTALL/medaka" build --keep-ir "$SCRATCH/compiler/entries/validated_worker.mdk" -o "$SCRATCH/worker-unlinked"
python3 package.py.txt "$INSTALL" "$SCRATCH"
python3 link.py.txt "$SCRATCH" "$INSTALL"
python3 controls.py.txt "$INSTALL" "$SCRATCH/validated-worker" "$SCRATCH"
taskset -c 8 python3 benchmark.py.txt "$CHECKOUT" "$INSTALL" "$SCRATCH/validated-worker" "$SCRATCH"
taskset -c 10 python3 benchmark.py.txt "$CHECKOUT" "$INSTALL" "$SCRATCH/validated-worker" "$SCRATCH"
~~~

The [package build](package.py.txt) and [link command](link.py.txt) use the emitter and runtime from the installation that produced the bytecode. The shared machine ran Linux x86-64.
