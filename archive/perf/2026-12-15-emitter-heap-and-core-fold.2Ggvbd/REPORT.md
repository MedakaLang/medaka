# The emitter starts at a 128 MiB heap; Core IR folds stop building child lists

**Status:** CLOSED RECORD.
**Date:** 2026-12-15
**Outcome:** three improvements (emitter heap, `foldExpr`, the stale-dir
sweep), two rejected (a collection floor, a ThinLTO cache), one measured but
untouched setting (GC marker count).
**Sources:** baseline `74cfde2793`; `foldExpr` is `67b9b5d18a` and the emitter
heap `9ba2b87d92` and the sweep the commit after it, all on the local branch
`perf/tracking-20261214`.
**Related work:** [the build-floor report](../2026-12-14-build-floor-and-check-probes.GXdziy/REPORT.md).

## Conclusion

1. **Emitter heap, kept.** `./medaka` has pre-expanded its GC heap to 128 MiB
   since the weak `mdk_gc_initial_heap_bytes` knob landed; `./medaka_emitter`,
   which every `medaka build` and every native `medaka test` file runs, kept
   Boehm's 64 KiB start and collected 14 times on hello world and 46 times on
   `pds/serve.mdk`. Stage A of `test/build_native_medaka.sh` now links the same
   128 MiB into the emitter. Over ten real emitter calls it removed 5.7% to
   32.0% of the emitter's instructions with none worse, for +22 to +104 MB of
   maxrss (the most on the smallest programs, where 45 MB becomes 148 MB).
2. **Not 64 MiB.** At 64 MiB hello world gets the whole win (−17%, +34 MB), but
   `map_test`'s emitter gets 4.8% *worse* with 16 collections instead of 24, and
   `pds/serve` 0.6% worse. Total marking work is the live heap summed over the
   collections, so fewer collections that land at bigger live heaps can cost
   more. A setting has to cut collections by a large factor everywhere to win
   everywhere; 128 MiB does on this corpus, 64 MiB does not.
3. **A collection floor, rejected.** libgc 8.2's `GC_set_min_bytes_allocd`
   (collect only after N bytes allocated, without pre-expanding) showed the
   same non-monotone shape: a 32 MiB floor made `map_test` 6.5% worse, and a
   64 MiB floor saved it 9.1% where the 128 MiB heap saves 14.7%. It was tried through a
   temporary environment read and not kept.
4. **`foldExpr`, kept.** `core_walk.foldExpr` built each node's children as a
   fresh List and folded a partial application over it. It now walks them in
   place (`foldChildren`). The Core lint, on by default behind `medaka build`,
   runs it over the whole program after each of 18 lowering passes, and 160-odd
   other folds share it. Emitted IR is byte-identical; mutator instructions
   fall 1.5–1.6%.
5. **GC marker count, recorded only.** With one marker instead of the default
   (one per core) the emitter spends less CPU: hello 224 → 190 ms, `pds/serve`
   ~9.2 → ~7.9 s, at the cost of wall time (6.6 → 7.9 s on serve; two markers
   kept the wall at 6.6 s with ~7.8 s CPU). The self-check (`./medaka`) gains
   no CPU from fewer markers and takes ~45% more wall time. Choosing CPU over wall for the
   emitter is a policy call this report leaves open.
6. **The stale-dir sweep, kept.** With the above in, a per-process profile of
   a hello build (`perf report --sort comm`) put `find` at 27% of its CPU: the
   per-build sweep runs `find -H <root> -maxdepth 1 -type d -name
   'medaka_build_*' -mmin +360`, and GNU find stats, dups and closes every
   subdirectory of the root regardless of the name test. This box's
   `/var/tmp/medaka-scratch` holds ~58,000 entries (40,500 `tmp.*` left by
   other tools), ~155 ms per build. The sweep now lists the root in-process and
   hands `find` only the `medaka_build_*` entries, spawning it only when there
   are any: hello build 590 → 442 ms CPU (−25%) here; on an uncluttered root
   the saving is two process spawns.
7. **A ThinLTO cache, rejected.** Passing `-Wl,--thinlto-cache-dir` to the
   build's link saves ~40 ms of a ~180 ms hello link only when the same
   program is relinked. The cache holds two modules (program and runtime), and
   one warmed by hello did not speed up `bintrees` or `dictionary_specialize`.

## Method and controls

The emitter is measured alone: each workload's emitter command line (arguments
and `MEDAKA_*` environment) was captured from a real `medaka build` or
`medaka test` run through a `MEDAKA_EMITTER` wrapper that copied the build's
temporary directory, then replayed. The corpus is hello world
(`main = println "hi"`), the `medaka test` emitter calls of `stdlib/`
`map_test`, `json_test`, `string_test`, `list_test`, `regex_test` and
`array_test`, `medaka build` of `test/bench_fixtures/dictionary_specialize.mdk`
and `bintrees.mdk`, and `medaka build pds/serve.mdk` (12 MB of IR).

Heap settings were swept through `GC_INITIAL_HEAP_SIZE` on the baseline
emitter, which is what the linked value does (`mdk_gc_init` expands the heap
by it only when that variable is unset). Counts are `perf stat -e
instructions:u` under `setarch -R` with `GC_MARKERS=1`; with one marker the
count repeats exactly run to run (3 runs of serve and 4 of hello gave one
value each), while the default parallel markers spread it by ±4%. Collections
are counted from `GC_PRINT_STATS=1`, maxrss from `getrusage`. CPU comparisons
interleave the two arms and use `perf stat -e task-clock`.

For `foldExpr`, two worktrees at `74cfde2793`, one with the change, each built
by `make medaka`. Mutator instructions are taken under a pinned 4 GiB heap and
one marker (one collection per run), because at the default heap the change
moves collection trigger points and the total swings by several percent in
either direction (hello +3.8%, serve −4.7% in one-marker counts).

## Results

| Workload | Metric | Before | After | Change |
|---|---|---:|---:|---:|
| hello emitter, 128 MiB heap | instructions, one marker | 958.5 M | 795.6 M | −17.0% |
| `map_test` emitter, 128 MiB | instructions, one marker | 4,611 M | 3,935 M | −14.7% |
| `array_test` emitter, 128 MiB | instructions, one marker | 2,363 M | 1,608 M | −32.0% |
| `pds/serve` emitter, 128 MiB | instructions, one marker | 29,290 M | 27,611 M | −5.7% |
| `map_test` emitter, 64 MiB | instructions, one marker | 4,611 M | 4,832 M | +4.8% |
| hello emitter, 64 MiB, default markers | task-clock, 12 interleaved pairs | 277 ms | 206 ms | −25.5% |
| hello emitter, `foldExpr` | instructions, 4 GiB heap | 795.0 M | 783.1 M | −1.5% |
| `pds/serve` emitter, `foldExpr` | instructions, 4 GiB heap | 18,121 M | 17,839 M | −1.6% |
| `medaka build` hello, both changes | task-clock incl. children, 12 interleaved pairs | 646 ms | 588 ms | −8.9% |
| `medaka test stdlib/map_test.mdk`, both changes | task-clock incl. children, 8 interleaved pairs | 3,348 ms | 3,042 ms | −9.1% |

All ten programs at four heap settings are in
[emitter-heap-sweep.txt](emitter-heap-sweep.txt).

`pds/serve`'s emitter runs 29.3 G instructions at the default heap (8–10
CPU-s across runs) but 18.1 G and ~4.8 CPU-s with a 4 GiB heap (one
collection): about 40% of a large build's emitter CPU is collection. 128 MiB recovers little of that
on serve; only a heap of several times its ~600 MB peak would, which is a
memory decision, not a free win.

## Evidence and validation

`foldExpr`: hello and `pds/serve` IR compared byte for byte between the arms. A new
`core_walk_test` case pins the visit order over clause bodies, guards, arm bodies,
record-update fields and block statements; swapping an arm's guards and body in
`foldArm` turns it and one older test red. `make preflight` for the commit ran 38
gates including `diff_compiler_selfproc`, all green; the self-compile fixpoint was
left to CI.

Emitter heap: the linked symbol is checked with `nm`; a hello emit runs 2
collections (14 before). The value was first carried in the emitter's toolchain
stamp and cache key. CI's artifact-provenance step compares that stamp with the
bare toolchain fingerprint, so on the pull request every job that took the built
binaries went red. The value now lives in `runtime/medaka_emitter_heap.c`, which
the emitter's source fingerprint already covers: a second `make medaka` skips
stage A, a changed value relinks, and the stamp keeps its meaning.
Targeted gates, all green: `check_fingerprint_parity`, `diff_compiler_build`, `diff_compiler_rt_obj`,
`diff_native_cli`, `diff_compiler_runtime_c_abi`, `diff_compiler_gc_stress`,
`diff_compiler_partition_stability`, `native_fixtures/run` and
`diff_compiler_selfproc`. The full suite, which a `runtime/` edit (here a comment)
selects, has not run; CI was down.

Machine-local, not durable: the replay scripts and copied build directories
under the session scratchpad.

## Limits and follow-up

Wall-clock and CPU figures come from a shared 12-core box under varying load;
the instruction counts are the claim. RSS rises most for the smallest builds
(hello 45 → 148 MB). On a CI runner that runs builds in parallel the extra
memory multiplies; no runner was measured. The Core lint itself (19% of the
hello emitter's instructions before this change) is on by default by a
recorded decision (`docs/ops/CLI-CONFORMANCE.md`, `MEDAKA_CORE_LINT`) and was
not changed.
