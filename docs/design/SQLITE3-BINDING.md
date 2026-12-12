# sqlite3: libsqlite3 through Medaka's FFI

**Status:** as built by sprint `sqlite-ffi-core` (2026-11-24); the corrections the build made to
the original design are folded in and listed under "As built". The pure-Medaka `sqlite/` project
is a sibling, finished and not a dependency: this project copies the classes it needs by value.
The user-facing page is `sqlite3/README.md`; this page records the decisions behind it.

## What it is

A top-level project `sqlite3/` that calls the real SQLite C library: full SQL, indexes, WAL,
locking and transactions are SQLite's own. Medaka code does the marshalling, the handle safety, the
typed errors and the effect rows. **Native builds only** (`medaka build`): `medaka run` refuses
every reached user extern, and `--target wasm` refuses each one that has no `js` binding. There is
no C shim: every C function is bound directly with `extern … bind c "sqlite3_…"`, plus three libc
symbols for copying bytes.

## Modules

| module | responsibility | imports |
|---|---|---|
| `lib/raw.mdk` | One `extern` per C function, typed exactly as the C prototype (`int` is `I32`, `sqlite3_int64` is `I64`, `sqlite3_uint64` is `U64`, `double` is `Float`, a pointer or `size_t` is `Int`, a static string is `String`, text that can come from a database file is a pointer `Int`), plus the C constants. Rows `<FFI "c/sqlite3">`; the libc copies `<FFI "c/libc">`. No checks: unsafe by contract. | `i32`, `i64` |
| `lib/cmem.mdk` | Bytes between C memory and Medaka: read `n` bytes at a pointer into `Bytes`, write `Bytes` into a fresh `sqlite3_malloc64` buffer, read a C string. Words of 7 bytes (an `Array Int` word holds 63 bits). | `lib.raw`, `bytes` |
| `lib/error.mdk` | `DbError` and `ErrorKind`: one kind per SQLite primary result code plus `Unsupported` (69); the eight classes of the pure `sqlite/` project's `dberror` module (branch `sqlite-redesign`) keep their names and codes. Pure leaf. | stdlib only |
| `lib/value.mdk` | `Value` (`Null`, `Integer I64`, `Real Float`, `Text String`, `Blob Bytes`), `Row`, typed getters. Pure. | `lib.error`, `i64`, `bytes` |
| `lib/db.mdk` | The safe layer: `Db p`, open/close, statements, transactions. The only module that holds a pointer across calls. | all of the above |

## The API (boundary depth)

```
export data Db (p : Authority FileWrite*)   -- abstract: the path, and a Ref to the connection (0 once closed)
open         : (path : String @FileWrite*) -> <FFI "c/sqlite3", FFI "c/libc", FileRead path, FileWrite path> Result DbError (Db path)
openReadOnly : (path : String @FileRead*)  -> <FFI "c/sqlite3", FFI "c/libc", FileRead path> Result DbError (Db path)
close        : Db p -> <FFI …, FileRead p, FileWrite p> Result DbError Unit   -- checkpoints the WAL, unlinks -wal/-shm; Misuse while a transaction is open
withDb       : (path : String @FileWrite*) -> (Db path -> <e> Result DbError a) -> <FFI …, FileRead path, FileWrite path | e> Result DbError a
exec         : Db p -> String -> List Value -> <FFI …, FileRead p, FileWrite p> Result DbError Int     -- one statement; rows changed
execScript   : Db p -> String -> <FFI …, FileRead p, FileWrite p> Result DbError Unit                -- many statements, no parameters
executeMany  : Db p -> String -> List (List Value) -> <FFI …, FileRead p, FileWrite p> Result DbError Int
execRows     : Db p -> String -> List Value -> <FFI …, FileRead p, FileWrite p> Result DbError (List Row) -- INSERT … RETURNING
query        : Db p -> String -> List Value -> <FFI …, FileRead p> Result DbError (List Row)
fold         : Db p -> String -> List Value -> b -> (b -> Row -> <e> b) -> <FFI …, FileRead p | e> Result DbError b
transaction  : Db p -> (Db p -> <e> Result DbError a) -> <FFI …, FileRead p, FileWrite p | e> Result DbError a
vacuum       : Db p -> <FFI …, FileRead p, FileWrite p> Result DbError Unit
```

`FFI …` is `FFI "c/sqlite3", FFI "c/libc"` where the function reads C memory. A program's own bound
may write `FFI "c/*"`.

## Rules that make it safe

- **Handles.** `Db p` cannot be built outside `lib/db.mdk` (`export data`, constructor private). The
  pointer lives in a `Ref`; `close` zeroes it, and every operation on a zeroed handle is
  `Err` (`Misuse`), never a call into C. Statements never escape: each call prepares, steps, copies
  every column of a row before the next step, and finalizes on every path.
- **Values.** INTEGER is `I64` both ways; `getInt` answers `Int` or a `Mismatch` naming `getI64`,
  never a wrapped number. TEXT is read as bytes (pointer, then length) and decoded strictly: an
  embedded NUL is kept, invalid UTF-8 is a `Mismatch` (read it with `CAST(x AS BLOB)`). BLOB goes in
  through a `sqlite3_malloc64` copy and comes out byte for byte; an empty blob binds with
  `sqlite3_bind_zeroblob` (a NULL pointer would bind NULL). NULL is decided by `sqlite3_column_type`.
  A NaN is refused before the call (SQLite stores it as NULL). Parameters must match
  `sqlite3_bind_parameter_count` (SQLite binds a missing one as NULL).
- **Rows honest about the file.** `Db p` carries its path as an authority index, so every operation
  charges `FileRead p` and, if it can write, `FileWrite p`, as the stdlib's `Socket h` charges `Net h`.
  `query` and `fold` accept only a statement that `sqlite3_stmt_readonly` calls read-only and that
  returns columns, and run it under `PRAGMA query_only = 1`, restored on every path. `path` is pattern-ranging, so the manifest grants `path*`: the `-journal`, `-wal`
  and `-shm` siblings.
- **Other files through SQL.** At open the library sets `SQLITE_LIMIT_ATTACHED` to 0, which refuses
  `ATTACH`, `VACUUM INTO` and plain `VACUUM` (all three attach); `vacuum` raises it to 1 for its own
  `VACUUM`. Extension loading stays off (the library default; the binding never enables it). A path
  that starts with `file:` (the system library is built `USE_URI`) and the empty path are refused
  (`Unsupported`, 69). `SQLITE_OPEN_NOFOLLOW` refuses a path through a symbolic link. Outside the
  row, stated: SQLite's anonymous temporary files (unlinked when opened), the read-only open of the
  database's directory to sync it, `/dev/urandom`. The row is a static claim: the runtime confines
  catalog file calls, not C code.
- **SQL text is program code.** The binding bounds file reach; it does not make untrusted SQL safe
  (the system library may compile in functions such as `fts3_tokenizer` that take pointers).

## Effects and the manifest

A program that opens `notes.db` with a literal path is granted `FileRead = "notes.db*"`,
`FileWrite = "notes.db*"`, `FFI = ["c/libc", "c/sqlite3"]`. A `main` that says `<IO>` makes the path
bound vacuous; the library's own signatures never say `IO`, and its demo's manifest is checked in.

## Packaging

- **System library (v1).** `sqlite3/medaka.toml` declares `sqlite3 = "vendor"`; `make -C sqlite3
  vendor` links `vendor/libsqlite3.so` to the installed runtime library (`libsqlite3.so.0`), so no
  `-dev` package and no header are needed; the binary records the soname and loads the system copy
  at run time. With the `-dev` package installed, `sqlite3 = ""` works as well.
- **Consumers name the directory themselves.** `medaka build` links the libraries every package of
  the build declares, so the name `sqlite3` reaches a consumer's link line from
  `sqlite3/medaka.toml`; a search directory is the root manifest's alone, so a project that depends
  on `sqlite3` adds `sqlite3 = "<path>/sqlite3/vendor"` (or `""`) to its own manifest; without it
  the build stops with `B-FFI-LIB-NOT-FOUND`, naming `sqlite3`'s manifest and the line to write.
- **Bundled (later).** An amalgamation built to `vendor/libsqlite3.a` by the project Makefile
  (measured: 23 s, 1.9 MB, static). Whether its source is committed is a decision for Val.
- **Floor and platforms.** SQLite 3.37.0 or newer (`sqlite3_changes64`); tested with 3.46.1. Linux
  x86_64 measured; arm64 and macOS untested.

## Testing

Pure modules have `*_test.mdk` siblings that run under `medaka test`. Anything that reaches an
extern runs as a probe program built inside the project (where `[foreign-libraries]` applies) by a
native runner, `sqlite3/test/*_test.mdk`, which also runs each probe under valgrind memcheck with a
suppression file for the collector, and grades values and errors against the `sqlite3` CLI.
A probe is a program, not a test body, because it runs under valgrind (and, for one case, strace),
which a test body cannot be wrapped in. `medaka test` of a file in this project links `libsqlite3`
as `medaka build` does, so the row's `prepare` (`make -C sqlite3 vendor`) builds the vendored
library first.

## As built

Where the build moved the design above.

- **`close` carries `FileRead p, FileWrite p`.** Closing a WAL database checkpoints it and unlinks
  `-wal` and `-shm`, so a read-only open still needs the write row to close. `close` and `withDb`
  answer `Misuse` while a transaction is open (`withDb` rolls it back first and says the body's
  writes were not kept); the handle stays usable after the `close` refusal.
- **`query` and `fold` run under `PRAGMA query_only = 1`.** The read-only statement check alone let
  `PRAGMA optimize(0x10002)` write `sqlite_stat1` under a read-only row. A `fold` callback that
  sets `query_only` itself has it cleared when the fold returns.
- **`temp_store_directory` and `data_store_directory`** in SQL text are refused (`Unsupported`)
  in every entry point: they move the temporary-file directory of the whole process.
- **Column names are read after the first step.** Read before it, a schema change by another
  connection or process between prepare and first step gave the old names beside the new values
  (silent wrongness). A zero-row result reads its names from the prepared statement. A by-name
  getter on a name that occurs twice in a row answers `Range`.
- **Path refusals.** Besides `file:` and the empty path, a path whose last component is empty,
  `.` or `..` (`x.db/`, `x.db/.`, `.`) is `Unsupported` before anything is created; SQLite would
  have created a directory or a file under it. `d/x.db`, `./x.db` and `d/../x.db` open.
- **A `transaction` body that ended the transaction itself** (`COMMIT`, `ROLLBACK`, `END`) answers
  `Misuse` and no `COMMIT` is run; the message says the writes are committed or discarded as the
  statement it ran said.
- **`cmem.withCopy` answers `Option a`** (`None` when `sqlite3_malloc64` fails), which the layers
  above turn into `NoMem`.
- **The effect checker rejects a literal path with a `..` component or a final `.`**:
  `open "d/../x.db"` fails to type-check ("reaches ... where only ...* is admitted") while
  `./x.db` and `d/./y.db` pass, and a path built as a named root plus a suffix is admitted. The
  run-time refusal above is the only guard for built paths.
- **Tests are native runners.** Each reaches C only through a probe program that its runner
  builds, runs natively and under valgrind memcheck, and grades against the `sqlite3` CLI; the
  differential runner compares written and read values with the CLI over a seeded corpus.

## Not done

- Reusable prepared statements, WAL tuning and busy handling beyond `setBusyTimeout`.
- A typed `get` driven by a class in place of the twenty getters of one shape.
- A bundled amalgamation (the decision is to commit it gzipped; the build is measured at 23 s).
- Enrolment in `test/gates.toml`, the preflight map and CI: owed to the PR that merges the
  project into `main`.
