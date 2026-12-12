# Reuse module exports for guard checks and linked arities for trap sites

The four-import VM command retired 13.3 million fewer user instructions, from 794.2 million to 780.9 million. Its elapsed time varied by CPU. An entry with no imports and no recursive work retired 7.7 million fewer instructions and finished faster on all three CPUs.

| Workload | CPU 10 median before → after | CPU 6 | CPU 9 |
|---|---:|---:|---:|
| fs, regex, json and map imports | 174.72 → 176.03 ms | 180.20 → 185.76 ms | 185.33 → 180.60 ms |
| Fibonacci with argument zero | 60.51 → 59.74 ms | 63.97 → 60.02 ms | 62.43 → 61.10 ms |

Guard exhaustiveness depends on the constructors visible from each module. As the diagnostics pass walks the modules in dependency order, it now takes each module's export table from the resolver. A sibling still binds the private constructors of its own subject. A missing export table takes the existing reconstruction path. During lowering, the lookup for a trap-reporting call uses the names already indexed by the library arity table.

The installed comparison uses fresh binaries from parent `131de622d183892c0f29fa7b37e44076d6a9cbd2` and that source with both changes. Each installation contained its runtime, its stdlib and 59 interfaces generated with `medaka interface write --stdlib`. The two commands were `medaka run --engine=vm test/stage_count_fixtures/startup4.mdk` and the [Fibonacci workload](../2026-11-30-linked-vm-acceptance.Ik3BNp/REPORT.md) at zero. Both installations printed the expected output, parsed and typechecked one user module and lowered just the user code against the package. CPU 10 used 15 alternating elapsed pairs and seven separate hardware-counter pairs. CPUs 6 and 9 used 25 pairs in seeded random order per case. Whole-process medians use the ordinary collector on a shared Linux host. [CPU 10 samples](installed.tsv) · [CPU 6 and 9 samples](repeat.tsv)

A second build named the current module surface and sibling subject explicitly at the lookup site. On CPU 10 the final four-import pair took 157.54 and 159.27 ms, with 794.24 and 780.90 million instructions. Fibonacci at zero took 55.99 and 55.35 ms, with 240.69 and 233.02 million instructions. The startup, regex, TOML and two package-trap fixtures emitted identical bytecode and entry indices across the paired installations. The traps also matched in exit code, output and error location. [Final samples](final.tsv)

The diagnostic walk was also measured in isolation. On the four-import graph, comparing reconstruction with reuse lowered allocation from 1,467,248 to 85,680 bytes and elapsed time from 1.39 to 0.13 ms. The regex and TOML ports went from 1.21 to 0.14 ms and 1.14 to 0.11 ms. Each value is the median of seven fresh processes. The timer and allocation counters cover the constructor walk after resolution. For 747 fixture inputs the two modes returned identical ordered constructor declarations or identical load errors. [Fixture results](isolated.tsv)

To reproduce the isolated measurement from the parent revision, apply the [probe patch](probe.diff.txt), copy the [entry](probe.mdk.txt) into `compiler/entries/`, and build it with `medaka build`. Run each mode, `control` and `reuse`, with the entry's source directory, the entry path and the stdlib directory as the remaining arguments. Set `GC_MARKERS=1` and `GC_INITIAL_HEAP_SIZE=268435456`. Compare output below the allocation and elapsed-time line. The isolated probe holds each resolver export beside its source module. The installed code looks it up by module id.
