# Reusing transitive imports while checking successive VM inputs

**Status** CLOSED RECORD, measured 2026-12-01 UTC.

The 200th input in a chain of small modules took 53.77 MB of allocation even though all 199 earlier modules hit the typechecker’s interface cache. With the import reachability change it took 32.15 MB. The complete sequence fell from 3.97 GB to 2.61 GB of cumulative allocation. The allocation counter measures bytes allocated during the drives. Flat cost per input remains open under MedakaLang/medaka#4807.

## Workload

Each input exports an Int value that reads the preceding input through a module alias. A synthetic empty entry lets the graph driver record the latest real input immediately. The probe checks every diagnostic list and the number of earlier modules served on every iteration. The measured interval starts after parsing the new input and includes resolution and the keyed tree drive. It uses an empty prelude and excludes execution and terminal I/O. [Graph driver probe](graph-drive.mdk.txt)

The helper probe measures `importerReachIndex` directly over already parsed declarations. It counts every reachable pair. Dense rows import every earlier module, once in ascending order and once in descending order. The unordered chain supplies the modules in reverse dependency order. A masked three-module graph cross-check also compared all 512 edge sets, every module order and both seed policies against the original walk. All 6,144 combinations agreed. [Graph shapes](import-graphs.mdk.txt)

## Results

Medians from three paired fresh processes, alternating arm order on CPU 9 with the default collector. Decimal MB and GB. The graph-driver total sums each drive’s measured interval. [Individual samples](samples.tsv)

| Workload, 200 inputs | Parent allocation | Changed allocation | Parent time | Changed time |
|---|---:|---:|---:|---:|
| Final incremental drive | 53.77 MB | 32.15 MB | 52.1 ms | 26.7 ms |
| All 200 drives | 3.97 GB | 2.61 GB | 3.60 s | 2.58 s |
| Chain, reachability only | 11.07 MB | 0.38 MB | 9.16 ms | 0.23 ms |
| Star | 0.27 MB | 0.28 MB | 0.16 ms | 0.13 ms |
| Dense, ascending imports | 12.87 MB | 4.48 MB | 31.10 ms | 3.77 ms |
| Dense, descending imports | 12.83 MB | 3.53 MB | 34.46 ms | 2.39 ms |
| Reverse-order chain | 11.07 MB | 11.09 MB | 5.97 ms | 8.16 ms |

The parent rebuilds each row’s complete set of transitive imports. Its weighted CPU profile attributed 25.9% of cycles to `declEnvReachFrom` and its callees. Reusing every preceding dependency gave a dense ascending graph 120.95 MB of allocation at 200 modules. The candidate algorithm reuses the largest completed direct dependency, then walks the edges outside it. A reverse-order chain has no completed direct dependency to reuse and pays for the lookup before the original walk. Timings on this shared host are secondary to the allocation and equality checks.

## Reproduction

The parent package sources for this change are at `b6e56ce9cb5456d7c789b3729cb664be532aa007`. The control used the same compiler modules from the VM session runtime branch at `c80f2d9e6`, whose changes to the compiler only add a C source file to the VM probe and tests. The candidate adds the accompanying `tc_env.mdk` and `tc_decls.mdk` changes. Both probes were built with the same native Medaka compiler.

Copy the two probe sources into an empty project as `graph_drive.mdk` and `import_graphs.mdk`. Add a dependency named `compiler` pointing to the selected checkout’s `compiler/` directory. For each checkout, build with `medaka build --allow-internal graph_drive.mdk -o drive` and likewise for `import_graphs.mdk`. Run each executable with `taskset -c 9` on Linux. No interface files or prewarmed process are required.
