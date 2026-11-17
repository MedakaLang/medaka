# sql-fidelity — findings (sprint sqlite-sql-fidelity)

## F1 — the eval engine fails on a record-syntax type used positionally; native agrees with itself

- **Category:** compiler-bug
- **Severity:** workaround-required
- **Repro:**
  ```medaka
  data CT = CT { fc : Int } deriving (Eq, Debug)
  main =
    let t = CT 1
    println (debug (t == t))
  ```
- **Expected:** `True` on `run`, the native build and the wasm build.
- **Actual:** `medaka run` (the eval engine) stops with `runtime error [E-NONEXHAUSTIVE-MATCH]`; the native build prints `True`. A positional pattern `f (CT c) = c` is non-exhaustive in eval only; a record pattern `CT { fc = c }` works.
- **Workaround:** `ColumnName` is built and matched in record syntax everywhere (`bareColumn`, `qualifiedColumn`).
- **Notes:** four `inlang_test_oracle` rows went red in the first build of `S-colname`. Draft issue: `/var/tmp/medaka-sprints/sqlite-sql-fidelity/issues/eval-engine-positional-record.md`.

## F2 — a record field named like another record's field makes the access ambiguous

- **Category:** ergonomics
- **Severity:** annoyance
- **Repro:** two records in one module with a field `seed` (or `table`); `\k => k.seed` over an unannotated lambda.
- **Expected:** the access resolves from the use site's other constraints.
- **Actual:** `ambiguous field .seed: it is declared by Case and OracleRow and the record type is undetermined; annotate the record`.
- **Workaround:** a signed helper (`caseWords : Case -> List String`), and `qualifier` for `ColumnName`'s field because `Join` already has `table`.
- **Notes:** the message is exact and names both records; the cost is the extra helper per access.

## F3 — a type shaped like `Result` is a lint finding, so a result that names an unknown value uses `Result` itself

- **Category:** ergonomics
- **Severity:** annoyance
- **Repro:** `data ColumnCollation = Builtin Collation | Foreign String` (`rule-clone-type`).
- **Expected:** a two-armed type whose arms mean "known" and "named but unknown" reads better than `Ok` and `Err`.
- **Actual:** the lint rule requires `Result String Collation`, where `Err` carries the collation's name.
- **Workaround:** `Column.collation : Result String Collation`, documented at the field.
- **Notes:** correct by the rule; the reading cost is that `Err` here is not a failure.

## F4 — a shell script in a test string needs three layers of escaping

- **Category:** ergonomics
- **Severity:** annoyance
- **Repro:** `corpusDiffScript` in `sqlite/test/dml_oracle_test.mdk`, one line of shell inside a Medaka string with `\"` and `\\n`; an awk program passed as an argument to avoid a fourth layer (`floatNormalizer`).
- **Expected:** a raw or multi-line string literal for program text.
- **Actual:** none; the script is one long line.
- **Workaround:** pass the awk program as a separate argument; keep the shell small.
- **Notes:** a gate-less row cannot ship a `.sh` file (the surface rule), so the script lives in the test source.
