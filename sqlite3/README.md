# `sqlite3`: SQLite through Medaka's FFI

A binding to the real SQLite C library (`libsqlite3`): full SQL, indexes,
transactions and the file format are SQLite's own, and Medaka code does the
marshalling, the handle safety, the typed errors and the effect rows. It is a
separate project from the pure-Medaka [`../sqlite/`](../sqlite/), which
implements the database in Medaka itself and runs on every target; this one
calls `libsqlite3` through `extern` declarations, with no C shim, and builds
**natively only** (`medaka build`).

A program that opens `notes.db` with a literal path is granted the pattern
`notes.db*`: that file and every name beginning with it, which covers the
`-journal`, `-wal` and `-shm` files SQLite keeps beside it. The grant is
`FileRead = "notes.db*"` and `FileWrite = "notes.db*"`, checked in as
`capabilities/notes_demo.toml` and compared with `medaka manifest` by a row of
the `demo_test` runner. The effect row of the demo's `main` is the whole claim:

```
main : <FFI "c/libc", FFI "c/sqlite3", FileRead "notes.db*", FileWrite "notes.db*", Stdout> Unit
```

`notes_demo.mdk` is that program in full: open, save three notes in one
transaction with parameters, read them back through typed getters (a NULL
column through its `Option` twin), add a column up with a fold, and watch a
NOT NULL violation arrive as `ConstraintFailed` with the extended code 1299.

## A first program

Open a file, create a table, insert with parameters, query it and read typed
values, and close (`withDb` closes on both outcomes):

```
import lib.db.{Db, exec, query, withDb}
import lib.error.{DbError}
import lib.value.{Value(..), getInt, getString, int}

greet : Db p ->
  <FFI "c/libc", FFI "c/sqlite3", FileRead p, FileWrite p> Result DbError String
greet db = do
  _ <- exec
    db
    "CREATE TABLE IF NOT EXISTS people(id INTEGER PRIMARY KEY, name TEXT NOT NULL)"
    []
  _ <- exec db "INSERT OR REPLACE INTO people(id, name) VALUES (?1, ?2)" [
    int 1,
    Text "Ada",
  ]
  rows <- query db "SELECT id, name FROM people WHERE id = ?1" [int 1]
  match rows
    [row] => do
      id <- getInt 0 row
      name <- getString 1 row
      Ok "\{id} \{name}"
    _ => Ok "nobody"

main : <FFI "c/libc", FFI "c/sqlite3", FileRead "app.db*", FileWrite "app.db*", Stdout> Unit
main = match withDb "app.db" greet
  Ok line => println line
  Err e => println "app.db: \{debug e.kind} (\{e.message})"
```

Every call answers a `Result DbError a`; `open` and `close` are there too for a
handle that outlives one function. Build it as below, from inside this project
(it checks and builds there; it prints `1 Ada`).

## Building on a clean machine

1. Install the SQLite runtime library: `libsqlite3-0` on Debian and Ubuntu.
   The `-dev` package and `sqlite3.h` are not needed.
2. Link it into the project: `make -C sqlite3 vendor`. This makes
   `sqlite3/vendor/libsqlite3.so` a link to the installed `libsqlite3.so.0`,
   found with `ldconfig -p` on Linux. Elsewhere, name it:
   `make -C sqlite3 vendor SQLITE3_LIB=/path/to/libsqlite3.so.0`. Running it
   again is harmless.
3. Build a program inside the project with `medaka build`, for example
   `medaka build sqlite3/notes_demo.mdk -o notes_demo`. The binary records the
   library's soname and loads the system copy at run time.

## Using it from another project

`medaka build` links the libraries that every package of the build declares, so
the name `sqlite3` reaches the link line of a project that depends on `sqlite3`
through `sqlite3/medaka.toml`. The directory does not: a dependency's directory
is never searched, and the consumer's own `[foreign-libraries]` line says where
the consumer's copy of the library is. Without that line the build stops, naming
`sqlite3`'s manifest and the line to write:

```
error [B-FFI-LIB-NOT-FOUND]: foreign library `sqlite3` not found in the linker's default search path; it is declared at ./../sqlite3/medaka.toml:6, whose directory is not searched; write `sqlite3 = "../sqlite3/vendor"` under [foreign-libraries] in ./medaka.toml
```

```toml
[package]
name = "app"
entry = "main.mdk"

[dependencies]
sqlite3 = "../sqlite3"

[foreign-libraries]
sqlite3 = "../sqlite3/vendor"
```

The modules are then `sqlite3.lib.db`, `sqlite3.lib.value` and
`sqlite3.lib.error` (`lib.raw` and `lib.cmem` are the unchecked layer under
them). With the `-dev` package installed, `sqlite3 = ""` works as well. Where
the linker already finds `libsqlite3.so`, the line can be left out: the build
links, and prints one note that the `vendor` directory of `sqlite3` is not
searched and the line that would search it.

## The API

`lib.db` is the safe layer. `Db p` is abstract: its constructor is private, so
a handle comes from `open` or `openReadOnly` and a forged or stale pointer
never reaches C. `p` is the database path itself as an authority index, so
every function's effect row names the file it can touch.

| function | what it does | file rows |
|---|---|---|
| `open path`, `openReadOnly path` | open (and create), read-only open | `FileRead path` (+ `FileWrite path` for `open`) |
| `close db` | close; a second `close` is `Misuse` | `FileRead p, FileWrite p` |
| `withDb path body` | open, run `body`, close on both outcomes | read and write of `path` |
| `exec db sql params` | one statement; the rows it changed | read and write |
| `executeMany db sql lists` | one statement, once per parameter list | read and write |
| `execRows db sql params` | one statement that returns rows (`RETURNING`) | read and write |
| `query db sql params` | one read-only statement; its rows | read |
| `fold db sql params init f` | the same, folded without building a list | read, plus `f`'s row |
| `transaction db body` | `BEGIN IMMEDIATE`, the body, commit or rollback | read and write |
| `execScript db sql` | many statements, no parameters | read and write |
| `vacuum db`, `setBusyTimeout db ms` | `VACUUM`; the lock wait | read and write; none |
| `lastInsertRowid db`, `changes db`, `libVersion ()` | counters and the library version | none |

All of them also carry `FFI "c/sqlite3"` (and `FFI "c/libc"` where C memory is
read). No signature in `lib/` names `IO`; a program whose `main` row says `IO`
makes its path bound vacuous, which is why the demo's row is narrow and its
manifest is checked in.

## Values

`lib.value` has `Value` (`Null`, `Integer I64`, `Real Float`, `Text String`,
`Blob Bytes`) and `Row`, with getters by index and by name and an `Option`
twin of each for NULL.

- INTEGER is 64 bits both ways (`Integer I64`); `getInt` answers an `Int` or a
  `Mismatch` naming `getI64`, never a wrapped number.
- REAL is a `Float`; a NaN is refused before the call (`Mismatch`), since
  SQLite would store NULL for it. The infinities round-trip, and so does -0.0
  in an untyped column or through a bare `SELECT ?1`; a column declared REAL
  reads it back as `0.0` (see the limits below).
- TEXT is read by pointer and byte length and decoded strictly: an embedded
  NUL is kept, `""` is not NULL, and text that is not UTF-8 is `Mismatch`
  (select `CAST(x AS BLOB)` to read its bytes).
- BLOB goes in and out byte for byte; an empty blob binds with
  `sqlite3_bind_zeroblob`, since a NULL pointer would bind NULL.
- NULL is decided by the column type before any read; a plain getter on NULL
  is `Mismatch`, its `Option` twin answers `None`.
- A by-name getter on a name that two columns of the row carry (`SELECT 1 AS
  a, 2 AS a`, a join of two tables on `id`) is `Range`, "column name a is
  ambiguous"; read those cells by index. Names are compared exactly, so `a` and
  `A` are two names.
- A statement takes exactly one statement and exactly as many values as it has
  parameters (SQLite binds a missing one as NULL; this refuses it).

## Error kinds

`DbError` has a `kind`, the SQLite result code (extended, for a SQLite
failure: `ConstraintFailed` with `2067` for UNIQUE) and a message; decide by
`kind`, never by the message. There is one kind per SQLite primary code:
`SqlError` 1, `Internal` 2, `Perm` 3, `Abort` 4, `Busy` 5, `Locked` 6,
`NoMem` 7, `ReadOnly` 8, `Interrupt` 9, `IoError` 10, `Corrupt` 11,
`NotFound` 12, `Full` 13, `CantOpen` 14, `Protocol` 15, `Empty` 16,
`Schema` 17, `TooBig` 18, `ConstraintFailed` 19, `Mismatch` 20, `Misuse` 21,
`NoLfs` 22, `Auth` 23, `Format` 24, `Range` 25, `NotADatabase` 26, and
`Other n` for any other. `Unsupported` (69) is the binding's own refusal and
never comes from C. The binding makes these refusals itself, before or
instead of a C call:

| the call | the kind |
|---|---|
| any call on a closed handle; a second `close` | `Misuse` |
| `close` with a `BEGIN` or `SAVEPOINT` open; a `transaction` body that ended the transaction itself; a nested `transaction` | `Misuse` |
| SQL text with a NUL byte; more than one statement in a call that takes one; a text with no statement | `Misuse` |
| `query` or `fold` of a statement that writes or returns no columns | `Misuse` |
| SQL text longer than 2,147,483,646 bytes | `TooBig` |
| a negative busy timeout | `Range` |
| a parameter count that differs from the statement's; a column index out of range; an unknown or ambiguous column name | `Range` |
| a value that does not fit its getter; a NaN to bind; a TEXT that is not UTF-8 | `Mismatch` |
| the empty path; a `file:` path; a path with a NUL byte; a path whose last component is empty, `.` or `..` | `Unsupported` |
| SQL text naming `temp_store_directory` or `data_store_directory` (the temporary-file directory is process-wide) | `Unsupported` |
| a library older than the floor (3.37.0), at `open` | `Unsupported` |
| a path through a symbolic link or a missing directory; a directory given to `open` or `withDb` | `CantOpen` (SQLite's, with `NOFOLLOW` set) |
| a directory given to `openReadOnly` | `IoError` (266, "disk I/O error"; the shell's `-readonly` says the same) |
| a write through a read-only handle, or by a `fold` callback | `ReadOnly` |

## Effect rows and their reach

A function's row is what it can do to the file: every reading entry charges
`FileRead p`, every entry that can write charges `FileRead p, FileWrite p`,
and the path is pattern-ranging, so a program that opens `notes.db` is granted
`notes.db*`, which covers the `-journal`, `-wal` and `-shm` files SQLite keeps
beside it. `query` and `fold` run only a statement SQLite calls read-only that
returns columns, and run it with `PRAGMA query_only` on (put back on every
path, and left alone when the program set it before the call), because
`sqlite3_stmt_readonly` is true for `PRAGMA optimize`, which writes
`sqlite_stat1`. A write a `fold` callback makes through the same connection
while the fold runs is `ReadOnly` for the same reason.

Other files are reachable only by the named path:

- `ATTACH`, `VACUUM INTO` and plain `VACUUM` are refused (the attached-database
  limit is 0; `vacuum` raises it for its own statement and restores it on both
  outcomes). Extension loading is never enabled.
- The empty path (a private temporary database), a `file:` path (the system
  library accepts URIs), a path with a NUL byte and a path whose last
  component is empty, `.` or `..` (`x.db/`, `x.db/.`, `.`: SQLite drops the
  empty and `.` component and opens `x.db` with its journal, which the row
  `x.db/*` does not name) are `Unsupported`; a path through a symbolic link is
  `CantOpen` (`SQLITE_OPEN_NOFOLLOW`). The refusal is at run time: the
  manifest of a program that opens the literal `data/notes.db/` still prints
  `FileWrite = "data/notes.db/*"`, a pattern that names no file the program
  could open.
- SQL text that names `temp_store_directory` or `data_store_directory`
  (the pragma, in any case or spacing, or its `pragma_` function) is
  `Unsupported` before the statement is prepared, because the setting is
  process-global and takes effect at prepare.

**The path check admits some literals and not others.** The effect checker
rejects a literal path with a `..` component or a final `.`, though `./x.db`
and `d/./y.db` pass. A program whose `main` row is the bare
`<FFI "c/libc", FFI "c/sqlite3", FileRead, FileWrite>` and that says
`open "d/../x.db"` stops at `medaka check` with ``reaches "d/../x.db" where
only "d/../x.db*" is admitted``, and says that the `..` is not resolved because
`d` can be a symlink. A path built as a named root plus a suffix
(`root ++ "/../x.db"`) is admitted, which is one reason the run-time refusal
above matters.

## What the library does not do

These are stated limits, each measured where a number is given.

- **The row is a static claim.** The runtime confines the catalog file calls,
  not C code. SQLite's own anonymous temporary files (opened and unlinked,
  under the directory `$TMPDIR` names when it is set) and the read-only open
  of the database's directory to sync it are outside the row. SQL text is
  program code: the binding bounds the files a statement can name, it does not
  make untrusted SQL safe (the system library may compile in functions such as
  `fts3_tokenizer`, which takes pointers; Debian's build does).
- **`openReadOnly` on a WAL database may create files.** SQLite needs the
  `-wal` and `-shm` files to read a WAL database; a read-only open of one
  whose `-wal` and `-shm` are gone creates them (measured: after a `query` and
  a `close`, `g.db-wal` and `g.db-shm` are left behind). This is inherent to
  SQLite, and the manifest's `FileRead "x.db*"` is therefore not read-only in
  effect for WAL databases (the `immutable` flag needs a URI, which the
  binding refuses).
- **`close` charges a write.** It checkpoints a WAL database into the file
  and removes `-wal` and `-shm`, so a program that only uses `openReadOnly`
  still names a `FileWrite "x.db*"` bound on the same path. A split type for
  read-only handles is later work.
- **Reading a large value costs memory.** A TEXT or BLOB is copied through an
  `Array Int` of one word per byte on the way out: about 14.6 bytes of
  resident memory per byte read (`SELECT zeroblob(100000000)` through `fold`:
  0.68 s and 1,466,508 KB; 20 MB: 296 MB). A value near SQLite's 1 GB limit
  needs about 14 GB and fails loudly, never wrongly.
- **A `PRAGMA` with an argument runs through `query` and `fold`.** Some are
  settings that change process-wide or connection state without writing the
  file: `hard_heap_limit` (a small one makes that call and every later
  SQLite call in the process fail with `NoMem`), `soft_heap_limit`, `threads`, `locking_mode`
  (`EXCLUSIVE` makes a reader on another connection `Busy`), `secure_delete`,
  `journal_size_limit` and `mmap_size`. They are not refused because the
  legitimate read pragmas take arguments too (`table_info(t)`,
  `index_list(t)`), and no file is written either way. Treat SQL text as
  program code, as above.
- **`close` with a hand-managed transaction open** (a `BEGIN` or `SAVEPOINT`
  the program ran) is `Misuse`, and the handle stays open and usable: closing
  would roll the transaction back and lose its writes. Commit or roll back
  first. `withDb` after a body that returned `Ok` with a transaction open
  rolls it back, closes the handle and answers that `Misuse`, whose message
  says the body's writes were not kept; after an `Err` it rolls back, closes
  and answers the body's error.
- **Column names and count are read after the first step.** `prepare`
  compiles against the schema the connection cached, and the first step
  re-prepares the statement when another connection or process changed the
  table since (`ALTER TABLE ... DROP COLUMN` between two calls changes what
  `SELECT *` returns). The binding therefore reads the count and every name
  once the first row is back, when the statement holds its read transaction
  and cannot be re-prepared again. A call that returns no rows has no names
  to read, and none is shown.
- **A `transaction` body that ends the transaction itself** (`COMMIT`, `END`
  or `ROLLBACK`) is answered `Misuse` after an `Ok`, with a message saying so,
  and no COMMIT is run: the writes are committed (`COMMIT`, `END`) or
  discarded (`ROLLBACK`) as the statement the body ran said. After an `Err`
  the body's error is answered and no ROLLBACK is run. A body that ends the
  transaction and begins another cannot be told from an ordinary one; its
  second transaction is committed. A body that ends the transaction and then
  closes the handle is the same case, with the same answer. Leave the commit
  to `transaction`.
- **-0.0 in a REAL column reads back as `0.0`.** That is SQLite's REAL
  affinity (the shell does the same); in an untyped column, or through
  `SELECT ?1`, the sign is kept.
- **A `fold` callback that writes** through the same connection is
  `ReadOnly`; one that calls `close` gets `Busy` and the handle stays open.
  A callback that sets `PRAGMA query_only = 1` itself has it cleared when the
  fold returns, because the binding turns it off again unless it found it on
  before the call; set it before calling `fold` to keep it.
- **No finalizers.** A program that never closes a handle leaks its
  connection; `withDb` closes on both outcomes. The `Ref` check and the C call
  are not atomic, so a handle is for one thread.
- **Foreign keys stay SQLite's default (off)**, as in CPython's and rusqlite's
  bindings; run `PRAGMA foreign_keys = ON` through `execScript` to turn them
  on. The busy timeout is 5000 ms (`setBusyTimeout` changes it).
- **Not here yet:** a reusable prepared statement, named parameters,
  savepoints, WAL with two processes, callbacks (the authorizer, the busy
  handler, user functions: the FFI cannot express a C callback), a bundled
  SQLite.

## Targets

Native builds only. `medaka run` refuses a program that reaches an extern
("the target `eval/run` calls foreign code through no host"), and
`medaka check --target wasm` refuses each extern that has no `js` binding.
Both refusals are pinned by rows of the `demo_test` runner, not lifted.

## Version floor and platforms

SQLite 3.37.0 or newer (`sqlite3_changes64`); the binding refuses an older
library at `open` with `Unsupported`; only installing a newer system library
fixes that, since a built program loads the system copy at run time. Tested with 3.46.1, the Debian 13
package (built `USE_URI`, `ENABLE_LOAD_EXTENSION` and `ENABLE_FTS3_TOKENIZER`,
which the limits above account for). Linux x86_64 is measured; arm64 and macOS
are untested (`make vendor` finds the library with `ldconfig -p`, which is
Linux-only; pass `SQLITE3_LIB=`).

## How it was checked

The `differential_test` runner stores seeded values through the binding and
has the `sqlite3` shell read them back (`typeof`, `hex`, decimal for INTEGER,
`printf('%!.17g')` for REAL), then has the shell store the same values as
literals and has the binding read them. On seeds 1, 2 and 3, each run covers
the generator's fixed edge values and 2,000 random ones in each direction (100
random ones under valgrind): 0 disagreements, with five TEXT values that are
not UTF-8 answered `Mismatch`. The error corpus has one statement per kind the
binding reaches (1, 5, 8, 11, 14, 19, 20, 21, 25, 26, 69); the shell's own
messages and primary codes are compared by oracle commands, and the extended
codes of the constraint failures are the header's (275, 1299, 1555, 2067).

Speed is a fraction of a second for 10^5 rows of three columns, in one
transaction, written by `executeMany` and read back by a fold: the same order
as the `sqlite3` shell for the write, and slower for the read, which decodes
every row into a `Value`. It is recorded and never gated; set
`SQLITE3_TIMING_FILE=<path>` and run the differential runner to append the
timings to that file.

## Tests

Run from the repository root (the runners locate the project from it). The
runners in the `test` directory build the probe programs of its `probes`
directory inside this project and run them natively and under valgrind memcheck
(`gc.supp` silences the collector's frames). They need `valgrind`,
`strace` and the `sqlite3` shell on `PATH`; a missing tool is a failed row,
not a skip.

```sh
make -C sqlite3 vendor
for runner in raw db_open db_query differential demo value_gen; do
  medaka test "sqlite3/test/${runner}_test.mdk"
done
for unit in error value; do
  medaka test "sqlite3/lib/${unit}_test.mdk"
done
```
