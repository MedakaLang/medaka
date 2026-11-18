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
