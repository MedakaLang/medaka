# The process and stdio runtime archives, cached; three check-time probes rejected

**Status:** CLOSED RECORD.
**Date:** 2026-12-14
**Outcome:** one improvement (the `medaka build` floor), three rejected attempts.
**Sources:** baseline `70d16a5292`; the archive cache is `5a69086a35` on the
local branch `perf/tracking-20261214`; the rejected `andThen` trial is
[andthen-trmc.patch](andthen-trmc.patch) over `5a69086a35`.
**Related work:** #5063 (process runtime compiled per build).

## Conclusion

1. **Build floor, kept.** Every `medaka build` compiled
   `runtime/medaka_process.c` and `runtime/medaka_stdio.c` with clang. Caching
   each as a single-member archive beside the VM archive (`runtimeUnitArchive`,
   `compiler/driver/build_vm_runtime.mdk`) takes a hello-world build from 1.24
   to 0.86 CPU-s (−30%); the produced binary is byte-identical.
2. **`readOnly` string compares, rejected.** Declaring `mdk_string_compare_raw`
   and `mdk_string_eq` `memory(read) nounwind willreturn` lets LLVM merge the
   two compares of `impl Ord String`'s `compare` in the specialised `Map.get`,
   but the `tc_unify` check moves by −0.03% Ir: not worth the churn in every
   `.ll.golden` and the seed.
3. **One-loop `List.andThen`, rejected.** Rewriting `impl Thenable List`'s
   `andThen` as one self-recursive function (`go (y :: ys) rest = y :: go ys
   rest; go [] (x :: rest) = go (f x) rest`) halves its allocations and is now
   constant-stack on native, VM and WasmGC (it was replaced by the accumulator
   form for WasmGC stack depth on 2026-10-27, `11bce8777e`; WasmGC's TRMC now
   accepts it). On the whole self-check it is worse on average: +0.46%
   instructions over 8 runs, because the candidate binary is bimodal under ASLR
   (67.63 G or 69.03 G) while the baseline is fixed at 68.355 G.
4. **The per-build temp-dir sweep** (`sweepStaleTempDirs`) costs ~0.1 CPU-s on
   this box only because `/var/tmp/medaka-scratch` holds ~58,000 entries
   (40,500 `tmp.*`, 8,100 `medaka_repl_*` left by other tools). Rate-limiting it
   was not done: `test/build_cmd_test.mdk` pins that every real build sweeps.

## Method and controls

Each arm runs from its own worktree with its own `medaka` (built by
`make medaka`), so neither reads the other's stdlib or caches; the warm-up run
is discarded. Instruction counts are `perf stat -e instructions:u`; check runs
use `GC_MARKERS=1 GC_INITIAL_HEAP_SIZE=2147483648`. The self-check workload is
`medaka check compiler/driver/medaka_cli.mdk`; the helper probe is
`medaka check compiler/types/tc_unify.mdk` under callgrind (exact Ir; valgrind
fixes the address layout). Build-floor CPU is the process tree's rusage
(user + sys, children included) of `medaka build hello.mdk -o …` with
`main = println "hi"`, 5 runs per arm.

## Results

| Workload | Metric | Before | After | Change |
|---|---|---:|---:|---:|
| `medaka build` hello world | CPU-s, mean of 5 | 1.24 | 0.86 | −30% |
| `check tc_unify.mdk`, `readOnly` compares | callgrind Ir | 5,530,381,594 | 5,528,635,040 | −0.03% |
| `check tc_unify.mdk`, one-loop `andThen` | callgrind Ir | 5,530,683,552 | 5,466,320,388 | −1.16% |
| self-check, one-loop `andThen` | instructions:u, mean of 8 | 68.355 G | 68.670 G | +0.46% |
| self-check, one-loop `andThen`, ASLR off | instructions:u | 68.352 G | 69.033 G | +1.00% |

The 8 self-check runs per arm are in [andthen-selfcheck-8x.txt](andthen-selfcheck-8x.txt).
The candidate's two modes have the same number of collections (12) and the same
in-use heap at exit in the runs inspected, so the step is not a collection count;
its cause was not identified.

## Evidence and validation

Archive cache: `compiler/driver/build_vm_runtime_test.mdk` covers reuse,
invalidation on a header change, repair of a corrupt entry and the uncached
path. A process-using program (`test/llvm_fixtures/s13_run_command.mdk`) and a
stdio-using probe build, link and run on a cache miss and on a hit. `make
preflight` for the commit passed 23 of 23 gates, `diff_compiler_selfproc`
included.

`andThen` trial: identical output on VM and native for a 300,000-element
`flatMap`; a 1,000,000-element `andThen` on a long input and on a long inner
list ran under WasmGC (node), where a non-tail recursion control of the same
size overflows. The tree evaluator, which has no TRMC, overflowed earlier with
the candidate (at n = 11,000 for a two-element `flatMap`, against between 11,000
and 14,000 before).

## Limits and follow-up

The bimodal instruction count of the `andThen` candidate is unexplained; a
change that moves allocation shape should be measured over several ASLR runs,
not one. The temp-dir litter on the shared box is a housekeeping matter, not a
compiler change.
