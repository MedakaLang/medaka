# Collector and calling-convention knobs after the vendored libgc

**Status:** CLOSED RECORD.
**Date:** 2026-12-19
**Outcome:** one change adopted, for `./medaka` only: collection headroom
capped at 512 MiB (item 5). Of the other four measurements, one is inconclusive
and three are rejected attempts.
**Sources:** `725bea8e89` (`main`, after #5694, which vendors libgc).
**Related work:** #4090 (retention census, and the same headroom finding in
October), epic #4093, the 2026-12-15 gap table
([report](../2026-12-15-ocaml-ghc-optimisation-gaps.Hxt8iz/REPORT.md)),
[Boehm incremental mode](../2026-12-17-boehm-incremental-mode.Hq4cS7/REPORT.md),
[emitter heap](../2026-12-15-emitter-heap-and-core-fold.2Ggvbd/REPORT.md).

## Conclusion

The refreshed gap table ([suite-2026-12-19.md](suite-2026-12-19.md)) leaves
four programs behind OCaml on instructions: `listsum` 3.16×, `exprsimp` 1.59×,
`fib` 1.27× and `nqueens` 1.21×. `listsum` and `exprsimp` are mostly
allocator and collector cost (58% and 25% of instructions, against OCaml's 6%
and 10%).

1. **`tailcc` → `fastcc` (rejected).** Every emitted function is `tailcc`. On
   x86-64 LLVM pads a `tailcc` callee's popped argument area for alignment, so
   a function with no stack arguments still returns with `ret $8`, and each
   caller adds `sub $8,%rsp` after the call. A text pass over the kept IR
   ([fastcc_pass.py](fastcc_pass.py.txt)) turned a function to `fastcc` when
   it is internal, its address does not escape, it makes no indirect
   `musttail`, and every function joined to it by `musttail` edges qualifies
   and shares its prototype, so guaranteed tail calls survive. Result: `fib`
   −6.06%, `bintrees` −3.14%, `exprsimp` −2.56%, the others within ±0.01%,
   and the compiler's typecheck −0.14%. Its hot functions escape as closures
   or sit in `musttail` groups with mixed prototypes. Turning every function to
   `fastcc` and dropping guaranteed tail calls gives the ceiling: `exprsimp`
   −5.40%, compiler −1.1%, `nqueens` +1.03%. Not worth an emitter
   calling-convention change for the compiler's runs. It is still the
   best-aimed lever found for `fib` and `exprsimp`.
2. **A 4 or 8 MiB initial heap for user programs (rejected).** `listsum` −8.0%
   and −9.1%, `exprsimp` −4.2% and −5.1%, but `bintrees` +13.3% and +13.1%,
   `hashbench` +8.3% at 4 MiB, and `listops` +14.7% at 8 MiB. Not a win
   everywhere, as the emitter-heap report found for its own heap sizes.
3. **Boehm incremental mode on `medaka check` (rejected).** On
   `check compiler/types/tc_infer.mdk`: +19.5% instructions with one marker,
   and 34.5 and 40.3 CPU-s against 6.0 and 5.7 with the default markers. The 2026-12-17
   report rejected it for the benchmarks; the compiler's large live heap does
   not change the answer.
4. **A larger libgc header cache (inconclusive).** `HDR_CACHE_SIZE` 8 → 32
   and 128 in the vendored libgc: −1.4% and −1.9% instructions on the
   typecheck probe, same output. Cycles and task-clock on the shared box varied
   more than that between repeats, so no time claim.
5. **Headroom as a multiple of live (adopted, capped, `./medaka` only).** libgc collects only when it is
   out of free blocks *and* has allocated `min_bytes_allocd()` since the last
   collection, which is `(2 × composite in use + atomic in use / 4 + roots) /
   divisor`. The runtime already sets the divisor to its minimum, 1. With a
   multiplier k on that threshold (prototype patch, [kspace.sh](kspace.sh.txt)),
   `check` of the whole compiler goes from 42 to 19 collections and from
   22.3 to 16.8 CPU-s at k=3, while peak RSS goes from 1.06 to 2.19 GB. Small
   checks do not change. Total marking is about allocation × live / headroom,
   so with headroom proportional to live it depends on allocation and k, not
   on how much is live. #4090 found the same in October: retaining less did
   not cut CPU, and it named this policy as the one worth costing, as a
   box-level call.

   An independent review raised these points before adopting it:
   - Bound the added slack in absolute terms (for example
     `min(k × N, N + 512 MiB)`).
   - Patch libgc instead of estimating live data from the runtime.
     `GC_get_memory_use` counts whole blocks holding any live object, and
     libgc caches the threshold before the runtime would see the collection.
   - `medaka run`, the language server, MCP and the REPL also run inside
     `./medaka`, so they would inherit the policy.
   - Measure the emitter, CI memory under parallel gates, and interleaved
     pairs before claiming a CPU figure.

   **As built.** `runtime/bdwgc/collection-headroom.patch` adds
   `GC_mdk_set_headroom(factor, cap)`, which makes the threshold
   `min(factor × N, N + cap)`. `runtime/medaka_cli_gc.c` sets factor 3 and cap
   512 MiB, overriding a weak no-op `mdk_gc_configure` in `medaka_rt.c`. Only
   stage B's provenance object includes that file, compiled with the link's GC
   flags, so the emitter, the probes and user programs keep libgc's own
   threshold. `medaka_rt.c` never names the patched function, so a runtime
   object compiled against the vendored headers still links against a system
   libgc; the first version called it from `medaka_rt.c`, and
   `diff_compiler_llvm_ffi`, which links that way, failed to link.
   `MEDAKA_GC_HEADROOM=1` turns it off in `./medaka`.

   Measured on the built `./medaka`, headroom off then on:

   | `check` of | collections | instructions, 1 marker | user CPU-s, 3 or 2 runs | peak RSS |
   |---|---|---:|---|---|
   | `compiler/types/tc_infer.mdk` | 18 → 9 | −18.1% | 5.00, 5.04, 5.13 → 3.29, 3.81, 4.12 | 411 → 739 MB |
   | `compiler/driver/medaka_cli.mdk` | 31 → 16 | −11.9% | 25.89, 26.43 → 21.90, 23.39 | 1.68 → 2.14 GB |
   | `compiler/frontend/lexer.mdk` | 3 → 3 | 0.0% | interleaved medians of 10, task-clock: 429 → 412 ms | 157 → 157 MB |
   | `stdlib/list.mdk` | 1 → 1 | 0.0% | interleaved medians of 10, task-clock: 76 → 73 ms | 77 → 77 MB |

   The cap is what keeps the whole-compiler figure under the prototype's
   2.19 GB at k=3 uncapped. The headroom-off arm here peaks higher than the
   prototype's baseline (1.68 against 1.06 GB): this is `./medaka` with its
   128 MiB initial heap, where the prototype measured a probe binary.

## Method and controls

- **Suite.** The 2026-11-10 harness (`bench.py`, OCaml 5.3.0, GHC 9.6.6) from a
  scratch copy. `hashbench`, `mapbench` and `wordfreq` were built from copies
  with the stdlib renames
  ([bench_renames.sh](../2026-12-18-sigaltstack-root.qmc6uf/bench_renames.sh)).
  `wordfreq_hash` no longer builds and is left out.
- **Programs and the typecheck probe.** Programs were built with
  `./medaka build --keep-ir`. The compiler-shaped probe is
  `compiler/entries/check_all_main.mdk` built the same way, run on a file's
  closure. For items 1, 4 and 5 both arms link the same kept IR with
  `clang -O2`, no LTO, against the vendored libgc or a variant of it
  ([cc_faithful.sh](cc_faithful.sh.txt), [hdrcache.sh](hdrcache.sh.txt)).
- **Instructions.** `perf stat -e instructions:u` with `GC_MARKERS=1`. Programs
  run under `setarch -R`; the typecheck probe runs with
  `GC_INITIAL_HEAP_SIZE=128 MiB` to match `./medaka`.
- **CPU and RSS.** `/usr/bin/time` with the default markers: user+sys and
  maximum RSS. The box is shared, so single CPU figures carry about ±10%.
  Instruction counts back the direction.
- **Output identity.** Every arm's stdout was compared with its baseline's;
  all were identical.

## Results

| Workload | Change | Instructions | CPU s | Peak RSS |
|---|---|---:|---:|---:|
| `fib` | `fastcc` where tail calls survive | 2,087.9 M → 1,961.4 M (−6.06%) | | |
| `exprsimp` | same | 1,405.7 M → 1,369.6 M (−2.56%) | | |
| `bintrees` | same | 1,250.4 M → 1,211.1 M (−3.14%) | | |
| typecheck probe, `lexer.mdk` closure | same | 2,947.1 M → 2,943.0 M (−0.14%) | | |
| `check tc_infer.mdk` | incremental mode | 15,979 M → 19,091 M (+19.5%) | 6.0, 5.7 → 34.5, 40.3 | 411 → 376–388 MB |
| typecheck probe, `tc_infer.mdk` | header cache 32 / 128 | −1.4% / −1.9% | noisy | |
| typecheck probe, `tc_infer.mdk` | k = 2 / 3 / 4 | −9.4% / −18.6% / −19.0% | 4.68 → 4.41 / 3.58 / 3.32 | 338 → 451 / 610 / 723 MB |
| typecheck probe, whole compiler | k = 2 / 3 | | 22.3 → 19.4 / 16.8 | 1.06 → 1.65 / 2.19 GB |

Initial heap for user programs, instructions against the default:

| Program | 4 MiB | 8 MiB |
|---|---:|---:|
| listsum | −7.99% | −9.14% |
| exprsimp | −4.23% | −5.08% |
| typeclass | −2.38% | −2.63% |
| bintrees | +13.32% | +13.13% |
| hashbench | +8.34% | +0.46% |
| listops | −1.44% | +14.66% |
| hello (start-up) | +1.81% | +3.53% |

The other programs move by less than 2.5%.

## Evidence and validation

Reproducers beside this report: [fastcc_pass.py](fastcc_pass.py.txt),
[cc_faithful.sh](cc_faithful.sh.txt),
[heap_floor_suite.sh](heap_floor_suite.sh.txt), [kspace.sh](kspace.sh.txt),
[hdrcache.sh](hdrcache.sh.txt), [incr_check.sh](incr_check.sh.txt). They
name a machine-local scratch directory and are not durable inputs. Only the
headroom change touches the tree; CI is its gate run.

## Limits and follow-up

- Only x86-64 Linux was measured. The `tailcc` padding is an x86-64 lowering;
  other targets were not looked at.
- The k-space figures come from a prototype patch on a probe binary. The
  as-built figures are from `./medaka`, but CI memory under parallel gates is
  read from the PR's CI run, not measured here. A `medaka run`, language
  server, MCP or REPL process inherits the headroom; each adds at most 512 MiB
  over libgc's own threshold.
- What does reduce marking under any headroom policy is allocating less.

## Allocation census of `check`

`make alloc-census` had been reporting SKIPPED since the bytecode VM landed:
its instrumented links named only `runtime/medaka_rt.c`, not `runtime/vm/*.c`,
`medaka_process.c` or `medaka_stdio.c`. `test/retain_census.sh` had the same
gap. Both now link them, and the census runs again. The instrumented and plain
runs gave the same output.

`check compiler/driver/medaka_cli.mdk` at `725bea8e89` allocates 310.5 M
objects and 10.77 GB:
- **What kind of cell.** 38% by count are data records, 24% `Cons`, 9% `Some`,
  8% tuples and 7% closures.
- **What happens to it.** 72% are returned or stored. Only about 10% stay local
  or do not escape.
- **Where.** The persistent `Map`'s node builders lead the sites:

| Site | Allocations | Cell |
|---|---:|---:|
| `map.balanceR` | 20.49 M | 48 B |
| `map.balanceL` | 16.48 M | 48 B |
| `map.get`, specialised to `String`, returning `Some` | 7.24 M | 16 B |
| `map.bin` | 6.96 M | 48 B |
| `map.insert`, specialised to `String` | 6.76 M | 48 B |

The four node builders are about 51 M cells and 2.4 GB, 23% of the bytes. Each
insert copies its path, one node per level, so the count follows the number of
inserts. A DWARF call-graph profile of `check compiler/types/tc_infer.mdk` puts
6.1% of samples in `map.*` leaves. The first caller outside the map module is
spread thin: the largest, `types.tc_scope.methodScopeHere`, has 6.6% of those
samples, then a long tail of resolver and typechecker scopes. No single caller
carries the cost.
