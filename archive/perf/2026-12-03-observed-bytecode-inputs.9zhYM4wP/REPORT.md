# Building a VM bytecode entry from the inputs the compiler used

The producer records each file read while checking and lowering the user's program. It hashes the bytes the compiler received, including the results of failed reads. If the same path yields different contents during preparation, the producer declines to save the entry. Publication uses the prepared bytecode, recorded inputs and diagnostics. It can therefore finish after a source file changes without associating the old bytecode with the new source. [Producer changes](record-inputs.patch.txt) · [Stability test](stability.mdk.txt)

For the installed four-import program, a system-call trace counted 61 distinct source files, 12 interface files, 12 parsed-declaration files and one elaborated-tree file. The ordinary source invocation and bytecode preparation opened the same 86 inputs. Every recorded hash matched the content independently hashed in Python. [Trace comparison](trace.py.txt)

The verifier rechecks the loader's chosen modules, imports, owning packages, trust classifications, target profile, internal-call setting, current native package and remaining input bytes. A file newly read during graph validation also invalidates the entry. Changes to the entry, a dependency or a stdlib side file between compilation and publication all prevented execution of the old bytecode. Restoring the original files made that same bytecode usable again. A nearer project manifest with identical bytes also invalidated it. [Verifier](validate.mdk.txt) · [Controls](controls.py.txt)

A prototype with separate preparation, publication and execution took 33 and 31 ms to validate and run the four-import program on CPUs 8 and 10. Its first run took 276 and 215 ms respectively. Ordinary execution on those trials took 210 and 182 ms. Each cell is the median of nine randomized rounds. A separate comparison with recording disabled measured 631.01 and 631.08 million instructions for the ordinary four-import run before and after adding the recording hooks. Other workloads and all elapsed times are in the samples. [CPU 8](separate-cpu8.tsv) · [CPU 10](separate-cpu10.tsv) · [Inactive recording](inactive-cpu9.tsv)

## Compiling, publishing and running in one process

The next prototype runs the ordinary VM frontend on a miss, writes its receipt into a new private generation, atomically replaces the active-generation pointer, and executes the same prepared program in memory. A successful lookup loads the bytecode before replaying compile warnings and starting the program. A runtime exit or fault propagates directly. Two concurrent writers produced correct output and a readable active generation. A missing cache directory fell back to ordinary execution. The benchmark supplies the private cache directory explicitly.

| Program | Installed CLI | Same worker, ordinary path | First run and publication | Validated repeat |
|---|---:|---:|---:|---:|
| Four imports | 173 / 190 ms | 208 / 186 ms | 211 / 193 ms | 32 / 32 ms |
| Integer Fibonacci 25 | 78 / 71 ms | 77 / 82 ms | 83 / 80 ms | 33 / 33 ms |
| Regex survey | 201 / 184 ms | 227 / 204 ms | 214 / 216 ms | 76 / 75 ms |
| TOML grouping | 251 / 233 ms | 268 / 273 ms | 276 / 259 ms | 130 / 126 ms |

Each pair gives CPU 8 and CPU 10 medians from nine randomized rounds. The ordinary path in the worker uses the same native binary as the first-run and repeat columns. The installed CLI went through its public entry point and was built with the release build flags. All runs used their real arguments and checked stdout, stderr and exit status. First-use startup still exceeds 100 ms. [CPU 8 samples](inline-cpu8.tsv) · [CPU 10 samples](inline-cpu10.tsv) · [Driver](inline-benchmark.py.txt)

The ordinary driver, a first run and its repeat agreed on runtime arguments, stdin, environment, an exit of 2 after writing a file, a runtime fault with its source location, and a compile warning that had to appear exactly once. Damaging each of six files in the entry forced rechecking and a single execution of the program. A changed dependency manifest moved an override diagnostic to its correct line. An invalid program produced the ordinary error and published no generation. [Controls](inline-controls.py.txt)

These workers model a packaged installation. The public CLI treats a distribution without a compiler source tree as having unknown source freshness. The one-process worker uses that same verdict when checking the native package. Giving it source-checkout privileges caused a would-be repeat to miss and rebuild; the control that requires the active-generation pointer to stay unchanged caught that error even though the program printed the correct output both times.

The public CLI still owns dispatch and cache policy. The experiment retains old generations, and the fixture directory belongs to a single user. Production integration needs a bounded retention policy, build identity covering the runtime and compiler, and the public driver's actual build-source verdict. The inline worker stamps its build inputs into its private entry checksum. The source fingerprint used for installed interfaces alone excludes runtime C. No timing here changes the first-use acceptance criterion.

## Reproduction

Start from commit `3acf524e52edec153b4a3fba637286a958ec9fce`. Use `git apply --unidiff-zero` for both patches. Apply [record-inputs.patch.txt](record-inputs.patch.txt), build the producer with `make medaka`, copy its CLI, emitter, runtime and stdlib into an installation, and generate its interfaces with `medaka interface write --stdlib`. The measured installed CLI SHA-256 was `c81673a97243d59ea877b17576059968203fde4b1d68da77693d011b7d44988a`. Run the trace driver against that installation and the producer checkout. The stability probe can run as a compiler entry with its input and receipt paths.

In a copy of that producer's compiler tree, apply [inline-run.patch.txt](inline-run.patch.txt). Keep the producer checkout and its `.medaka.srcstamp` available for the native link. The worker's embedded build key in this patch is for this experiment. Give other worker builds their own key for cross-build tests. Compile and time it with the commands below. The package script is shared with the previous experiment. The benchmark's checkout argument names the default-switch rehearsal, which contains its Fibonacci fixture. [Package script](../2026-12-02-validated-vm-replay.KO5AQFTP/package.py.txt) · [Link script](link.py.txt)

~~~sh
MEDAKA_ROOT="$INSTALL" "$INSTALL/medaka" build --keep-ir "$WORK/compiler/entries/inline_worker.mdk" -o "$WORK/worker-unlinked"
python3 package.py.txt "$INSTALL" "$WORK"
python3 link.py.txt "$WORK" "$INSTALL" "$PRODUCER" worker
VM_CONTROL_CHECKOUT="$CHECKOUT" python3 inline-controls.py.txt "$INSTALL" "$WORK/observed-worker" "$SCRATCH"
taskset -c 8 python3 inline-benchmark.py.txt "$CHECKOUT" "$INSTALL" "$WORK/observed-worker" "$SCRATCH"
taskset -c 10 python3 inline-benchmark.py.txt "$CHECKOUT" "$INSTALL" "$WORK/observed-worker" "$SCRATCH"
~~~

The separate verifier can be built from [validate.mdk.txt](validate.mdk.txt) as a compiler entry on the producer tree. Name its output `subset-unlinked`, use the same package and pass `subset` to the link script. Run its controls with the installation, resulting `observed-subset` executable and scratch directory.
