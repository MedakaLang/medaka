# Findings — redesign survey (2026-11-17)

**Status:** LIVE. Language and tooling findings from re-evaluating the library's design
against the compiler at `1a46b2288`. The library's own defects are in
`docs/design/SQLITE-REDESIGN.md`, not here.

## F1 — An impure callback is reported at an unrelated later line

- **Category:** error-message
- **Severity:** annoyance
- **Repro:**
  ```medaka
  transact : (path : String) -> (Int -> Result String Int) -> <FileRead path> Result String Int
  transact path step = match readFile path
    Err e => Err e
    Ok _ => step 1

  bump : Int -> <Stdout> Result String Int
  bump n =
    println "sneaky"
    Ok n

  appMain : Unit -> <FileRead "data/app.db", Stdout> Unit
  appMain () = match transact "data/app.db" bump
    Ok n => println n
    Err e => println e

  main = appMain ()
  ```
- **Expected:** the error at `bump` in `transact "data/app.db" bump`, the argument whose
  row does not fit the parameter's empty row.
- **Actual:** the program is refused, correctly, but the caret is on the `n` of
  `Ok n => println n`, the next line:
  ```
  error: f1.mdk:13:18: performs <Stdout> where only <> is allowed
     |
  13 |   Ok n => println n
     |                   ^
  ```
- **Workaround:** none needed; read the call above the reported line.
- **Notes:** the first effectful statement after the call takes the blame.

## F2 — Two effects chapters disagree about pattern grants on wasm

- **Category:** tooling (documentation)
- **Severity:** annoyance
- **Repro:** `docs/advanced/effects-4-authority.md`, the list under "The check has
  limits", says `medaka build --target wasm` refuses a call that grants a pattern such
  as `"cfg/*"`. `docs/advanced/effects-7-reference.md`, "Open edges", says a pattern
  grant builds and the host checks each path.
- **Expected:** one statement.
- **Actual:** chapter 7 is the true one. A program whose `commit` is charged
  `FileWrite "scratch/app.db*"` builds for wasm and runs with the same output as native.
- **Workaround:** trust chapter 7.

## F3 — A field read in a lambda is ambiguous although the list fixes its type

- **Category:** surprising-semantics
- **Severity:** annoyance
- **Repro:** three record types in scope declare a field `name` (`Column` and `Table`
  imported, `Plan` local), and `t : Table`:
  ```medaka
  describe t = debug (map (c => c.name) t.columns)
  ```
- **Expected:** `c` is a `Column`, because `t.columns : List Column`.
- **Actual:**
  ```
  error: main.mdk:9:54: ambiguous field `.name`: it is declared by `Column`, `Plan` and `Table` and the record type is undetermined; annotate the record, as in `(r : Column).name`
  ```
- **Workaround:** a named helper with a signature, `colName : Column -> String`.
- **Notes:** the lambda is checked before the list argument. It matters for the
  redesign's records, which want plain field names (`name`, `columns`, `rootPage`) on
  several types; the catalog module exports accessors where a lambda would otherwise
  read a shared field.

## F4 — `verify_compiler_bugs.sh` reports B3 open on a correct rejection

- **Category:** tooling
- **Severity:** annoyance
- **Repro:** `MEDAKA_ROOT=$PWD bash sqlite/findings/verify_compiler_bugs.sh`
- **Actual:** `B3   OPEN   run executed the ill-typed program: error: ... no impl of
  Display for Foo; add ...`. The text after the colon is the type error `run` printed,
  so `run` refused the program; the script's test for "executed" matches the reworded
  diagnostic.
- **Workaround:** read the row's text, not its verdict.
