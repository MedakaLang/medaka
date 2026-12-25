# How many cells die before the function that allocated them returns

**Status:** CLOSED RECORD.
**Date:** 2026-12-25
**Outcome:** measurement; no change proposed. In the compiler's own two
workloads, 9 to 12% of the cells an optimised build allocates are dead before
their allocating function's frame ends. That is the ceiling of any scheme that
keeps cells on the stack. A further 32 to 42% die exactly one frame up:
returned to the caller and dropped there.
**Sources:** `main` `660290411` with the shadow-count prototype of the
[collector alternatives report](../2026-12-24-gc-options-generational-refcount-sizing.yWJRRb/REPORT.md)
(`instrument.py.txt`, `medaka_shadow_rc.c.txt` there) and the three files
attached here.
**Related work:** the collector alternatives report above; the static census
of the same question, `make alloc-census` and "Allocation census baseline" in
`compiler/PERF-RESULTS.md` (sprint #4027, which also gave LLVM the allocator
attributes that let it delete unused cells).

## Conclusion

The question was what typed locality, or escape analysis without any surface,
could remove: a value that provably does not outlive a call can live in that
call's frame and never reach the collector. The shadow counts already say
when each cell dies. This adds which activation allocated it, and whether that
activation was still running.

Share of the cells an optimised build allocates:

| | `check` of the compiler | the emitter over the compiler |
|---|---:|---:|
| cells allocated | 316.0 M | 688.6 M |
| dead before the allocating frame ended, every tail call ends the frame | 9.3% | 11.7% |
| the same, a direct tail call outside a loop made an ordinary call | 13.4% | 14.1% |
| the same, tail calls through a code pointer too | 14.2% | 14.5% |
| the same, no tail call ends a frame (not reachable: a loop's frame would grow) | 16.6% | 17.7% |
| dead one frame up | 42.1% | 31.9% |

Four things follow.

1. **The ceiling for stack allocation is about a tenth of the cells.** It is a
   ceiling of this run: a compiler has to prove the same on every path. The
   static census of `compiler/PERF-RESULTS.md` proves it for 12.9 M
   allocations of that `check` (3.6%), against the 29.3 M here.
2. **Tail calls cost 6 to 7 points, and loops are the smaller part.** Loop
   tail calls take 2.4 points on `check` and 3.2 on the emitter. Ordinary
   direct tail calls take 4.1 and 2.4, and those a compiler can simply not
   make tail calls when it wants the frame.
3. **LLVM already deletes much of what looks local in the IR.** The IR writes
   356.9 M cells on `check` and an optimised build allocates 316.0 M: 11.5%
   are deleted (6.6% on the emitter). Most of them are the tuple a derived
   `==` or `compare` matches on: eight such functions are 28.6 M of the
   40.9 M. Before that correction the in-frame
   share reads 19.3% and 17.2%.
4. **The larger group is values returned and dropped by the caller.** By kind,
   on `check` before the correction: list cells 11.7% of all cells, other
   constructors 8.7%, `Some` 6.2%, tuples 4.9%, closures 2.9%, strings 2.6%.
   A promise on a parameter does not reach these. `Some` and tuples have a
   fixed size and could come back in registers. "One frame up" overstates
   that: it includes a cell handed to a tail call. The
   [report on returned results](../2026-12-25-results-returned-in-registers.C8kY8y/REPORT.md)
   counts the cells a receiver drops on the spot: 8.2% of an optimised
   build's cells on `check` and 5.7% on the emitter under a rule a compiler
   can check.

## Method and controls

- **Counts:** `instrument.py rc --owned` over the compiler's emitted IR (every
  parameter owned, so a value dies at its last use), as in the earlier screen.
- **Activations:** `frames.py.txt` adds a hook at each function's entry, before
  each `ret` and before each `musttail` call, and classes the tail call: inside
  a cycle of direct tail calls (a loop), other direct, or through a code
  pointer. The runtime (`frames-runtime.patch.txt`) keeps a stack of
  activations with four stamps each, one a reading of tail calls; a
  tail-entered callee inherits its caller's stamp where the reading keeps the
  frame. A cell records the depth and the clock at its allocation. At its
  death the deepest frame still there from before the allocation is found by
  bisection, once a reading.
- **Granularity:** the emitter's functions, before LLVM inlines anything. A
  small function that builds a cell and returns it counts as one frame up.
- **Correction for cells LLVM deletes:** the counted build keeps every
  allocation, because each cell is passed to a count operation. A second build
  of the same IR with the frame hooks only, at `-O2`, counts births a function
  as a real build makes them. A function's deleted cells are taken from its
  in-frame cells first, then from its one-up cells; taking them in the other
  order moves no row by more than 0.2 points (`raw/`).
- **Controls:** both builds print what the plain compiler prints, on both
  workloads. The counted build reports 0 operations on a dead cell and frees
  the same 339,184,200 cells on `check` as the earlier screen. Every tail call
  the hooks announced was entered by its callee (0 misses in 1.5 G and 3.6 G
  activations).
- Box: the shared development box under load; nothing here is a timing.

## Results

Activations: 1.53 G on `check`, 3.56 G on the emitter. Entered by a loop tail
call 22.8% and 29.8%, by another direct tail call 18.4% and 15.5%, through a
code pointer 1.2% and 1.5%. Deepest stack 40,945 frames.

By kind on `check`, share of the 356.9 M cells the IR writes (before the
correction; the full tables for both workloads are in `raw/`):

| kind | freed | in frame | one up | two up | three up | four or more |
|---|---:|---:|---:|---:|---:|---:|
| tuple | 20.5% | 11.3% | 4.9% | 1.2% | 1.7% | 1.5% |
| list cell | 24.2% | 1.5% | 11.7% | 5.7% | 3.1% | 2.1% |
| other constructor | 27.2% | 0.9% | 8.7% | 4.5% | 3.0% | 10.1% |
| `Some` | 9.3% | 0.7% | 6.2% | 1.6% | 0.4% | 0.4% |
| closure | 6.0% | 1.9% | 2.9% | 1.1% | 0.1% | 0.0% |
| string and other pointer-free | 6.0% | 2.5% | 2.6% | 0.6% | 0.2% | 0.2% |
| `Ref` | 1.0% | 0.2% | 0.3% | 0.1% | 0.4% | 0.1% |

5.0% of cells are never freed by counting (cycles of closures, and what is
still live at exit).

Where the cells are, after the correction (`raw/check.txt`):

- In frame: string keys built for one lookup (`support.util.lenKey` 3.7 M,
  `types.registry.regKeyRender` 2.0 M), `types.repr.tupleHeadTagTc` 1.7 M,
  `types.tc_infer.applicationRow` 1.5 M.
- One up: the `Option` of a `Map String` lookup (5.4 M), `frontend.ast.tabKeyOf`
  (4.6 M), `frontend.ast.identOriginOf` (3.9 M), `types.effect_rows.rowFlatGo`
  (3.8 M), `support.ordmap.unitPairs` (3.8 M).
- Lost to loops: spread thin, no function above 0.8 M on `check`; on the
  emitter `backend.llvm_text_coverage.scan` alone is 8.3 M.

## Limits and follow-up

- One run of each workload; both are the compiler. A numeric program or a
  server is not measured.
- A dynamic ceiling. What a compiler could prove is less, and how much less
  was not measured here.
- "One frame up" is counted at the granularity of emitted functions. Inlining
  moves some of those cells in frame, and the correction shows LLVM then
  deletes few of them (the one-up share rises after it).
- The second build's frame hooks are calls LLVM cannot see through, so it may
  inline a little less than a real build and delete a little less.
- The prototype is not in the tree. It is the local branch
  `proto/frame-lifetime` on the measuring box; the three attached files apply
  to the earlier report's prototype.
