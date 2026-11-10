# Inline pointer-free free lists for mdk_alloc_atomic (#5060): SHIPPED

**Status:** CLOSED RECORD.
**Date:** 2026-11-10
**Outcome:** improvement (shipped)
**Sources:** reference = `runtime/medaka_rt.c` at 7fb8a80e4 (arm `ptrfree_prechange`); candidate = the slice commit on `slice/s-ptrfree-mech`
**Related work:** #5060 (pointer-free cells skip the inline free lists), #5074, epic #5058; design `archive/perf/2026-11-10-ptrfree-design.2xItWz/REPORT.md`

## Conclusion

Candidate (c) ships. Pointer-free cells below `MDK_ALLOC_INLINE_LIMIT` come from per-thread inline `GC_I_PTRFREE` lists; their heads sit in an uncollectable block chained on a global list, and a push-other-roots callback (previous callback first) pushes every listed cell's link word. `mandel` instructions fall 43% and CPU seconds 2.5-8% across three separate runs; `check`, `emit` and `wordfreq` improve; `listsum` is unchanged (instructions +0.0/+0.1%; its CPU seconds swing both ways, +5.9% to -4.5%, at 0.2 s). Inline PTRFREE is turned off when `GC_is_incremental_mode()` reads 1. Whole-compiler wins here are 1.5-5% CPU; the large effect is on float-box-heavy programs.

## Method and controls

Harness `scripts/perf_alloc` (arms.py builds, measure.py runs): reference `ptrfree_prechange`, arm `base` (= the live runtime). Compiler and emitter rebuilt per arm; `GC_MARKERS=1`; interleaved arms, 3 rounds, 5 reps for program workloads (1 for check/emit); `perf stat instructions:u,cycles:u`; CPU s = min(user+sys). Two separate full runs (measure-run1/2.json), plus a 5-round x 20-rep rerun of listsum and mandel to size listsum's noise. All digests equal in every run. Callgrind: `valgrind --tool=callgrind` on each arm's `mandel` and `listsum`; "alloc+collector" = Ir of all `GC_*`, `mdk_alloc*`, memset, pthread_mutex, get_index functions (everything except `mdk_program_main`).

## Results

| Workload | Metric | Run 1 | Run 2 |
|---|---|---:|---:|
| mandel | instructions | -43.0% | -43.0% |
| mandel | CPU s | -8.0% | -7.6% (20-rep rerun: -2.5%) |
| mandel | cycles | -7.5% | -6.6% (rerun -3.0%) |
| wordfreq | instructions | -8.7% | -8.7% |
| wordfreq | CPU s | -7.2% | -14.4% |
| check | instructions | -0.1% (spread 0.8%) | -1.6% |
| check | CPU s | -3.5% | -5.0% |
| emit | instructions | -1.7% | -3.9% (spread 10.7%) |
| emit | CPU s | -1.5% | -2.2% |
| listsum | instructions | -0.0% | +0.0% (rerun +0.1%) |
| listsum | CPU s | +0.9% | +5.9% (20-rep rerun -4.5%) |
| RSS (all) | peak MiB | within +-1.1% | emit +2.0% (run 1: -0.0%), check +0.4% (run 1: -3.5%) |

Callgrind alloc+collector instructions (35,173,239 float boxes on mandel; 20,020,000 cons cells on listsum):

| Arm | mandel total Ir | mandel alloc+coll. per box | listsum alloc+coll. per cons |
|---|---:|---:|---:|
| ptrfree_prechange | 3,094,917,736 | 67.5 (named set; 68.6 as total minus mdk_program_main) | 65.4 (66.9) |
| base (final) | 1,800,380,913 | 34.0 (34.8) | 65.4 (66.9) |

`mdk_alloc_atomic` hit path: 14 instructions (objdump), 491.9 M Ir on mandel = 14 per box.

## Evidence and validation

`measure-run1.json`, `measure-run2.json`, `measure-listsum-mandel-20reps.json`, `gate-final.log` in this directory. Stress gate: green on the final runtime (22 rows incl. the `GC_ALL_INTERIOR_POINTERS=1` pass) and under `GC_ENABLE_INCREMENTAL=1`; red on `mut_ptrfree_roots_unpushed` (word_counts under MDK_GC_STRESS=20), `mut_ptrfree_head_only` (word_counts, 2 rows) and `mut_interior_pap` (pap_heap segfault). With `GC_ENABLE_INCREMENTAL=1`, callgrind of `mandel` shows every allocation going through `mdk_alloc_atomic_refill` -> `GC_malloc_atomic` (105,519,717 Ir in GC_malloc_atomic, the same as the pre-change arm) and identical output.

## Limits and follow-up

`mandel` is not instruction-bound: cycles fall far less than instructions. Per-thread blocks are never freed; short-lived allocating threads would need a thread-exit unlink. libgc other than 8.2 keeps `GC_malloc_atomic`. The `base` arm was built from the commit's runtime before one pointer-type fix (`void *old` -> `void **old` in the CAS loop, a warning only; identical machine code). `check`/`emit` RSS differences of +-2% are inside run-to-run variation (run 1 and run 2 of the same arms disagree in sign).
