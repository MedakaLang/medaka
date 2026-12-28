# Which call outlives each cell, and what a region could hold

**Status:** CLOSED RECORD.
**Date:** 2026-12-28
**Outcome:** a census; nothing was built. It sizes two designs for regions.
**Sources:** compiler IR of main `6602904113535b0d9d127db83ceb04755e1a4e35` (2026-12-23) with the
shadow counts and frame hooks of local branch `proto/frame-lifetime`
(`8214dc739d2389666508b38a8f5f5abf97f262b8`); the census is one commit on it, local branch
`proto/region-extent` (`901cbed755`, and `62e182e56d` for the table by allocating
function), in that branch's `medaka_shadow_rc.c` only (a file of its runtime, not on main).
**Related work:** the frame-lifetime report of 2026-12-25 ("how many cells die before the
function that allocated them returns") and the nursery screen of the same day, both on
branch `perf/frame-lifetime-record` and not on main. This census reuses their harness.

## Conclusion

Almost every byte the compiler allocates dies inside a call that is still running and
that holds little: on `check` of the compiler, 62.5% of all bytes die inside an
activation that holds under 1 KiB of such cells, 88.8% inside one that holds under
1 MiB, and 5.3% are never freed. Only 6.8% of bytes were ever the content of a `Ref`
or an array, or reachable from one.

The cells do not die where they are allocated. After the cells LLVM already deletes at
`-O2`, 8.7% of bytes die in the activation that allocated them, 33.6% in its caller and
34.8% two or more frames up (emitter: 12.7%, 25.8%, 41.3%). A rule that keeps a cell in
the region of the function that allocates it reaches the first figure. Everything past
it needs the callee to allocate where a caller says.

A region taken at run time, which holds whatever is allocated while one call runs and
copies the call's result out at its end, does not have that limit. Four functions as
such regions (one module's parse, desugar, resolve and typecheck) take in 81.2% of what
`check` allocates: 69.0% of all bytes are dropped with an arena and 12.2% are copied
out. Twelve functions do the same for the emitter workload: 83.5% taken in, 64.8%
dropped, 18.8% copied.

These are counts of bytes. No time was measured. The nursery screen bounds what any
scheme for young cells can save on `check` with the generational mode on: the
allocation path (10.8% of cycles) and the sweep (6.1%).

## Method and controls

**Host.** A cell's host is the deepest activation that was running before the cell was
allocated and is still running when its count reaches zero. Every tail call ends an
activation, so one turn of a loop is an activation (the "strict" reading of the
earlier report). When an activation ends, what it hosted is filed under the bytes it
hosted in all (classes of a factor of 4 from 1 KiB), under the number of frames from
the allocating activation up to the host, and under a flag.

**Flag.** A cell is flagged when a store into a cell overwrites it, and when a cell
that holds it dies and that cell is a `Ref`, an array or itself flagged. A cell that
was ever in a mutable cell, or reachable from one, is flagged by the time it dies,
because only a mutable cell lets go of a field before it dies.

**A function as a region.** For each activation: the bytes allocated while it ran
(what an arena would take in) and the part of those that died while it ran, was never
flagged and is not a `Ref` or an array (what the arena would drop). The rest would be
copied to the heap, at the end or when stored in a mutable cell. `MEDAKA_SRC_SCOPES`
takes a set of functions as written regions and counts their outermost activations;
an activation of one under another is counted apart.

**Workloads.** `check compiler/driver/medaka_cli.mdk`, and the emitter over the
compiler (`MEDAKA_EMITTER_MODE=1`, `stdlib/runtime.mdk stdlib/core.mdk
compiler/driver/medaka_cli.mdk compiler stdlib`), both from the prototype tree, one
marker, in a memory-capped scope. The counted binary is the IR at `-O1`; each run is
deterministic, so each is run once.

**Controls.**

- The output of each run is byte-identical to the earlier census's.
- `errors.dead_ops` and `errors.cascade_dead` are 0 in every run.
- The emitter run reproduces the earlier census's cells exactly (680,999,149 and
  56,127,007 born, 54,840,992 counted stores). `check` is 0.03% under it in cells
  born; the earlier tree held stale interface files that it read and rejected.
- Two runs of `check` with different census code give the same tables.
- Cells LLVM deletes at `-O2` are found as in the earlier report (births per function
  in a build without counts) and taken off the bytes that die in their own
  activation: 10.7% of bytes on `check`, 5.6% on the emitter.

## Results

Bytes are a share of all bytes allocated. `check`: 356.8 M cells, 11,247 MiB. Emitter:
737.1 M cells, 25,500 MiB.

| Bytes that die inside an activation hosting | `check` | emitter |
|---|---:|---:|
| under 1 KiB | 62.5% | 49.3% |
| under 16 KiB | 74.1% | 62.2% |
| under 1 MiB | 88.8% | 74.6% |
| under 64 MiB | 94.7% | 83.0% |
| any | 94.7% | 97.0% |
| never freed | 5.3% | 3.0% |

| Of all bytes | `check` | emitter |
|---|---:|---:|
| freed and never flagged | 87.9% | 85.5% |
| of those, die in the allocating activation | 19.4% | 18.3% |
| the same less what LLVM deletes | 8.7% | 12.7% |
| die one frame up | 33.6% | 25.8% |
| die two or more frames up | 34.8% | 41.3% |

| Written regions | Workload | Regions | Taken in | Dropped | Copied out |
|---|---|---:|---:|---:|---:|
| 4 functions | `check` | 1,815 | 81.2% | 69.0% | 12.2% |
| 9 functions, outermost | `check` | 2,269 | 85.4% | 72.8% | 12.6% |
| 9 functions, inner | `check` | 147,877 | 54.6% | 46.6% | 8.0% |
| 12 functions | emitter | 31,672 | 83.5% | 64.8% | 18.8% |

The four: `checkBodyImpl`, `parsedModule`, `resolveModuleUnder`, `desugarIn`. The nine
add `processSCC`, `inferClauseEff`, `checkNestedReqs`, `rejectCyclicAliases`,
`runStampCtx`. The twelve are the four and `core_pass.step`, `auditChunks`,
`validateForEmission`, `emitFns`, `dceFilter`, `planOver`,
`dictPassModulesIfEnabled`, `lowerProgramEmitPasses`.

An arena is as large as what its call allocates. With the four, 122 arenas take in 16
to 64 MiB and 9 take in 64 to 256 MiB; the inner regions of the nine take 46.6% of all
bytes out of the outer arenas. On the emitter 11 arenas take in 256 MiB to 1 GiB (a
pass over the whole program).

A function is a poor region when its result is most of what it builds: `lexSource`
would copy 47.9% of its arena, `emitFns` 42.2%.

### By allocating function (`check`)

A rule in types must name, per function, where its result is allocated. 3,672
functions allocate. Cells that are not mutable and were never held by a mutable
cell:

| Die | Share of all bytes |
|---|---:|
| in the allocating activation | 18.6% (before what LLVM deletes) |
| one frame up | 33.3% |
| two or three frames up | 22.3% |
| four or more frames up | 11.7% |
| mutable, held by a mutable cell, or never freed | 14.2% |

The 67.2% that die in a caller are allocated by few functions: half by 39, 80% by
197, 90% by 374, 95% by 560. By kind of function: 38.4% of all bytes from the
compiler's top-level functions, 14.5% from local helpers and lambdas, 14.3% from
the library.

Most of these functions are uniform. 2,056 functions give at least 95% of what they
allocate to a caller that drops it, and they carry 42.8% of all bytes; 145 more give
80 to 95% (6.1%). 457 functions give 50 to 80% and carry 16.2%: their result is
dropped by some callers and kept by others. The balancing functions of `map`
(`balanceL`, `balanceR`, `singleton`, `bin`, `buildRange`) allocate 9.9% of all
bytes, about a fifth of it kept or held by a mutable cell and most of the rest dying
two or more frames up.

The count is of allocating functions. A function that only passes such a result up,
and one that takes it as an argument, is not counted.

## Evidence and validation

- [`check.summary.txt`](check.summary.txt), [`emit.summary.txt`](emit.summary.txt): every
  table, with the hosts and the candidate functions by name.
- [`check-4.set.txt`](check-4.set.txt), [`check-9.set.txt`](check-9.set.txt),
  [`emit-12.set.txt`](emit-12.set.txt): the written sets, by arena size.
- [`check.alloc.txt`](check.alloc.txt): the table by allocating function, with the top
  functions by name; [`alloc.mdk.txt`](alloc.mdk.txt) prints it.
- [`summ.mdk.txt`](summ.mdk.txt), [`ids.mdk.txt`](ids.mdk.txt): the summarizer and the
  name lookup. [`link.sh.txt`](link.sh.txt), [`run.sh.txt`](run.sh.txt): how the binary
  was linked and run.
- Machine-local and not durable: the counted IR `cli/o/rc_frm.ll`, its name table and
  the `-O2` births of the earlier screen, under
  `/var/tmp/medaka-scratch/claude-0/s/494135885529/scratchpad/`.

## Limits and follow-up

- The base is four days old. It is before the allocation cuts by source (10.7% of
  bytes), the cell-less `Option` (`Some` cells are 4.5% of bytes here) and the
  compiler's in-place hash tables.
- A host is found with the exact time of death. A static rule places a cell where the
  program says, and cannot do better than the figures by frame.
- Cells alive at exit have no host and no flag.
- The copy counted for a region is an upper figure on `check` by about 1%: what an
  arena takes in is counted in requested bytes rounded to 16, cells in collector sizes.
- "Dropped" leaves out `Ref` and array cells, which a region would keep on the heap,
  and every flagged cell, which a store would have copied there.
- Nothing here measures the cost of a copy, of a store check, or of scanning arenas
  as roots.
