# catalog-read — findings

**Status:** CLOSED. Written by the `S-catalog-read` slice of sprint `sqlite-one-catalog`.

## F1 — `rowid` on a table with no alias is also loud on D10 and D42

- **Category:** surprising-semantics
- **Severity:** annoyance
- **Repro:**
  ```sh
  sqlite3 t.db "CREATE TABLE t(id INTEGER PRIMARY KEY DESC, name TEXT); INSERT INTO t VALUES (7,'ada'),(9,'bob')"
  sqlite/main t.db "SELECT rowid, name FROM t"
  ```
- **Expected:** `1|ada` and `2|bob`, which is what `sqlite3` prints.
- **Actual:** an `unknown column` error. At the sprint base the same question printed the
  right lines on D10 (by accident: the text scanner took `id` for the alias, and `SELECT *`
  on that table was wrong instead) and a wrong answer on D42.
- **Workaround:** none; this is census class X2 (a table with no rowid alias has no `rowid`
  column in the cell rows). The sprint contract's X2 list (D14 to D17, D37) omitted D10 and D42,
  which have no alias either. `oracle_test`'s `read:` row leaves the third question ungraded
  for them as it does for the contract's five.
- **Notes:** answering it needs the rowid carried beside the cells of a table with no alias,
  not a catalog change.

## F2 — the packet's grep for `columnNames` in `select.mdk` cannot be empty

- **Category:** tooling
- **Severity:** annoyance
- **Notes:** `sqlite/lib/select.mdk` calls `lib.sqlite.columnNames db name` (SELECT * naming),
  which the packet keeps and defines as the catalog's names. It no longer reads `CREATE` text;
  the word still matches the acceptance grep. `pkColumnIndex` and `schemaSql` do not.
