# catalog-fix-b — rows written before ADD COLUMN, DELETE on a blocked table, UTF-16 databases

Slice FIX-B of sprint `sqlite-one-catalog`.  Every fact below was measured against
`sqlite3` 3.46.1 (`ALTER TABLE t ADD COLUMN`, then `SELECT quote(c), typeof(c)`).

## A short row reads as the column's constant DEFAULT

`ALTER TABLE ADD COLUMN` rewrites no row, so an old row holds fewer fields than the
table has columns and `sqlite3` reads each missing field as the column's `DEFAULT`
(NULL when it has none), passed through the column's affinity.  `lib.catalog.padCells`
does the padding; `lib.sqlite.tableRowCells` composes it with the rowid substitution
and is the one way any reader gets a row's cells.

`ADD COLUMN` accepts only a constant default (`DEFAULT (1+1)`, `CURRENT_TIMESTAMP`,
`(abs(-3))` are "non-constant default" errors), so a `Column.defaultValue` of `None`
for a non-constant DEFAULT is never read: a column from the original `CREATE TABLE`
is present in every row.  Constants measured, with the cell an old row reads:

| clause | column type | cell |
|---|---|---|
| `DEFAULT 5`, `+3`, `- 3`, `(5)`, `(-5)` | INT | integer |
| `DEFAULT 1e3` | INT / none | integer 1000 / real 1000.0 |
| `DEFAULT 0x10`, `0xFFFFFFFFFFFFFFFF` | INT | 16, -1 (64-bit two's complement) |
| `DEFAULT 9223372036854775808` | INT | real |
| `DEFAULT '5'`, `'  12  '` | INT / NUMERIC | integer |
| `DEFAULT 1.0` | INT | integer 1 |
| `DEFAULT 3` | REAL | real 3.0 |
| `DEFAULT 5`, `2.5` | TEXT | text `5`, `2.5` |
| `DEFAULT 'it''s'`, `"abc"`, bare `abc` | any | text (quote unescaped) |
| `DEFAULT TRUE` / `FALSE` | INT | integer 1 / 0 |
| `DEFAULT X'ab'` | any | blob |
| `DEFAULT NULL` | any | NULL |

## Not handled

- A signed string (`DEFAULT -'5'`, `+'5'`) is an expression to sqlite3 (`-5`).  The
  reader reads it as no constant (`None`, so NULL).  A table with any DEFAULT is a
  write blocker, so this is a wrong READ of a short row only, and not reachable by
  any shape this sprint's census holds.
- More than 16 hex digits in a default: sqlite3 refuses the statement; the reader
  reads no constant.

## DELETE and UTF-16

`DELETE` refuses a target table with a `writeBlocker`, as INSERT and UPDATE do (the
invariant is "a blocked table is never written"; the earlier CASCADE reason was wrong:
the cascade fires from the parent, which has no blocker).  `fromBytes` refuses a header
text encoding other than 0 (an empty database) or 1 (UTF-8).
