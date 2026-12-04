# Preparing library name scopes and native package lookup tables

The installed VM spent 48 million fewer user instructions on the four-import program when its first run could reuse both sets of tables. The reduction repeated on two CPUs. The release rehearsal still misses its targets of under 100 ms for four imports and at most 10× native for Fibonacci 25. On the rebuilt prototype the best of the first three fresh processes took 112 and 132 ms for four imports. Fibonacci 25 took 54 and 63 ms against native at 3.5 and 3.8 ms. This result is an experiment on the Linux x86-64 default-switch candidate at `0f53298ece21d92d58f792e0d36cb6e9c27b8862`. [Default-switch draft](https://gitlab.com/medakalang/medaka/-/merge_requests/211) · [Earlier installation experiment](../2026-12-03-installed-library-environment.0jteqh2r/REPORT.md)

## Fresh processes

All three prototype configurations used the same executable and the same 60 installed module interfaces. Each wall measurement includes loading the executable, checking the user program, lowering it and executing it. Each round shuffled the workloads and configurations on a single CPU. Wall times are medians of nine processes with ordinary collector settings. Instruction counts are medians of three hardware-counter runs with one GC marker. Timings varied with load on the shared machine. [Benchmark driver](measure.py.txt) · [CPU 8 samples](scope-cpu8.tsv) · [CPU 10 samples](scope-cpu10.tsv)

| Program and metric | Earlier image layers only | With library scopes | With scopes and package tables |
|---|---:|---:|---:|
| Four imports, million instructions | 417.3 | 384.4 | 369.1 |
| Four imports, median ms on CPU 8 / 10 | 134.8 / 159.9 | 129.1 / 139.6 | 133.3 / 129.3 |
| Fibonacci 0, million instructions | 156.5 | 156.5 | 141.2 |
| Fibonacci 25, million instructions | 252.0 | 252.0 | 236.7 |
| Fibonacci 25, median ms on CPU 8 / 10 | 58.5 / 60.8 | 62.8 / 56.2 | 61.4 / 75.0 |

The four-import program used 11 module scopes. Fibonacci imports no modules and used only the package tables added here. Wall time gave a less consistent result than instruction count. In an earlier cohort with the same image, four imports took 124 and 108 ms with both layers enabled. In the repeated cohort above, the draft distribution itself took 195 and 210 ms at the median. [Earlier CPU 8 samples](earlier-rows-cpu8.tsv) · [Earlier CPU 10 samples](earlier-rows-cpu10.tsv)

## What the installation prepares

A scope section holds the module's public exports, bare-name bindings, importing modules and collisions. Each hit requires the current checked-library verdict, the validated syntax that actually reached desugaring, the placed runtime and core prelude, the module's current dependency key, and the actual validated exports of each direct import. The consumer reconstructs the lazy namespace lookup and alias table against the current program. Each read gets a fresh mutable value-origin index. User modules, private sibling views and resolution errors use ordinary resolution. [Compiler changes](compiler-hooks.patch.txt) · [Input checks](observe.c.txt)

The native package section holds the binding arities, dictionary counts, instances and method tables of the exact accepted package. Every use still relocates unfoldings against the current installation root. Both layers identify earlier records by their index in the same compiled image after the existing byte-for-byte input comparison succeeds. The 182 sections total 29,959,560 bytes, up 1,765,420 bytes from the earlier 122-section image. Keeping an extra copy of the source and declaration file in every scope section had used 3.74 MB for those keys alone. [Image reader and writer changes](image-io.patch.txt)

## Checks

Fresh captures of the four-import graph matched the installed values for 11 scopes and the package tables. Reversing all explicit imports reproduced the same values for all 59 scopes and the package tables. The comparison hashes every reachable field, including strings and tagged immediates. Changing one name in a captured binding made the comparison fail. [Comparison](compare.py.txt) · [Results](equivalence.txt)

Damaged and missing sidecars, source changes, relocated installations, JSON diagnostics, async code, sibling access and a denied library operation were compared with the draft executable and ordinary resolution. Corrupting the image reference for `string` prevented reuse in its dependents. Corrupting the reference for the package tables sent only that lookup back to ordinary construction. Whitespace-altered, missing, malformed and checksum-corrupt package descriptions also exercised the ordinary reader. [Freshness checks](controls.py.txt) · [Freshness results](freshness.txt) · [Reference changes](reference-control.py.txt) · [Reference results](input-references.txt) · [Package controls](package-controls.py.txt)

The million-byte parser, SQLite aggregate, 137-case SQL parser, gzip decoder and self-hosted typechecker all produced their expected output on the linked route with zero bytecode library frames. Independent reads of the 59 scopes preserved 21,897 cells and 34,424 links through a forced collection under both interior-pointer settings. Mutating a reference in one read left the other intact. Memcheck found zero address errors in the graph audit with undefined-value checks disabled and the collector stack-scan suppression applied. [Application results](applications.txt) · [Audit](audit.py.txt) · [Audit results](allocation-audit.txt)

## Reproduction

Build the pinned draft checkout and its installation, then reproduce the [earlier image](../2026-12-03-installed-library-environment.0jteqh2r/REPORT.md). Use its output as `RAW`. The commands below take absolute paths, an empty `WORK`, the Fibonacci fixtures from the earlier report and a disk-backed `SCRATCH`. Two independent builds produced an image with SHA-256 `fdcc02184eb631a55b5848bce6d49b29b0a245f81b1ce6bb1502f13fb967a696`. The binary representation and the observation hooks used here assume one command per process and the compiler and runtime layouts of this checkout. [Build driver](build.py.txt)

```sh
python3 build.py.txt "$CHECKOUT" "$INSTALL" "$RAW" "$WORK"
taskset -c 8 python3 measure.py.txt "$CHECKOUT" "$INSTALL" "$WORK/install" "$FIXTURES" "$SCRATCH"
taskset -c 10 python3 measure.py.txt "$CHECKOUT" "$INSTALL" "$WORK/install" "$FIXTURES" "$SCRATCH"
python3 compare.py.txt "$CHECKOUT" "$WORK" "$RAW" "$INSTALL"
python3 controls.py.txt "$CHECKOUT" "$INSTALL" "$WORK/install/medaka" "$SCRATCH"
python3 package-controls.py.txt "$CHECKOUT" "$WORK" "$INSTALL" "$RAW"
python3 reference-control.py.txt "$CHECKOUT" "$WORK" "$RAW" "$INSTALL" "$SCRATCH"
python3 audit.py.txt "$CHECKOUT" "$WORK" "$RAW"
```
