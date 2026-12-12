# Reusing resolver checks from installed library interfaces

On the four-import startup workload, reusing verified library body checks saved 33.65 million user instructions across a fresh `medaka run --engine=vm` process. Wall time fell by 1, 13 and 15 ms in three paired measurements on this shared machine. The change applies when the linked VM loads an installed standard library. Refs MedakaLang/medaka#4792.

| Input and CPU | Before, ms | After, ms | Before, million instructions | After, million instructions |
|---|---:|---:|---:|---:|
| fs, regex, json and map, CPU 10 | 196.38 | 195.47 | 828.65 | 795.01 |
| Same fixture, CPU 6 | 196.94 | 183.96 | — | — |
| Same fixture, CPU 9 | 203.45 | 188.69 | — | — |
| Regex survey program, CPU 8 | 192.53 | 185.51 | 997.09 | 980.81 |
| TOML survey program, CPU 8 | 214.49 | 212.01 | 1,102.93 | 1,086.23 |
| Fibonacci with zero input, CPU 10 | 57.43 | 52.80 | 240.75 | 240.80 |

The zero-input control imports no library. Its instruction count moved by 0.02% and its median wall time increased by 0.65 and 1.26 ms in the two repeats. The four-import program printed `hi`, parsed and typechecked only the user module, and linked the shipped package on both arms. Both survey programs reproduced the full expected bytes.

The interface writer records facts only for a module that passes checks along with its transitive imports. The reader reports the modules for which it actually decoded and seeded those facts under the current keys. The resolver can then skip the declaration body walk for those libraries. It still constructs the scope and exports, checks imports, resolves user code and supplies the graph to the target checker. A library whose own header matches can still have an unavailable dependency. That library receives its usual source checks.

For the four-import workload, build parent `d41751b2ffcc9e7f2f44a8013e06d51a9ef02b43` and the candidate in separate trees. Install each CLI, emitter, runtime and stdlib into its own directory. Run `medaka interface write --stdlib` in each installation and verify all 59 interface files were produced. Time the absolute path to `test/stage_count_fixtures/startup4.mdk` with `medaka run --engine=vm`, pointing `MEDAKA_ROOT` to each installation with `MEDAKA_STRICT=1`. The table gives medians for fresh processes, with warm filesystem caches and ordinary GC settings. CPU 10 used 15 alternating timed pairs and seven separate hardware-counter pairs. CPUs 6 and 9 used 25 timed pairs after two warmups, in seeded random order, with package linking required. [Installed samples](installed.tsv) · [Repeat samples](repeat.tsv)

For the survey inputs, run `taskset -c 8 python3 ports.py.txt PARENT_INSTALL CANDIDATE_INSTALL CHECKOUT SCRATCH`. The harness requires package linking, checks stdout and stderr, and runs two warmups, 21 timed samples and seven counter samples per arm in seeded random order. [Benchmark](ports.py.txt) · [Survey samples](ports.tsv)

After integration with the resolver diagnostic changes at `615701d5bd`, a fresh CPU 10 comparison against that parent gave 218.34 → 209.42 ms and 826.92 → 794.31 million user instructions for the four-import fixture. The zero-input control took 72.17 → 72.32 ms and 240.68 → 240.70 million instructions. The stage and package-link checks passed on both arms. [Integrated samples](integrated.tsv)
