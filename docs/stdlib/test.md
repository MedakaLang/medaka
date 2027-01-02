# test

Assertions for unit tests.

Import it in either form:

```
import test                -- Test.expectEqual
import test.{expectEqual}  -- expectEqual
```

An assertion produces an `Expectation`, `Pass` or `Fail`, carrying the
rendered operands it compared, so a report shows the values and not only
a verdict. Write a test as `test "name" = expectEqual expected actual`
and run the file with `medaka test`, which also runs the file's doctests
and `prop` declarations. `run` runs a list of tests from an ordinary
program instead.

## `Expectation`

```
data Expectation
  = Pass String String
  | Fail String String String
```

The result of one assertion.

Both outcomes carry the two operands as rendered text, so a caller can
report them without the `Eq` or `Debug` instance the assertion used.
`Fail` carries a message ahead of them. An assertion with no operands to
show (`pass`, `fail`) renders both as the empty string.

Instances: `Eq`, `Debug`

[Source of `Expectation`](../../stdlib/test.mdk#L20)

## Assertions

### `pass`

```
pass : Expectation
```

Types: [`Expectation`](#expectation)

An assertion that always passes.

```medaka
> pass
Pass "" ""
```

[Source of `pass`](../../stdlib/test.mdk#L32)

### `fail`

```
fail : String -> Expectation
fail msg
```

Types: [`Expectation`](#expectation)

An assertion that fails with a message.

```medaka
> fail "not ready"
Fail "not ready" "" ""
```

[Source of `fail`](../../stdlib/test.mdk#L40)

### `expectTrue`

```
expectTrue : Bool -> Expectation
```

Types: [`Expectation`](#expectation)

Passes when the value is `True`.

```medaka
> expectTrue True
Pass "True" "True"
> expectTrue False
Fail "expected True but got False" "True" "False"
```

[Source of `expectTrue`](../../stdlib/test.mdk#L50)

### `expectFalse`

```
expectFalse : Bool -> Expectation
```

Types: [`Expectation`](#expectation)

Passes when the value is `False`.

```medaka
> expectFalse False
Pass "False" "False"
> expectFalse True
Fail "expected False but got True" "False" "True"
```

[Source of `expectFalse`](../../stdlib/test.mdk#L61)

### `expectSatisfies`

```
expectSatisfies : Debug a => String -> (a -> Bool) -> a -> Expectation
expectSatisfies what p x
```

Types: [`Debug`](core.md#debug), [`Expectation`](#expectation)

Passes when `x` satisfies `p`, naming the property as `what`.

`what` completes the sentence "expected …", so it names the property
rather than the call: `"a positive number"`, not `"p x"`. The value is
rendered in either outcome.

```medaka
> expectSatisfies "a positive number" (n => n > 0) 3
Pass "a positive number" "3"
> expectSatisfies "a positive number" (n => n > 0) 0
Fail "expected a positive number but got 0" "a positive number" "0"
```

[Source of `expectSatisfies`](../../stdlib/test.mdk#L76)

### `expectEqual`

```
expectEqual : (Eq a, Debug a) => a -> a -> Expectation
expectEqual expected actual
```

Types: [`Eq`](core.md#eq), [`Debug`](core.md#debug), [`Expectation`](#expectation)

Passes when the two values are equal.

The operands and the message render both values in their `debug` form.
When the two renderings are long, the message starts at the first
character where they differ, counted in the renderings (a string's opening
quote is its first character), with a little of each around it, and then
gives both in full on lines of their own. Two values that differ and have
one rendering, as two NaNs do, get a message that says so.

```medaka
> expectEqual 42 42
Pass "42" "42"
> expectEqual 1 2
Fail "expected 1 but got 2" "1" "2"
```

[Source of `expectEqual`](../../stdlib/test.mdk#L95)

### `expectNotEqual`

```
expectNotEqual : (Eq a, Debug a) => a -> a -> Expectation
expectNotEqual expected actual
```

Types: [`Eq`](core.md#eq), [`Debug`](core.md#debug), [`Expectation`](#expectation)

Passes when the two values differ.

```medaka
> expectNotEqual 1 2
Pass "1" "2"
> expectNotEqual 1 1
Fail "expected values to differ but both were 1" "1" "1"
```

[Source of `expectNotEqual`](../../stdlib/test.mdk#L171)

### `expectLessThan`

```
expectLessThan : (Ord a, Debug a) => a -> a -> Expectation
expectLessThan expected actual
```

Types: [`Ord`](core.md#ord), [`Debug`](core.md#debug), [`Expectation`](#expectation)

Passes when `actual` is less than `expected`.

```medaka
> expectLessThan 10 3
Pass "10" "3"
> expectLessThan 10 15
Fail "expected 15 < 10" "10" "15"
```

[Source of `expectLessThan`](../../stdlib/test.mdk#L187)

### `expectGreaterThan`

```
expectGreaterThan : (Ord a, Debug a) => a -> a -> Expectation
expectGreaterThan expected actual
```

Types: [`Ord`](core.md#ord), [`Debug`](core.md#debug), [`Expectation`](#expectation)

Passes when `actual` is greater than `expected`.

```medaka
> expectGreaterThan 0 5
Pass "0" "5"
> expectGreaterThan 10 3
Fail "expected 3 > 10" "10" "3"
```

[Source of `expectGreaterThan`](../../stdlib/test.mdk#L200)

### `expectAtLeast`

```
expectAtLeast : (Ord a, Debug a) => a -> a -> Expectation
expectAtLeast floor actual
```

Types: [`Ord`](core.md#ord), [`Debug`](core.md#debug), [`Expectation`](#expectation)

Passes when `actual` is at least `floor`.

Inclusive: `actual` equal to `floor` passes. Use it for a count that is
allowed to grow, where pinning the exact value would fail on every
addition.

```medaka
> expectAtLeast 3 5
Pass "3" "5"
> expectAtLeast 3 2
Fail "expected 2 >= 3" "3" "2"
```

[Source of `expectAtLeast`](../../stdlib/test.mdk#L217)

### `expectAtMost`

```
expectAtMost : (Ord a, Debug a) => a -> a -> Expectation
expectAtMost ceiling actual
```

Types: [`Ord`](core.md#ord), [`Debug`](core.md#debug), [`Expectation`](#expectation)

Passes when `actual` is at most `ceiling`.

```medaka
> expectAtMost 3 2
Pass "3" "2"
> expectAtMost 3 5
Fail "expected 5 <= 3" "3" "5"
```

[Source of `expectAtMost`](../../stdlib/test.mdk#L230)

### `expectOk`

```
expectOk : (Debug e, Debug a) => Result e a -> Expectation
expectOk r
```

Types: [`Debug`](core.md#debug), [`Result`](core.md#result), [`Expectation`](#expectation)

Passes when the result is `Ok`.

```medaka
> expectOk (Ok 1 : Result String Int)
Pass "Ok _" "Ok 1"
> expectOk (Err "boom" : Result String Int)
Fail "expected Ok but got Err \"boom\"" "Ok _" "Err \"boom\""
```

[Source of `expectOk`](../../stdlib/test.mdk#L243)

### `expectErr`

```
expectErr : (Debug e, Debug a) => Result e a -> Expectation
expectErr r
```

Types: [`Debug`](core.md#debug), [`Result`](core.md#result), [`Expectation`](#expectation)

Passes when the result is `Err`.

```medaka
> expectErr (Err "boom" : Result String Int)
Pass "Err _" "Err \"boom\""
> expectErr (Ok 1 : Result String Int)
Fail "expected Err but got Ok 1" "Err _" "Ok 1"
```

[Source of `expectErr`](../../stdlib/test.mdk#L257)

### `expectErrContains`

```
expectErrContains : (Debug e, Debug a, Display e) => String -> Result e a -> Expectation
expectErrContains needle r
```

Types: [`Debug`](core.md#debug), [`Display`](core.md#display), [`Result`](core.md#result), [`Expectation`](#expectation)

Passes when the result is an `Err` whose message contains `needle`.

`needle` is matched against `display e`, the text a caller would print,
not against the `debug` rendering. An `Ok` fails regardless of `needle`.

```medaka
> expectErrContains "no such column" (Err "no such column: age" : Result String Int)
Pass "Err containing \"no such column\"" "Err \"no such column: age\""
> expectErrContains "no such column" (Err "syntax error" : Result String Int)
Fail "expected the error to contain \"no such column\" but got \"syntax error\"" "Err containing \"no such column\"" "Err \"syntax error\""
> expectErrContains "no such column" (Ok 1 : Result String Int)
Fail "expected Err but got Ok 1" "Err containing \"no such column\"" "Ok 1"
```

[Source of `expectErrContains`](../../stdlib/test.mdk#L276)

### `expectOkThen`

```
expectOkThen : (Debug x, Display x) => (a -> <e> Expectation) -> Result x a -> <e> Expectation
expectOkThen k _
```

Types: [`Debug`](core.md#debug), [`Display`](core.md#display), [`Expectation`](#expectation), [`Result`](core.md#result)

Runs `k` on the `Ok` payload, or fails naming the error.

The failure message carries the error's `display`, so a test whose setup step
fails says why. The continuation may perform effects, such as reading a
file the setup step wrote. The payload needs no `Debug` instance, so this accepts a
`Result` whose success type derives nothing, which `expectOk` cannot.

```medaka
> expectOkThen (n => expectEqual 1 n) (Ok 1 : Result String Int)
Pass "1" "1"
> expectOkThen (n => expectEqual 1 n) (Err "boom" : Result String Int)
Fail "expected Ok but got Err boom" "Ok _" "Err \"boom\""
> expectOkThen (n => expectEqual 1 n) (Err (Some 7) : Result (Option Int) Int)
Fail "expected Ok but got Err (Some 7)" "Ok _" "Err (Some 7)"
```

[Source of `expectOkThen`](../../stdlib/test.mdk#L308)

### `expectSome`

```
expectSome : Debug a => Option a -> Expectation
expectSome o
```

Types: [`Debug`](core.md#debug), [`Option`](core.md#option), [`Expectation`](#expectation)

Passes when the option is `Some`.

```medaka
> expectSome (Some 1)
Pass "Some _" "Some 1"
> expectSome (None : Option Int)
Fail "expected Some but got None" "Some _" "None"
```

[Source of `expectSome`](../../stdlib/test.mdk#L326)

### `expectNone`

```
expectNone : Debug a => Option a -> Expectation
expectNone o
```

Types: [`Debug`](core.md#debug), [`Option`](core.md#option), [`Expectation`](#expectation)

Passes when the option is `None`.

```medaka
> expectNone (None : Option Int)
Pass "None" "None"
> expectNone (Some 1)
Fail "expected None but got Some 1" "None" "Some 1"
```

[Source of `expectNone`](../../stdlib/test.mdk#L340)

### `expectWithin`

```
expectWithin : Float -> Float -> Float -> Expectation
expectWithin expected actual eps
```

Types: [`Expectation`](#expectation)

Passes when `actual` is within `eps` of `expected`.

```medaka
> expectWithin 1.0 1.0005 0.01
Pass "1.0" "1.0005"
> expectWithin 1.0 2.0 0.01
Fail "expected 2.0 within 0.01 of 1.0" "1.0" "2.0"
```

[Source of `expectWithin`](../../stdlib/test.mdk#L354)

### `expectTextContainsAll`

```
expectTextContainsAll : List String -> String -> Expectation
expectTextContainsAll needles actual
```

Types: [`Expectation`](#expectation)

Passes when `actual` contains every string in `needles`.

An empty `needles` list passes. On failure the message names the first
missing string and shows the text, cut when it is long, and the operands are
the full requirement and the whole text.

```medaka
> expectationTag (expectTextContainsAll ["alpha", "gamma"] "alpha beta gamma")
"Pass"
> expectationMessage (expectTextContainsAll ["alpha", "delta"] "alpha beta gamma")
"expected text containing \"delta\" but got \"alpha beta gamma\""
```

[Source of `expectTextContainsAll`](../../stdlib/test.mdk#L392)

### `expectLineContainsAll`

```
expectLineContainsAll : List String -> String -> Expectation
expectLineContainsAll needles actual
```

Types: [`Expectation`](#expectation)

Passes when one line of `actual` contains every string in `needles`.

The strings must occur on the same line, in any order, so a source
location and its diagnostic can be required together rather than found
in different parts of a report. On failure the message shows the strings and
the text, cut when it is long.

```medaka
> expectationTag (expectLineContainsAll ["file.mdk:3:", "bad type"] "error: file.mdk:3: bad type\nhelp")
"Pass"
> expectationTag (expectLineContainsAll ["file.mdk:3:", "bad type"] "file.mdk:3:\nbad type")
"Fail"
> expectationMessage (expectLineContainsAll ["a", "b"] "a\nb")
"expected one line containing every string of [\"a\", \"b\"] but got \"a\\nb\""
```

[Source of `expectLineContainsAll`](../../stdlib/test.mdk#L427)

### `expectTextStartsWithAndContains`

```
expectTextStartsWithAndContains : String -> List String -> String -> Expectation
expectTextStartsWithAndContains prefix needles actual
```

Types: [`Expectation`](#expectation)

Passes when `actual` begins with `prefix` and contains every string in
`needles`.

```medaka
> expectationTag (expectTextStartsWithAndContains "accepted" ["Env"] "accepted: Env")
"Pass"
> expectationTag (expectTextStartsWithAndContains "accepted" ["Env"] "note: Env accepted")
"Fail"
```

[Source of `expectTextStartsWithAndContains`](../../stdlib/test.mdk#L446)

### `expectEqualText`

```
expectEqualText : String -> String -> Expectation
expectEqualText expected actual
```

Types: [`Expectation`](#expectation)

Passes when two texts are equal after removing one trailing
auto-printed Unit from each: a trailing `()`, or a last line that is
exactly `0`.

Only a `0` occupying the whole last line is removed; text that ends in
the digit `0` is compared as written. A mismatch names the first
differing line, 1-indexed. `expectEqualLines` compares without removing
anything, for text where a trailing `()` or a whole-line `0` is part of
the answer.

```medaka
> expectEqualText "same" "same"
Pass "same" "same"
> expectEqualText "result()" "result"
Pass "result" "result"
> expectEqualText "value: 10" "value: 1"
Fail "line 1: expected \"value: 10\" but got \"value: 1\"" "value: 10" "value: 1"
```

[Source of `expectEqualText`](../../stdlib/test.mdk#L509)

### `expectEqualLines`

```
expectEqualLines : String -> String -> Expectation
expectEqualLines expected actual
```

Types: [`Expectation`](#expectation)

Passes when two texts are equal, naming the first line at which they
diverge.

Nothing is removed before comparing, so a text whose last line is
exactly `0` compares as itself. Both arguments are whole texts; a caller
holding a list of lines joins them with `"\n"`.

```medaka
> expectEqualLines "a\nb" "a\nb"
Pass "a\nb" "a\nb"
> expectEqualLines "a\nb" "a\nc"
Fail "line 2: expected \"b\" but got \"c\"" "a\nb" "a\nc"
> expectEqualLines "a" "a\nb"
Fail "line 2: expected nothing but got \"b\" (1 line remaining)" "a" "a\nb"
```

[Source of `expectEqualLines`](../../stdlib/test.mdk#L529)

### `expectAll`

```
expectAll : List Expectation -> Expectation
expectAll es
```

Types: [`Expectation`](#expectation)

Passes when every expectation in the list passes.

The result is the first `Fail`, with its message prefixed by the member's
position and the list's length, so a long list locates the failing fact.
The `Fail`'s operands are that member's own.

```medaka
> expectAll [pass, pass, pass]
Pass "" ""
> expectAll [pass, fail "oops", pass]
Fail "member 2 of 3: oops" "" ""
> expectAll [expectEqual 1 1, expectEqual 2 3, expectEqual 4 5]
Fail "member 2 of 3: expected 2 but got 3" "2" "3"
```

[Source of `expectAll`](../../stdlib/test.mdk#L557)

### `labelFail`

```
labelFail : String -> Expectation -> Expectation
labelFail label _
```

Types: [`Expectation`](#expectation)

The expectation with `label` prefixed onto its message when it is a
`Fail`, and unchanged when it is a `Pass`.

`expectAll` reports only the first `Fail`, so a label that says which
row or file failed has to be on the message to survive aggregation.

```medaka
> labelFail "t1" pass
Pass "" ""
> labelFail "t1" (fail "mismatch")
Fail "t1: mismatch" "" ""
```

[Source of `labelFail`](../../stdlib/test.mdk#L576)

### `expectEach`

```
expectEach : List (String, Expectation) -> Expectation
expectEach rows
```

Types: [`Expectation`](#expectation)

Passes when every labelled expectation passes, naming the first that
does not.

The failure message is the row's label followed by its own message, as
in `"users.sql: line 3: …"`.

```medaka
> expectEach [("a", pass), ("b", pass)]
Pass "" ""
> expectEach [("a", pass), ("b", fail "oops")]
Fail "b: oops" "" ""
```

[Source of `expectEach`](../../stdlib/test.mdk#L591)

## Grading a check's findings

### `expectNoFindings`

```
expectNoFindings : String -> Result String (List String) -> Expectation
expectNoFindings what _
```

Types: [`Result`](core.md#result), [`Expectation`](#expectation)

Passes when a check ran and reported nothing.

A check returns `Err` when it could not run and `Ok` with the lines it
found when it did. Both a check that could not run and a check that
found something fail, with different messages and operands. `what`
names the check and heads the failure message.

```medaka
> expectNoFindings "hardening" (Ok [])
Pass "no findings" "no findings"
> expectNoFindings "hardening" (Ok ["pds.service: no MemoryDenyWriteExecute"])
Fail "hardening:\n  pds.service: no MemoryDenyWriteExecute\n" "no findings" "1 findings"
> expectNoFindings "hardening" (Err "could not read pds.service")
Fail "hardening: could not read pds.service" "no findings" "the check could not run"
```

[Source of `expectNoFindings`](../../stdlib/test.mdk#L617)

### `expectFindings`

```
expectFindings : String -> Result String (List String) -> Expectation
expectFindings what _
```

Types: [`Result`](core.md#result), [`Expectation`](#expectation)

Passes when a check ran and reported at least one finding.

The inverse of `expectNoFindings`, for showing that a check can fire.
A check that could not run fails, as does one that reported nothing.
Only the count of findings is reported, not their text.

```medaka
> expectFindings "injected secret" (Ok ["shell.mdk:12: literal token"])
Pass "a finding" "1 findings"
> expectFindings "injected secret" (Ok [])
Fail "injected secret: nothing was reported" "a finding" "no findings"
> expectFindings "injected secret" (Err "could not read shell.mdk")
Fail "injected secret: could not read shell.mdk" "a finding" "the check could not run"
```

[Source of `expectFindings`](../../stdlib/test.mdk#L640)

## Reading an expectation

### `holds`

```
holds : Expectation -> Bool
```

Types: [`Expectation`](#expectation)

Whether an expectation passed.

The body of a `prop` is a `Bool`, so an assertion from this module becomes
one with `holds`:

```medaka
import list.{reverse}
import test.{expectEqual, holds}

prop "reversing twice gives the list back" (xs : List Int) =
  holds (expectEqual xs (reverse (reverse xs)))
```

```medaka
> holds (expectEqual 1 1)
True
> holds (expectEqual 1 2)
False
```

[Source of `holds`](../../stdlib/test.mdk#L672)

### `expectationTag`

```
expectationTag : Expectation -> String
```

Types: [`Expectation`](#expectation)

The name of the outcome's constructor, `"Pass"` or `"Fail"`.

```medaka
> expectationTag pass
"Pass"
> expectationTag (fail "not ready")
"Fail"
```

[Source of `expectationTag`](../../stdlib/test.mdk#L683)

### `expectationMessage`

```
expectationMessage : Expectation -> String
```

Types: [`Expectation`](#expectation)

The failure message, empty for a `Pass`.

```medaka
> expectationMessage (fail "not ready")
"not ready"
> expectationMessage pass
""
```

[Source of `expectationMessage`](../../stdlib/test.mdk#L694)

### `expectationExpected`

```
expectationExpected : Expectation -> String
```

Types: [`Expectation`](#expectation)

The expected operand as the assertion rendered it.

```medaka
> expectationExpected (expectEqual 1 2)
"1"
```

[Source of `expectationExpected`](../../stdlib/test.mdk#L703)

### `expectationActual`

```
expectationActual : Expectation -> String
```

Types: [`Expectation`](#expectation)

The actual operand as the assertion rendered it.

```medaka
> expectationActual (expectEqual 1 2)
"2"
```

[Source of `expectationActual`](../../stdlib/test.mdk#L712)

## Running tests

### `run`

```
run : List (String, Unit -> Expectation) -> <Stdout> Bool
run tests
```

Types: [`Expectation`](#expectation)

Runs a list of named tests, printing each result and a summary.

Each test is a name and a function from `Unit` to an `Expectation`.
Returns `True` when every test passes.

```medaka
import test as Test
import test.{expectEqual}

main =
  let passed = Test.run [
    ("adds", _ => expectEqual 5 (2 + 3)),
    ("joins", _ => expectEqual "ab" ("a" ++ "b")),
  ]
  exit (if passed then 0 else 1)
```

[Source of `run`](../../stdlib/test.mdk#L747)

## Golden files

### `expectGolden`

```
expectGolden : (path : String) -> String -> <FileRead path> Expectation
expectGolden path actual
```

Types: [`Expectation`](#expectation)

Compares `actual` against the contents of the golden file at `path`,
via `expectEqualText`.

Never writes the golden. A file that cannot be read, most often a golden
that does not exist yet, is a `Fail` naming the path.

```medaka
> expectGolden "stdlib/no-such-golden-doctest-fixture.golden" "hello"
Fail "expected golden: ENOENT: stdlib/no-such-golden-doctest-fixture.golden: No such file or directory" "" "hello"
```

[Source of `expectGolden`](../../stdlib/test.mdk#L761)

