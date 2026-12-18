# Runtime-trap-format unification — design

**Status:** OPEN, but the `Array.set`/`Vector.set` OOB row is discharged: `setInPlace`
(`stdlib/array.mdk`) and the `IndexMut (Vector a)` impl (`stdlib/vector.mdk`) both raise
the `indexErrorAt` extern, so interp and native now agree on
`[E-INDEX-OOB]: index N out of bounds`. What remains open is the wasm trap collapse
(§7 fork 1), `Array.blitInPlace`'s five bare `panic`s (`stdlib/array.mdk:385-393`), and the
absent loc on native/wasm (§5). Staged-and-ready open work (reproduction matrix, target
format, touchpoints, staging plan already written); resolves
`compiler/RUNTIME-DESIGN.md`'s explicitly-deferred "panic unwind model" item.

Status: DESIGN (2026-07-07, read-only scoping over `90d775fd`, every row reproduced
on the built binary incl. wasm via Node 24). Playground-filed deferred item. The four
backends trap differently on the same runtime error.

## 1. Reproduction matrix (what the user SEES)
All exit 1.

| Trap | interp (`run`) | native binary | wasm (node) | playground |
|---|---|---|---|---|
| div-zero | `f:L:C: runtime error [E-DIV-ZERO]: division by zero` | same, **no loc** | `divide by zero` (**engine trap, no code/msg**) | `program panicked` |
| mod-zero | `f:L:C: … [E-MOD-ZERO]…` | same, no loc | `remainder by zero` (engine) | `program panicked` |
| non-exhaustive | `f:L:C: … [E-NONEXHAUSTIVE-MATCH]…` | same, no loc | `unreachable` | `program panicked` |
| array/list OOB `.[i]` | `f:L:C: … [E-INDEX-OOB]: index N…` | ~~no index N~~ → `index N` (no loc) since #1787 | array: `[E-INDEX-OOB]: index N` since #1787; **list `.[i]` = hard wasm emit gap** | `program panicked` |
| `Array.set`/`Vector.set` OOB | `stdlib/array.mdk:L:C: … [E-INDEX-OOB]: index N…` (**stdlib loc, not the caller's**) | same, no loc | as the `.[i]` row — shared `indexErrorAt` lowering | `program panicked` |
| user `panic "msg"` | `f:L:C: [E-PANIC]: msg` | same, no loc | `unreachable` (**msg dropped, partial stdout LOST**) | `program panicked` |
| no `main` | `program has no 'main' binding` (bare) | `emitter failed … no main` (bare) | build-time | build-time |

**Reads:** interp/native now agree on code and message for every coded trap and differ
only in **loc** (interp has it, native does not). **Wasm is the real gap** (engine text
not Medaka's; `unreachable` collapses nonexhaust/panic). The **playground erases
everything** (`worker.js:99` `/unreachable|trap|RuntimeError/i` → one generic `program
panicked` for all five). The two under-coded non-wasm paths this matrix once named —
stdlib set-OOB and native user-`panic` — are both coded now, the first via
`indexErrorAt`, the second by `mdk_panic` prefixing `runtime error [E-PANIC]: `.

## 2. Target format
Per trap, stderr, exit 1: `[<file>:<L>:<C>: ]runtime error [E-CODE]: <message>`.
Codes reuse the landed set (`E-DIV-ZERO`/`E-MOD-ZERO`/`E-NONEXHAUSTIVE-MATCH`/
`E-INDEX-OOB`/`E-PANIC`). Loc prefix present when available (interp always; native/wasm
only if the Core-IR-loc project lands — see §5). Message+code consistent even without
loc. Bad-main → the diagnostic channel as a coded driver diagnostic (`E-NO-MAIN`).

## 3. Touchpoints (grouped)
- **(1) eval.mdk** (IN seed graph): `:693` `panic "non-exhaustive match"` →
  `runtimePanic` (infra `:1664`, `currentEvalLoc` `:1649`); `:2214/:2248/:2458`
  no-main panics → diagnostic channel (`E-NO-MAIN`), share one builder; `:2462`
  `main:Async` panic → coded+located.
- **(2) stdlib/array.mdk, stdlib/vector.mdk** (NOT in emitter graph): the
  `setInPlace`/`IndexMut` half is **done** — both raise `indexErrorAt`
  (`stdlib/runtime.mdk:200`), which is the coded-OOB seam fork 4 asked for, so the
  "stdlib has no `runtimePanic`" constraint is answered. Still bare `panic`:
  `Array.blitInPlace`'s five argument checks, `stdlib/array.mdk:385-393`.
- **(3) runtime/medaka_rt.c** (NOT in seed graph, C): `mdk_oob:192`, `mdk_div_zero:345`,
  `mdk_mod_zero:349`, `mdk_nonexhaustive_match:360` already coded (loc blocked, §5;
  `mdk_oob` could take the index arg → `index N` -- **DONE, #1787**, though not the way
  this line assumed: rather than change `mdk_oob`'s own signature (its remaining callers
  are bounds checks with no index in hand), #1787 added a PARALLEL `mdk_oob_at(index)`
  plus the `indexErrorAt` extern the prelude's Index/IndexMut impls raise, and gave wasm
  the matching numbered trap.  `mdk_oob()` survives for the argument-less sites);
  `mdk_panic` wrapping its message with `runtime error [E-PANIC]: ` — **done**,
  `05720f053`.
- **(4) typecheck.mdk `:969-970`/`:997`** (IN seed graph): dedup the T-EFFECT-PARAM
  "must end in '*'…" message into one builder.
- **(5) wasm_emit.mdk** (NOT in LLVM seed graph): `panic` lowering `:941-944/:1252` →
  `unreachable` (msg dropped); division `:4196-4197` raw `i64.div_s/rem_s` **no
  guard** (native peer `llvm_emit.mdk:2626` `emitIntDivZeroChecked`); OOB/nonexhaust
  `unreachable` `:3957-3969/:2650/:3001`. To carry a message: a wasm trap helper
  streaming bytes via the existing `mdk_write_err_byte` host import before trapping.
  Consumers: `playground/worker.js:94-104`, `test/wasm/run.js:122`.

## 4. Seed re-mint (verified by import trace)
- eval.mdk (1) → IN seed graph (imported by the driver) → **re-mint owed**.
- typecheck.mdk (4) → IN seed graph → **re-mint owed**.
- stdlib array/vector (2) → NOT in emitter graph (compiler uses low-level externs)
  → no re-mint (but the seam's native lowering may touch runtime_rt.c/emitter).
- runtime_rt.c (3) → C, not in seed → no re-mint.
- wasm_emit.mdk (5) → not in LLVM seed → no LLVM re-mint.
Batch B1+B3 (the two in-graph edits) into ONE re-mint.

## 5. Core-IR-loc blocker
Native/wasm traps carry no loc because Core IR drops source spans (genuinely blocked
on threading `Loc` through Core IR — a large separate project). **Message+code
consistency = ~90% of the beginner win and needs NONE of it.** Recommended scope
EXCLUDES Core-IR locs; the residual gap is only "interp has file:L:C:, native/wasm
don't" (precision degradation, not identity inconsistency). Partial loc win without the
project: `mdk_oob` printing `index N` -- **taken, #1787** (via `mdk_oob_at`; see (3)).

## 6. Staging (ascending risk)
| Bite | Scope | Model | Re-mint |
|---|---|---|---|
| B1 | typecheck.mdk (4) dedup message builder | Sonnet | yes (in-graph, mechanical) |
| ~~B2~~ | ~~medaka_rt.c (3): `mdk_panic` → `[E-PANIC]` prefix; `mdk_oob(index)` → `index N`~~ **DONE** — the index half as `mdk_oob_at` + wasm parity (#1787), the `mdk_panic` half in `05720f053` | Sonnet | no |
| B3 | eval.mdk (1): route `:693`/`:2462` via `runtimePanic`; no-main → `E-NO-MAIN` | Opus | **yes — make seed** |
| B4 | stdlib array/vector (2): coded-OOB seam — **done** for `setInPlace`/`IndexMut` via `indexErrorAt`; `Array.blitInPlace`'s five checks remain | Opus | no (stdlib) |
| B5 | wasm_emit.mdk (5): divisor guard + coded trap text via `mdk_write_err_byte` + surface in worker.js/run.js | Opus | no (wasm from source) |
Order B1→B2→B3→B4→B5; batch B1+B3 re-mint.

## 7. Design forks
1. **Wasm: coded message text vs stable code + generic text.** Full parity (B5) = a
   real emitter change (trap preamble streaming the coded message + `unreachable`, +
   teach `worker.js`). Cheaper: keep `unreachable`, map distinguishable engine signals
   to codes — feasible only for div/mod ("divide by zero"/"remainder by zero");
   `unreachable` is indistinguishable across nonexhaust/OOB/panic → generic
   `program panicked` is the floor without the emitter change. **In scope for 0.1.0?**
2. **Wasm divisor guard** — codegen change to a hot arith path; worth it vs engine
   trap + playground string-map?
3. **Wasm partial-stdout on trap** — `run.js:122` loses pre-trap stdout (native +
   playground preserve it); one-line flush for parity — in scope?
4. **Stdlib coded-OOB seam (B4):** SETTLED as the primitive — `indexErrorAt : Int -> a`
   (`stdlib/runtime.mdk:200`), lowered per backend, not compiler special-casing of
   `"…out of bounds"` panic strings. Open residue: whether `Array.blitInPlace`'s five
   argument checks get a seam of their own or reuse this one.
5. **User-panic code identity:** SETTLED — native user `panic` prints
   `runtime error [E-PANIC]: <msg>`, matching the interpreter minus the loc.
6. **`main : Async`** — the repro surfaced `Unknown effect: Async`, not the
   runAsync-missing panic (`eval.mdk:2462`). Confirm the trigger before coding.
7. **Exit codes** — already uniformly 1; confirm that's intended.

Critical files: `compiler/eval/eval.mdk`, `runtime/medaka_rt.c`,
`compiler/backend/wasm_emit.mdk`, `stdlib/array.mdk` + `stdlib/vector.mdk`,
`playground/worker.js` (peer `compiler/backend/llvm_emit.mdk:2626`).
