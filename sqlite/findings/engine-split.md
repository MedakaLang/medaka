# engine-split — findings (sprint sqlite-engine-split)

## F1 — the eval engine is stricter than native and wasm about positional records and top-level initialisation

- **Category:** surprising-semantics
- **Severity:** workaround-required
- **Repro:** a record of a record-syntax type built positionally, or a top-level parser value that reaches its own group without a leading `deferPure`, runs on the native engine and panics on `medaka run` (the eval engine reports the value as evaluating its own group).
- **Expected:** all three engines agree on whether a program runs.
- **Actual:** the eval engine is stricter about initialisation order than native and wasm; sprint 4 and this sprint met it again when a row built a record positionally.
- **Workaround:** build records by field; start a recursive parser's `defer` block with `deferPure ()`.

## F2 — doctests that pass on the eval engine can fail natively over a name only one engine resolves

- **Category:** tooling
- **Severity:** annoyance
- **Repro:** moving the evaluator's doctests to a new module without its `ArithOp(..)` import: eval resolved the name, native did not.
- **Expected:** both engines agree on an unbound name.
- **Actual:** `medaka test` is run on both engines for every module that holds doctests; the per-module table in `census/doctest_counts.tsv` is the guard.
- **Workaround:** the doctest floor is checked on eval AND native after every move.

## F3 — `make docs-links` goes red when a module a document cites is deleted

- **Category:** tooling
- **Severity:** annoyance
- **Repro:** deleting `sqlite/lib/aggregate.mdk` leaves citations in `compiler/EMITTER-GAPS.md` and `archive/design/WASM-FLOAT-TYPING-DESIGN.md`, outside the sprint's surface; a new module named `plan` makes an exception row in `test/DOC-LINK-EXCEPTIONS.txt` stale.
- **Expected:** a sprint confined to `sqlite/` can move modules.
- **Actual:** the check reads the whole tree; the sprint ran with the failure named in its contract (§6) and the two-line edit is owed to the PR that merges the branch into `main`.
