# `sqlite3/` — SQLite through Medaka's FFI

A binding to the real SQLite C library (`libsqlite3`): full SQL, indexes,
transactions and the file format are SQLite's own, and Medaka code does the
marshalling, the handle safety, the typed errors and the effect rows. It is a
separate project from the pure-Medaka [`../sqlite/`](../sqlite/), which
implements the database in Medaka itself and runs on every target; this one
calls `libsqlite3` through `extern` declarations, with no C shim, and builds
**natively only** (`medaka build`).

A program that opens `notes.db` with a literal path is granted exactly that
file (`FileRead = "notes.db*"`, `FileWrite = "notes.db*"`), and the grant is
checked in as `capabilities/notes_demo.toml` and compared with `medaka manifest` by a row of the `demo_test` runner.

```
main : <FFI "c/libc", FFI "c/sqlite3", FileRead "notes.db*", FileWrite "notes.db*", Stdout> Unit
```

That is the whole effect row of the demo's `main`.

`notes_demo.mdk` is the whole claim in one program: open,
save three notes in one transaction with parameters, read them back through
typed getters (a NULL column through its `Option` twin), add a column up with
a fold, and watch a NOT NULL violation arrive as `ConstraintFailed` with the
extended code 1299.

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

`medaka build` reads `[foreign-libraries]` from the manifest of the program
being built only, so a project that depends on `sqlite3` declares the library
itself; a dependency's own line is not passed on, and without it the link
fails with `undefined symbol: sqlite3_…`.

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
them). With the `-dev` package installed, `sqlite3 = ""` works as well.

## Targets

Native builds only. `medaka run` refuses a program that reaches an extern
("the target `eval/run` calls foreign code through no host"), and
`medaka check --target wasm` refuses each extern that has no `js` binding.
Both refusals are pinned by rows of the `demo_test` runner, not lifted.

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
  SQLite would store NULL for it. The infinities and -0.0 round-trip.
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
never comes from C: the empty path, a `file:` path, a library older than the
floor, SQL text naming `temp_store_directory`. The binding's other refusals
borrow SQLite's kinds: a closed handle, a nested transaction, a statement
`query` will not run, more than one statement are `Misuse`; a wrong parameter
count or a column out of range is `Range`; a value that does not fit its
getter is `Mismatch`.

## Effect rows and their reach

A function's row is what it can do to the file: every reading entry charges
`FileRead p`, every entry that can write charges `FileRead p, FileWrite p`,
and the path is pattern-ranging, so a program that opens `notes.db` is granted
`notes.db*`, which covers the `-journal`, `-wal` and `-shm` files SQLite keeps
beside it. `query` and `fold` run only a statement SQLite calls read-only that
returns columns, and run it with `PRAGMA query_only` on (put back on every
path, and left alone when the program set it itself), because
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
  could open. The effect checker itself rejects literals such as `x.db/.`,
  `..` and `d/../x.db`.
- SQL text that names `temp_store_directory` or `data_store_directory`
  (the pragma, in any case or spacing, or its `pragma_` function) is
  `Unsupported` before the statement is prepared, because the setting is
  process-global and takes effect at prepare.

## What the library does not do

These are stated limits, each measured where a number is given.

- **The row is a static claim.** The runtime confines the catalog file calls,
  not C code. SQLite's own anonymous temporary files (opened and unlinked) and
  the read-only open of the database's directory to sync it are outside the
  row. SQL text is program code: the binding bounds the files a statement can
  name, it does not make untrusted SQL safe (the system library may compile in
  functions such as `fts3_tokenizer`, which takes pointers; Debian's build
  does).
- **`openReadOnly` on a WAL database may create files.** SQLite needs the
  `-wal` and `-shm` files to read a WAL database; a read-only open of one
  whose `-wal` and `-shm` are gone creates them. The manifest's
  `FileRead "x.db*"` is therefore not read-only in effect for WAL databases
  (the `immutable` flag needs a URI, which the binding refuses).
- **`close` charges a write.** It checkpoints a WAL database into the file
  and removes `-wal` and `-shm`, so a read-only program names a `FileWrite`
  bound on the same path too. A split type for read-only handles is later
  work.
- **Reading a large value costs memory.** A TEXT or BLOB is copied through an
  `Array Int` of one word per byte on the way out: about 14.6 bytes of
  resident memory per byte read (`SELECT zeroblob(100000000)` through `fold`:
  0.68 s and 1,466,508 KB; 20 MB: 296 MB). A value near SQLite's 1 GB limit
  needs about 14 GB and fails loudly, never wrongly.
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
  second transaction is committed. Leave the commit to `transaction`.
- **-0.0 in a REAL column reads back as `0.0`.** That is SQLite's REAL
  affinity (the shell does the same); in an untyped column, or through
  `SELECT ?1`, the sign is kept.
- **A `fold` callback that writes** through the same connection is
  `ReadOnly`; one that calls `close` gets `Busy` and the handle stays open.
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

## Version floor and platforms

SQLite 3.37.0 or newer (`sqlite3_changes64`); the binding refuses an older
library at `open` with `Unsupported`. Tested with 3.46.1, the Debian 13
package (built `USE_URI`, `ENABLE_LOAD_EXTENSION` and `ENABLE_FTS3_TOKENIZER`,
which the limits above account for). Linux x86_64 is measured; arm64 and macOS
are untested (`make vendor` finds the library with `ldconfig -p`, which is
Linux-only; pass `SQLITE3_LIB=`).

## Measured

The `differential_test` runner stores seeded values through
the binding and has the `sqlite3` shell read them back (`typeof`, `hex`,
decimal for INTEGER, `printf('%!.17g')` for REAL), then has the shell store
the same values as literals and has the binding read them. On seeds 1, 2 and
3, each run covers the generator's fixed edge values and 2,000 random ones in
each direction (100 random ones under valgrind): 0 disagreements, with five TEXT values that are not UTF-8
answered `Mismatch`. The error corpus has one statement per kind the binding
reaches (1, 5, 8, 11, 14, 19, 20, 21, 25, 26, 69); the shell's own messages
and primary codes are compared by oracle commands, and the extended codes of
the constraint failures are the header's (275, 1299, 1555, 2067).

Timing, recorded and never gated: 10^5 rows of three columns in one
transaction, then read back by a fold, against the shell doing the same, on a
12-core x86_64 Linux box with SQLite 3.46.1 (2026-11-25, three runs, a shared
box):

| | binding | `sqlite3` shell |
|---|---|---|
| write 10^5 rows (one `executeMany` in one transaction; one INSERT per row in one transaction) | 174 to 249 ms | 180 to 196 ms |
| read them back (a fold; one aggregate query) | 76 to 94 ms | 13 to 17 ms |

The binding's read decodes every row into a `Value` and the shell's is one
aggregate inside the library, so the read column compares different work.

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

`SQLITE3_TIMING_FILE=<path>` makes the differential's timing row append its
numbers to that file.

## Owed before this lands on `main`

This project was built on a branch that could not use CI or touch the repository's own gate tables.
Before it merges: `gates.toml` rows for the runners (`kind = "native"`,
`project = "sqlite3"`, a toolchain naming `sqlite3`, `valgrind` and `strace`),
a cost sample and `medaka gate balance && make gen-ci`; a CI step that
provides `libsqlite3.so` (the `-dev` package, or `make -C sqlite3 vendor`) on
the shards; preflight and the project-enrolment gate green for `sqlite3/`;
and the design page.
