# Static cell lookups across executable layouts

A VM dispatch can ask whether an address identifies a compiled closure or a statically allocated value. The runtime keeps the result of recent searches in a thread-local table. Two frequently used addresses that hash to the same entry can displace one another on every lookup. We observed 242,788 misses in one distribution and 728,356 in another for the same 1,092,531 lookups in generic Fibonacci. [Original measurements](https://gitlab.com/medakalang/medaka/-/blob/ec0efee5dff77f21fa2f3c6b0ac6abf9c0397b5c/archive/perf/2026-12-04-constrained-argument-copies.LEN5YHIQ/REPORT.md)

The candidate keeps the last two inserted addresses at each of the 16 indices. Each pair shares the head of the registry that was searched. Publishing a new segment invalidates both results. A miss can then become a hit even if another thread registered the address. Keys stay hidden from the garbage collector. On x86-64 each thread's table grows from 384 to 640 bytes. The first entry still serves hits in one comparison.

## Installed command

Each distribution included 60 standard library interfaces. Both used the same user sources. We measured three fresh processes for hardware instructions with one collector marker and seven for wall time using ordinary collector settings on each CPU. The output, exit status, linked route and decompressed bytes were checked. [All installed samples](installed.tsv)

| Workload | Whole-process instructions | CPU 8 median ms, before → after | CPU 10 median ms, before → after |
|---|---:|---:|---:|
| Generic Fibonacci 25 | −1.84% | 190.5 → 215.0 | 196.4 → 204.0 |
| Typed Fibonacci 25 | −0.02% | 81.9 → 92.2 | 80.4 → 75.6 |
| Dynamic gzip, 64 KiB | +0.28% | 1117.5 → 1116.1 | 1033.4 → 1054.5 |
| Stored gzip, 64 KiB | −1.41% | 752.2 → 800.3 | 744.2 → 720.5 |
| 137 SQL parser checks | −0.82% | 1427.9 → 1550.0 | 1568.3 → 1606.1 |
| Four imports | +0.00% | 195.7 → 197.9 | 216.1 → 212.3 |

On the installed executables, Callgrind measured 2.05% fewer instructions inside VM execution for generic Fibonacci. On a smaller 4 KiB input it measured 3.91% fewer for dynamic gzip and 2.92% fewer for stored gzip. Generic Fibonacci and SQL took longer on both CPUs in the elapsed-time cohort. The control executable SHA-256 was `3a0d03cb7cce3eed25f52a39abe9b272956f7a11a64abe624ffff0ed9d5e1996` and the candidate was `2f0cbdd06d53d40f98fff6419749c35d5cbb82495c44d543fdd626216311ed31`.

## Matched executable layouts

A split runner loads one bytecode object and invokes the package compiled into its executable. We linked 32 pairs of runners with independently varied code and read-only relocation data placement. Within each pair, the bytecode, native package, package code address modulo 2048 and package closure address modulo 2048 matched. Each value below uses the median of two fresh processes per arm and placement. Instruction counts include runner startup and bytecode loading. The four-import row only executes the compiled object. First-use source loading and checking are measured separately with the installed command. [640 hardware counter samples](layouts.tsv)

| Workload | Control range, million instructions | Candidate range, million instructions | Median paired change | Largest paired increase |
|---|---:|---:|---:|---:|
| Generic Fibonacci 25 | 2007.16–2258.98 | 2007.22–2136.25 | −3.87% | +0.05% |
| Dynamic gzip, 4 KiB | 558.74–571.90 | 558.73–559.11 | −0.08% | +0.03% |
| 137 SQL parser checks | 2256.99–2260.25 | 2256.45–2257.65 | −0.02% | all 32 lower |
| Typed Fibonacci 25 | 100.91–100.99 | 100.88–100.95 | −0.03% | +0.02% |
| Four-import bytecode | 5.68–5.80 | 5.65–5.70 | −0.57% | +0.24% |

Generic Fibonacci saved up to 11.10% at a placement where the control repeatedly searched the registry. Dynamic gzip saved up to 2.24%. The small differences on typed Fibonacci and SQL limit the cases where layout explains changes seen in packaged commands.

## Direct calls and the packaged tradeoff

A separate compiler trial emitted a direct bytecode call when a statically known local function received every dictionary and value argument. Escaping, partial, excess and native-package calls kept their ordinary path. The emitter passed all 119 tests, including under- and overapplication controls. The candidate programs agreed on output and source locations. On generic Fibonacci, direct calls removed 242,785 closures (9,711,400 bytes) and 242,785 bytecode steps. On the same VM binary this saved 234 million execution instructions. The typed, gzip, SQL parser and four-import objects differed by fewer than 1,100 instructions each. [Compiler trial](direct-calls.patch.txt) · [One-runtime comparison](direct-replay.tsv)

The two SQLite program fixtures show how often this applies to application code. The text-query fixture saved 416 closed allocations, and the DISTINCT fixture saved three. Outputs matched their native executables byte for byte. The PDS Merkle-tree reference corpus matched native output on all 11 reference cases and all 17 proof rows. It made exactly 2,644 closed and 2,771 capturing allocations in both arms. Building a tree of 100 records made 4,186 closed and 10,317 capturing allocations in each. The two PDS workloads executed the same number of bytecode steps in each arm. [SQLite counts](sqlite.tsv) · [PDS counts](mst.tsv)

We tested four separate distributions in nine shuffled rounds per workload on CPUs 7 and 9 with one collector marker. Values below are paired by workload and CPU, comparing each distribution’s median user cycles with the original build. Fresh processes validated all output and the linked route. [Four-build samples](four-build-counters.tsv) · [Counter driver](counters.py.txt)

| Workload | Cache alone, CPU 7 / 9 | Direct calls alone, CPU 7 / 9 | Both, CPU 7 / 9 |
|---|---:|---:|---:|
| Generic Fibonacci 25 | +7.9% / −4.7% | −9.3% / −12.8% | −7.8% / +6.5% |
| Dynamic gzip, 64 KiB | −1.2% / −3.7% | +3.4% / +3.3% | −1.8% / +1.8% |
| 137 SQL parser checks | +0.4% / +7.1% | +4.5% / +12.6% | +2.8% / +1.5% |
| Four imports | +11.5% / −3.4% | +11.7% / −2.7% | +9.0% / −1.3% |
| Typed Fibonacci 25 | +3.2% / +4.6% | −0.6% / +2.0% | +3.9% / +3.3% |

The variation on the four-import control exceeded 10% on CPU 7 while its instruction count changed by less than 0.02%. Repeat timings on this shared host need that context. In an independent two-build cohort, the cache increased median cycles on generic Fibonacci by 3.3% and 4.4% and on SQL by 5.4% and 3.3%. On another two-build comparison, adding direct calls to the larger cache saved 10.0% of whole-process instructions for generic Fibonacci. Dynamic gzip changed by +0.16% and SQL by +0.07%. [Two-build counters](events.tsv) · [Direct-only installation](direct-installed.tsv) · [Direct calls with the larger cache](combined-installed.tsv)

Keep both trials experimental. Generic Fibonacci is the clear beneficiary of direct calls. The tested application paths saved few or zero closures, and gzip used more packaged cycles on both CPUs with direct calls alone. A second entry per set reduced placement sensitivity in the controlled runner. Across the tested distributions it gave no consistent elapsed-time or CPU-cycle improvement on SQL and generic Fibonacci.

## Correctness and reproduction

The candidate passed all 56 bytecode runtime tests, 12 VM parity checks and five linked application checks. The registration test caches two misses whose addresses are 6144 bytes apart. A second thread publishes a segment containing differently sized objects at both addresses. The first thread must recover both sizes. Removing the registry-generation comparison failed on the first address. Retaining the older entry after a change of generation failed on the second. Both failures reproduced with interior pointers enabled and disabled under Boehm GC. Each build passed 16 repetitions per collector mode and ran cleanly under Memcheck in both modes. [Registration test](../../../test/vm/static_cell_registry_test.c)

Apply the [cache trial patch](lookup.patch.txt) to reproduce the candidate. Use control source `6e41314654d0d27ec4fb3d54004c1dad9750258f` and candidate source `486fccc5a54d7fff500c03f57a9b22d7ab0b725b`. Build each in its own checkout with `make medaka`. For installed measurements, create and extract a distribution from each checkout with `sh scripts/make_dist.sh OUTPUT`. The test host provided Linux x86-64, GNU-compatible ELF linking, clang 21, GDB and hardware user-mode instruction counters. Replace CPU IDs with available logical CPUs. [Installed benchmark driver](../2026-12-03-prepared-vm-dictionaries.thy1svDk/measure.py.txt)

To reproduce the matched-layout experiment, generate fixtures with the installed driver and use the replay driver and its companion capture script to produce `package.o`, the five control bytecode objects and their entry indices. The driver accepts two installed binaries. Both can point to the control distribution for this experiment, which consumes only the control bytecode. The original captured objects came from the argument-copy study. [Replay driver](https://gitlab.com/medakalang/medaka/-/blob/ec0efee5dff77f21fa2f3c6b0ac6abf9c0397b5c/archive/perf/2026-12-04-constrained-argument-copies.LEN5YHIQ/replay.py.txt) · [Layout driver](layouts.py.txt)

```sh
python3 "$MEASURE" "$CONTROL" "$CONTROL_INSTALL" "$CANDIDATE_INSTALL" "$FIXTURES" 8 10
CC=clang-21 python3 "$REPLAY" "$CONTROL" "$CONTROL_INSTALL" "$CONTROL_INSTALL" "$FIXTURES" "$OBJECTS"
CC=clang-21 python3 "$REPORT/layouts.py.txt" "$CONTROL" "$CANDIDATE" "$OBJECTS" "$FIXTURES" "$OUTPUT" --cpu 6
```

To count allocations, compile the [closure counter](closure-count.c.txt) as C and link it alongside the split runner with the GNU linker flags -Wl,--wrap=mdk_vm_closure_new and -Wl,--wrap=mdk_vm_run. The counters cover successful closure creation inside VM execution. Each run validates the result before recording its counters. [Closure counts](closures.tsv)

To repeat the four-build comparison, build the compiler patch on the control and on the cache trial, then package each. All builds in the comparison used the same user sources. The direct-only executable SHA-256 was d72274829bc8cb08aa03276a8acc039ba02ae34de60e540d23ee29a71633304b and the combined executable was 5612bfbe67f338c23b3280865a4082eebde928b142f61a0e2408d6be020b9d9f. Use the same input directory generated by the installed benchmark.

    python3 "$REPORT/counters.py.txt" "$CONTROL" "$FIXTURES" "$OUTPUT" --arm control "$CONTROL_INSTALL" --arm cache "$CACHE_INSTALL" --arm direct "$DIRECT_INSTALL" --arm combined "$COMBINED_INSTALL" --cpus 7 9
