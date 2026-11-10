# Padding-byte removal: SHIPPED

**Status:** CLOSED RECORD.
**Date:** 2026-11-10
**Outcome:** improvement; SHIPPED (closes #5059 padding granule)
**Sources:** pre-flip runtime = `runtime/medaka_rt.c` at `623d54e58`; candidate = the S-pad-mech commit on top of it. Epic #5058, part of #5074.
**Related work:** `archive/perf/2026-11-10-pad-audit.0wV9n0/REPORT.md` (audit: flip with conditions M1, M2, review rule G1).

## Conclusion

Interior pointers are switched off before `GC_INIT` (guarded by `!GC_is_init_called()`, value read back), small cells drop the extra byte, and the inline allocator stays off when the read-back is 1 (M1: `GC_ALL_INTERIOR_POINTERS=1`). Whole `check`: CPU seconds -4.8..-5.1%, peak RSS -10.2..-10.8%, instructions -1.0..-1.5%, in two separate full runs of 3 rounds; `emit` similar (CPU -6.0/-10.9%, RSS -6.6/-13.9%). The ship rule (CPU and RSS improving beyond spread on `check`) holds. Unlike the earlier `nopad` harness arm, instructions did NOT rise on the compiler workloads. Small programs: `listsum` instr +0.3%, `wordfreq` instr +2.4% (CPU -1.7..-6.3%, RSS -17%), `mandel` -15.1%.

## Method and controls

`scripts/perf_alloc` arms `preflip` (reference) and `base` (live tree), five workloads, `--rounds 3`, run twice (`run1.txt`/`measure.json`, `run2.txt`/`measure-run2.json`). `MEDAKA_CODEGEN_JOBS=4`, `nice`, shared box. Digests equal on all workloads in both runs. Wall time is not recorded.

## Results

Run 1 / run 2 (change of `base` vs `preflip`):

| Workload | instr | cpu_s | cycles | RSS |
|---|---:|---:|---:|---:|
| check | -1.0% / -1.5% | -5.1% / -4.8% | -3.4% / -4.8% | -10.2% / -10.8% |
| emit | -0.1% / -0.7% | -6.0% / -10.9% | -5.6% / -9.9% | -6.6% / -13.9% |
| listsum | +0.3% / +0.3% | -1.1% / +6.4% | -0.9% / +3.8% | 0 / -1.1% |
| mandel | -15.1% / -15.1% | -24.4% / -24.3% | -20.5% / -21.3% | 0 / 0 |
| wordfreq | +2.5% / +2.4% | -6.3% / -1.7% | -5.6% / +0.1% | -17.1% / -17.0% |

Spreads (instr): check 0.7-1.1%, emit 1.9-3.8%, others <= 1.0%. The `listsum` and `wordfreq` CPU deltas are inside run-to-run noise (0.2 s programs); the instruction count is the stable column. `mdk_alloc` hit path: 16 instructions before and after; the diff is constants only (`cmp $0x17f` to `$0x180`, `lea 0x10(%rdi)` to `0xf(%rdi)`).

## Evidence and validation

`test/diff_compiler_gc_stress.sh`: 22 rows (each run plain and under `GC_ALL_INTERIOR_POINTERS=1`) green on the new runtime; red on `mut_ptrfree_head_only` (word_counts) and on `mut_interior_pap` (pap_heap, segfault); green on `mut_interior_pap_preflip` (same mutant, interior pointers on).

## Limits and follow-up

The gate's power against a heap-stored interior pointer is shown only by the PAP mutant. G1 (no runtime C reads a cell through a pointer that walked to its end across an allocation) is a review rule; nothing enforces it. Measured on this box and libgc 8.2.8 only.
