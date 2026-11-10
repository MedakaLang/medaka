# Allocation hit path: drop the no-op dirty call; size padding measured

**Status:** CLOSED RECORD.
**Date:** 2026-11-10
**Outcome:** improvement (first arm, shipped); measured but not shipped (second arm)
**Sources:** baseline `db4b756c0a7eaed02a003cb16dfdf27a948858f3`; candidates are the two patches in [arms.py](arms.py) applied to that commit's `runtime/medaka_rt.c`
**Related work:** #4093 (box-throughput epic); the runtime baseline in [../2026-11-10-ocaml-haskell-baseline.1uUYEL/REPORT.md](../2026-11-10-ocaml-haskell-baseline.1uUYEL/REPORT.md)

## Conclusion

Removing the `GC_end_stubborn_change` call from `mdk_alloc`'s hit path saves
4.1% of the instructions and 3.4% of the CPU seconds of a full `check` of the
compiler, with byte-identical output. That change ships with this report.

Removing the one-byte size padding as well saves 10.2% of CPU seconds and 14.2%
of peak RSS against the baseline. That arm is **not** shipped: it was produced
with `GC_set_all_interior_pointers(0)`, which also changes which heap-stored
pointers keep an object alive, and that has not been audited.

Both are whole-compiler results on the `check` verb. Neither was measured on
`build`, the emitter, or any program other than the compiler.

## Method and controls

Three compiler binaries were built from the same sources with
`medaka build compiler/driver/medaka_cli.mdk`, each against its own copy of the
runtime selected through `MEDAKA_ROOT` ([arms.py](arms.py)):

- `base`: the runtime as checked in at the baseline.
- `nostub`: the line `GC_end_stubborn_change(slot);` deleted from `mdk_alloc`.
- `nopad`: `nostub`, plus `GC_set_all_interior_pointers(0)` before `GC_INIT()`,
  and the granule computation in `mdk_alloc` and `mdk_alloc_refill` changed from
  `(size + 16) / 16` to `(size + 15) / 16`, which is what Boehm itself computes
  once the extra byte is off.

Toolchain: clang 21.1.8 `-O2` with ThinLTO, Boehm 8.2.8 (`libgc.a`), Debian 13
x86-64. These binaries come from `medaka build`, not `make medaka`, so they
re-check the prelude on every run instead of using its cached interface. That
is held constant across the arms.

[measure.py](measure.py) runs `medaka check` on the lexer closure
(`compiler/frontend/lexer.mdk`) and on the whole compiler
(`compiler/driver/medaka_cli.mdk`) with `GC_MARKERS=1`. Per workload it takes
three rounds, interleaved across the arms, under
`perf stat -e instructions:u,cycles:u`, and records the median instruction
count, the minimum cycles and CPU seconds (user + sys), and the largest peak
RSS. The lexer closure is also run once per arm under callgrind. The whole
process is inside the measured interval.

The box was shared and busy (load about 9 on 12 cores). The interleaving is the
control for that; instruction counts are the primary metric.

Why the deleted call is a no-op: Boehm documents `GC_end_stubborn_change` as
mattering "only if the incremental collection is enabled in the manual VDB mode
(otherwise the function does nothing)", and manual VDB as usable "only if the
client has the appropriate `GC_END_STUBBORN_CHANGE` and `GC_reachable_here`
calls" on its pointer stores. Emitted code and the rest of the runtime make no
such calls on theirs, so manual VDB was never a mode this runtime could run
in. On the installed libgc, `GC_get_manual_vdb_allowed()` is 0 by default and
stays 0 after `GC_enable_incremental()`.

## Results

Full `check` of the compiler:

| Arm | Instructions, median | Cycles, minimum | CPU seconds, minimum | Peak RSS |
|---|---:|---:|---:|---:|
| `base` | 157.66 B | 134.68 B | 41.20 | 2,298 MiB |
| `nostub` | 151.14 B (−4.1%) | 130.55 B (−3.1%) | 39.80 (−3.4%) | 2,299 MiB |
| `nopad` | 150.52 B (−4.5%) | 121.53 B (−9.8%) | 36.99 (−10.2%) | 1,972 MiB (−14.2%) |

Lexer closure:

| Arm | Callgrind instructions | Hardware instructions, median | CPU seconds, minimum | Peak RSS |
|---|---:|---:|---:|---:|
| `base` | 5,335.5 M | 5,184.4 M | 1.08 | 121 MiB |
| `nostub` | 4,983.5 M (−6.6%) | 4,895.9 M (−5.6%) | 1.05 | 120 MiB |
| `nopad` | 4,872.4 M (−8.7%) | 4,866.5 M (−6.1%) | 0.90 | 105 MiB |

The hardware instruction count is not repeatable to the instruction: the spread
between the three runs of one arm was 1.0% (`base`), 1.4% (`nostub`) and 2.7%
(`nopad`) on the full check. The 4.1% step from `base` to `nostub` is clear of
that. The 0.4% step in instructions from `nostub` to `nopad` is not; that arm's
gain is in cycles, CPU seconds and RSS, which is what a smaller heap would
produce. The lexer-closure CPU seconds are too short to rank.

`nostub` saves more than the call's own cost (2.3% of instructions in the
baseline profile) because without it `mdk_alloc` makes no call on its hit path
and needs no frame.

## Evidence and validation

Raw measurements: [measure.json](measure.json). All three arms exit 0 and print
the same stdout and stderr on both workloads (`lexer_digest`, `full_digest`).

`arms.py` and `measure.py` are parametrised copies of the scripts that produced
`measure.json`; the recorded run used versions with this machine's scratch
paths written in, and the copies were only syntax-checked. The built arm
binaries and callgrind outputs are machine-local.

The shipped change was then applied on top of `7aefcaa2c` and the compiler
rebuilt with `make medaka` (both stages). In that binary `mdk_alloc`
disassembles to a 15-instruction leaf with no call. It checks its own source
with exit 0, and `diff_compiler_closure_alloc`, `diff_compiler_runtime_c_abi`,
`diff_compiler_rt_obj`, `diff_compiler_stack_overflow` and
`diff_compiler_tmc_parity` pass.

Not run for this record: the rest of the differential gate suite, the
self-compile fixpoint gate, anything on macOS, and any workload under
incremental collection. The shipped change goes through CI like any other.

## Limits and follow-up

- `nopad` conflates two things: no padding byte, and no recognition of
  heap-stored interior pointers. A Boehm built with `DONT_ADD_BYTE_AT_END`
  would isolate the first. Until one of those is audited or built, the 10.2%
  and 14.2% figures are the size of the prize, not a result to ship.
- The earlier negative-results entry in `compiler/PERF-RESULTS.md` (2026-06-10,
  `GC_set_all_interior_pointers(0)`) still stands: do not flip it without an
  audit that no heap-stored pointer targets an object interior.
- Pointer-free cells (float boxes, strings) do not use the inline free lists at
  all. That path was not touched here.
