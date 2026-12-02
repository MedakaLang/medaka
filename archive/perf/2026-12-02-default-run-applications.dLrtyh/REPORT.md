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
