# Prepare module name maps when target checking reaches a body

The installed four-import VM retired 835.07 million user instructions before the change and 827.61 million after. At startup, the target checker indexes each declared function, let binding and extern under its module's prefix. Looking up an import or rewriting a body builds the unit's full rename map on first use. Both the entry's `main` and name lookups through imports use the ordinary rename rules.

| CPU | Four imports before → after | Fibonacci at zero before → after |
|---|---:|---:|
| 10 | 144.71 → 141.38 ms | 39.03 → 39.16 ms |
| 6 | 175.60 → 176.80 ms | 53.96 → 53.01 ms |
| 9 | 186.04 → 185.71 ms | 61.75 → 60.71 ms |

Elapsed times varied by CPU. The no-recursion control retired 240.69 and 240.71 million instructions. The parent installation used the GitLab !173 train binary from pipeline 3139934693. The candidate was built locally on the integrated revision `2c44e4ee77a912b129b47791472953b6d7b4daf2`. Each arm had its own native package, runtime and 59 interfaces generated with `medaka interface write --stdlib`. Both printed the expected values, parsed and typechecked one source module and lowered only user code. On CPU 10 we ran 15 alternating elapsed pairs and seven separate counter pairs. CPUs 6 and 9 each ran 25 randomized elapsed pairs after two warmup pairs. These were fresh processes under the ordinary collector on a shared host. [CPU 10 samples](installed.tsv) · [CPU 6 and 9 samples](repeat.tsv)

Using the same host compiler for the two route probes, allocation inside the four-import interpreter reach fell from 19.24 MB to 17.38 MB. Instructions for the whole probe, including loading, parsing and output, fell from 383.12 to 375.05 million. On the emitter's reach, which reads every body, allocation rose from 22.98 to 23.04 MB and the instruction count fell from 401.08 to 400.82 million. Both the sparse and dense 601-function chains saved about 0.36 MB on interpreter reach. All route measurements used five alternating pairs on CPU 6 with one collector marker and a 256 MiB initial heap. The probe also compared ordered routes on the target fixtures and module emitter entries. It returned identical routes in 294 fixture and mode combinations and identical load refusals in the remaining 14. [Probe and chain construction](../2026-11-30-reached-bodies.QwFXDmmM/REPORT.md) · [Route samples](routes.tsv) · [Corpus agreement](agreement.tsv)
