# Findings: the write path reads the catalog (S-catalog-write)

Measured with the CLI built from this slice and `sqlite3` 3.46.1.

1. **`CREATE TABLE IF NOT EXISTS t(...)` and `CREATE TABLE main.t(...)` now parse as statements.**
   The strict parser rejected both; the catalog's `createTableP` reads them (census shapes D40 and D41
   are stored texts it must read) and stores `CREATE TABLE t(...)`. `IF NOT EXISTS` on a new name creates the
   table as `sqlite3` does. On an existing name the CLI prints `error: table users already exists` where
   `sqlite3` succeeds and changes nothing: loud, not silent, and the same verdict (an error) as before.
   `temp.t`, `other.t`, `TEMP`, `AS SELECT` and a stored generated column stay rejected (`dml_probe` rows).
2. **A database holding a view or a trigger is now refused for every write.** The rewrite dropped them with
   `integrity_check` still `ok`. The message names the entry: `cannot mutate: database has a view named v
   (would be silently dropped)`. Rows: `write: a view or a trigger refuses ...` in `sqlite/test/dml_oracle_test.mdk`.
3. **`CREATE TABLE USERS(...)` on a database holding `users` was accepted at base** (the existing-name check
   compared case-sensitively) and wrote a second table `sqlite3` then refused to open
   (`malformed database schema (USERS) - table USERS already exists`). It is now refused
   (`table USERS already exists`); row `CREATE TABLE T (a INTEGER)` in `dmlRejects`. This is the same
   expression, one line, in a function the packet names (`refuseExisting`); it was not in the packet's rules.
4. **`INSERT INTO USERS ...` (a table name in another case) now writes.** The target is found with the
   catalog's case-folding lookup instead of an exact name match. `sqlite3` accepts it.
5. **`UPDATE`/`DELETE` `WHERE` and the right side of a `SET` accept `rowid`/`_rowid_`/`oid` on a table with a
   rowid alias** (`resolveColumn`). `SET rowid = 9` stays `update: unknown column: rowid` (a `SET` target is a
   declared column) and `SET <alias> = 9` stays `cannot UPDATE the INTEGER PRIMARY KEY column`.
6. **Messages that changed** (none is pinned by a test or golden; `delete_negative.golden` and `update.golden`
   keep theirs):
   - `cannot write to a table whose stored schema this library cannot parse (...): <sql>` is now
     `cannot write to table t: <blocker>` (INSERT, UPDATE).
   - `refusing to write: the parsed schema and the reader's INTEGER PRIMARY KEY scan disagree ...` is gone
     (the case it guarded writes now).
   - `cannot mutate: database has WITHOUT ROWID table (not supported)` is now
     `cannot mutate: table t cannot be read: WITHOUT ROWID tables are not supported`.
   - A `CREATE TABLE` with a constraint the library does not enforce is still a parse error; its text is now
     the blocker with a position (`error: DEFAULT on column 'a' at 36`, `error: WITHOUT ROWID table at 40`).
   - `DELETE` on a table with a blocker still writes (it never checked the schema); `INSERT` and `UPDATE` refuse.
7. **Not examined:** a database that holds `sqlite_sequence` (an `AUTOINCREMENT` table elsewhere) is carried
   through a rewrite as an ordinary readable table, as at base.
