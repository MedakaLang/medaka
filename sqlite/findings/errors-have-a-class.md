# errors-have-a-class — findings (sprint sqlite-errors-have-a-class)

## F1 — a format-layer failure that spans two classes has no typed way across the `String` boundary

- **Category:** ergonomics
- **Severity:** workaround-required
- **Repro:** `btree` returns `Result String`; the rowid-range failure (a rowid beyond ±2^62, `varint: value does not fit Int`) must be `Unsupported` while a truncated varint is `Corrupt`, and both reach `lib.sqlite` as the same shape.
- **Expected:** the producer answers its class, or the type carries a reason beside the text.
- **Actual:** `sqlite.mdk` matches a constant that `varint.mdk` exports, the one place that decides a class from text.
- **Workaround:** the constant is the producer's own; it goes when `btree` returns `DbError` (a later sprint moves the format layer).
- **Notes:** every other class is attached at the producer or decided from bytes (`fromBytes`) or from a catalog lookup.

## F2 — a conversion from `String` to a typed error cannot be written without reading the text

- **Category:** surprising-semantics
- **Severity:** annoyance
- **Repro:** a caller of a converted function that still holds a `Result String` has no way to build a `DbError` with the right class.
- **Expected:** none: that is the point.
- **Actual:** the migration therefore runs bottom-up with a one-way `mapErr display` bridge, and `dberror.mapMessage` rewrites a message while keeping the class.
- **Workaround:** convert callees before callers; never write a `String` to `DbError` bridge.
- **Notes:** all 40 bridges are gone at the end of the sprint.

## F3 — the pre-commit shout check rejects a rewritten message line in a doctest

- **Category:** tooling
- **Severity:** annoyance
- **Repro:** rewriting a doctest line whose text contains three or more capitalised words (an SQL keyword list in an error message).
- **Expected:** a doctest's expected value is data, not a comment.
- **Actual:** the hook counts the rewritten line as an added shouting comment.
- **Workaround:** the `DROP TABLE users` doctest pins the class (`mapErr resultCode … -> Err 1`) instead of the text.
- **Notes:** the text is still pinned by a row in `engine_test`.

## F4 — a spawn helper that treats any non-zero exit as a failed spawn cannot grade an exit status

- **Category:** ergonomics
- **Severity:** workaround-required
- **Repro:** `test/oracle_support.spawnOut` fails on a non-zero exit; a row that runs a refusing CLI now exits non-zero by design.
- **Expected:** a helper that returns the status and both streams.
- **Actual:** rows that grade a refusal use `spawnRaw`; one oracle row needed a new `PRefused` piece in `oracle_support.mdk`.
- **Workaround:** `spawnRaw` plus the status in the row.
- **Notes:** the `sql_oracle.sh` rejects section grades the demo `sql_demo`, which keeps exit 0 (D18).
