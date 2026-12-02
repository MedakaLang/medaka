# Startup with user-built OCaml bytecode libraries

Four user-built OCaml libraries can load into a fresh source interpreter at run time, with their implementations compiled in advance. This adds work for reading the library interfaces, resolving names and loading code. A client compiled against those same libraries once can start in about 2–3 ms on this box. The earlier [interpreter comparison](../2026-12-01-interpreter-startup-comparison.yuyE73/REPORT.md) uses collections already linked into Debian's stock OCaml toplevel.

| Fresh process | Plain | Four libraries with one function each | Four libraries with 128 functions each |
|---|---:|---:|---:|
| Stock toplevel, source client and dynamic library loading | 51.95 ms | 63.93 ms | 66.02 ms |
| Custom toplevel, source client and prelinked libraries | — | 57.29 ms | 75.35 ms |
| Precompiled client and linked libraries under ocamlrun | 2.35 ms | 2.21 ms | 2.53 ms |
| Stock toplevel, millions of user instructions | 233.78 | 237.11 | 268.77 |
| Custom toplevel, millions of user instructions | — | 238.32 | 270.02 |
| Precompiled client, millions of user instructions | 3.94 | 3.95 | 4.22 |

Each library defines one or 128 distinct functions that add one. The client calls the first function from each library in succession and prints four. The plain control prints four. The source client's wall times show appreciable shared-host variation, including a reversal between the stock and custom toplevels. For the 128-function case, both source paths retired about 35 million more instructions than the plain source control. The precompiled client added 0.28 million instructions. These are measurements of startup with simple module initializers on this host.

Copy the [benchmark](benchmark.py.txt) to a Python file and run `taskset -c 8 python3 benchmark.py /path/to/scratch` with Debian OCaml 5.3.0, strace and perf installed. It builds each library with ocamlc, builds a separate custom toplevel with ocamlmktop for each library size and precompiles each client into a bytecode executable. It checks successful file opens for all four project interfaces on both source paths and all four bytecode objects on the dynamic path. The precompiled clients opened zero project interface or bytecode-object files. Every program printed the expected value. Times run from spawning the process through exit on a warm filesystem, including ordinary startup and printing. There are two warmups, 31 randomized timed runs and nine separate hardware-counter samples per case. [Raw samples](samples.tsv)

## Reading the same libraries as source

The stock OCaml toplevel can also read a module's implementation with `#mod_use`. We compared this with loading its compiled `.cmo` using `#load`. Both modes used identical library sources and identical client expressions, in fresh processes on CPU 8. The client called one function from each library and printed four.

| Functions defined per library | Source implementations, ms | Compiled objects, ms | Source instructions, millions | Object instructions, millions |
|---|---:|---:|---:|---:|
| 1 | 39.95 | 37.39 | 234.58 | 228.30 |
| 128 | 245.49 | 42.00 | 1,031.20 | 259.68 |

Both paths pay to compile the small client. Loading compiled implementations cuts elapsed time by about 203 ms for the 512-function graph. Here the source path uses OCaml's interactive module-loading directive. Measurements use 31 randomized elapsed samples and nine counter samples per arm after two warmups. Run `taskset -c 8 python3 source-object.py.txt /path/to/scratch`. [Benchmark](source-object.py.txt) · [Raw samples](source-object.tsv)
