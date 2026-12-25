# How many cells a result returned in registers would leave unbuilt

**Status:** CLOSED RECORD.
**Date:** 2026-12-25
**Outcome:** measurement; no change proposed. A function that builds an
`Option` or a tuple and returns it, to a caller that takes it apart on the
spot, accounts for 8.2% of the cells an optimised build allocates on `check`
of the compiler and 5.7% on the emitter (5.0% and 3.3% of the bytes), under a
rule a compiler can check. No pass avoids these cells today.
**Sources:** `main` `660290411` with the prototype of the
[frame lifetime report](../2026-12-25-frame-lifetime-of-cells.tvkbgn/REPORT.md)
and the files attached here.
**Related work:** the frame lifetime report, which found a third to two fifths
of cells dead one frame above the one that built them; the
[OCaml and GHC gaps report](../2026-12-15-ocaml-ghc-optimisation-gaps.Hxt8iz/REPORT.md),
whose table lists constructed-product returns as absent.

## Conclusion

The compiler has two kinds of worker: one for a `U64`, `U32`, `I32` or `Float`
that crosses a call raw, and one for a function that returns a wrapped
function. Neither returns an `Option` or a tuple without its cell, and the
counts here are of a compiler that has both.

Share of cells, `check` of the compiler and the emitter over the compiler:

| | `check` | emitter |
|---|---:|---:|
| cells the IR writes | 356.9 M | 737.1 M |
| a small cell a function built and returned, which its receiver dropped in its own code (any kind) | 14.1% | 9.9% |
| the same, built by a function that builds its result on every return path | 9.4% | 6.6% |
| the same, and every return of the cell reached its receiver through direct calls | 7.6% | 5.5% |
| that last row as a share of an optimised build's cells | 8.2% | 5.7% |
| of which `Some` | 5.0% | 3.7% |
| of which tuples | 2.8% | 1.7% |
| of which other constructors and list cells | 0.5% | 0.3% |
| that row as a share of the bytes allocated | 5.0% | 3.3% |

1. **The plain rule reaches a little over half of the ceiling.** The rule is
   GHC's for constructed product results: every value a function can return
   is a cell it builds there, a literal, or the result of a call or tail call
   of a function that qualifies. 6,049 of the compiler's 39,101 emitted
   functions qualify. What the rule leaves out is mostly sum types with a
   path that hands back a held value (the parser's result type, list cells)
   and results that reach their receiver through a closure or a dictionary.
2. **The rule costs no cell.** A qualifying function never returns a cell it
   merely held, so its caller never has to rebuild one that existed. Where the
   receiver hands the value on (2.1% of cells on `check`) or keeps it (3.3%),
   the receiver builds the cell the function would have built.
3. **Few functions carry it.** 300 functions build any such cell on `check`
   and 51 build nine tenths of them (453 and 71 on the emitter). The largest
   is `map.get` at a `String` key: 4.4 M of its 8.0 M `Some` cells are dropped
   on the spot.
4. **By bytes it is smaller than by cells**, because a `Some` is 16 bytes
   against a mean of 33. Collections follow bytes. Taking the collector's
   third of `check`'s instructions by the 5.0% of bytes and about 35
   instructions a cell for the allocation, its stores and the receiver's
   loads gives about 3% of `check`'s instructions. That is a projection; no
   build was made.

The machine side holds: LLVM returns two and three words in registers under
the convention emitted functions use, and a guaranteed tail call between two
functions that return a pair stays a jump (`register-returns.ll.txt`; four
words go through memory on the caller's stack).

## Method and controls

- **Counts and frames** as in the frame lifetime report: `instrument.py rc
  --owned`, then `frames.py`.
- **Return values:** `frames.py --retval` hands the value of each ordinary
  return to the runtime (`returns-runtime.patch.txt`). A returned cell the
  returning activation built is fresh; one a callee returned to it is passed
  on; any other is held. A cell keeps how many returns in a row had it as
  their value and which activation received the last.
- **At a cell's death:** if that receiver is still running, the cell died in
  the receiver's own code (dropped on the spot), under a call the receiver
  made (handed on), or because a cell that held it died. Otherwise it was
  kept. Cells of at most 32 bytes only: a header and up to three words.
- **The rule, statically:** `retstatic.py` reads the IR after `mem2reg` and
  follows each returned value through `phi` and `select` to an allocation
  with a constant header, a literal, or a direct call. `frames.py --static`
  marks those functions and announces each direct call, so the runtime can
  tell an activation whose result could come back in registers: its function
  qualifies, and it was entered by a direct call, or by a direct tail call
  from such an activation.
- **Cells LLVM deletes** are taken out a function, as in the frame lifetime
  report; the table's fifth row and the kinds under it have that correction.
- **Controls:** output equal to the plain compiler's on both workloads; 0
  operations on a dead cell; the same cells freed as every earlier run
  (339,184,200 and 713,083,926). For every returned cell whose receiver was
  running, the number of returns equals the number of frames gone under the
  strict reading of the frame lifetime report (0 disagreements).

## Results

Returned cells at their death on `check`, share of the cells the IR writes,
before the static rule (`raw/check.txt`; the emitter's are in
`raw/emitter.txt`):

| kind | dropped on the spot | handed on | kept |
|---|---:|---:|---:|
| `Some` | 4.9% | 0.9% | 1.6% |
| other constructor | 4.2% | 1.1% | 3.3% |
| tuple | 2.8% | 0.6% | 1.1% |
| list cell | 1.4% | 1.8% | 2.5% |
| string and other pointer-free | 0.7% | 0.0% | 0.1% |

Of 875 M ordinary returns on `check`, 65.6% return no cell. Of the returns of
a `Some`, 88% are of one the returning activation built; of a tuple 69%, of a
list cell 52%, of another constructor 43%.

The functions, `check`, cells dropped on the spot:

- `Some`: `map.get` at `String` 4.4 M, `frontend.ast.identOriginOf` 1.9 M,
  `support.util.lookupAssoc` 1.2 M, `types.tc_solve.collectByParamGo` 1.0 M,
  `list.lookup` at `Ns` 0.7 M.
- tuples: `types.effect_rows.rowFlatGo` 2.1 M,
  `types.tc_mono.tyAppSpineOnto` 1.4 M, `frontend.ast.mapTyInExpr` 1.3 M.
- other constructors, outside the rule: the parser's `expectTok`, `failP` and
  `emit` workers and `types.tc_solve.walkDispatch`, 1.4 to 1.7 M each.

## What a change would be

Not built; read from `compiler/backend/llvm_emit.mdk`.

- The raw worker is the model: a second definition with its own return type,
  the uniform one kept as a wrapper, and a result kept raw only where every
  tail call stays a tail call (`rawRetOk`). The raw worker is about 500 lines.
- A tuple result is the smaller half. A match over several words with no cell
  behind them already exists for a clause chain's parameters (`bindArm`), so
  a caller that matches a call's result would take the worker's words as
  those roots.
- An `Option` result needs one thing more: a scrutinee whose tag is a word of
  its own.
- Other units call the worker, so its existence is part of what a unit
  exposes, as a raw worker's is.

## Limits and follow-up

- One run of each workload; both are the compiler.
- The receiver's side is dynamic. "Dropped on the spot" says the receiver's
  code released the last reference on this run. A receiver that showed the
  value to a call and then matched it counts, and would have to build the
  cell on that path.
- The instruction figure is a projection from bytes and a guessed cost a
  cell. A copying nursery would make these same cells cheap, and the two
  gains would not add.
- The prototype is the local branch `proto/frame-lifetime` on the measuring
  box.
