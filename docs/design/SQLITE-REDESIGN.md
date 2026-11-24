# SQLite library redesign: a pure engine, one catalog, one shell

**Status:** sprints 1, 2, 2b, 3, 4, 5, 7 and 8 LANDED 2026-11-17, 2026-11-18, 2026-11-23 and 2026-11-24 on the branch `sqlite-redesign` (`sqlite-one-catalog`, `sqlite-one-shell`, `sqlite-sql-fidelity`, `sqlite-errors-have-a-class`, `sqlite-front-end-without-holes`, `sqlite-engine-split`, `sqlite-one-coercion`, `sqlite-one-image`); sprint 6's question was answered by sprint 8, and the SQL surface and the writer are otherwise as §10 lists. A re-evaluation of the `sqlite/` dogfood project against
the language as it is now, with a target architecture and a sprint order. The later
sprints are outlined in §8. The decisions in §9 were run
through the `decision-triage` skill and none is brought to Val; she can overturn any of
them in one line. All work lives on the branch `sqlite-redesign` until CI can run again.

Every `file:line` below was read at `1a46b2288`. Every claim marked *probed* was run on
the binary built from that commit, on `run`, the native build and the wasm build unless
it says otherwise.

## 1. What exists

`sqlite/` reads and writes real SQLite files and runs a useful subset of SQL over them:
21 modules and 12,830 lines under `sqlite/lib/`, a CLI (`sqlite/main.mdk`), 41 demo and
probe programs beside it, six gates that compare its answers with the `sqlite3` CLI, a
floor gate for its in-language tests and a gate that compares native with wasm. It was started in June 2026, before named authorities, authority-indexed data,
pattern-ranging binders, `Bytes`, effect-indexed types and the record fixes existed.

Three things about it are right and stay:

- **Bytes first.** The reader is a pure function of a byte image. That is why the wasm
  port needed no library change and why every query test runs without a file.
- **The oracle.** Each gate asks `sqlite3` the same question at run time. A design
  change is safe to make because that comparison does not move.
- **Typed results by closure.** `RowType a` carries its decoder, and `Expr a` is a
  phantom layer over one untyped tree. Neither needs a language feature Medaka lacks.

## 2. What is wrong: effects

**E1. Every row is a bare label.** The library has 15 signatures with a row
(`sqlite/lib/sqlite.mdk:99`, seven in `sqlite/lib/mutate.mdk`, four in
`sqlite/lib/writer.mdk`, `sqlite/lib/dbwriter.mdk:1173`, two in
`sqlite/lib/sqlexec.mdk`). All say `<FileRead>` or `<FileWrite>` with the path
argument unnamed, although the externs beneath them are declared
`(path : String) -> <FileRead path> ...`. The library discards the authority at its
own boundary, so a program that opens one fixed database is charged the whole file
system, and the run-time confinement that a path grant buys is never armed.

*Probed:* `medaka manifest sqlite/main.mdk` prints `FileRead = true`, `FileWrite = true`,
`IO = true`. The same shape with a named path prints `FileRead = "data/app.db"` (§5.2).

**E2. The row is smeared over four layers.** `openDb`, the `write*` twins of every
`build*` function, `rewriteTable` and its three callers, `createTableIn`, `execStmt`:
each is a pure computation with a one-line read or write attached. The pure half
exists (`rewriteImage`, `sqlite/lib/mutate.mdk:255`) and is private.

**E3. The engine's API is a path.** `insert path table ...`
(`sqlite/lib/mutate.mdk:559`) opens the file, rewrites it and writes it, once per
statement. Two statements cannot share one read, a statement cannot run against a
database that is not a file, and so the wasm tandem gate covers queries in memory but
reaches `INSERT`, `UPDATE` and `DELETE` only through one file probe.

**E4. A write is not atomic.** `writeFileBytes path img` truncates the database and
then writes it. The header of `sqlite/main.mdk` promises that a refused statement
cannot leave a half-written file, which is true, and a crash during the write loses
the database, which it does not say.

**E5. The CLI's row says nothing.** `main : <IO, FileRead, FileWrite> Unit`
(`sqlite/main.mdk:154`). `IO` already contains the other two. What the CLI performs is
`<Stdout, FileRead, FileWrite>`.

**E6. Two top-level `Ref`s wire modules together.** (CLOSED by sprint 4: see §5.5.) The expression grammar needed the
query grammar for `IN (SELECT ...)` and the query grammar needs the expression grammar,
and they sit in two modules. The cycle is closed by `subqueryParserHole` and
`subqueryRenderHole` (`sqlite/lib/sqlparse.mdk:159`), which each entry point of
the statement parser's module (`sqlstmt`, since merged into `sqlparse`) must remember to fill. `Parser a` is `ParserE <> a`, a
computation the type says performs nothing, and one of them writes a global. Mutation
is not an effect in Medaka, so nothing reports it; a caller that renders an expression
without the install gets the text `<IN-subquery renderer not installed>`. The lesson
for the design is that module wiring must not go through state the row cannot see.

**E7. Failure is a string.** (CLOSED by sprint 3: see §5.4.) Every function returned `Result String`. The CLI decided
its exit code with `startsWith` on the message (`isSchemaNotUtf8Refusal`,
`sqlite/lib/mutate.mdk:146`), and the planner treated every `Err` from an index seek as
"no index, scan instead" (`sqlite/lib/select.mdk:2516`), which made a corrupt index
indistinguishable from an absent one.

## 3. What is wrong: architecture

**A1. The schema has four readers, and two of them disagree (S0).** A table's columns
are described by `SchemaEntry` (strings from `sqlite_master`), by `CreateTable` and
`ColDef` (the strict parser in the `schemadef` module, deleted in sprint 1), by `TableSchema` and
`Column` (`sqlite/lib/writer.mdk:51`), and by three character scanners over the
stored `CREATE` text: `pkColumnIndex`, `columnIndex` and `colNamesOf`
(`sqlite/lib/sqlite.mdk:282`, `:326`, `:437`). The query path uses the scanners. The
rowid alias is found by a case-sensitive search for the literal `INTEGER PRIMARY KEY`.

*Probed against `sqlite3` 3.46.1:* for a table `sqlite3` created as
`create table t(id integer primary key, name text)` holding rows 7 and 9,
`SELECT id, name FROM t` prints `|ada` and `|bob`, and `SELECT name FROM t WHERE id = 9`
prints nothing. The same happens for two spaces between `INTEGER` and `PRIMARY`, and for
`INTEGER NOT NULL PRIMARY KEY`. A quoted identifier (`"id"`) or a comment inside the
column list is `unknown column`. Exit code 0 in the silent cases. Most databases not
written by this library look like one of these.

The write path knows: `ipkCheck` (`sqlite/lib/mutate.mdk:290`) compares the scanner
with the parser (`ipkAgrees`, in the `schemadef` module, deleted in sprint 1) and refuses to write when
they differ, and `CREATE TABLE` stores a
normalised rendering instead of the user's text so that the scanner can find the alias
later. Both are one fact computed twice and reconciled at run time.

**A2. The catalog is re-read on every question.** `Db` is a header and the bytes
(`sqlite/lib/sqlite.mdk:41`). `findTable` decodes page 1 again on each call
(`:191` through `readSchema`, `:125`), and a query asks several times: once to plan,
once to resolve columns, once per joined table.

**A3. Tables travel as anonymous tuples.** A table to write is
`(String, String, Option Int, List (Int, List Cell))` or its twin without the rowid,
spelled out 19 times across `sqlite/lib/mutate.mdk`, `sqlite/lib/dbwriter.mdk` and
`sqlite/lib/writer.mdk`; a joined source is a 5-tuple
(`sqlite/lib/select.mdk:3167`). Because the tuple has no slot for an index, a rewrite
drops indexes, and so every mutation refuses any database that has one
(`sqlite/lib/mutate.mdk:151`), although the library can both write an index and seek
through one.

**A4. One module is six.** (CLOSED by sprint 5: `eval`, `plan` and `select` are three modules, see §5.6.) `sqlite/lib/select.mdk` was 3,613 lines: the syntax tree,
the typed builders, a renderer, the expression evaluator with SQLite's value
semantics, the scalar function library, the planner, and the join and grouping
executor.

**A5. Superseded surfaces are still exported.** (CLOSED by sprint 5: `aggregate`, `query`, `indexlookup` and the placeholder `render` are deleted and their demos and probes ported.) `aggregate` called
itself a compatibility shim that new code should not use. `query` is the
phase-one "decode, then filter" scan. `render` (`sqlite/lib/select.mdk:809`) produces
SQL text with `?` placeholders and a bind list for a server that does not exist; the
engine executes the tree directly, and a second renderer (in `sqlstmt`, now `sqlite/lib/sqlrender.mdk`)
prints the same tree with literals inline.

**A6. Types are shaped by compiler bugs that are fixed.** `ColDef`, `CreateTable`,
`Stmt` and `Compound` are positional, `sqlite/lib/writer.mdk` reads records only by
destructuring, and `AggQuery`'s fields carry an `aq` prefix, each with a comment naming
a cross-module record defect. *Probed:* two modules with records that share field
names, read by dot access and written by record update, give the right answer on all
three engines; `sqlite/findings/verify_compiler_bugs.sh` reports B2 fixed. One
workaround was still needed when this was written: a partially applied constructor did not emit on wasm (B1w, two
sites in `sqlite/lib/sqlparse.mdk`). The wasm emitter has since been fixed and sprint 4 removed the workaround.

**A7. `Array Int` at the boundary.** `fromBytes` takes an `Array Int` and converts
it; the builders return one. `Bytes` is the type for this everywhere else.

## 4. The laws

Later sprints cite these by number.

- **L1. One shell.** Exactly one module under `sqlite/lib/` has a row in any
  signature. Every other module is pure, and a test checks it.
- **L2. A path is a named authority.** Every shell function names its path argument
  in its row. No signature in the project says `<IO>`.
- **L3. A statement is a function on a database value.** The engine never sees a
  path. A transaction is a pure step and one commit.
- **L4. One fact, one producer.** The schema is parsed once, when the database value
  is made. Nothing else reads `CREATE` text.
- **L5. An error has a class.** A caller decides by matching, never by reading a
  message.
- **L6. No wiring through mutable state.** A module that needs something from a
  module above it takes it as an argument.
- **L7. Bytes at every boundary.** `Array Int` appears only where a file extern
  requires it.

## 5. The target

### 5.1 The database value and its catalog

A database value is the header, the bytes and a catalog built once from page 1.

```medaka-nocheck: signatures of a module this design proposes; the types they mention do not exist yet
public export data Column = Column {
  name : String,
  declaredType : String,
  affinity : Affinity,
  notNull : Bool,
}

public export data Table = Table {
  name : String,
  columns : List Column,
  rowidAlias : Option Int,
  rootPage : Int,
  createSql : String,
  writeBlocker : Option String,
}

public export data Index = Index {
  name : String,
  table : String,
  columns : List String,
  rootPage : Int,
  createSql : String,
}

export data Catalog

readCreateTable : String -> Result String Table
catalogOf : List MasterRow -> Result String Catalog
tableNamed : Catalog -> String -> Option Table
columnIndex : Table -> String -> Option Int
indexServing : Catalog -> String -> String -> Option Index
```

`readCreateTable` is tolerant where SQLite is: it reads any column list `sqlite3`
stores (case, spacing, quoted names, comments, parenthesised types, column and table
constraints) and records what it cannot enforce in `writeBlocker` instead of failing.
Reading never needs to understand a `CHECK`; writing must not ignore one. So the read
path consults the table and the write path consults `writeBlocker` first, and the two
strict refusals of today (`refuseIfUnsupported` and the strict parser's rejections)
become one read of one field. The rowid alias is SQLite's rule: a rowid table with a
single-column primary key whose declared type is exactly `INTEGER`, compared without
case, as a column constraint or a table constraint.

`CREATE TABLE` as a statement parses with the same reader, and the stored text is the
text `sqlite3` would store. `ipkAgrees`, the three scanners and the strict model are
deleted.

As landed by sprint 2b: `Column` gains `collation : Result String Collation` (the
`COLLATE` clause; `Err` holds a collation SQLite does not ship, which a statement that
needs it refuses by name). A resolved name is a `ColumnRef { slot, columnType }` where
`columnType` is the affinity and collation of a declared column and `None` for an
expression's slot. `comparisonAffinity` is SQLite's datatype3 section 4.2 rule over
`Option Affinity` (`None`, an expression, is not `Some AffBlob`, a column of no type).
`indexServing` serves no column whose collation is not BINARY. A REAL column's whole
number reads as a real (`padCells`), as `sqlite3` reads it. The one value order is
`recordfmt.compareValues`: NULL, numbers (an INTEGER against a REAL compares exactly),
TEXT under the collation, BLOB; the index writer, the seek and every comparison, sort,
grouping, `DISTINCT` and `min`/`max` use it.

### 5.2 The shell

One module, called `dbfile` here, holds every function with a row. The checked program
below is the whole shape, with a byte image standing in for the database value.

```medaka
import bytes.{Bytes, fromArrayAssumeByteDomain, toArray}

-- Read-only: an exact path.
load : (path : String) -> <FileRead path> Result String Bytes
load path = map fromArrayAssumeByteDomain (readFileBytes path)

-- A commit writes beside the database and renames over it, so the binder
-- ranges over patterns: the caller is charged the database and its siblings.
commit : (path : String @FileWrite*) ->
  Bytes ->
  <FileWrite path> Result String Unit
commit path img = do
  let staged = path ++ ".medaka-staged"
  () <- writeFileBytes staged (toArray img)
  () <- fsync staged
  rename staged path

-- A transaction: the step is a pure function of the image.
transact : (path : String @FileWrite*) ->
  (Bytes -> Result String (Bytes, a)) ->
  <FileRead path, FileWrite path> Result String a
transact path step = do
  img <- load path
  (next, out) <- step img
  () <- commit path next
  Ok out

touch : Bytes -> Result String (Bytes, Int)
touch b = Ok (b, 1)

report : Unit -> <FileRead "data/app.db", Stdout> Unit
report () = println (map (_ => "read") (load "data/app.db"))

main = println (transact "data/app.db" touch)
```

As landed (sprint 2): `sqlite/lib/dbfile.mdk` holds `load : (path : String) -> <FileRead path> Result
String Db`, `commit` and `transact` over the `Db` value rather than the byte stand-in above. The
commit protocol is longer than the block: a leftover `<path>.medaka-staged` is discarded (the name is reserved); a path that does
not exist is first created as an empty file (so the link test is sound); the staged file is created
at the target's mode (`writeFileMode`), written, flushed, and renamed over the path; and a path that
is a symbolic link, dangling or not, is refused (a rename would replace the link by a regular file,
where a write in place wrote through it); the link and an existing target are left as they were, and
a dangling link's missing target is left as an empty file. The commit also refuses a path that is not
a regular file, a file the caller cannot write itself (a rename needs only the directory), and a
path ending in a slash, and it reserves the staging name `<path>.medaka-staged`. `transact` reads a missing or 0-byte
file as `emptyDb`, writes nothing for a step that fails or returns an unchanged image, and commits
once otherwise. Checked on `run`, native and wasm (the wasm host binds every extern the protocol
uses); the link refusal is exercised through the CLI on native.

As landed (sprint 8): `load`, `transact` and `commit` also look at the database's siblings
before they read or write. A `<path>-journal` that starts with the eight-byte rollback-journal
magic, or a `<path>-wal` that starts with a write-ahead-log magic (`37 7f 06 82` or `37 7f 06 83`),
is refused with status 69 and the file untouched, whether or not `<path>` exists, because
`sqlite3` would roll the journal back or read the frames when it opens the database and this
library would not. A sibling without the magic is ignored, as `sqlite3` ignores it; a sibling the
caller cannot read is `IoError` (10), never absent. The names of the siblings extend the path, so
`load`'s binder is `(path : String @FileRead*)` and a read-only program's manifest says
`FileRead = "<path>*"` rather than `"<path>"`. A symbolic link is the exception the effect rule
forces: a sibling named from `canonicalizePath path` would reach the whole domain, which the
narrow binders reject, so the entry points name the siblings from the path as given, and the
CLI (`sql_path.mdk`, `main.mdk` `runOpen`, where the rows are the bare `FileRead`) resolves the path
first through one exported function, `dbfile.refuseSiblingsResolved`. A library caller that may
be handed a link resolves it first (K16). The texts are `cannot open <path>: <path>-journal holds an unfinished
transaction; sqlite3 rolls it back when it opens the database` and `cannot open <path>: <path>-wal holds write-ahead log
frames; sqlite3 reads them when it opens the database` (`cannot commit <path>: ` before the same bodies from `commit`);
an unreadable sibling is `cannot open <path>: cannot read <path>-journal: <host message>`, status 10.

What the types buy, each *probed*:

- `medaka manifest` on that program prints `FileRead = "data/app.db*"`,
  `FileWrite = "data/app.db*"`, `Stdout = true`. A program that only calls `load`
  prints `FileRead = "data/app.db*"` (sprint 8: it was `"data/app.db"`, before `load`
  looked at the siblings) and no `FileWrite`. A handler's row says whether
  it can change the database.
- The step's arrow has no row, so a step that prints or opens a file is refused by
  `check`. A statement cannot perform IO in the middle of a transaction, and a step
  that returns `Err` writes nothing. The type states the property the CLI header
  now only asserts.
- The staged write, the flush and the rename run on `run`, native and wasm, and the
  staged file is gone afterwards. A crash leaves the old image or the new one.
- The binder is pattern-ranging because `path ++ ".medaka-staged"` is an extension of the
  path; with a plain binder the body is refused. The suffix must not be one `sqlite3`
  interprets (`-journal`, `-wal`, `-shm`).

The CLI takes its path from the command line, so its manifest stays the whole domain
for both file labels, and says `Stdout` instead of `IO`. A checked-in manifest for the
CLI and one for an example program with a literal path are compared by a test, as
`pds/capabilities/` is.

### 5.3 The engine

```medaka-nocheck: signatures of the proposed pure engine; Db, Change, Stmt and DbError are the design's types
fromBytes : Bytes -> Result DbError Db
toBytes : Db -> Bytes
emptyDb : Db

query : Db -> Select -> RowType a -> Result DbError (List a)
apply : Db -> Change -> Result DbError (Db, Int)
run : Db -> Stmt -> Result DbError (Db, Outcome)
```

`Change` is `Insert`, `Update`, `Delete` or `CreateTable`. `apply` returns a new
database value; nothing is written until the shell commits it. The CLI becomes: parse
(pure); for a query, `load` then `query`; for a change, `transact path (db => run db
stmt)`. A read-only statement never acquires `FileWrite`.

As landed (sprint 2): there is no `Change` type and no `apply`. Each verb is its own pure function
(`insert`, `update`, `delete`, `createTable : Db -> ... -> Result String (Db, ...)`), and
`lib.sqlexec.run : Db -> Stmt -> Result String (Db, ExecOut)` runs a parsed statement: `Stmt` is
already the sum of changes, and a third representation would be a translation with no consumer. The
seam for in-place page writes is the verbs' signature. `DbError` is sprint 3.

The whole-image rewrite stays. Replacing it with in-place page mutation is a feature,
not a repair, and `apply : Db -> Change -> Result DbError (Db, Int)` is the seam it
would go behind.

### 5.4 Errors

```medaka-nocheck: the proposed error type; a sketch of its classes, not final constructor names
public export data DbError =
  | IoFailed String
  | NotADatabase String
  | Corrupt String
  | Unsupported String
  | SqlSyntax Int String
  | NoSuchTable String
  | NoSuchColumn String
  | ConstraintFailed String
  | TypeMismatch String
```

The lower layers keep `Result String` inside a module where the string is only ever
shown; the class is attached where a layer's answer crosses into the next. The CLI
matches on `Unsupported` for its exit code, and the planner falls back to a scan only
on "no index serves this column", which becomes an `Option`, not an `Err`.

As landed by sprint 3: one `DbError` in the leaf module `lib.dberror` (it imports the
standard library only), eight classes numbered by SQLite's primary result codes:

| class | exit status | meaning |
|---|---|---|
| `SqlError` | 1 | the statement is wrong for this database, or is not in the grammar this library reads |
| `ConstraintFailed` | 19 | NOT NULL, UNIQUE |
| `Mismatch` | 20 | a value of the wrong storage class where one class is required |
| `Corrupt` | 11 | the file contradicts the format or itself |
| `NotADatabase` | 26 | the file has no SQLite header |
| `IoError` | 10 | the host refused a read, a write, a flush or a rename |
| `Internal` | 2 | an invariant of this library broke |
| `Unsupported` | 69 | a valid statement on a valid database that this library declines and `sqlite3` runs |

`Display` prints the message alone, byte for byte what the library returned as a
`String`; there is no second accessor. The class is attached at the producer for a
module whose failures span classes (`sqlite`, `catalog`'s lookups, the engine, the
write path, `sqlparse`'s and `sqlstmt`'s entry points, `dbfile`); the format layer
(`btree`, `recordfmt`, `recordenc`, `varint`, `overflow`, `wideint`, `header`), the
parsec grammars and `rowtype`'s decoders keep `Result String`. `fromBytes` classes a bad
header from the bytes. `seekByIndex` answers `Ok None` when no index serves a column,
and an `Err` (a corrupt index) propagates: the planner never scans past it. The CLI
prints a refusal on standard error with the text unchanged and exits with the class's
code; the usage line exits 1; rows are the only thing on standard output. The
class of every `Err` site of `sqlite/lib` was assigned once, by the rule above, in
the sprint's class table, and a test of a converted module names the class. Not done, by decision: the context half of the proposal (a structured
prefix for the 21 re-wraps), which stays message text because no consumer reads it.

### 5.5 The SQL front end

The syntax tree moves to its own module, so that the parser, the renderer, the builders
and the engine all import it and none imports another for it. The expression parser
takes the query parser as an argument (`sqlExprWith : Parser Compound -> Parser
SqlExpr`), and the statement grammar ties the knot where both are in scope. The
renderer is one module over the whole tree. Both `Ref`s go, and `Parser a = ParserE <>
a` becomes true of every parser in the project.

As landed by sprint 4 (amending the argument above): the two grammars sit in ONE module, `sqlparse`, as
§5.6 says, so `IN (SELECT ...)` reaches the query grammar by ordinary recursion inside a `defer` continuation
and no parser is passed as an argument; five statement values start their `defer` block with `deferPure`, the
module's rule for its expression grammar, after the compiler refused the cyclic value group without it. A fallback
`sqlExprWith` was licensed and not needed. Both `Ref`s and their `install` calls are gone: `parseSqlExpr` answers
the same on its first call and its thousandth, on `run`, native and wasm (before, one call gave three different
answers depending on what ran earlier, and the CLI printed `<IN-subquery renderer not installed>` inside a
`VALUES` message). The tree, `Stmt`, `dumpExpr` and the operator texts live in `sqlast`; both inline renderers
and the select-list names in `sqlrender`; the typed builders in `sqlbuild`; `queryString`, `queryStringDistinct`
and `runSelect` in `sqlexec`; `sqlstmt` is deleted and no module re-exports another's names. A boundary row in the
oracle test fails when `sqlparse` imports `select`, a library module holds a top-level `Ref`, or one re-exports
by `export import`. The resolver answered an `Option` here; sprint 5 changed it (below).

As landed by sprint 5: the resolver answers why. `Resolver = ColumnName -> Resolution`, with `Resolved`,
`NoSuchColumn` and `Ambiguous`, and the module that owns it is `eval` (resolution is part of evaluating a name; the
planner and the join scope read it from there). A bare name two scope entries declare, a bare rowid spelling over
two or more entries, and a qualifier that two entries answer to and both declare the column, are `Ambiguous` and are
refused with `ambiguous column name: X`, which is `sqlite3`'s own text, status 1 as before. A qualifier that two
entries answer to is resolved by scanning every such entry, not the first: when exactly one declares the column the
name resolves to it, and a declared column counts before a rowid alias, as in `sqlite3`. `GROUP BY`'s alias rule
reads an ambiguous name as a column. `IN (SELECT ...)` in an `UPDATE` value or a `VALUES` row is refused before
compiling (`eval` compiles only a tree that holds no `EInSubquery`; its `EInSubquery` arm stays an internal error,
an invariant), where it used to reach that arm and exit 2.

As landed by sprint 2b, ahead of the move: a column reference is
`ColumnName { qualifier : Option String, column : String }`, never a dotted string that
resolution re-splits (the typed builders keep the dotted-string convention and split a
string with exactly one `.`); `lib.sqltoken` is the one producer of SQLite's name
lexing (start and continue characters, the quoted forms, the 147 keywords, the
bare-keyword rule per position, `quoteName`), and every DML name position reads what
`CREATE TABLE` reads. A query addresses a row as its declared columns then the rowid;
writes keep the declared columns.

### 5.6 Module map

| layer | module | comes from | may import |
|---|---|---|---|
| format | `varint`, `wideint`, `header`, `overflow`, `recordfmt`, `recordenc`, `btree` | unchanged | stdlib, format |
| error | `dberror` | new (sprint 3); the class, the exit code and the text of every refusal | stdlib only |
| format | `dbwriter` (the design's `image`; the file kept its name) | one `DbImage` and one `build` over table records, `Bytes` out; the typed `writer` lowers to it through the catalog | format, catalog |
| catalog | `catalog` | new; the model and affinity rules of `schemadef`, the scanners and `SchemaEntry` of `sqlite` | format, `sqltoken` |
| value | `sqlite` | `sqlite` without the scanners and without `openDb` | format, catalog |
| SQL | `sqltoken` | unchanged | parsec |
| SQL | `sqlast` | the tree in `select`, `Stmt` in `sqlstmt`, `dumpExpr` (landed sprint 4) | catalog |
| SQL | `sqlparse` | `sqlparse` and the grammar of `sqlstmt` (landed sprint 4: one grammar module) | `sqltoken`, `sqlast`, catalog |
| SQL | `sqlrender` | the two inline renderers (landed sprint 4) | `sqlast` |
| engine | `eval` | the evaluator, scalar functions and name resolution in `select` (landed sprint 5) | `sqlast`, `catalog`, format |
| engine | `plan` | the planner in `select` and `indexlookup`'s seek (landed sprint 5) | format, catalog, value, `sqlast`, `eval` |
| engine | `select` | the join, grouping and set-operation executor (landed sprint 5) | value, `plan`, `eval`, `rowtype` |
| engine | `mutate`, `sqlexec` | the same modules, as functions on `Db`; both read `eval`, not `select`, for evaluation | value, `eval`, `select`, `dbwriter` |
| typed API | `rowtype`, `sqlbuild`, `writer` | `rowtype`; the builders in `select` (`sqlbuild` landed sprint 4); `writer` lowering to catalog tables | `sqlast`, catalog |
| shell | `dbfile` | `openDb`, every `write*`, every path-taking function | value, engine |

Deleted: `aggregate`, `query`, the placeholder `render`, `schemadef`, `indexlookup` (all five gone as of sprint 5).
The directory stays flat, as `pds/lib` is; the layer is a column in this table and a
check in the boundary test.

## 6. Each effect feature, and whether this project should use it

| feature | used | why |
|---|---|---|
| a named path, `(path : String) -> <FileRead path>` | yes, every shell function | L2; without it the manifest and the run-time grant are the whole file system |
| a pattern-ranging binder, `String @FileWrite*` | yes, `commit` and `transact` | a commit writes a sibling of the database; this is the feature's intended case |
| an arrow with no row as a parameter | yes, the transaction step | states "no IO inside a transaction" in the type |
| a row variable, `(a -> <e> b) -> <e> c` | not yet | the engine returns lists; a streaming fold over rows would take one, and no consumer needs it |
| an authority-indexed type, `data DbFile (p : Authority FileWrite*)` | not yet | *probed, works*; a named path does the same job until a program stores a database handle in a record, and the type is ten lines when one does |
| a label of its own, `effect ...` | no | a label on pure code guards a secret (the PDS's `Sign`). Here the database value is the capability and `FileWrite` at its path is the only way to make a change real; a second label would name nothing the first does not |
| an effect-indexed type | already, through parsec's `ParserE` | once E6 is gone the `<>` index is honest; nothing to add |
| `<IO>` | never | L2 |
| `medaka manifest` as a test | yes | the property this design exists to deliver should be a gate, not a paragraph |

## 7. What does not change

The file format modules, the overflow arithmetic, `RowType`, the phantom `Expr`
builders, the SQL the engine accepts, the oracle gates, the wasm tandem gate, and the
whole-image write strategy. No sprint in this design adds a SQL feature.

## 8. Sprint order

| # | sprint | question | closes |
|---|---|---|---|
| 1 | `sqlite-one-catalog` (landed 2026-11-17) | The schema is parsed once and has one reader. | A1 (the S0), A2, the model half of A6 |
| 2 | `sqlite-one-shell` (landed 2026-11-17) | The engine is a function on a database value, and one module touches the file. | E1 to E5, A7; L1 to L3 gated |
| 2b | `sqlite-sql-fidelity` (landed 2026-11-17) | A comparison applies the column's affinity, `rowid` names a row of any table, and every identifier the DDL accepts the DML accepts. | the parked classes X1 (a silent wrong answer), X2, the quoted names of an `INSERT` column list |
| 3 | `sqlite-errors-have-a-class` (landed 2026-11-17) | A caller never reads a message to decide. | E7 |
| 4 | `sqlite-front-end-without-holes` (landed 2026-11-18) | The parser and renderer are wired by arguments. | E6, the tree's move |
| 5 | `sqlite-engine-split` (landed 2026-11-18) | `select` is one executor, not six modules. | A4, A5 |
| 6 | `sqlite-one-writer` (not run under this name; sprint 8 answered its question) | One image builder over table records, indexes included. | A3; mutations on indexed databases |
| 7 | `sqlite-one-coercion` (landed 2026-11-23) | One conversion and one lexer, graded by a standing differential fuzzer against `sqlite3`. | the silent wrong answers of the SQL surface (§10 lists what stays kept) |
| 8 | `sqlite-one-image` (landed 2026-11-24) | One image type and one set of builders under the writer; the header is carried; a hot journal is refused; a duplicate rowid is an `Err`. | A3, the header and stored `CREATE TABLE` text divergences |

Sprint 2b sits before sprint 3 because X1 is a silent wrong answer, which the severity rule
places ahead of the sprints that move code. Sprint 1 is first because it fixes silent wrong answers and because every later sprint
reads the database value it defines. Sprint 2 is the effects work and depends only on
that value. Sprints 3 to 6 are independent of one another after 2.

## 9. Decisions, triaged

| decision | answer | settled by |
|---|---|---|
| Which sprint is first | the catalog, then the shell | Q1: the severity rule puts an S0 first, and the shell's `apply` is simpler once `Db` holds a catalog |
| One tolerant DDL reader, or keep a strict one for statements | one reader plus `writeBlocker` | Q1 (L4) and Q2: SQLite itself parses a statement and a stored schema with one grammar |
| Does `commit` flush the containing directory | no; atomic, and the last commit may be lost on power failure | Q1: `dirname path` is outside the authority `path*`, and widening the row to the directory defeats L2. A directory handle (`DataDir d`, as the PDS uses) is the durable variant when a consumer needs it |
| A database label (`effect Sql ...`) | none | Q3: one mechanism; see §6 |
| `DbFile p` handle | deferred | reversible and internal |
| Delete `aggregate`, `query`, placeholder `render` | yes, in sprint 5, porting their demos to the unified builders | reversible and internal; each calls itself superseded |
| Subdirectories under `sqlite/lib/`, or moving the 41 demos | no | the layer table and a boundary test do the job without a move |
| Keep the whole-image rewrite | yes | replacing it is a feature; the seam is `apply` |
| One error type or one per layer (sprint 3 D4) | one `DbError` in a leaf module | Q2: SQLite has one result-code space across its layers; a per-layer set would need a conversion at every boundary |
| The classes (D5) and their codes (D1, D11, D19) | eight, by SQLite's result codes plus `Unsupported` 69 (outside SQLite's 0 to 28, the shell's 126 and up, with `EX_UNAVAILABLE` as the precedent) | Q1: a script must tell "this library declines a valid statement" from "the statement is wrong" without reading text |
| The planner's fallback (D9) | `Ok None` scans; an `Err` propagates | Q1: a plan narrows and never decides; a corrupt index is not "no plan" |
| A parse failure (D10) | `SqlError`, including grammar the library recognises and declines | Q1: parsec carries the reason as text, so a finer class would be read from it |
| Error text (D3) | byte-identical; `error: ` stays the CLI's prefix | the class sits beside the message; a changed text is a defect |
| Migration (D7) | bottom-up by layer with a `mapErr display` bridge at an unconverted caller; never a bridge from `String` to `DbError` | each slice lands green and census-identical; a bridge from text would class by text |
| Where the value order lives (sprint 2b D5) | one `compareValues` in `recordfmt`; the three comparators are deleted | Q1: one fact, one producer (L4); a seek that orders differently from the filter is a silent wrong answer |
| Whose affinity a comparison applies (D6, D7) | `catalog.comparisonAffinity` over `Option Affinity`; `None` is not `Some AffBlob` | Q1: measured on `sqlite3` (a TEXT column against a BLOB column converts nothing, against a literal it converts the literal) |
| Collation (D1, D8, D9) | built in `BINARY`/`NOCASE`/`RTRIM`; an index on a column that is not BINARY serves no seek; an unknown collation is an `Err` where a statement needs it | Q1: never guess; a plan narrows, declining is always safe |
| `rowid` on a table with no alias (D10) | a hidden trailing slot of a query's row; writes keep the declared columns | Q3: internal and reversible; writers rebuild from `(rowid, cells)` pairs |
| A column reference (D11) | `ColumnName` record; typed builders keep dotted strings | R23: a re-split string is a composite string key and a quoted `a.b` would resolve as a qualifier |
| Names (D12, D13) | `sqltoken` owns lexing, the keyword list and the per-position rule, measured | Q2: sprint 1 took the same rule from the same measurement |
| The double-quoted-string fallback, the `COLLATE` operator, `CAST`, unary `+` (D14, D15) | not implemented; loud | Q2: SQLite calls the fallback a misfeature; §7 forbids new SQL |

## 10. Open edges

- A power failure can lose the last commit (§9). A single writer never tears the database. A process killed
  after the commit's empty-file step leaves a 0-byte file, which `load` and `sqlite3` both read as
  an empty database; a process killed before the rename leaves the old image and a `.medaka-staged` file
  that the next commit discards.
- A commit does not keep hard links or the file's owner: no extern reads a link count or sets an
  owner. A path whose directory is a symbolic link commits normally; the path itself may not be a link.
- A dangling link at the path is refused, but the commit's first step has already created its
  missing target as an empty file, as `sqlite3` leaves an empty file after a failed statement on a
  missing path.
- The file's owner becomes the writer's (a rename makes a new file): the commit refuses a file the
  caller may not write, so only a caller who could have written it replaces it.
- A commit needs write access to the database's directory (it stages a sibling) and a name short
  enough for the staging suffix; `sqlite3` needs the same for its journal.
- There is no locking, and the staging name is shared: two writers racing on one path can tear
  the database (one renames the other's half-written staged file), where `sqlite3` stays intact.
  Closing this needs an exclusive create or a lock, neither of which the stdlib has.
- The link test compares canonical paths, because the stdlib has no `lstat`. A path whose real name
  exceeds PATH_MAX cannot be resolved, and a symbolic link there is replaced. A setuid or setcap
  install is also outside the checks (`fileExists` tests the real user). The file's group and ACL
  are not kept, so a database shared by group is locked to its last writer.
- Kept divergences of sprint 2b, each loud: `COLLATE` as an operator, `CAST` and unary `+`; SQLite's
  double-quoted-string fallback (`WHERE "zzz" = 'zzz'` is `unknown column`); a bare column that is neither
  grouped nor aggregated (`sqlite3` answers an arbitrary row's value); an alias or a result-column
  number inside a larger `ORDER BY` expression, and an alias in `WHERE`; a predicate in a select
  list (`SELECT x IS NULL`, `x ISNULL`: the executor projects values, not predicates); writes to a table
  with a `COLLATE` column or to a database that holds an index (the writer's blockers); `UPDATE ... SET rowid` on a
  table with no alias; a custom collation; a REAL's text (`recordfmt.realText`, used for printing, for `||` and for TEXT affinity) rounds the
  exact value to fifteen significant digits as `sqlite3` does, and differs from `sqlite3` 3.46.1 on x86-64 in the last
  digit near a rounding tie (about 1 in 100,000 random doubles: that build generates digits in 80-bit arithmetic); a database whose `sqlite_master` spans more than one page.
- The clock words `CURRENT_DATE`, `CURRENT_TIME` and `CURRENT_TIMESTAMP` are refused in every expression term (the library
  has no clock; `sqlite3` answers with the time); quoted, or as a `CREATE TABLE` column name, they are a column. A bare name
  that two tables of a join both declare, and a bare `rowid` over two or more tables, are refused as `sqlite3` refuses them,
  with the text `unknown column` (the resolver answers an `Option`). Postfix `x ISNULL` and `x NOTNULL` read as `IS NULL` and
  `IS NOT NULL`; the spelling `x NOT NULL` stays refused. `IN (SELECT <compound>)` takes its affinity and collation from the
  last arm, as `sqlite3` does; a compound's own `ORDER BY` and set operators from the first.
- Refused where `sqlite3` answers, each loud: `SELECT *` together with `GROUP BY` or an aggregate (the library does
  not model which member row `sqlite3` shows); `IN (SELECT <compound>)` whose first and last arms differ in collation or
  affinity class (which member of an equal class survives the dedup is planner-dependent; `UNION ALL` is exempt).
- Exit status (sprint 3), each a kept divergence from `sqlite3`, labelled K1 to K8: (K1) `IoError` exits 10 where `sqlite3` exits 8 for a
  read-only file or 1 for a path it cannot open (the file externs answer a message, not an errno); (K2) SQL the parser does
  not read exits 1 where `sqlite3` runs it, including a `CREATE TABLE` the writer cannot write, the double-quoted-string
  fallback, and a statement `sqlite3` refuses with a code other than 1 at parse (`LIMIT 'x'`); (K3) `Unsupported` (69) has no
  `sqlite3` counterpart; (K4, as rewritten by sprint 5) an ambiguous name exits 1 with `ambiguous column name: X`, `sqlite3`'s own text; what stays kept is that a `GROUP BY` key is compiled before the select list, so `SELECT t.k AS k FROM t JOIN t ON 1 GROUP BY k` is refused by both but the CLI names `k` where `sqlite3` names `t.k`;
  (K5) an inaccessible path reads as missing, so `transact` says `table not found` where the truth is `IoError` (telling
  ENOENT from EACCES needs a stdlib primitive); (K6) an unreadable table is `Unsupported` where `sqlite3` says 11 for a
  corrupt schema (telling a corrupt schema from a valid one this library cannot read would read the message); (K7) a
  by-design blocker (an index, a `COLLATE` column, a `DEFAULT` short row) answers before the statement is validated, so
  a wrong statement on a blocked database exits 69 where `sqlite3` exits 1, 19, 20 or 11; a valid multi-page
  `sqlite_master` and a rowid beyond 2^62 are `Unsupported`; a header page-count field that disagrees with the file is
  ignored; (K8) a corrupt index is noticed only by a seek, so the reads that do not seek still answer and a statement
  `sqlite3` answers from the index alone is refused (11). One class is decided from text: the
  rowid-range failure reaches `sqlite` from `btree` as a `String` and is matched against a constant `varint` exports;
  it goes when `btree` returns `DbError`.
- Exit status, from the sprint-3 reviews (K8 and the widened K7): a seek through a corrupt index is refused with `Corrupt`
  (11), so a statement `sqlite3` answers from the index alone (a covering read) is refused here, and the statement is
  validated before any plan produces rows only for an un-aliased single-table `SELECT` (an aliased or joined read, an
  `IN` subquery and every write still meet the corruption first); an index the library does not serve (an entry with
  extra key columns, a rowid beyond `Int`, a `COLLATE` column) is never read, so corruption in it goes unseen and the
  statement answers from the table; the first equality conjunct decides the plan, so clause order changes which
  corruption is met. A by-design blocker and the statement-level refusals (a bare column outside `GROUP BY`, a predicate
  used as a value, `SELECT *` with `GROUP BY`, a column named twice, a rowid out of range, a `VALUES` predicate) answer
  69 before the statement's own names, tables and value counts are checked, where `sqlite3` exits 1, 19, 20 or 11; a
  spelling of the rowid in an `UPDATE` target or an `INSERT` column list is `Unsupported`. A header the up-front check
  calls not-a-database moved about a hundred answers to 26 with the text `header: not a SQLite database header`, as
  `sqlite3`; NOT NULL is checked before the alias's storage class within one row (19 where `sqlite3` says 20); damaged
  schema bytes (a name that is not UTF-8, an entry type with a stray byte, an encoding field of 2, 3 or 0xff) are 69 or 1
  where `sqlite3` says 11; a missing file is `IoError` (10) for a read and the dump form where `sqlite3` says 1 and 0,
  and an empty database for a write.
- Sprint 4's two moved answers, both text only (status 1 or unchanged): a message that held
  `<IN-subquery renderer not installed>` now holds the rendered subquery (6 corpus statements), and a clock word
  in a non-first item (a later IN-list item, a later function argument, a `CASE` arm after the first `WHEN`,
  `coalesce(count(*), w)`) now gets the no-clock message instead of `expected ')'` (48 statements). The ambiguous-name
  text (K4) is sprint 5's.
- Sprint 5's moved answers: (M4) an ambiguous name says `ambiguous column name: X` where it said
  `compilePred: unknown column: X` (about 1,480 corpus statements, status 1 both: rule C1); three shapes the CLI
  answered and `sqlite3` refuses as ambiguous (a self-join qualifier, an alias equal to another table's name, a
  `GROUP BY` alias over an ambiguous column) now refuse (214 statements, accept to status 1: rule C2); a qualifier
  answered by two entries now resolves through whichever declares the column (68 statements the CLI refused now answer
  as `sqlite3` does: rule C3). Consequences of the same rules that the corpus does not hold and the end review
  measured: 24 statements move from 69 (the "must appear in the GROUP BY clause" decline) to 1 (the ambiguity
  error), about 30 change text only (a `count(*) AS k ... GROUP BY k` over an ambiguous `k`, and similar), 4 move from 1
  to 69, and 3 base silent wrong answers become correct (`SELECT k FROM t WHERE k IN (SELECT o.oid FROM t AS o JOIN
  o ON 1)` returned 1,2,3, now no rows as `sqlite3`); statements with two errors name the other error first in about
  1,100 cases (status 1 both). (M5) `IN (SELECT ...)` in an `UPDATE` value or `VALUES` row is refused with the existing
  UPDATE/DELETE text or a new INSERT text, status 69, where it exited 2 (60 statements), and 232 further statements
  (rule C2 of M5) change text only; the refusal answers after the value's own compile errors, as the base ordered
  them. (M6) the output of `render_demo` changes because the placeholder renderer it printed is deleted.
- Kept by sprint 5 (K9): `SELECT *` over scope entries that share a name is expanded without asking the resolver,
  so `SELECT * FROM t JOIN u AS T ON 1 ORDER BY c` is accepted where `sqlite3` refuses it as ambiguous (the base
  refused it with `unknown column`, by accident). `sqlite3` accepts the same shape when the two same-named entries
  share no column, and about 54 other accepts of this family are older than the sprint, so closing it needs a move
  list of its own: it is the first item of the fidelity work noted below.
- Pre-existing at sprint 5, closed by sprint 7: `substr` with a TEXT number argument returned NULL; a duplicate `SET`
  target kept the first assignment; `--` was not read as a comment; `%` on a REAL operand returned an integer; TEXT
  truthiness, `sum`/`avg` over TEXT and `LIKE` on BLOB differed; `sum` overflow panicked; `coalesce` with one argument was
  accepted. Still open: a grouped query whose result column is spelled otherwise than its `GROUP BY` term (`SELECT t.k
  FROM t GROUP BY k`) is refused (loud).
- Sprint 7 (`sqlite-one-coercion`) put a standing differential fuzzer in the tree: `sqlite/test/sql_gen.mdk` draws
  statements from a seed, `sqlite/fuzz_probe.mdk` runs one through the CLI's SQL path (`sqlite/sql_path.mdk`) and prints
  exact SQL literals, `sqlite/test/sql_fuzz.mdk` runs `sqlite3` beside it per statement and grades the pair, and
  `sqlite/test/fuzz_fresh.mdk` runs fresh seeds. The grader and the generator import no `lib.*` module (a boundary row
  checks), so nothing the library prints is read back with the library's own reader. The verdict classes are AGREE,
  BOTH-REFUSE (same status), BOTH-REFUSE-CODE, REAL-15-DIGITS (equal at 15 significant digits only), LOUD, LOUD-UNSUPPORTED,
  CLI-ACCEPTS, SILENT, SILENT-WRITE, CORRUPT, BAD-STREAM and CRASH; only the first two agree. At the fixed seed
  (20261123, 2,000 cases) every family the sprint owned agrees; the pin table in `sqlite/test/dml_oracle_test.mdk` holds
  what does not, each with its reason, and a fix deletes its pins in the commit that moves the answer. A fresh run of 20,000
  cases over five other seeds drew no SILENT, SILENT-WRITE, CLI-ACCEPTS or CRASH case, only the loud kept divergences below.
- Sprint 7's moved answers: (M7) one numeric conversion (`coerceNumericCell`) behind truthiness (`WHERE`, `NOT`,
  `AND`/`OR`, `CASE`, `ON`, `HAVING`, the `WHERE` of `UPDATE` and `DELETE`), arithmetic and the inputs of `sum`/`avg`; the
  integer reader (`cellInt64`, low 32 bits for `substr` positions, saturating for `%`) reads `substr` and `%` operands as
  `sqlite3` does (`'1e1'` is 1 there); `%` answers REAL when an operand is REAL and NULL on a zero divisor; a NaN result is
  NULL; `LIKE` with a BLOB operand is false; `sum` and `avg` follow `sqlite3` 3.46's accumulator (exact in 64 bits while
  every term is an integer, then a compensated sum), and an integer overflow is `integer overflow`, status 1; `coalesce`
  with one argument is `wrong number of arguments to function coalesce()`; `substr` of a BLOB is a BLOB; a BLOB read as
  text is the UTF-8 it spells (`upper(x'c3a9')` is `é`, and `UPDATE ... SET t = upper(b)` writes it).
  (M8) one trivia lexer (`lib.sqltoken`): `--` and `/* */` are white space in every token gap (an unterminated block runs to
  the end of the text, but a bare trailing `/*` is a `/` and a `*`), white space is SQLite's five characters (a vertical tab is
  not one), a number is one maximal token (`1_0` is 10, `.5` and `1.` are numbers, hex is two's complement up to 16 digits,
  `hex literal too big: <text>` past that and for `-0x8000000000000000` through any parentheses, `unrecognized token: "<text>"`
  for a number glued to a name character); `OFFSET` only after `LIMIT`; a duplicate `SET` target keeps the last assignment
  in any spelling; the comment-separated words of a statement route as SQL at the CLI's front door. Two refusal texts
  changed with the token move: `LIMIT 1.5` and `LIMIT 0x8000000000000000` say `expected a non-negative integer` (status 1
  both). (M9) an `ON` that names a table to its right is accepted only where `sqlite3` accepts it and then filters the whole
  `FROM`; elsewhere it is `ON clause references tables to its right`, status 1.
- Kept by sprint 7, each loud unless noted: (K10) a `LEFT JOIN` whose `ON` names a later table is refused even when a
  null-rejecting term of the `WHERE` or of an inner join's `ON` lets `sqlite3` reduce it to an inner join first (the library
  has no such analysis); `t CROSS JOIN u ON c` is refused by the parser where `sqlite3` runs it. (K11) a `sum` overflow is
  raised for a group `sqlite3` never forms or never reaches (a `HAVING` term on a `GROUP BY` key moves into the `WHERE`
  there; `LIMIT` stops before the group), so those statements answer rows in `sqlite3` and `integer overflow` here.
  (K12, silent but display only) a BLOB prints as `<blob>` in list mode. Not fixed, silent, pinned: the bytes of a BLOB that
  is not UTF-8, read as text by a text function, keep a per-byte reading (`upper(x'ff')`), and a stored non-UTF-8 TEXT through a
  text function is rewritten (the library holds text as `String`); a TEXT with an embedded NUL has a `length` that counts
  past the NUL where `sqlite3` stops there.
- Sprint 7's scope list for the next fidelity work: `SELECT a . k` (a gap around the dot) is refused; `LIMIT -1`, `LIMIT 2.0`
  and a hex bound at or above 2^63 are declined (K2); `SELECT *` over same-named scope entries (K9). (`CREATE TABLE` stored `renderCreate t` rather
  than the user's text; closed by sprint 8, M14.)
- Sprint 8 (`sqlite-one-image`) made the file the library writes one description. `dbwriter` holds `DbImage` (the header,
  then the `sqlite_master` entries in order, a table being a catalog `Table` with its rows) and `build`, the only builder:
  it sorts rows, refuses a duplicate rowid and a wrong width, derives each index's entries from its table, writes views
  verbatim and emits the header; the five old builders and `writer`'s four typed ones are gone, replaced by `build` and
  `writer.buildTables`, whose tables lower through the catalog (a `TableSchema` is one rendered `CREATE TABLE` text read
  back by `catalog.readCreateTable`, so the alias, the affinities and the write blocker are the catalog's). The fuzzer
  of sprint 7 gained an image list (its own fixed seed, count and pin table) that grades the file as well as the answer:
  the header field by field, parity (a probe that changed its file where `sqlite3` did not, or the reverse, is
  SILENT-WRITE) and a round trip. Across both lists at fresh seeds, 20,000 old and 3,250 image cases drew no SILENT,
  SILENT-WRITE, CORRUPT or CRASH.
- Sprint 8's moved answers: (M10) a write keeps `user_version`, `application_id` and `default_cache_size`, advances the
  file change counter, the version-valid-for number and the schema cookie by one, leaves a database holding a view
  writable (views are carried verbatim; it was 69), and writes nothing for an `UPDATE` or `DELETE` that changes no stored
  row (it rewrote the file); an `INSERT` and a `CREATE TABLE` always write, `CREATE TABLE IF NOT EXISTS` over a taken name
  does not; a write onto a view is `cannot modify <name> because it is a view` and `CREATE TABLE` over a view's name is
  `view <name> already exists` (status 1, `sqlite3`'s texts). (M11) a write keeps a 512- to 65536-byte page size and
  the reserved bytes of every page, where it converted to 4096 and none; an `auto_vacuum` or incremental-vacuum file, and
  a file whose schema format is 1, 2 or 3, is refused 69 (`cannot mutate: the database uses auto_vacuum, whose
  pointer-map pages a rewrite would drop`; `cannot mutate: the database's schema format is <n>; this library writes format
  4`); format 0, which `sqlite3` writes when only a pragma was set, is written as format 4, as `sqlite3` does. (M12) none:
  the builder callers that were not changed by a rule are byte-identical. (M13) a typed TEXT, REAL or second primary key
  goes from a wrong or corrupt file to `Unsupported`, `cannot write to table <t>: <why>`; a name that needs quoting goes from
  a file `sqlite3` refuses to a correct one (`sqltoken.quoteName`); a duplicate table name is `table <name> already exists`
  and `build` refuses the other name collisions `sqlite3` refuses at `CREATE` with its own texts. (M14) the
  `sqlite_master.sql` of a created table is `sqlite3`'s stored text: `CREATE TABLE ` and then the statement's source from the
  first character of the table's name to the last token of its definition, with the quotes, case, spacing, newlines and
  comments between kept byte for byte; the keywords' own spelling, `IF NOT EXISTS`, a `main.` qualifier and the comments and `;` outside the
  definition are dropped. `.dump` now agrees; the typed writer stores the text it renders. (M15) a read or write over a hot journal or a live WAL goes from status 11, or exit 0
  with the change later rolled back, to 69 with the file untouched (§5.2), and a read-only program's manifest says
  `path*`. (M16) a symlinked database is judged by its target's siblings through the CLI; a row that needs the next
  rowid when the table already holds 4611686018427387903 is `cannot insert into <t>: the next rowid does not fit in 63
  bits` (69; it was a process abort); a REAL that differs from the stored one only in its sign of zero changes nothing.
- Kept by sprint 8, each loud unless noted: (K13) a trigger, an `auto_vacuum` file and a schema format of 1 to 3 are
  database-level blockers that answer 69 before the statement is validated (K7's order); the fuzzer pins them
  (`av1`, `av2`, `trig`). (K14) the header fields a rewrite cannot keep (the page count, the freelist trunk and count, the
  SQLite version number) are not graded, and the schema cookie advances on every committed write where `sqlite3` keeps
  it on DML; a write also compacts the file. (K15) `UPDATE` that sets a column to the value a short record already
  implies (an added column with no default) rewrites the file where `sqlite3` does not (pinned, silent but a parity
  difference only); a typed `UNIQUE` index over duplicate keys is not detected because no caller builds one. (K16)
  sibling files: a journal or `-wal` that holds only its magic or a zero-record header is refused 69 where `sqlite3` deletes
  the journal and answers; so is a hot journal beside a missing database; a hot journal beside a symbolic link whose target
  is clean is refused where `sqlite3` answers; a dangling-symlink `-journal` lets the CLI write where `sqlite3` returns
  14; the refusal names the sibling of the path as the user gave it, so for a link `l.db` over `real.db` it says
  `l.db-journal` although the hot file is `real.db-journal`; the dump forms print the path twice (`Error opening X: cannot
  open X: ...`); a library program that calls `load`, `transact` or `commit` with a bound path (`notes_demo`) names the
  siblings from the path as given, so a link there skips the refusal (a draft issue, S0, is owed). (K17) a database
  whose `sqlite_master` is longer than one page: at a 512-byte page the schema of about five small tables fills page
  1, so `CREATE TABLE` answers 69 where the old builder converted the file to 4096 (§10 lists the multi-page schema as
  kept, and with six such tables every statement is refused at the read); the spill refusal says `CREATE TABLE text`
  even when the entry is a long view; a table that needs more than one interior page at a small page size is refused
  69. (K18) `CREATE TABLE Av(x)` over a view `av` says `view av already exists` (the stored spelling) where `sqlite3`
  says `view Av already exists`; status 1 both. (K19) `INSERT` of NULL into a `NOT NULL INTEGER PRIMARY KEY` is
  refused (19) where `sqlite3` assigns a rowid; the typed writer stores a cell without the column's affinity (the file
  fails `integrity_check`, a pre-existing S2, draft issue owed); `build` writes a whole-number REAL in a REAL column as
  eight bytes where `sqlite3` writes an integer (bytes only: `typeof`, `quote` and every read agree); the rowid limit is
  2^62-1 and the CLI refuses the integer literal 9223372036854775808 where `sqlite3` reads it as a REAL.
- Owed to the PR that merges `sqlite-redesign` into `main`: `make docs-links` is red until the two-line edit of
  `test/DOC-LINK-EXCEPTIONS.txt` (delete the stale `sqlite/lib/plan.mdk` exception, add one for the deleted
  `aggregate.mdk`) and the four citations of `aggregate.mdk` in `compiler/EMITTER-GAPS.md` and
  `archive/design/WASM-FLOAT-TYPING-DESIGN.md` are reworded; and `test/lint_baseline.toml` rows for the deleted or
  split modules are stale until a PR can run `--write`.
- Language findings from this survey are in `sqlite/findings/redesign-survey.md`.
