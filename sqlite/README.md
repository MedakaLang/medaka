# sqlite

A SQLite database file reader and writer, plus a small SQL engine, written in Medaka
(`lib/`: B-tree page parsing, record encoding, a SQL tokenizer and parser, the evaluator (`eval`), the planner (`plan`), the executor (`select`),
and mutate paths). It builds on `../parsec`. The `*_demo.mdk` and `*_probe.mdk` files at this
level are runnable examples and probes of one feature each; `test/` holds the project's
checks and `findings/` records design findings from building it. Run a demo with
`medaka run sqlite/<name>_demo.mdk`.

## Where the file is touched

Every function in `lib/` is a pure function on a `Db` (a database image plus its schema, read
once). The one module that reads or writes a database file is `lib/dbfile.mdk`: `load`, `commit`
and `transact`, each naming its path in its effect row (`<path>*`: they also look at `<path>-journal` and
`<path>-wal`, and refuse, status 69 with the file untouched, one that `sqlite3` would roll back or replay when it opens
the database). A commit is staged beside the file and renamed over it. `main.mdk` is the CLI; its manifest is checked in under `capabilities/` with the
manifests of `notes_demo.mdk`, which shows the narrow one for a program with a literal path, and
`test/inlang_test_oracle_test.mdk` checks that `lib/` has no effect row outside `dbfile` and that
the manifests are what `medaka manifest` prints.

## The command line

`main.mdk` takes `<db>` (the schema), `<db> <table>` (its rows) or `<db> "<SQL>"` (one
statement). Success exits 0 and stdout carries rows only. A refusal prints one line on stderr
(`error: <message>`; the schema and table forms print `Error: <message>`, an unopenable file
`Error opening <path>: <message>`) and exits with the SQLite result code of its class, as
`sqlite3` does: 1 a wrong statement, 19 a constraint, 20 a datatype mismatch, 11 a corrupt file,
26 not a database, 10 a host failure, 2 an internal fault. 69 is the library's own: a valid
statement it declines by design and `sqlite3` runs. The usage line goes to stderr and exits 1.
Callers decide by the status, never by the text (`lib/dberror.mdk`).

## What the SQL surface answers

A comparison converts its operands by SQLite's affinity rules and orders them by the one value
order (`lib/recordfmt.mdk` `compareValues`: NULL, numbers, text under the column's collation,
blob), so `WHERE id = 9` on a TEXT key, an `IN (SELECT …)` across types and a seek through an
index answer as `sqlite3` does. `rowid`, `_rowid_` and `oid` name a row of any table. Every
identifier `CREATE TABLE` accepts (quoted, bracketed, backtick, non-ASCII, `$`) works in every
statement, and a bare keyword is a name wherever `sqlite3` takes it as one (`lib/sqltoken.mdk`).
One conversion (`lib/eval.mdk` `coerceNumericCell`) reads a value as a number for truthiness, arithmetic, `sum` and `avg`;
one lexer (`lib/sqltoken.mdk`) skips `--` and `/* */` comments and reads a number as one token (hex, `1_0`, `.5`, a number glued
to a name is refused); an `ON` may name a later table only where `sqlite3` accepts it. A standing fuzzer grades these against
`sqlite3`: `test/sql_gen.mdk` draws statements from a seed, `fuzz_probe.mdk` runs one through the CLI's SQL path
(`sql_path.mdk`), `test/sql_fuzz.mdk` runs both engines and grades the pair, and `test/fuzz_fresh.mdk` runs fresh seeds
(`medaka build` it; `medaka run` refuses a program that spawns processes). The census that grades the rest is
`test/sql_corpus.mdk` run against `sqlite3`; what stays loud on purpose is listed in `docs/design/SQLITE-REDESIGN.md` §10.

## What a write does to the file

A write rebuilds the whole file from one description (`lib/dbwriter.mdk`: `DbImage` and `build`; the typed
`lib/writer.mdk` `buildTables` lowers to it through the catalog). The rebuild keeps what `sqlite3` keeps: the page size
and the reserved bytes of every page, `user_version`, `application_id`, `default_cache_size`, views (verbatim) and the text
of each `CREATE TABLE` as `sqlite3` stores it. It advances the file change counter and the schema cookie, and a statement that
changes no stored row writes nothing. It refuses, with status 69, a database that uses `auto_vacuum`, one whose schema
format is 1, 2 or 3, and one that holds a trigger. A duplicate rowid, a row of the wrong width and a schema-name
collision are an `Err`, not a corrupt file. `test/sql_fuzz.mdk` grades the written file against `sqlite3`'s (the header
field by field, whether either changed the file, and a read of each). What differs on purpose is listed in
`docs/design/SQLITE-REDESIGN.md` §10 (K13 to K19).

## The front end

The syntax tree, `Stmt`, `dumpExpr` and the operator texts are in `lib/sqlast.mdk`; the one grammar is `lib/sqlparse.mdk` (`parseStmt`, `parseQuery`, `parseSqlExpr`); both inline renderers are `lib/sqlrender.mdk`; the typed builders (`eCol`, `withWhere`, …) are `lib/sqlbuild.mdk`; `lib/select.mdk`, `mutate.mdk` and `sqlexec.mdk` run a tree against a `Db`, and `queryString` lives in `sqlexec`. No module re-exports another's names, and a boundary row in `test/inlang_test_oracle_test.mdk` fails when the parser imports the engine.
