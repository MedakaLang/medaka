# `sqlite3/` — SQLite through Medaka's FFI

A binding to the real SQLite C library. It is a separate project from the
pure-Medaka [`../sqlite/`](../sqlite/): this one calls `libsqlite3` through
`extern` declarations, with no C shim. **Native builds only** (`medaka build`);
`medaka run` and the wasm target refuse a reached foreign call.

**Status:** the raw layer and its test instrument are in place
(`lib/raw.mdk`, `lib/cmem.mdk`, `test/`). The safe layer (`lib/db.mdk`) is not
written yet.

## Building on a clean machine

1. Install the SQLite runtime library: `libsqlite3-0` on Debian and Ubuntu. The
   `-dev` package and `sqlite3.h` are not needed.
2. Link it into the project: `make -C sqlite3 vendor`. This makes
   `sqlite3/vendor/libsqlite3.so` a link to the installed `libsqlite3.so.0`,
   found with `ldconfig -p` on Linux. Elsewhere, name it:
   `make -C sqlite3 vendor SQLITE3_LIB=/path/to/libsqlite3.so.0`.
3. Build a program inside the project with `medaka build`. The manifest's
   `[foreign-libraries] sqlite3 = "vendor"` applies to the project of the
   program being built, so a program elsewhere declares the library in its own
   `medaka.toml`.

SQLite 3.37.0 or newer is required; 3.46.1 is the tested version. Linux x86_64
is measured; arm64 and macOS are untested.

## Tests

The runners under `test/` build probe programs from `test/probes/` inside this
project and run them natively and under valgrind memcheck
(`test/gc.supp` silences the collector's frames). They need `valgrind` and the
`sqlite3` shell on `PATH`; a missing tool is a failed row, not a skip.

```sh
medaka test sqlite3/test/raw_test.mdk
```
