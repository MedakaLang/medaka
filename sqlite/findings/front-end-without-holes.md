# front-end-without-holes — findings (sprint sqlite-front-end-without-holes)

## F1 — a value group of mutually recursive parsers is refused as cyclic until a `deferPure` breaks it

- **Category:** surprising-semantics
- **Severity:** workaround-required
- **Repro:** merge the query grammar and the expression grammar into one module so `IN (SELECT …)` recurses by name: the compiler reports `T-CYCLIC-VALUE` for the statement values.
- **Expected:** parser values that recurse through a `defer` continuation are accepted.
- **Actual:** five statement values must start their `defer` block with `deferPure`, as the module already did for its expression grammar.
- **Workaround:** `deferPure` at the head of each of the five values.
- **Notes:** the spike (run, native, wasm) found it before anything moved; the licensed fallback (`sqlExprWith`) was not needed.

## F2 — a doctest line that names several SQL keywords trips the shout check when it is moved

- **Category:** tooling
- **Severity:** annoyance
- **Repro:** moving a doctest whose expected text holds three or more capitalised keywords into a new module (no lint baseline row there).
- **Expected:** a doctest value is data.
- **Actual:** the moved line is a shouting-comment finding; three doctests were reworded weaker and restored in `S-callers` by rewording the sentence around the value.
- **Workaround:** reword the surrounding sentence, keep the expected value.

## F3 — `sqlexec`'s doctests passed on the eval engine and failed natively for a missing import

- **Category:** tooling
- **Severity:** annoyance
- **Repro:** `medaka test lib/sqlexec.mdk` natively reported `unbound variable AMul` for seven doctests; the floor gate runs them on the eval engine, where the name resolved leniently.
- **Expected:** both engines agree on an unbound name.
- **Actual:** the import (`ArithOp(..)`) now travels with the tree in `sqlast`; the count is 7 of 7 on both engines.

## F4 — the mutable-state boundary row sees an `Array` only as a token of a printed top-level type

- **Category:** tooling
- **Severity:** annoyance
- **Repro:** a `sqlite/lib` top-level value of type `Map k (Array v)`, of a `data` type with an `Array` field, or `ts : (Hole, Int -> Int)` (any type containing `->` is skipped).
- **Expected:** the row names every top-level value that holds mutable state.
- **Actual:** the row flags a top-level value whose printed type contains `Array` as a token reached through `List`, `Option`, `Result`, `String` and the scalars, and so `p : (Array Int, Int)` and `t : (Int, Array Int)` are flagged; an `Array` hidden inside a `data` type (a `Cell` holds one for a blob) is not, because resolving it through `data` flagged 78 real bindings. A `Ref` is resolved through `data` and `newtype` declarations to any depth, and flagged anywhere in a type.
- **Workaround:** none needed today; the row reads `data` and `newtype` declarations as source text, one declaration per line plus its indented lines.

