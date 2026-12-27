# Scalar representation on Core IR

**Status:** PROPOSAL, not built. What is built is described in [REPORT.md](REPORT.md).

## Problem

Two places decide how a `Float` travels. `llvm_emit.mdk` finds raw workers from
the emitter's own types (`collectFloatWorkers`). `wasm_emit.mdk` finds Floats again
from the shape of expressions (`cexprIsFloat`). A `Float` field, tuple slot, `Option`
or array cell is a pointer to a box in both, so an n-body step still allocates
one box for each field it writes. A worker chosen inside one emitter cannot change
what a closure, a method slot or a constructor holds.

## Proposal

Each binder, parameter, result and constructor field of Core IR has a
**representation**: `Word`, `F64`, `U64`, `U32` or `I32`. It is stamped by a pass after
specialization, new in `compiler/ir`, and checked by `core_validate`. Two
nodes convert, and nothing converts implicitly:

- `CBox rep e` makes the word of a raw value;
- `CUnbox rep e` reads the raw value of a word.

The pass is a worker/wrapper split, as GHC's: `f` becomes `f$w`, whose parameters are
raw, and a wrapper `f` with the uniform convention, which closures, dictionaries and
the runtime keep using. A saturated call of `f` is a call of `f$w` with `CUnbox`
arguments; `CUnbox (CBox x)` is `x`. An emitter prints a representation and decides
none.

Rules the pass must keep, as the native workers do:

1. A parameter turns raw only when the body computes with it.
2. A parameter also read as a word carries its box beside the raw value
   (`F64` and `Word`, 0 for none yet), so a box is made at most once.
3. A result turns raw only when each call in tail position returns the same
   representation; otherwise a tail call would have work after it.
4. A raw value is never in a word slot and a word is never only in a raw slot: the
   collector scans words, and `core_validate` can check this one.
5. Evaluation order is the source's. A conversion has no effect and cannot trap.

## Steps

1. Stamp and validate only; both emitters ignore the stamps. Compare the stamps with
   `collectFloatWorkers` on the compiler and the programs of the report.
2. The native emitter reads the stamps, and its own analysis and `static32Kind` go.
3. Wasm reads the stamps: `F64` is a wasm `f64` parameter, and `cexprIsFloat` goes.
4. Raw constructor fields. This changes the heap layout, which the collector's
   descriptors, the C runtime, generic `==` and `debug`, the VM and separately
   compiled units all read, so it is an ABI raise of its own. It is the step that
   removes what `c04_nbody` still allocates.
5. Method workers: a method whose instance is known calls the instance's `$w` entry.

Steps 1 to 3 change no layout and can land alone. The VM keeps boxes: its
instructions work on words, and a stamp would only cost it decoding.

## Not chosen

- NaN-boxing or a tagged float word: every word read would pay for it, and Int's 63
  bits and the collector's pointer test would both change.
- Raw Floats in closure calls: the convention between a closure and an unknown
  caller has to be one for all types.
