# Compiler build census and partition bitcode cache

**Status:** CLOSED RECORD.
**Date:** 2026-11-10 UTC; measurements were made 2026-11-09 UTC.
**Outcome:** Warm partition bitcode caching retained; implementation bucketing and punctuation-token optimization rejected.
**Sources:** Baseline `033c9f1b8fcd5c3a4a3959b616cf3914ee8ad7d4`; cache candidate `7d4321c0bcf17ae3fe95a5e94b0eb44b70345546`; rejected scanner candidate: [scanner.patch](scanner.patch).
**Related work:** [PR #5049](https://github.com/MedakaLang/medaka/pull/5049).

## Method and controls

The original native emitter was restored from its normal build cache in a worktree at the baseline commit. The compiler CLI import graph was emitted directly under Callgrind, once, with one GC marker and a fixed 2 GiB initial heap. The command, run from the baseline worktree with all paths absolute, was:

```sh
env GC_MARKERS=1 GC_INITIAL_HEAP_SIZE=2147483648 MEDAKA_PERF=1 \
  valgrind --tool=callgrind --callgrind-out-file=emitB.callgrind \
  --log-file=emitB.valgrind "$PWD/medaka_emitter" \
  "$PWD/stdlib/runtime.mdk" "$PWD/stdlib/core.mdk" \
  "$PWD/compiler/driver/medaka_cli.mdk" "$PWD/compiler" "$PWD/stdlib" > cli.ll
callgrind_annotate --inclusive=no --threshold=70 emitB.callgrind
```

Phase shares are inclusive caller edges, while named allocator/GC shares are exclusive function counts; they overlap and must not be summed. This direct emitter process does not include clang or the shell. The baseline emitter was saved before compiler-source edits. For the scanner A/B, two forced emitter rebuilds propagated the modified emitter, then the modified binary ran the same Callgrind command against baseline source restored at the same paths; the source was restored in a `finally` block and emitted LLVM was compared byte-for-byte. The experiment combined scanner code and the candidate grouped-codegen layout, so it does not isolate the scanner's effect.

The 23-partition baseline ran clang on each actual partition serially with `-x ir -O2 -flto=thin -c -ffunction-sections -fdata-sections`, under Cachegrind `--trace-children=yes --cache-sim=no --branch-sim=no`; individual process instruction totals were summed. The warm bitcode-cache arm ran the actual `pcg_cached_compile` implementation on the same named inputs after native cold population, under Cachegrind with the same flags and child tracing. Its 328 process summaries include the shell, hash/copy helpers and one `clang -dumpmachine`; no clang process compiled a partition. Forked shell counters can be inherited, so the sum is a conservative upper bound, not an exact process-tree total. The baseline excludes its shell orchestration, further making the comparison conservative.

The whole rebuild check used private empty `MEDAKA_SCRATCH`, `FORCE_EMITTER_REBUILD=1`, `MEDAKA_BUILD_CACHE_DIR=`, and `MEDAKA_CODEGEN_JOBS=2`; `strace -f -e trace=execve` counted partition-compilation clang invocations. The second run reused the private cache. The rejected grouping comparison compiled both actual partition layouts with at most two jobs and used a private ThinLTO cache; `strace -f -e trace=open,openat` confirmed cache-entry reads before and after changing the same byte-identical function body. The probe used shared libgc and omitted provenance; the mutated binaries were never executed.

The small values below are also recorded in [measurements.tsv](measurements.tsv). Large raw IR, profiles, binaries and the experimental scripts were machine-local under `/tmp/medaka-build-profile-033c9f1`; that path is temporary and is not a durable reproduction input. Regenerate IR and partitions from the pinned baseline using the checked-in `test/build_native_medaka.sh` and `test/lib/pcg_partition.sh`; the scratch harnesses supply no additional compiler semantics.

The rejected scanner patch has zero-context hunks; check it on the pinned base with `git apply --check --unidiff-zero scanner.patch` before applying it with the same option.

## Results and interpretation

## Compiler build census at `033c9f1b8` — implementation partition overhead

Profiled the real `medaka_emitter` CLI graph with Callgrind 3.24.0,
`GC_MARKERS=1`, and `GC_INITIAL_HEAP_SIZE=2147483648`. The emitted LLVM text
was 82,683,459 bytes; the process used 253.12 billion instructions. This is
Medaka's emission process, excluding clang and the partitioning shell.
One-call phase boundaries give the following inclusive attribution (rounded):

| Phase | Billion instructions | Share |
|---|---:|---:|
| Elaboration | 143.93 | 56.9% |
| LLVM emission | 64.13 | 25.3% |
| Lowering | 19.86 | 7.8% |
| Loading | 10.12 | 4.0% |
| Emission planning | 6.22 | 2.5% |
| DCE reachability | 1.02 | 0.4% |

The remainder is driver work. Within LLVM emission, `finishCheckedText` costs
32.91 billion instructions (13.0% of the whole process), including 12.35 million
string slices. `lookupTab` and its equality work cost 21.43 billion (8.47%);
the parameter-polarity caller alone costs 9.43 billion, averaging about 1,000
comparisons per query. Imported-member overlay scanning costs another 7.46
billion. Loading, planning, and DCE are lower-priority targets than those scans
and transient token/table construction.

Exclusive named `GC_*` functions account for 43.09% and `mdk_alloc` another
7.33%. These are disjoint instruction counts, not allocated bytes or elapsed
time; they are already included in the phase totals. Collection can reclaim
objects allocated in an earlier phase. The fixed heap and single marker reduce
measurement variability but do not make conservative-GC behavior a semantic
constant.

The current emitter uses `impl.` scope markers, while the partitioner only
grouped historical `impl:` markers. The CLI consequently produced 1,115
partitions. Assigning implementation scopes to 32 stable buckets produces 335:
303 partitions are byte-identical, while 812 implementation partitions become
32. Their total input shrinks from 10,404,587 to 2,969,595 bytes because repeated
external declarations are shared within a bucket. Module partitions remain
separate. Group edits and insertions retain bucket assignments; adding a module
can still renumber partition filenames. The 32 buckets contain 13–41 groups
each in this graph; their inputs range from 41 KB to 276 KB.

A matched Cachegrind experiment compiled the exact same 45 complete definitions
and bodies separately and together, using clang `-O2 -flto=thin`, cache and
branch simulation disabled, and child tracing enabled:

| Layout | Clang invocations | Instructions |
|---|---:|---:|
| Separate implementation groups | 23 | 1,018,769,954 |
| One implementation bucket | 1 | 105,536,006 |

That is an 89.6% reduction for this matched subset. It is not a whole-build
speedup: common module compilation, ThinLTO optimization, and linking are not
included. An exhaustive clang census was stopped to limit shared-box load.

The grouping candidate was rejected after a real ThinLTO reuse experiment.
Both layouts compiled the same graph; a single literal in the same implementation
function was changed, with byte-identical original function bodies verified first.
The original layout added one cache entry; grouping added 65. `strace` confirmed
existing entries were actually opened (905 original-layout entries and 267
grouped entries after the edit), rather than inferring reuse from files merely
remaining on disk. The probe used shared libgc and omitted provenance; it was a
cache-behavior comparison, not production-binary parity. The mutated binaries
were never executed. This argues for caching individual partition bitcode while
preserving the fine-grained ThinLTO import boundaries.

Session targets were 25% fewer partition-compilation instructions and 15% fewer
whole-emitter instructions. The subset clears the first bar, but the full
partition-compilation target remains unestablished. A punctuation-literal
scanner experiment, combined with the new partition layout and two compiler
generations, measured 253.23 billion whole-emitter instructions versus 253.12
billion, with byte-identical LLVM for the original source at the original paths.
The 15% target was missed; the scanner change was discarded. Neither candidate
justifies a whole-emitter speedup claim.

The retained approach caches each partition's ThinLTO bitcode without changing
partition membership. Its key covers the complete input digest, effective clang
arguments, toolchain fingerprint, target, and relevant Darwin/clang environment
settings. A hit validates the copied object's checksum; corruption, failed
hashing, or an unavailable cache falls back to compilation. Publication uses
unique temporary files, and an end-of-build trim bounds the cache (default 8,192
objects). `MEDAKA_PARTITION_CACHE=0` disables it.

For the same 23 partitions above, a warm-cache run summed 752,372,695
instructions across 328 traced processes, including the shell, hashing, copying,
and helper startup, versus the original 1,018,769,954 clang-only instructions.
Forked shell profiles can inherit counters, so this sum is an upper bound rather
than an exact aggregate. The only clang process was target discovery with
`-dumpmachine`; none compiled a partition. This establishes at least a 26.1%
reduction for this matched cache-hit workload,
clearing the 25% bar in that case. It is avoided recompilation, not faster cold
code generation, and does not establish a 25% whole-build improvement.

A forced real two-stage build with private empty caches made 1,997 partition
clang invocations (882 emitter partitions plus 1,115 CLI partitions). A second
forced build made zero, confirmed with `execve` tracing, while still emitting
and linking both stages successfully. Whole-binary caching was disabled for
both runs. The original partition layout and ThinLTO cache keys are unchanged.
Traced wall times are deliberately not used as a speedup claim.

Raw profiles, the pinned source snapshot, and scratch experiment scripts are
under `/tmp/medaka-build-profile-033c9f1` (temporary evidence). Expensive runs were
serial; native compilation/linking used at most two jobs after the initial build.

## Evidence and validation

The cache PR's original preflight passed five gates; the partition gate grades cache hits, invalidation, corruption, failed hashes and compiler invocations, unavailable caches and eviction. The merge onto newer main used normal commit hooks and passed the partition and fingerprint-parity gates. The two forced native builds and the LLVM equality check described above provide additional controls. The TSV values are small transcriptions of the tool outputs, not substitutes for the raw profiles.

## Limits and follow-up

Neither the 26.1% matched-subset reduction nor zero warm partition compile calls establishes a 25% whole-build speedup. The fixed-heap one-marker profile is a controlled instruction census, not wall time or allocated bytes; conservative GC can vary with heap and layout. Main advanced substantially after the pinned baseline, including changes to collector complexity and AST representation, so do not present these figures as a current-main measurement. The 15% whole-emitter target was missed by the scanner/grouping candidate; the independent kind-lookup investigation needs a fresh same-head baseline.
