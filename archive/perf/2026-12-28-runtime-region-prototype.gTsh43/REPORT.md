# Run-time regions: a prototype, measured

**Status:** CLOSED RECORD.
**Date:** 2026-12-28
**Outcome:** improvement where a region is one module's phase or one loop iteration;
a loss where a region is a whole-program pass.
**Sources:** base `main` `1639145b667bb599707c1524709bdae87d927ae7`; prototype commits
`1a861c4c0156a1b0dad25f022f6a0a48c9f7a022` and
`51011c9a866c76ff9467ccdb0095e779ea994dde` on the local branch `proto/runtime-region`
(not pushed), whose whole change is [`prototype.patch.txt`](prototype.patch.txt).
**Related work:** the
[region-extent census](../2026-12-28-region-extent-census.HNZp1e/REPORT.md), which
counted bytes only and proposed this measurement.

## Conclusion

A region here is a call: `withRegion site f` runs `f` with the cells it builds taken
from a bump arena, and when `f` returns the runtime copies out what is still reached
and drops the rest. Nothing is declared in types. The prototype is not for merge.

- **`check` on the compiler, three regions (parse, resolve, typecheck of one module):
  30.9% fewer CPU-seconds** without generational mode (17.04 to 11.78, least of 5
  rounds) and 8.1% fewer with it (14.35 to 13.19). Peak memory falls in both (2,288 to
  1,919 MiB; 1,661 to 1,592 MiB). The prototype with its regions switched off costs
  what the baseline costs.
- **Three benchmark programs, one added line each: 36% to 57% fewer CPU-seconds.**
  Two loop programs drop from 47 and 38 MiB to 4 and 3 MiB; one whole-program region
  raises peak memory 31%.
- **The emitter over the compiler: 11% to 16% fewer CPU-seconds** with the regions that
  pay (front end, plus one region per emitted function). With all twelve functions the
  census named it is 13% slower and peak memory goes from 4,515 to 12,128 MiB: one
  region around the whole pass pipeline holds a 1.9 GB arena.
- Regions and generational mode remove the same cost. With generational mode on, the
  gain is 8% on `check` and within noise on the emitter (0.3% by the least run, 6.4% by
  the mean), with 17% less peak memory there.
- The copy at region exit is the price of having no types: 9.8% of the cycles of the
  `check` run with regions on.

## Method and controls

**The prototype.** Two externs, `regionEnter : Int -> Int` and `regionLeave : a -> a`,
and `withRegion` in `compiler/support/region.mdk`. In `runtime/medaka_rt.c`:

- Between the two calls `mdk_alloc_fields` and `mdk_array_alloc`, which serve every cell
  emitted code builds, take cells from an arena behind an 8-byte header holding the
  size. Each nesting depth has a 64 GiB stretch of one reservation. Strings and other
  pointer-free cells, and the C runtime's own cells, stay on the collected heap.
- `regionLeave` copies out, to the enclosing region's arena or to the heap, what is
  reached from its argument, from older cells a region word was stored into, and from
  the runtime's own cells allocated meanwhile. A cell is copied once, so sharing and the
  identity of a `Ref` or array are kept.
- No cell is promoted when it is stored. The store barrier that generational mode
  already emits (`setRef`, `arraySetUnsafe`, the runtime's own stores) lists the older
  cell, and the exit fixes the listed cells.
- The collector scans every open arena as a root.
- `MEDAKA_RGN=0` makes every region a no-op. `MEDAKA_RGN_SITES=1,4` opens the named
  sites only. `MEDAKA_RGN_STATS=1` prints counters. `MEDAKA_RGN_VERIFY=1` never reuses
  an arena address and makes a closed arena's pages unreadable, so a use of a cell that
  was not copied out is a fault.

**Sites.** 1 `parsedModule`, 2 `resolveModuleUnder`, 3 `desugarIn`, 4 `checkBodyImpl`,
5 `core_pass.step`, 6 `lowerProgramEmitPasses`, 7 `dceFilter`, 8 each `emitFn` call
inside `emitFns`, 9 `dictPassModulesIfEnabled`, 10 `auditChunks`,
11 `validateForEmission`, 12 `planOver`. Sites 1 to 4 are the census's four; 5 to 12
are its emitter set, except that the census took `emitFns` whole.

**Workloads.** `check compiler/driver/medaka_cli.mdk` with `MEDAKA_NO_CHECK_STORE=1`;
the emitter over the compiler (`MEDAKA_EMITTER_MODE=1`, `stdlib/runtime.mdk
stdlib/core.mdk compiler/driver/medaka_cli.mdk compiler stdlib`); three programs of
`test/bench_fixtures` with their loop counts raised tenfold (`listops` threefold), and
the same programs with one call wrapped ([`bintrees_rgn.mdk.txt`](bintrees_rgn.mdk.txt),
[`listsum_rgn.mdk.txt`](listsum_rgn.mdk.txt), [`listops_rgn.mdk.txt`](listops_rgn.mdk.txt)).

**Runs.** [`measure.sh.txt`](measure.sh.txt) and [`bench.sh.txt`](bench.sh.txt): the
configurations interleaved round by round, each run in a memory-capped scope under
`nice`, CPU-seconds as user plus system time from `/usr/bin/time`. The tables give the
least and the mean of the rounds. The box is shared and its load was 1.5 to 4.5 during
the runs, so the two differ by up to 10%; a difference under 5% is not a finding here.
"Baseline" is a build of the base commit in its own worktree; "off" is the prototype
with `MEDAKA_RGN=0`. Both `./medaka` binaries are default builds (units, clang 21.1.8).
"Generational" is `MEDAKA_GC_GENERATIONAL=64`.

**Controls.** Every run exits 0 with the same standard output as its "off" run, except
where a row says otherwise. Baseline and "off" agree within noise on all three
workloads, so the hooks themselves (one thread-local test per allocation, the barrier
reading a second flag) cost nothing measurable.

## Results

### `check`, sites 1, 2 and 4 (site 3 is not on its path), 5 rounds

| Configuration | CPU-s least | CPU-s mean | Wall s least | Peak MiB |
|---|---:|---:|---:|---:|
| baseline | 17.04 | 18.60 | 12.24 | 2,288 |
| prototype, regions off | 17.19 | 18.52 | 12.40 | 2,288 |
| prototype, regions on | 11.78 | 13.21 | 10.47 | 1,919 |
| baseline, generational | 14.35 | 16.21 | 12.84 | 1,661 |
| prototype off, generational | 14.33 | 15.88 | 12.72 | 1,662 |
| prototype on, generational | 13.19 | 13.70 | 11.95 | 1,592 |

Regions on against baseline: -30.9% by the least, -29.0% by the mean. With
generational mode: -8.1% and -15.5%. Regions without generational mode is the fastest
row and uses 15% more memory than the generational baseline.

One run with counters: 1,519 regions take 6,983 MB into arenas (headers included; the
largest arena is 185 MB), and 533 MB of that, 7.6%, is copied out in 17.9 M cells.
9.2 M stores pass the barrier's inline test and list about 107,000 cells. 4.3 M cells
of the runtime's own (124 MB) are listed and read at an exit.

Where the cycles go, one profiled run each, generational mode off
([`profile.txt`](profile.txt)):

| Billions of cycles | regions off | regions on |
|---|---:|---:|
| everything else (the program) | 28.7 | 26.3 |
| collector, marking | 19.9 | 5.5 |
| collector, sweeping and blocks | 2.8 | 0.8 |
| allocation | 4.6 | 2.8 |
| region exit (copy and fix) | 0 | 4.3 |
| store barrier, slow path | 0 | 0.3 |
| `memcpy` and `memset` | 0.1 | 0.5 |
| kernel | 3.4 | 4.1 |
| all | 60.7 | 44.2 |

### Programs, 5 rounds

| Program | Baseline CPU-s | Prototype, unchanged source | One region | Peak MiB |
|---|---:|---:|---:|---|
| `bintrees`, a region per tree | 1.38 | 1.37 | 0.88 (-36%) | 47 to 4 |
| `listsum`, a region per list | 1.34 | 1.31 | 0.57 (-57%) | 38 to 3 |
| `listops`, one region for the pipeline | 0.44 | 0.46 | 0.24 (-45%) | 350 to 460 |

Least of 5; the means are in [`programs.tsv`](programs.tsv). With generational mode the
region rows are the same within noise.

### The emitter over the compiler, 3 rounds

| Configuration | CPU-s least | CPU-s mean | Wall s least | Peak MiB |
|---|---:|---:|---:|---:|
| baseline | 58.29 | 58.74 | 44.46 | 4,449 |
| prototype, regions off | 55.99 | 57.14 | 42.60 | 4,480 |
| sites 1-4 and 8 | 51.64 | 53.61 | 41.99 | 4,761 |
| sites 1-4, 7, 8, 10, 11, 12 | 49.14 | 50.98 | 40.95 | 5,160 |
| baseline, generational | 50.13 | 54.58 | 43.29 | 4,950 |
| sites 1-4 and 8, generational | 49.98 | 51.10 | 41.29 | 4,104 |

All twelve sites, an earlier round of 3 ([`emit-12-sites.tsv`](emit-12-sites.tsv)):
67.95 CPU-s least against 59.89 with regions off, peak 12,128 MiB against 4,515; with
generational mode all three runs were stopped by the 12 GiB cap.

By site, one run with all twelve open ([`emit.sites.txt`](emit.sites.txt)):

| Site | Regions | Arena MB, all | Largest MB | Copied out | Exit s |
|---|---:|---:|---:|---:|---:|
| 1 `parsedModule` | 520 | 1,681 | 70 | 7.3% | 0.35 |
| 2 `resolveModuleUnder` | 520 | 600 | 12 | 5.4% | 0.06 |
| 3 `desugarIn` | 520 | 303 | 14 | 18.6% | 0.09 |
| 4 `checkBodyImpl` | 521 | 5,234 | 185 | 8.0% | 1.79 |
| 5 `core_pass.step` | 30 | 5,474 | 972 | 20.3% | 3.79 |
| 6 `lowerProgramEmitPasses` | 1 | 1,890 | 1,890 | 28.0% | 1.54 |
| 7 `dceFilter` | 1 | 156 | 156 | 2.8% | 0.01 |
| 8 `emitFn`, each | 34,112 | 1,886 | 9 | 19.7% | 2.77 |
| 9 `dictPassModulesIfEnabled` | 1 | 331 | 331 | 17.6% | 0.13 |
| 10 `auditChunks` | 1 | 1,016 | 1,016 | 0.0% | 0.03 |
| 11 `validateForEmission` | 1 | 962 | 962 | 1.4% | 0.16 |
| 12 `planOver` | 1 | 374 | 374 | 6.7% | 0.11 |

Subsets, 2 rounds, CPU-s least ([`emit-subsets.tsv`](emit-subsets.tsv)): off 59.58;
sites 1-4 53.04; adding 7, 10, 11, 12 gives 52.86; adding 9 to those 54.34; adding 8
instead 48.31; adding 5 instead 52.38.

What the sites show:

- Site 8 is the gain beyond the front end: 34,112 regions of at most 9 MB. Its exit
  costs 1.7 times as much per byte copied as site 4's. Why was not looked into; the
  exit reads every listed cell whole, an array included, at each of those exits.
- Sites 10 and 11 drop nearly everything and still gain nothing measurable (53.04
  without them, 52.86 with them and sites 7 and 12), while each holds about 1 GB until
  it ends: peak memory rises from 4,553 to 5,144 MiB.
- Site 6 encloses site 5: what each pass returns is copied into site 6's arena and
  stays there until the pipeline ends. A region around a loop whose iterations each
  return a large value keeps every one of them.
- The collector reads an open arena whole at every collection, dead cells included, and
  everything a dead arena cell points at on the heap stays alive until the exit. A
  small arena hides both costs; a 1.9 GiB one does not.

The census ranked these functions by the share of bytes dropped. That ranking did not
predict the result: sites 10 and 11 look best on it and pay nothing, and site 8 looks
poor (the census had `emitFns` copying 42.2%) and pays most.

## Evidence and validation

- Raw rows: [`check.tsv`](check.tsv), [`programs.tsv`](programs.tsv),
  [`emit-4-sites.tsv`](emit-4-sites.tsv), [`emit-12-sites.tsv`](emit-12-sites.tsv),
  [`emit-subsets.tsv`](emit-subsets.tsv), [`emit-final.tsv`](emit-final.tsv). Columns:
  configuration, round, user s, system s, wall s, peak kB, output hash, exit code.
  `check.tsv`, `emit-4-sites.tsv` and `programs.tsv` were taken at the first prototype
  commit (the second adds site numbers and sites 5 to 12, and changes nothing a region
  does); `emit-12-sites.tsv` between the two; the rest at the second.
- Counters: [`check.sites.txt`](check.sites.txt), [`emit.sites.txt`](emit.sites.txt).
- Tests: [`t1.mdk.txt`](t1.mdk.txt) (a result that dies, leaves whole, leaves in part
  with sharing; a `Ref` and an array made outside and written inside; a `Ref` made
  inside and returned twice; a closure, strings, floats; nested regions; a table filled
  from 4,000 regions; 40 regions deep) and [`t2.mdk.txt`](t2.mdk.txt) (three nested
  sites under every switch setting). Both print the same with regions off, on, under
  verify mode, under `MDK_GC_STRESS=1`, and under generational mode with
  `MEDAKA_GC_GEN_VERIFY=1`.
- The compiler under `MEDAKA_RGN_VERIFY=1`: `check` of the compiler, the emitter over
  the compiler (twelve sites, and the nine-site set), `build` of a program (the binary
  is byte-identical to the one built with regions off), `test` of a compiler test file,
  and a `check` that reports errors all exit as with regions off, with the same output;
  `check` also with generational mode at 64 MiB, and the smaller verbs with
  `MDK_GC_STRESS=50` and with generational verify.
- Verify mode sees a missed cell: with `MEDAKA_RGN_BREAK=1` (listed cells left unfixed)
  and with `MEDAKA_RGN_BREAK=2` (the result left unfixed) `check` faults in 0.04 s.
- Machine-local and not durable: the two worktrees, the profiles `rgn/perf.*.data`, and
  the run logs, under
  `/var/tmp/medaka-scratch/claude-0/s/710372982189/scratchpad/`.
- Not run: the gate suite, `medaka run` of a program that uses the externs (the VM has
  no implementation; loading bytecode turns regions off), macOS.

## Limits and follow-up

- **Soundness is tested, not argued.** Verify mode shows no use of a dropped cell on
  the paths above; it says nothing of paths not run. Known holes: a store made by a
  second thread is not listed (the compiler runs program code on one thread); a C
  static that holds a program cell is not followed at an exit; an 8-aligned word that
  is not a pointer but equals the address of an arena cell would be rewritten.
- **The times are noisy.** A shared box, 2 to 5 rounds. The `check` and program
  results are far outside the noise; the emitter's generational row is not.
- **Native only.** The VM, the tree evaluator and Wasm have no implementation of the
  two externs.
- **The 8-byte header** makes a 16-byte cell cost 24 bytes of arena.
- **Costs left on the table:** the exit lists an older cell, not the slot stored into;
  the runtime's own cells are read whole at an exit; the collector reads an open arena
  whole. Each is a known cost with a known remedy, none built.
- **Placement is by hand.** The measurements give a rule (below) and no tool applies
  it.

A region pays when its body allocates much more than it returns, its arena stays small
(the ones that paid here are under 200 MB), and it is not inside another region that
loops over it with large results. One module's phase and one iteration of a loop fit;
a whole-program pass does not.
