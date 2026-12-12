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

## Release archive with native calls resolved at load time

Build `6b9c47e7ca49ce24b60c3b4ee23c7a09e709e8b5` passed the same six bare-run checks. The release contained 60 installed interfaces. Its CLI SHA-256 was `a42e495f2b2b844a3b038447920e8c1353c361e4add3d649bdabe14b8db7d314`. The timing method and CPU matched the preceding runs. [Raw samples](prelinked-samples.tsv)

| Workload | Bare run | Reference | Result |
|---|---:|---:|---|
| Regex census | 182.72 ms | Python 27.39 ms | 6.67× |
| TOML grouping | 226.14 ms | Python 42.82 ms | 5.28× |
| Four-import startup | 158.87 ms | | Target under 100 ms |
| Fibonacci 25 | 69.32 ms | Native 4.01 ms | 17.3×, target 10× |
| Reverse one million strings | 237.58 ms | | Length and first string matched |
| Walk 100,000 files | 336.27 ms | | 100,000 entries |

The startup and Fibonacci medians were 162.07 ms and 74.81 ms over seven fresh processes. The release also passed the five application checks from the preceding build. The bytecode object, validator and instruction-set test suites passed all 52 assertions on each of the VM and native test engines in the rehearsal checkout. Separate two-CPU comparisons measured the effect of resolving calls on a 256 KiB checksum. [Paired checksum measurements](../2026-12-02-prelinked-native-calls.reysi9oy/REPORT.md)

## Release archive with the static-cell lookup and updated standard library

The archive for `35202c6e20f3374266f37b8e30d9fd7d5f24afbb` contained 60 installed interfaces. The CLI SHA-256 was `edb83fb4b29d94b18977fb5fb992313c75a8481089277975aa44449fe4ce670e`. The five application checks passed again, and the Unicode 17 case-mapping conformance suite passed on both the VM and native test engines. It checks every Unicode scalar, including final-sigma context and identity mappings. The native-call and static-cell changes were integrated for this run. [Raw samples](static-lookup-samples.tsv)

On CPU 10 the regex port took 304 ms versus Python's 36 ms (8.4×). The TOML port took 229 ms versus 62 ms (3.7×). Four-import startup took 235 ms. Fibonacci took 104 ms versus 5.2 ms natively (20.0×). The million-string reversal completed in 230 ms and the 100,000-entry file walk in 351 ms. The subset timings use the minimum of the first three runs from the seven-round sequence. Load varied during the sequence, with a seven-run median of 171 ms for startup. Both first-use budgets still failed. The paired generic-arithmetic experiment isolates the registry change separately. [Paired runtime measurements](../2026-12-02-static-cell-lookup.n1pWgAmi/REPORT.md)
