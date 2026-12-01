# Building the graph's symbol origins directly

The private-name pass used to build a table of functions, constructors and instances for each module, then merge it into the graph's table. Folding declarations directly into the graph table saved 629 kB on a twelve-module standard library graph plus the prelude. The serialized declarations and complete origin tables agreed byte for byte. Elapsed startup time on the four-import fixture was flat.

The control was `39097f1485a61d575d48624e62c71187294ef7a2`. Build the [probe](probe.mdk.txt) as a compiler entry in each checkout with the same compiler, then invoke it with `plain /path/to/stdlib runtime path io list string map set array bytes temp hash_map hash_set`. It brackets the private-name pass with allocation snapshots and writes the renamed declarations, binder identities, constructors and instance origins to stdout. Five alternating pairs on CPU 8 used a 256 MiB initial heap. The instruction counts cover the entire probe, including serialization. The comparison also exercised graphs with colliding aliases, distinct aliases, a mixture of the two, and a test sibling accessing a private constructor. [Pass samples and output digests](pass.tsv)

| Workload | Median allocated bytes before → after | Median instructions before → after |
|---|---:|---:|
| Prelude and twelve library modules | 11,768,320 → 11,139,712 | 406.1M → 403.4M |
| Alias collision graph | 7,198,608 → 6,802,688 | 68.0M → 66.3M |
| Private test sibling | 40,832 → 40,832 | 2.69M → 2.69M |

Both CLI installations were rebuilt locally with their own emitter, runtime, standard library and 59 interfaces. Each command ran in a fresh process with source freshness checks and the default garbage collector. The link report confirmed linked bytecode with only user code lowered. Each arm ran 15 elapsed-time samples and seven `perf stat -e instructions:u,cycles:u` samples, alternating order. The four-import and Fibonacci-zero cases ran on CPU 6 and both ports on CPU 9. Each workload's output agreed. The change consistently reduces work in these cases. The elapsed differences are small on this shared host. [Installed samples](installed.tsv) · [Port samples](ports.tsv)

| Installed workload | Median ms before → after | Median instructions before → after |
|---|---:|---:|
| fs/regex/json/map | 207.1 → 207.4 | 882.5M → 879.5M |
| Fibonacci at zero | 61.5 → 60.2 | 242.4M → 241.6M |
| Regex port | 195.4 → 195.1 | 1029.6M → 1028.0M |
| TOML port | 190.9 → 191.4 | 1128.1M → 1126.1M |
