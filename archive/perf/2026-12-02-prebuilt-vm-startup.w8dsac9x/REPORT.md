# Startup from source and from a prepared bytecode object

The packaged CLI ran the four-import program from an existing bytecode object in 10–11 ms across two trials. Running the same source took 181–196 ms. The bytecode object's 11,916 bytes include the references needed to link the installed stdlib. Fibonacci 25 took about 17 ms from its 10,879-byte object. [Acceptance settings](acceptance.tsv) · [Default heap settings](default-heap.tsv)

| Workload | CPU and heap | From source | Prepared bytecode | Native executable |
|---|---|---:|---:|---:|
| Four imports | CPU 10, 2 GiB initial heap | 181.34 ms | 11.23 ms | 3.93 ms |
| Fibonacci 25 | CPU 10, 2 GiB initial heap | 77.25 ms | 16.55 ms | 4.72 ms |
| Four imports | CPU 8, default heap | 195.86 ms | 10.48 ms | 3.54 ms |
| Fibonacci 25 | CPU 8, default heap | 75.95 ms | 16.52 ms | 3.86 ms |

Each cell is the median of 17 fresh processes after two warmup rounds. Both trials ran on a shared Linux host. The distribution layout came from draft commit `40391c89a2313e07c2c13c75c44704acadc20043`. Its CLI SHA-256 was `8d28a24220cd0c8a4e1d837bf604f38a93d618257c30cb5285e1f397d15bdee1`. Each trial interleaved all six commands. The four-import source is the project acceptance fixture. The Fibonacci program read 25 from an environment variable because the test bytecode runner supplies an empty argument list. Every invocation checked exit status, stdout and stderr. The public source invocation also produced a linked route report.

The test runner prepared the bytecode once using the same installed compiler. Each timed replay read the object and entry index from disk, linked it, initialized the program and ran it. A public cache would also have to establish that the previously checked inputs, compiler, package, options and diagnostics still apply. The experiment measures the execution cost before that validation. First use still requires a source build. [Design acceptance criteria](../../../docs/design/INTERPRETER-DESIGN.md#9-acceptance)

## Reproduction

Pass the checkout, extracted distribution and writable scratch directory to the driver. Use a CPU available on the host. The final argument selects the heap setting. [Measurement driver](measure.py.txt)

```sh
taskset -c 10 python3 measure.py.txt "$CHECKOUT" "$DISTRIBUTION" "$SCRATCH" acceptance
taskset -c 8 python3 measure.py.txt "$CHECKOUT" "$DISTRIBUTION" "$SCRATCH" default-heap
```
