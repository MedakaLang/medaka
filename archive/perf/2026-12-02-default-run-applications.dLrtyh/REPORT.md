# Default run with captured callbacks and project imports

The release archive for `5d69b7a98a00495b709cea91160179c1b425c4df` took the linked VM route on all six acceptance programs. The regex and TOML ports returned their expected bytes. The two large inputs completed. Four-import startup and Fibonacci still exceed their budgets. [Acceptance criteria](../../../docs/design/INTERPRETER-DESIGN.md#9-acceptance)

| Workload | Bare run | Reference | Result |
|---|---:|---:|---|
| Regex census | 183.40 ms | Python 24.57 ms | 7.46× |
| TOML grouping | 220.35 ms | Python 40.85 ms | 5.39× |
| Four-import startup | 175.28 ms | | Target under 100 ms |
| Fibonacci 25 | 70.02 ms | Native 2.92 ms | 24.0×, target 10× |
| Reverse one million strings | 249.70 ms | | Length and first string both matched |
| Walk 100,000 files | 408.04 ms | | 100,000 entries |

Measurements used CPU 10 on the shared Linux host. The first four rows use the minimum of the first three fresh processes after warmup. The seven-run medians for startup and Fibonacci were 176.08 ms and 73.24 ms. Each large input ran once. Other builds were active. The archive contained 60 installed stdlib interfaces. The CLI had SHA-256 `2542820fe86fb3f178331c4a9d50e57550044d15611a023b4d57e02b1727a159`. [Raw samples](samples.tsv) · [Reproduction procedure and sources](../2026-12-02-default-run-callbacks.B5igCO/REPORT.md#reproduce)

In a separate installation from the same build, bare run completed the 1,000,001-byte fallback parser. A grouped query through the Medaka SQLite CLI returned the same three rows as SQLite. The route report counted 78 linked exports, 44 instances and zero library frames for that query. The VM test runner also passed all 16 PDS HTTP client assertions and all 86 HTTP parser assertions. [Parser and stack measurements](../2026-12-02-lifted-callback-stack.VVDXDk/REPORT.md)

## Release archive with shared Core validation and resolved native frames

Build `40391c89a2313e07c2c13c75c44704acadc20043` passed the same six bare-run checks. The route report confirmed linked execution for each. The release contained 60 installed interfaces and its CLI SHA-256 was `8d28a24220cd0c8a4e1d837bf604f38a93d618257c30cb5285e1f397d15bdee1`. The timing method and CPU matched the earlier run. These are separate acceptance runs on a shared machine. [Raw samples](core-frame-samples.tsv)

| Workload | Bare run | Reference | Result |
|---|---:|---:|---|
| Regex census | 181.39 ms | Python 24.01 ms | 7.55× |
| TOML grouping | 214.70 ms | Python 37.16 ms | 5.78× |
| Four-import startup | 153.50 ms | | Target under 100 ms |
| Fibonacci 25 | 66.81 ms | Native 2.93 ms | 22.8×, target 10× |
| Reverse one million strings | 225.04 ms | | Length and first string matched |
| Walk 100,000 files | 300.46 ms | | 100,000 entries |

The seven-run medians for startup and Fibonacci were 160.51 ms and 70.10 ms. With this archive, bare run also completed the million-byte parser, the SQLite grouped query and all 137 SQL parser checks. It decompressed a 31,280-byte payload byte-for-byte and reproduced the native Medaka typechecker's output on the polymorphic-let fixture. Each application produced a linked route report.
