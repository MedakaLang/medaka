# Cost of loading standard-library function bodies

The linked VM executes native package code for standard-library functions. The source front end still reads their syntax for name resolution, target checks and elaboration. We measured how much work those bodies induced by substituting the integer literal zero for ordinary library function bodies in a private copy of the installation. This deliberately changes the input to the compiler. Some of the savings come from checks having less code to inspect, including the loss of genuine call edges.

| Linked program | Full syntax, ms | Shortened bodies, ms | Full syntax, million user instructions | Shortened bodies, million user instructions |
|---|---:|---:|---:|---:|
| Four-import startup | 197.20 | 159.55 | 849.27 | 670.05 |
| Regex census | 202.20 | 186.28 | 1,009.82 | 928.45 |
| TOML grouping | 216.92 | 197.30 | 1,114.87 | 1,037.77 |

The control was the GitLab !169 merge-train installation from pipeline 3139774177. Both arms used identical compiler and runtime binaries, native package, source texts, types and marked trees. The transformation kept clause names, parameter patterns, locations and binder IDs, including those of attributed functions. It shortened 57 of the 58 module syntax files outside core. Their total size fell from 2,544,340 to 1,171,257 bytes. Each workload printed the expected bytes, typechecked one user module and lowered only user code against the package. We ran 21 randomized fresh-process elapsed samples and seven separate instruction-counter samples per arm on CPU 8, using the default collector. [Samples](samples.tsv)

A separate Callgrind run with one collector marker and a 256 MiB initial heap counted 1,015 million instructions for four imports and 813 million after substitution. The inclusive count for checking unavailable built-ins fell from 90.7 million to 3.0 million. A function body can be the only route from a user call to one of these built-ins. An implementation reusing compiled libraries therefore needs to retain those routes or recover them when the program can reach them. The elapsed difference also includes reduced work in syntax decoding, desugaring and name resolution.

To reproduce, build the projection below as a compiler entry using the control source. The program accepts a module syntax file and writes its modified serialization to stdout. Run the benchmark with the unmodified installation, a source checkout, the projection executable and a scratch directory. It creates a separate installation and writes every changed sidecar there. [Projection](project_bodies.mdk.txt) · [Benchmark](benchmark.py.txt)
