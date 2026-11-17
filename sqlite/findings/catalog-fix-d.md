# catalog-fix-d — numeric literals, DEFAULT values, empty type words, ALWAYS, bare keyword names

Slice FIX-D of sprint `sqlite-one-catalog`, serving #5327 (sqlite: a rowid alias
sqlite3 wrote in another spelling reads as NULL).  Every fact below was measured
against `sqlite3` 3.46.1 (`SELECT <literal>`, `ALTER TABLE ... ADD COLUMN ... DEFAULT`
read back with `quote(c), typeof(c)`, `CREATE TABLE` over the 147 keywords).

## How sqlite3 cuts a number

| input | tokenizes as |
|---|---|
| `.5`, `-.5`, `1.5`, `5.`, `1.e+3`, `1e5`, `1E+5`, `00.5` | one numeric token (a `.` before a digit opens a number; `5.` is a real) |
| `1_0`, `1.5_0`, `1e5_0`, `0x1_F` | one token; `_` only between two digits, and removed (`1_0` is 10, a REAL when it has a `.` or an exponent) |
| `1e`, `1e+`, `1_`, `1__0`, `12abc`, `0x`, `0xG`, `5._` | one ILLEGAL token (a number that runs on into `[A-Za-z0-9_$]` or a byte above 127): `unrecognized token` |
| `1.2.3`, `0x1.5` | `1.2` then `.3`: a syntax error from the parser, not the tokenizer |
| a size `VARCHAR(1_0)` | syntax error: sizes take no `_` separator |

The catalog lexer (`numP`) now cuts exactly this, keeps the source text, and turns an
illegal run into a `TBad` token, which makes the table unreadable (a statement is
refused; stored text never has one).

## What a DEFAULT reads as, per affinity (ADD COLUMN, short rows)

| literal | TEXT / VARCHAR | INT / NUMERIC | REAL | no type |
|---|---|---|---|---|
| `1.50` | `'1.50'` | `1.5` | `1.5` | `1.5` |
| `1E3` | `'1E3'` | `1000` | `1000.0` | `1000.0` |
| `-2.50` / `+2.50` / `- 1.50` | `'-2.50'` / `'2.50'` / `'-1.50'` (sign + source, `+` dropped, blank removed) | numbers | numbers | numbers |
| `-0.0` | `'-0.0'` | `0` | `0.0` | `0.0` |
| `1.5_0`, `1e5_0` | `'1.50'`, `'1e50'` (`_` removed) | | | |
| `007`, `-007`, `1_0`, `0x1F` | `'7'`, `'-7'`, `'10'`, `'31'` (an integer that fits 64 bits is its decimal text) | | | |
| `10000000000000000000`, `0010000000000000000000`, `-9223372036854775809` | the source text (an integer too big for 64 bits is a REAL, kept as written) | `1.0e+19` real | | |
| `0x1FFFFFFFFFFFFFFFF` (17 significant digits) | `'0x1FFFFFFFFFFFFFFFF'` (text, and `-` of it is `'0'`) | the same text | | |
| `0x00000000000000001` | `'1'` (leading zeros do not count) | `1` | `1.0` | `1` |
| `(1.50)`, `((1.50))`, `(+1.50)` | as `1.50` | | | |
| `(abc)`, `("abc")` | not constant (`ADD COLUMN` refuses; `CREATE TABLE` takes it) | | | |
| `-'5'`, `(-(5))`, `+'5'`, `-X'ab'` | evaluated by sqlite3 (`-5`, `5`, `0`) | | | |

The reader keeps a number's value and, for a REAL or a too-big integer, its source
text (`DefaultSrc.DsNum`); the column's affinity picks which one a row reads.  What it
does not evaluate (a sign before anything but a number, a parenthesised name or
function call, `CURRENT_*`, a hexadecimal literal of more than 16 significant digits)
is `OpaqueDefault`, and `padCells` is an `Err` for a short row that needs one.

## Empty type words

`a ""`, `a ''`, `a []`, `a "" INT`, `a "" CHAR`: sqlite3 dequotes the span to `""`,
which is a type, so NUMERIC (an INSERT of `'5'` stores the integer 5).  Only a
column with no type tokens is BLOB.  `affinityOfWords` carries the difference; the
old reader gave BLOB and the CLI wrote the text `'5'` into a NUMERIC column
(`integrity_check`: `TEXT value in t.<col>`).

## ALWAYS, CONSTRAINT, bare keyword names

- A type of two or more words ending in a bare `ALWAYS` reads normally on sqlite3
  (`INT ALWAYS`, `INTEGER ALWAYS PRIMARY KEY`, `"A" ALWAYS`).  sqlite3 trims `GENERATED
  ALWAYS` by source length (16 characters or more); a write needs the length, so it
  is a write blocker on the column, not a refusal.
- `CONSTRAINT` with nothing after it (end of the column) is a syntax error in
  sqlite3; `CONSTRAINT x` alone is valid.  The first is a write blocker here.
- Bare keywords refused as a COLUMN name (57 words, measured with
  `CREATE TABLE t(x INT, <word> INT)`) and as a TABLE name (the same plus `IF` and
  `CONSTRAINT`); the lists are in `lib.catalog` (`bareNameRefused`) and, as a
  separate measured copy, `test.ddl_shapes`.  `createTableP` refuses them; stored
  text is never tested.

## Not covered, seen on the way

- Floats print differently from `sqlite3` above 15 significant digits (`1e+19` for
  `1.0e+19`, `9.223372036854776e+18` for `9.22337203685478e+18`) and an overflowing
  literal (`1e400`) prints as infinity where sqlite3 prints `9.0e+999`.  The value is
  right; this is `floatToString` against `%!.15g`, outside this slice.
- `CREATE TABLE t(x INT, CONSTRAINT INT)` is accepted by sqlite3 (a named constraint
  with nothing after the name) and refused by the reader (`empty table constraint`).
- A BLOB default prints `<blob>` where sqlite3 prints the bytes (the known CLI divergence).
