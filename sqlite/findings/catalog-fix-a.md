# catalog-fix-a — CREATE TABLE fidelity and the rowid alias on `sqlite3`'s own spellings

Slice FIX-A of sprint `sqlite-one-catalog`, serving #5327 (sqlite: a rowid alias
sqlite3 wrote in another spelling reads as NULL).  Every fact below was measured
against `sqlite3` 3.46.1 (`CREATE TABLE`, `PRAGMA table_xinfo`, `typeof` after an
`INSERT`, and the presence of an `sqlite_autoindex` entry, which is how an
INTEGER PRIMARY KEY that is not the rowid alias shows).

## What a declared type is in sqlite3

A run of name or string tokens (bare words, `"quoted"`, `[bracketed]`,
`` `backticked` ``, `'strings'`), then at most one `(n)` / `(n, m)` size with
signed numbers (`+1`, `-2`, `.5`, `1.`, `1e+5`, `0x1F`; not `1_0`).  Nothing may
follow the size (`INTEGER(1) X` is a syntax error).  Facts that decide what the
catalog computes from it:

| fact | measured |
|---|---|
| `PRAGMA table_xinfo` type of a span that STARTS with a quote | the first token alone, dequoted (`a "x" INT` -> `x`, `a "INT" "EGER"` -> `INT`); a span that starts with a bare word is shown whole, quotes inside kept (`a x "y"` -> `x "y"`) |
| affinity | from that same text: `a "x" CHAR` stores '5' as an integer (NUMERIC), `a x "CHAR"` as text |
| rowid alias | only when the span is exactly ONE token that dequotes to `INTEGER` (`"INTEGER"`, `'integer'`, `[INTEGER]`, `` `INTEGER` ``); `"INTEGER" x`, `INTEGER "x"`, `"x" INTEGER`, `"INTEGER"(5)`, `INTEGER 'x'` are not; a comment before `PRIMARY` or after the type does not matter |
| comments | the type is the source span from its first to its last token, comments included (`VARCHAR /* INT */ X` is shown with the comment), so its affinity is not that of its words |
| `GENERATED` | a type word (`a GENERATED` has type `GENERATED`, `a GENERATED AS (1)` has type `GENERATED` and a generated clause); `INT GENERATED ALWAYS [AS (…)]` has type `INT` |
| bare keywords as type words | 81 of the 147 keywords are ordinary type words (`KEY`, `ROW`, `TEMP`, `GENERATED`, …); the other 66 end the type or are a syntax error (`ORDER`, `ON`, `CROSS`, `FULL`, `INDEXED`, `INNER`, `LEFT`, `NATURAL`, `OUTER`, `RIGHT` are usable as names, not as type words) |

`Column.declaredType` is that span as text sqlite3 reads back: bare words
upper-cased and joined by one space, a quoted word or string kept quoted (with
the quote character doubled inside), a size as `(n)` / `(n, m)`.  The affinity
and the alias test read the dequoted words, as above, never the display text.

## Deviations from the packet, each on the side of sqlite3 or of refusing

1. **`GENERATED` followed by `AS`.**  The packet says `GENERATED` is a type word
   unless `ALWAYS` or `AS` follows.  Measured: `b INT, a GENERATED AS (1)` has the
   type `GENERATED` and a generated clause, so only `GENERATED ALWAYS` ends the
   type.  Both agree on every shape in the packet's list.
2. **Bare keywords end a type.**  The packet names only `AS`.  A bare
   `a INT ORDER` or `a INT ON` was a type word and rendered as `a INT ORDER`, a
   schema `sqlite3` cannot open (the S0-1 class, through the type).  The list of
   words that cannot be a bare type word (`nonTypeWords`) was measured word by word
   with `CREATE TABLE t(a <word> INT)`.
3. **A type of two or more words ending in a bare `ALWAYS` is an `Err`.**
   sqlite3 cuts a trailing `GENERATED ALWAYS` off the type by character count
   (a type of 16 or more characters ending in `ALWAYS`), which cannot be
   reproduced without the source text, and `"INTEGER" ALWAYS` is exactly 16.
   `a ALWAYS` (one word) and `a X ALWAYS` read normally.
4. **`'inf'`, `'nan'` and `'Infinity'` stay text.**  S0-7 asked for hex only;
   sqlite3 keeps these as text under INTEGER, NUMERIC and REAL affinity, and
   `toFloat` reads them as numbers, so `numFromText`/`realFromText` now convert
   only a text that starts like a number (a digit or `.` after an optional sign).

## Rows, and what they cross

- `catalog_test.mdk`: 28 new tests (X23 to X35, the affinity and alias rules, the
  comment blocker, the bare-keyword and `AS`/`GENERATED` blockers, malformed
  sizes, `sqlite_` names, two primary keys, keyword rendering).
- `dml_oracle_test.mdk`, "create: …": 320 `CREATE TABLE` statements (26 shaped
  statements and 294 keyword statements), each run through the CLI on a fresh file
  and through `sqlite3`; the files are compared with `integrity_check`,
  `PRAGMA table_xinfo` and the `typeof` of every column after the same `INSERT`.
  Reverting keyword quoting or type quoting turns it red (member 31 and member 1
  respectively).
- `oracle_test.mdk`: a seventh `catalog` row (73 shapes, 11 per file) and three
  `read:` rows (X29, X30, X31).  X26 and X27 are left out of the `catalog` rows:
  their declared type holds a comment that sqlite3 keeps and the catalog drops.

## Left as it was

- A stored type that holds a comment reads (the alias test only needs one token);
  it is a write blocker, so such a table is never written.
- `CREATE TABLE IF NOT EXISTS t` on an existing `t` still errors where sqlite3 does
  nothing (loud).
- `PRAGMA table_xinfo` of a CLI-made file shows the type as upper-cased, as at the
  base; the verbatim text is parked.
