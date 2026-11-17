# catalog-model — findings (sprint sqlite-one-catalog, slice S-catalog-model)

## F1 — a record field shared by three types is ambiguous in a lambda

- **Category:** ergonomics
- **Severity:** workaround-required
- **Repro:**
  ```medaka
  -- Column, Table and Index each declare `name` (and `columns`, `rootPage`).
  map (t => t.columns) tables
  ```
- **Expected:** the type of `tables` fixes `t`, so `t.columns` resolves.
- **Actual:** `ambiguous field `.columns`: it is declared by `Index` and `Table` and the record type is undetermined; annotate the record, as in `(r : Index).columns``
- **Workaround:** a one-line helper with a signature (`tableColNames : Table -> List String`), which is what the contract's §4 F6 predicted. A doctest cannot define a helper, so its examples go through exported functions (`columnNames`, `isOk`) instead of field lambdas.
- **Notes:** the lambda's parameter type is not propagated from the argument that follows it in `map f xs`.

## F2 — `medaka check <file>` prints every inferred signature on success

- **Category:** tooling
- **Severity:** annoyance
- **Repro:** `./medaka check sqlite/lib/catalog.mdk | head -60`
- **Expected:** silence, or a summary line, on success.
- **Actual:** on success, a 160-line list of `name : type` lines (exit 0).
- **Workaround:** redirect to a file, read `$?`, then `grep -n error` the file.
- **Notes:** on a failing check the errors printed alone, so the list only appears on success.
