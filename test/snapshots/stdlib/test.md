# META
source_lines=818
stages=DESUGAR,MARK
# SOURCE
{- | Assertions for unit tests.

   An assertion produces an `Expectation`, `Pass` or `Fail`, carrying the
   rendered operands it compared, so a report shows the values and not only
   a verdict. Write a test as `test "name" = expectEqual expected actual`
   and run the file with `medaka test`, which also runs the file's doctests
   and `prop` declarations. `run` runs a list of tests from an ordinary
   program instead. -}

import list.{last}
import math.{approxEq}
import string.{contains, lines, startsWith, stripSuffix, unlines}

{- | The result of one assertion.

   Both outcomes carry the two operands as rendered text, so a caller can
   report them without the `Eq` or `Debug` instance the assertion used.
   `Fail` carries a message ahead of them. An assertion with no operands to
   show (`pass`, `fail`) renders both as the empty string. -}
public export data Expectation =
  -- Pass: expected, actual.  Fail: message, expected, actual.
  | Pass String String
  | Fail String String String
  deriving (Eq, Debug)

-- # Assertions

{- | An assertion that always passes.

   > pass
   Pass "" "" -}
export
pass : Expectation
pass = Pass "" ""

{- | An assertion that fails with a message.

   > fail "not ready"
   Fail "not ready" "" "" -}
export
fail : String -> Expectation
fail msg = Fail msg "" ""

{- | Passes when the value is `True`.

   > expectTrue True
   Pass "True" "True"
   > expectTrue False
   Fail "expected True but got False" "True" "False" -}
export
expectTrue : Bool -> Expectation
expectTrue True = Pass "True" "True"
expectTrue False = Fail "expected True but got False" "True" "False"

{- | Passes when the value is `False`.

   > expectFalse False
   Pass "False" "False"
   > expectFalse True
   Fail "expected False but got True" "False" "True" -}
export
expectFalse : Bool -> Expectation
expectFalse False = Pass "False" "False"
expectFalse True = Fail "expected False but got True" "False" "True"

{- | Passes when `x` satisfies `p`, naming the property as `what`.

   `what` completes the sentence "expected …", so it names the property
   rather than the call: `"a positive number"`, not `"p x"`. The value is
   rendered in either outcome.

   > expectSatisfies "a positive number" (n => n > 0) 3
   Pass "a positive number" "3"
   > expectSatisfies "a positive number" (n => n > 0) 0
   Fail "expected a positive number but got 0" "a positive number" "0" -}
export
expectSatisfies : Debug a => String -> (a -> Bool) -> a -> Expectation
expectSatisfies what p x =
  let a = debug x
  if p x then Pass what a else Fail "expected \{what} but got \{a}" what a

{- | Passes when the two values are equal.

   The operands and the message render both values in their `debug` form.
   When the two renderings are long, the message starts at the first
   character where they differ, counted in the renderings (a string's opening
   quote is its first character), with a little of each around it, and then
   gives both in full on lines of their own. Two values that differ and have
   one rendering, as two NaNs do, get a message that says so.

   > expectEqual 42 42
   Pass "42" "42"
   > expectEqual 1 2
   Fail "expected 1 but got 2" "1" "2" -}
export
expectEqual : (Eq a, Debug a) => a -> a -> Expectation
expectEqual expected actual =
  let e = debug expected
  let a = debug actual
  if eq expected actual then Pass e a else Fail (equalFailure e a) e a

-- > expectationMessage (expectEqual (0.0 / 0.0) (0.0 / 0.0))
-- "the two values are not equal, but both print as nan"

-- The message for two values that differ, from their renderings: the one line
-- `expected e but got a` while that is short enough to read, else one that starts
-- where they first differ, followed by both in full while they are short enough to
-- scan, as pytest truncates a long comparison.
equalFailure : String -> String -> String
equalFailure e a
  | e == a = "the two values are not equal, but both print as \{oneInFull e}"
  | stringLength e + stringLength a <= 160 = "expected \{e} but got \{a}"
  | otherwise =
    let k = firstDifference e a
    stringConcat [
      "the printed forms first differ at character \{k + 1}: expected ",
      around k e,
      " but got ",
      around k a,
      "\n",
      inFull e a,
    ]

-- The longest pair of renderings a failure prints whole.
inFullLimit : Int
inFullLimit = 4000

inFull : String -> String -> String
inFull e a =
  let n = stringLength e
  let m = stringLength a
  if n + m <= inFullLimit then
    "expected: \{e}\ngot: \{a}"
  else
    "the printed forms are \{n} and \{m} characters long, too long to print whole"

oneInFull : String -> String
oneInFull e
  | stringLength e <= inFullLimit = e
  | otherwise = "the same \{stringLength e} characters, too long to print whole"

-- The index of the first character where [e] and [a] differ, or the length of
-- the shorter when it is a prefix of the other.
firstDifference : String -> String -> Int
firstDifference e a = go 0
  where
    ce = stringToChars e
    ca = stringToChars a
    n = min (arrayLength ce) (arrayLength ca)
    go i
      | i < n && arrayGetUnsafe i ce == arrayGetUnsafe i ca = go (i + 1)
      | otherwise = i

-- Up to 40 characters of [s] on each side of index [k], in backquotes, with
-- `…` where it goes on.
around : Int -> String -> String
around k s =
  let n = stringLength s
  let lo = max 0 (k - 40)
  let hi = min n (k + 40)
  let before = if lo > 0 then "…" else ""
  let after = if hi < n then "…" else ""
  "`\{before}\{stringSlice lo hi s}\{after}`"

{- | Passes when the two values differ.

   > expectNotEqual 1 2
   Pass "1" "2"
   > expectNotEqual 1 1
   Fail "expected values to differ but both were 1" "1" "1" -}
export
expectNotEqual : (Eq a, Debug a) => a -> a -> Expectation
expectNotEqual expected actual =
  let e = debug expected
  let a = debug actual
  if neq expected actual then
    Pass e a
  else
    Fail ("expected values to differ but both were " ++ a) e a

{- | Passes when `actual` is less than `expected`.

   > expectLessThan 10 3
   Pass "10" "3"
   > expectLessThan 10 15
   Fail "expected 15 < 10" "10" "15" -}
export
expectLessThan : (Ord a, Debug a) => a -> a -> Expectation
expectLessThan expected actual =
  let e = debug expected
  let a = debug actual
  if lt actual expected then Pass e a else Fail "expected \{a} < \{e}" e a

{- | Passes when `actual` is greater than `expected`.

   > expectGreaterThan 0 5
   Pass "0" "5"
   > expectGreaterThan 10 3
   Fail "expected 3 > 10" "10" "3" -}
export
expectGreaterThan : (Ord a, Debug a) => a -> a -> Expectation
expectGreaterThan expected actual =
  let e = debug expected
  let a = debug actual
  if gt actual expected then Pass e a else Fail "expected \{a} > \{e}" e a

{- | Passes when `actual` is at least `floor`.

   Inclusive: `actual` equal to `floor` passes. Use it for a count that is
   allowed to grow, where pinning the exact value would fail on every
   addition.

   > expectAtLeast 3 5
   Pass "3" "5"
   > expectAtLeast 3 2
   Fail "expected 2 >= 3" "3" "2" -}
export
expectAtLeast : (Ord a, Debug a) => a -> a -> Expectation
expectAtLeast floor actual =
  let e = debug floor
  let a = debug actual
  if gte actual floor then Pass e a else Fail "expected \{a} >= \{e}" e a

{- | Passes when `actual` is at most `ceiling`.

   > expectAtMost 3 2
   Pass "3" "2"
   > expectAtMost 3 5
   Fail "expected 5 <= 3" "3" "5" -}
export
expectAtMost : (Ord a, Debug a) => a -> a -> Expectation
expectAtMost ceiling actual =
  let e = debug ceiling
  let a = debug actual
  if lte actual ceiling then Pass e a else Fail "expected \{a} <= \{e}" e a

{- | Passes when the result is `Ok`.

   > expectOk (Ok 1 : Result String Int)
   Pass "Ok _" "Ok 1"
   > expectOk (Err "boom" : Result String Int)
   Fail "expected Ok but got Err \"boom\"" "Ok _" "Err \"boom\"" -}
export
expectOk : (Debug e, Debug a) => Result e a -> Expectation
expectOk r =
  let a = debug r
  match r
    Ok _ => Pass "Ok _" a
    Err _ => Fail "expected Ok but got \{a}" "Ok _" a

{- | Passes when the result is `Err`.

   > expectErr (Err "boom" : Result String Int)
   Pass "Err _" "Err \"boom\""
   > expectErr (Ok 1 : Result String Int)
   Fail "expected Err but got Ok 1" "Err _" "Ok 1" -}
export
expectErr : (Debug e, Debug a) => Result e a -> Expectation
expectErr r =
  let a = debug r
  match r
    Err _ => Pass "Err _" a
    Ok _ => Fail "expected Err but got \{a}" "Err _" a

{- | Passes when the result is an `Err` whose message contains `needle`.

   `needle` is matched against `display e`, the text a caller would print,
   not against the `debug` rendering. An `Ok` fails regardless of `needle`.

   > expectErrContains "no such column" (Err "no such column: age" : Result String Int)
   Pass "Err containing \"no such column\"" "Err \"no such column: age\""
   > expectErrContains "no such column" (Err "syntax error" : Result String Int)
   Fail "expected the error to contain \"no such column\" but got \"syntax error\"" "Err containing \"no such column\"" "Err \"syntax error\""
   > expectErrContains "no such column" (Ok 1 : Result String Int)
   Fail "expected Err but got Ok 1" "Err containing \"no such column\"" "Ok 1" -}
export
expectErrContains : (Debug e, Debug a, Display e) =>
  String ->
  Result e a ->
  Expectation
expectErrContains needle r =
  let want = "Err containing \{debug needle}"
  let a = debug r
  match r
    Ok _ => Fail "expected Err but got \{a}" want a
    Err e =>
      if contains needle (display e) then
        Pass want a
      else
        Fail
          "expected the error to contain \{debug needle} but got \{debug (display e)}"
          want
          a

{- | Runs `k` on the `Ok` payload, or fails naming the error.

   The failure message carries the error's `display`, so a test whose setup step
   fails says why. The continuation may perform effects, such as reading a
   file the setup step wrote. The payload needs no `Debug` instance, so this accepts a
   `Result` whose success type derives nothing, which `expectOk` cannot.

   > expectOkThen (n => expectEqual 1 n) (Ok 1 : Result String Int)
   Pass "1" "1"
   > expectOkThen (n => expectEqual 1 n) (Err "boom" : Result String Int)
   Fail "expected Ok but got Err boom" "Ok _" "Err \"boom\""
   > expectOkThen (n => expectEqual 1 n) (Err (Some 7) : Result (Option Int) Int)
   Fail "expected Ok but got Err (Some 7)" "Ok _" "Err (Some 7)" -}
export
expectOkThen : (Debug x, Display x) =>
  (a -> <e> Expectation) ->
  Result x a ->
  <e> Expectation
expectOkThen k (Ok v) = k v
expectOkThen _ (Err e) =
  Fail
    "expected Ok but got Err \{derivedDisplayWrap (display e)}"
    "Ok _"
    "Err \{derivedDebugWrap (debug e)}"

{- | Passes when the option is `Some`.

   > expectSome (Some 1)
   Pass "Some _" "Some 1"
   > expectSome (None : Option Int)
   Fail "expected Some but got None" "Some _" "None" -}
export
expectSome : Debug a => Option a -> Expectation
expectSome o =
  let a = debug o
  match o
    Some _ => Pass "Some _" a
    None => Fail "expected Some but got \{a}" "Some _" a

{- | Passes when the option is `None`.

   > expectNone (None : Option Int)
   Pass "None" "None"
   > expectNone (Some 1)
   Fail "expected None but got Some 1" "None" "Some 1" -}
export
expectNone : Debug a => Option a -> Expectation
expectNone o =
  let a = debug o
  match o
    None => Pass "None" a
    Some _ => Fail "expected None but got \{a}" "None" a

{- | Passes when `actual` is within `eps` of `expected`.

   > expectWithin 1.0 1.0005 0.01
   Pass "1.0" "1.0005"
   > expectWithin 1.0 2.0 0.01
   Fail "expected 2.0 within 0.01 of 1.0" "1.0" "2.0" -}
export
expectWithin : Float -> Float -> Float -> Expectation
expectWithin expected actual eps =
  let e = debug expected
  let a = debug actual
  if approxEq expected actual eps then
    Pass e a
  else
    Fail "expected \{a} within \{debug eps} of \{e}" e a

-- The most characters of a searched text a failure message shows.
searchedShown : Int
searchedShown = 1000

-- The text an assertion searched, rendered, from its start up to
-- `searchedShown` characters.
searched : String -> String
searched text =
  let extra = stringLength text - searchedShown
  if extra <= 0 then
    debug text
  else
    "\{debug (stringSlice 0 searchedShown text)} [\{intToString extra} later characters omitted]"

missingTextNeedles : List String -> String -> List String
missingTextNeedles needles actual =
  filter (needle => not (contains needle actual)) needles

{- | Passes when `actual` contains every string in `needles`.

   An empty `needles` list passes. On failure the message names the first
   missing string and shows the text, cut when it is long, and the operands are
   the full requirement and the whole text.

   > expectationTag (expectTextContainsAll ["alpha", "gamma"] "alpha beta gamma")
   "Pass"
   > expectationMessage (expectTextContainsAll ["alpha", "delta"] "alpha beta gamma")
   "expected text containing \"delta\" but got \"alpha beta gamma\"" -}
export
expectTextContainsAll : List String -> String -> Expectation
expectTextContainsAll needles actual =
  let expected = debug needles
  match missingTextNeedles needles actual
    [] => Pass expected actual
    missing :: _ => notContained missing expected actual

-- The failure of a text that lacks `missing`, one string of the requirement
-- `expected`.
notContained : String -> String -> String -> Expectation
notContained missing expected actual =
  Fail
    "expected text containing \{debug missing} but got \{searched actual}"
    expected
    actual

lineContainsAll : List String -> String -> Bool
lineContainsAll needles line = match missingTextNeedles needles line
  [] => True
  _ => False

{- | Passes when one line of `actual` contains every string in `needles`.

   The strings must occur on the same line, in any order, so a source
   location and its diagnostic can be required together rather than found
   in different parts of a report. On failure the message shows the strings and
   the text, cut when it is long.

   > expectationTag (expectLineContainsAll ["file.mdk:3:", "bad type"] "error: file.mdk:3: bad type\nhelp")
   "Pass"
   > expectationTag (expectLineContainsAll ["file.mdk:3:", "bad type"] "file.mdk:3:\nbad type")
   "Fail"
   > expectationMessage (expectLineContainsAll ["a", "b"] "a\nb")
   "expected one line containing every string of [\"a\", \"b\"] but got \"a\\nb\"" -}
export
expectLineContainsAll : List String -> String -> Expectation
expectLineContainsAll needles actual =
  let expected = debug needles
  if any (lineContainsAll needles) (lines actual) then
    Pass expected actual
  else
    Fail
      "expected one line containing every string of \{expected} but got \{searched actual}"
      expected
      actual

{- | Passes when `actual` begins with `prefix` and contains every string in
   `needles`.

   > expectationTag (expectTextStartsWithAndContains "accepted" ["Env"] "accepted: Env")
   "Pass"
   > expectationTag (expectTextStartsWithAndContains "accepted" ["Env"] "note: Env accepted")
   "Fail" -}
export
expectTextStartsWithAndContains : String -> List String -> String -> Expectation
expectTextStartsWithAndContains prefix needles actual =
  let expected = "prefix \{debug prefix}, substrings \{debug needles}"
  if not (startsWith prefix actual) then
    Fail
      "expected text starting with \{debug prefix} but got \{searched actual}"
      expected
      actual
  else match missingTextNeedles needles actual
    [] => Pass expected actual
    missing :: _ => notContained missing expected actual

-- Strips a trailing "()" suffix if present, else drops the last line when
-- it is exactly "0" (the auto-printed Unit value or exit code a probe's last
-- line carries). The "0" arm must stay whole-line: stripping a trailing "0"
-- character would make "10" and "1" compare equal.
normalizeTrailingUnit : String -> String
-- lint-disable-next-line rule-stdlib-reimpl
normalizeTrailingUnit s = match stripSuffix "()" s
  Some s2 => s2
  None => match last (lines s)
    Some "0" => optionOr s (stripSuffix "0" s)
    _ => s

-- Renders "N line(s) remaining" for a nonempty tail, counting the head.
remainingCountMsg : List String -> String
remainingCountMsg rest =
  let n = 1 + length rest
  let noun = if n == 1 then "line" else "lines"
  "\{intToString n} \{noun} remaining"

-- Renders the first line at which two line lists diverge, 1-indexed. When
-- one side runs out first, the message names how many lines remain on the
-- other side, including the one shown.
diffLineMsg : Int -> List String -> List String -> String
diffLineMsg _n [] [] = "expected and actual differ only outside their lines"
diffLineMsg n [] (a :: rest) =
  "line \{intToString n}: expected nothing but got \{debug a} (\{remainingCountMsg rest})"
diffLineMsg n (e :: rest) [] =
  "line \{intToString n}: expected \{debug e} but got nothing (\{remainingCountMsg rest})"
diffLineMsg n (e :: es) (a :: asL) =
  if e == a then
    diffLineMsg (n + 1) es asL
  else
    "line \{intToString n}: expected \{debug e} but got \{debug a}"

{- | Passes when two texts are equal after removing one trailing
   auto-printed Unit from each: a trailing `()`, or a last line that is
   exactly `0`.

   Only a `0` occupying the whole last line is removed; text that ends in
   the digit `0` is compared as written. A mismatch names the first
   differing line, 1-indexed. `expectEqualLines` compares without removing
   anything, for text where a trailing `()` or a whole-line `0` is part of
   the answer.

   > expectEqualText "same" "same"
   Pass "same" "same"
   > expectEqualText "result()" "result"
   Pass "result" "result"
   > expectEqualText "value: 10" "value: 1"
   Fail "line 1: expected \"value: 10\" but got \"value: 1\"" "value: 10" "value: 1" -}
export
expectEqualText : String -> String -> Expectation
expectEqualText expected actual =
  let e = normalizeTrailingUnit expected
  let a = normalizeTrailingUnit actual
  if e == a then Pass e a else Fail (diffLineMsg 1 (lines e) (lines a)) e a

{- | Passes when two texts are equal, naming the first line at which they
   diverge.

   Nothing is removed before comparing, so a text whose last line is
   exactly `0` compares as itself. Both arguments are whole texts; a caller
   holding a list of lines joins them with `"\n"`.

   > expectEqualLines "a\nb" "a\nb"
   Pass "a\nb" "a\nb"
   > expectEqualLines "a\nb" "a\nc"
   Fail "line 2: expected \"b\" but got \"c\"" "a\nb" "a\nc"
   > expectEqualLines "a" "a\nb"
   Fail "line 2: expected nothing but got \"b\" (1 line remaining)" "a" "a\nb" -}
export
expectEqualLines : String -> String -> Expectation
expectEqualLines expected actual =
  if expected == actual then
    Pass expected actual
  else
    Fail (diffLineMsg 1 (lines expected) (lines actual)) expected actual

-- expectEach's accumulator: keep the first Fail, or stay Pass.  An
-- aggregate pass has no single pair of operands to report, so it collapses
-- to `pass` rather than keeping some arbitrary member's.
expectAllStep : Expectation -> Expectation -> Expectation
expectAllStep (Fail msg e a) _ = Fail msg e a
expectAllStep (Pass _ _) (Fail msg e a) = Fail msg e a
expectAllStep (Pass _ _) (Pass _ _) = pass

{- | Passes when every expectation in the list passes.

   The result is the first `Fail`, with its message prefixed by the member's
   position and the list's length, so a long list locates the failing fact.
   The `Fail`'s operands are that member's own.

   > expectAll [pass, pass, pass]
   Pass "" ""
   > expectAll [pass, fail "oops", pass]
   Fail "member 2 of 3: oops" "" ""
   > expectAll [expectEqual 1 1, expectEqual 2 3, expectEqual 4 5]
   Fail "member 2 of 3: expected 2 but got 3" "2" "3" -}
export
expectAll : List Expectation -> Expectation
expectAll es = expectAllAt 1 (length es) es

expectAllAt : Int -> Int -> List Expectation -> Expectation
expectAllAt _ _ [] = pass
expectAllAt k n ((Pass _ _) :: rest) = expectAllAt (k + 1) n rest
expectAllAt k n ((Fail msg e a) :: _) = Fail "member \{k} of \{n}: \{msg}" e a

{- | The expectation with `label` prefixed onto its message when it is a
   `Fail`, and unchanged when it is a `Pass`.

   `expectAll` reports only the first `Fail`, so a label that says which
   row or file failed has to be on the message to survive aggregation.

   > labelFail "t1" pass
   Pass "" ""
   > labelFail "t1" (fail "mismatch")
   Fail "t1: mismatch" "" "" -}
export
labelFail : String -> Expectation -> Expectation
labelFail _ (Pass e a) = Pass e a
labelFail label (Fail m e a) = Fail "\{label}: \{m}" e a

{- | Passes when every labelled expectation passes, naming the first that
   does not.

   The failure message is the row's label followed by its own message, as
   in `"users.sql: line 3: …"`.

   > expectEach [("a", pass), ("b", pass)]
   Pass "" ""
   > expectEach [("a", pass), ("b", fail "oops")]
   Fail "b: oops" "" "" -}
export
expectEach : List (String, Expectation) -> Expectation
expectEach rows =
  fold expectAllStep pass (map ((label, e) => labelFail label e) rows)

-- # Grading a check's findings

-- A finding, indented under the `what` line that heads the report, so a
-- multi-line failure message reads as one block belonging to one check
-- rather than as several unrelated messages.
indentFinding : String -> String
indentFinding hit = "  \{hit}"

{- | Passes when a check ran and reported nothing.

   A check returns `Err` when it could not run and `Ok` with the lines it
   found when it did. Both a check that could not run and a check that
   found something fail, with different messages and operands. `what`
   names the check and heads the failure message.

   > expectNoFindings "hardening" (Ok [])
   Pass "no findings" "no findings"
   > expectNoFindings "hardening" (Ok ["pds.service: no MemoryDenyWriteExecute"])
   Fail "hardening:\n  pds.service: no MemoryDenyWriteExecute\n" "no findings" "1 findings"
   > expectNoFindings "hardening" (Err "could not read pds.service")
   Fail "hardening: could not read pds.service" "no findings" "the check could not run" -}
export
expectNoFindings : String -> Result String (List String) -> Expectation
expectNoFindings what (Err e) =
  Fail "\{what}: \{e}" "no findings" "the check could not run"
expectNoFindings _ (Ok []) = Pass "no findings" "no findings"
expectNoFindings what (Ok hits) =
  Fail
    "\{what}:\n\{unlines (map indentFinding hits)}"
    "no findings"
    "\{intToString (length hits)} findings"

{- | Passes when a check ran and reported at least one finding.

   The inverse of `expectNoFindings`, for showing that a check can fire.
   A check that could not run fails, as does one that reported nothing.
   Only the count of findings is reported, not their text.

   > expectFindings "injected secret" (Ok ["shell.mdk:12: literal token"])
   Pass "a finding" "1 findings"
   > expectFindings "injected secret" (Ok [])
   Fail "injected secret: nothing was reported" "a finding" "no findings"
   > expectFindings "injected secret" (Err "could not read shell.mdk")
   Fail "injected secret: could not read shell.mdk" "a finding" "the check could not run" -}
export
expectFindings : String -> Result String (List String) -> Expectation
expectFindings what (Err e) =
  Fail "\{what}: \{e}" "a finding" "the check could not run"
expectFindings what (Ok []) =
  Fail "\{what}: nothing was reported" "a finding" "no findings"
expectFindings _ (Ok hits) =
  Pass "a finding" "\{intToString (length hits)} findings"

-- # Reading an expectation

-- These read an `Expectation` without naming its constructors, which a
-- caller that also declares a `Pass` or a `Fail` of its own cannot otherwise
-- do: the constructors resolve in this module, the accessors travel.

{- | Whether an expectation passed.

   The body of a `prop` is a `Bool`, so an assertion from this module becomes
   one with `holds`:

   ```medaka
   import list.{reverse}
   import test.{expectEqual, holds}

   prop "reversing twice gives the list back" (xs : List Int) =
     holds (expectEqual xs (reverse (reverse xs)))
   ```

   > holds (expectEqual 1 1)
   True
   > holds (expectEqual 1 2)
   False -}
export
holds : Expectation -> Bool
holds (Pass _ _) = True
holds (Fail _ _ _) = False

{- | The name of the outcome's constructor, `"Pass"` or `"Fail"`.

   > expectationTag pass
   "Pass"
   > expectationTag (fail "not ready")
   "Fail" -}
export
expectationTag : Expectation -> String
expectationTag (Pass _ _) = "Pass"
expectationTag (Fail _ _ _) = "Fail"

{- | The failure message, empty for a `Pass`.

   > expectationMessage (fail "not ready")
   "not ready"
   > expectationMessage pass
   "" -}
export
expectationMessage : Expectation -> String
expectationMessage (Pass _ _) = ""
expectationMessage (Fail m _ _) = m

{- | The expected operand as the assertion rendered it.

   > expectationExpected (expectEqual 1 2)
   "1" -}
export
expectationExpected : Expectation -> String
expectationExpected (Pass e _) = e
expectationExpected (Fail _ e _) = e

{- | The actual operand as the assertion rendered it.

   > expectationActual (expectEqual 1 2)
   "2" -}
export
expectationActual : Expectation -> String
expectationActual (Pass _ a) = a
expectationActual (Fail _ _ a) = a

-- # Running tests

goTests : List (String, Unit -> Expectation) -> Int -> Int -> <Stdout> Bool
goTests [] passed failed =
  println "\n\{intToString passed} passed, \{intToString failed} failed"
  eq failed 0
goTests ((name, thunk) :: rest) passed failed = match thunk ()
  Pass _ _ =>
    println ("  ok   " ++ name)
    goTests rest (passed + 1) failed
  Fail msg _ _ =>
    println "  FAIL \{name}: \{msg}"
    goTests rest passed (failed + 1)

{- | Runs a list of named tests, printing each result and a summary.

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
   ``` -}
export
run : List (String, Unit -> Expectation) -> <Stdout> Bool
run tests = goTests tests 0 0

-- # Golden files

{- | Compares `actual` against the contents of the golden file at `path`,
   via `expectEqualText`.

   Never writes the golden. A file that cannot be read, most often a golden
   that does not exist yet, is a `Fail` naming the path.

   > expectGolden "stdlib/no-such-golden-doctest-fixture.golden" "hello"
   Fail "expected golden: ENOENT: stdlib/no-such-golden-doctest-fixture.golden: No such file or directory" "" "hello" -}
export
expectGolden : (path : String) -> String -> <FileRead path> Expectation
expectGolden path actual = match readFile path
  Err e => Fail "expected golden: \{e}" "" actual
  Ok golden => expectEqualText golden actual

-- ── Instance laws ────────────────────────────────────────────────────────
-- LAW: derived `Eq Expectation` must separate the two constructors AND the
-- payload; an assertion library whose results compare equal regardless of
-- the failure message would make every `expectEqual` over an `Expectation`
-- pass vacuously.
-- The prop pins the result of `==` itself (the `== False` form is the subject); a `not` or `/=` rewrite would exercise another path.
-- lint-disable-next-line rule-bool-simplify
prop "Eq Expectation separates constructors and payloads" (m : String) =
  pass == pass
    && fail m == fail m
    && pass == fail m == False
    && fail m == fail (m ++ "!") == False

-- LAW: the operands travel on both outcomes, so a passing assertion is
-- still distinguishable by the values it compared, which is what the
-- native test driver reads instead of trusting the verdict.
prop "a passing expectEqual carries both rendered operands" (n : Int) =
  expectEqual n n == Pass (debug n) (debug n)

-- LAW: `Debug` agrees with `Eq`: equal expectations render identically,
-- distinguishable ones render differently.
-- The prop pins the result of `==` itself (the `== False` form is the subject); a `not` or `/=` rewrite would exercise another path.
-- lint-disable-next-line rule-bool-simplify
prop "Debug Expectation agrees with Eq" (m : String) =
  debug (fail m) == debug (fail m) && debug (fail m) == debug pass == False

-- LAW: `labelFail` touches the message and nothing else. A `Pass` comes back
-- unchanged, so labelling a sweep's rows cannot turn a passing row into a
-- reportable one; a `Fail`'s message gains the label and its operands do not,
-- so the label is never mistaken for part of a compared value.
prop "labelFail is identity on Pass and prefixes the message on Fail" (l : String) (m : String) =
  labelFail l pass == pass && labelFail l (fail m) == fail "\{l}: \{m}"

-- LAW: `expectAtLeast` is inclusive at its own floor. The boundary is the
-- whole reason it exists beside `expectGreaterThan`: a census pinned at "at
-- least 1" must accept exactly 1.
prop "expectAtLeast passes when actual equals the floor" (n : Int) =
  expectationTag (expectAtLeast n n) == "Pass"

-- LAW: `normalizeTrailingUnit` only drops a `0` that is the whole last line,
-- so `s` and `s ++ "0"` (an extra digit on `s`'s own last line) must always
-- compare unequal.
prop "expectEqualText never conflates a value with that value plus a digit" (n : Int) =
  let s = intToString (abs n)
  match expectEqualText s (s ++ "0")
    Pass _ _ => False
    Fail _ _ _ => True

-- LAW: `holds` reads the outcome and nothing else, so it is True for `pass`
-- and for every assertion that passed, and False for every `fail`.
prop "holds is True for a pass and False for a fail" (n : Int) (m : String) =
  holds pass && holds (expectEqual n n) && not (holds (fail m))
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("list") ((mem "last" false))))
(DUse false (UseGroup ("math") ((mem "approxEq" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "lines" false) (mem "startsWith" false) (mem "stripSuffix" false) (mem "unlines" false))))
(DData Public "Expectation" () ((variant "Pass" (ConPos (TyCon "String") (TyCon "String"))) (variant "Fail" (ConPos (TyCon "String") (TyCon "String") (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "Expectation")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Pass" (PVar "$der$a0") (PVar "$der$a1")) (PCon "Pass" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "Fail" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) (PCon "Fail" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2"))) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2")))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "Expectation")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Pass" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Pass ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "Fail" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Fail ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2")))))))))
(DTypeSig true "pass" (TyCon "Expectation"))
(DFunDef false "pass" () (EApp (EApp (EVar "Pass") (ELit (LString ""))) (ELit (LString ""))))
(DTypeSig true "fail" (TyFun (TyCon "String") (TyCon "Expectation")))
(DFunDef false "fail" ((PVar "msg")) (EApp (EApp (EApp (EVar "Fail") (EVar "msg")) (ELit (LString ""))) (ELit (LString ""))))
(DTypeSig true "expectTrue" (TyFun (TyCon "Bool") (TyCon "Expectation")))
(DFunDef false "expectTrue" ((PCon "True")) (EApp (EApp (EVar "Pass") (ELit (LString "True"))) (ELit (LString "True"))))
(DFunDef false "expectTrue" ((PCon "False")) (EApp (EApp (EApp (EVar "Fail") (ELit (LString "expected True but got False"))) (ELit (LString "True"))) (ELit (LString "False"))))
(DTypeSig true "expectFalse" (TyFun (TyCon "Bool") (TyCon "Expectation")))
(DFunDef false "expectFalse" ((PCon "False")) (EApp (EApp (EVar "Pass") (ELit (LString "False"))) (ELit (LString "False"))))
(DFunDef false "expectFalse" ((PCon "True")) (EApp (EApp (EApp (EVar "Fail") (ELit (LString "expected False but got True"))) (ELit (LString "False"))) (ELit (LString "True"))))
(DTypeSig true "expectSatisfies" (TyConstrained ((cstr "Debug" (TyVar "a"))) (TyFun (TyCon "String") (TyFun (TyFun (TyVar "a") (TyCon "Bool")) (TyFun (TyVar "a") (TyCon "Expectation"))))))
(DFunDef false "expectSatisfies" ((PVar "what") (PVar "p") (PVar "x")) (EBlock (DoLet false false (PVar "a") (EApp (EVar "debug") (EVar "x"))) (DoExpr (EIf (EApp (EVar "p") (EVar "x")) (EApp (EApp (EVar "Pass") (EVar "what")) (EVar "a")) (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "expected ")) (EApp (EVar "$core.display") (EVar "what"))) (ELit (LString " but got "))) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString "")))) (EVar "what")) (EVar "a"))))))
(DTypeSig true "expectEqual" (TyConstrained ((cstr "Eq" (TyVar "a")) (cstr "Debug" (TyVar "a"))) (TyFun (TyVar "a") (TyFun (TyVar "a") (TyCon "Expectation")))))
(DFunDef false "expectEqual" ((PVar "expected") (PVar "actual")) (EBlock (DoLet false false (PVar "e") (EApp (EVar "debug") (EVar "expected"))) (DoLet false false (PVar "a") (EApp (EVar "debug") (EVar "actual"))) (DoExpr (EIf (EApp (EApp (EVar "eq") (EVar "expected")) (EVar "actual")) (EApp (EApp (EVar "Pass") (EVar "e")) (EVar "a")) (EApp (EApp (EApp (EVar "Fail") (EApp (EApp (EVar "equalFailure") (EVar "e")) (EVar "a"))) (EVar "e")) (EVar "a"))))))
(DTypeSig false "equalFailure" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "equalFailure" ((PVar "e") (PVar "a")) (EIf (EBinOp "==" (EVar "e") (EVar "a")) (EBinOp "++" (EBinOp "++" (ELit (LString "the two values are not equal, but both print as ")) (EApp (EVar "$core.display") (EApp (EVar "oneInFull") (EVar "e")))) (ELit (LString ""))) (EIf (EBinOp "<=" (EBinOp "+" (EApp (EVar "stringLength") (EVar "e")) (EApp (EVar "stringLength") (EVar "a"))) (ELit (LInt 160))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "expected ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString " but got "))) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString ""))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "k") (EApp (EApp (EVar "firstDifference") (EVar "e")) (EVar "a"))) (DoExpr (EApp (EVar "stringConcat") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "the printed forms first differ at character ")) (EApp (EVar "$core.display") (EBinOp "+" (EVar "k") (ELit (LInt 1))))) (ELit (LString ": expected "))) (EApp (EApp (EVar "around") (EVar "k")) (EVar "e")) (ELit (LString " but got ")) (EApp (EApp (EVar "around") (EVar "k")) (EVar "a")) (ELit (LString "\n")) (EApp (EApp (EVar "inFull") (EVar "e")) (EVar "a")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "inFullLimit" (TyCon "Int"))
(DFunDef false "inFullLimit" () (ELit (LInt 4000)))
(DTypeSig false "inFull" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "inFull" ((PVar "e") (PVar "a")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "stringLength") (EVar "e"))) (DoLet false false (PVar "m") (EApp (EVar "stringLength") (EVar "a"))) (DoExpr (EIf (EBinOp "<=" (EBinOp "+" (EVar "n") (EVar "m")) (EVar "inFullLimit")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "expected: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "\ngot: "))) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the printed forms are ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " and "))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString " characters long, too long to print whole")))))))
(DTypeSig false "oneInFull" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "oneInFull" ((PVar "e")) (EIf (EBinOp "<=" (EApp (EVar "stringLength") (EVar "e")) (EVar "inFullLimit")) (EVar "e") (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (ELit (LString "the same ")) (EApp (EVar "$core.display") (EApp (EVar "stringLength") (EVar "e")))) (ELit (LString " characters, too long to print whole"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "firstDifference" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "firstDifference" ((PVar "e") (PVar "a")) (ELetGroup ((lgb "ce" (clause () (EApp (EVar "stringToChars") (EVar "e")))) (lgb "ca" (clause () (EApp (EVar "stringToChars") (EVar "a")))) (lgb "n" (clause () (EApp (EApp (EVar "min") (EApp (EVar "arrayLength") (EVar "ce"))) (EApp (EVar "arrayLength") (EVar "ca"))))) (lgb "go" (clause ((PVar "i")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "i") (EVar "n")) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "ce")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "ca")))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "i") (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig false "around" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "around" ((PVar "k") (PVar "s")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "stringLength") (EVar "s"))) (DoLet false false (PVar "lo") (EApp (EApp (EVar "max") (ELit (LInt 0))) (EBinOp "-" (EVar "k") (ELit (LInt 40))))) (DoLet false false (PVar "hi") (EApp (EApp (EVar "min") (EVar "n")) (EBinOp "+" (EVar "k") (ELit (LInt 40))))) (DoLet false false (PVar "before") (EIf (EBinOp ">" (EVar "lo") (ELit (LInt 0))) (ELit (LString "…")) (ELit (LString "")))) (DoLet false false (PVar "after") (EIf (EBinOp "<" (EVar "hi") (EVar "n")) (ELit (LString "…")) (ELit (LString "")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "before"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "stringSlice") (EVar "lo")) (EVar "hi")) (EVar "s")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "after"))) (ELit (LString "`"))))))
(DTypeSig true "expectNotEqual" (TyConstrained ((cstr "Eq" (TyVar "a")) (cstr "Debug" (TyVar "a"))) (TyFun (TyVar "a") (TyFun (TyVar "a") (TyCon "Expectation")))))
(DFunDef false "expectNotEqual" ((PVar "expected") (PVar "actual")) (EBlock (DoLet false false (PVar "e") (EApp (EVar "debug") (EVar "expected"))) (DoLet false false (PVar "a") (EApp (EVar "debug") (EVar "actual"))) (DoExpr (EIf (EApp (EApp (EVar "neq") (EVar "expected")) (EVar "actual")) (EApp (EApp (EVar "Pass") (EVar "e")) (EVar "a")) (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (ELit (LString "expected values to differ but both were ")) (EVar "a"))) (EVar "e")) (EVar "a"))))))
(DTypeSig true "expectLessThan" (TyConstrained ((cstr "Ord" (TyVar "a")) (cstr "Debug" (TyVar "a"))) (TyFun (TyVar "a") (TyFun (TyVar "a") (TyCon "Expectation")))))
(DFunDef false "expectLessThan" ((PVar "expected") (PVar "actual")) (EBlock (DoLet false false (PVar "e") (EApp (EVar "debug") (EVar "expected"))) (DoLet false false (PVar "a") (EApp (EVar "debug") (EVar "actual"))) (DoExpr (EIf (EApp (EApp (EVar "lt") (EVar "actual")) (EVar "expected")) (EApp (EApp (EVar "Pass") (EVar "e")) (EVar "a")) (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "expected ")) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString " < "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "")))) (EVar "e")) (EVar "a"))))))
(DTypeSig true "expectGreaterThan" (TyConstrained ((cstr "Ord" (TyVar "a")) (cstr "Debug" (TyVar "a"))) (TyFun (TyVar "a") (TyFun (TyVar "a") (TyCon "Expectation")))))
(DFunDef false "expectGreaterThan" ((PVar "expected") (PVar "actual")) (EBlock (DoLet false false (PVar "e") (EApp (EVar "debug") (EVar "expected"))) (DoLet false false (PVar "a") (EApp (EVar "debug") (EVar "actual"))) (DoExpr (EIf (EApp (EApp (EVar "gt") (EVar "actual")) (EVar "expected")) (EApp (EApp (EVar "Pass") (EVar "e")) (EVar "a")) (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "expected ")) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString " > "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "")))) (EVar "e")) (EVar "a"))))))
(DTypeSig true "expectAtLeast" (TyConstrained ((cstr "Ord" (TyVar "a")) (cstr "Debug" (TyVar "a"))) (TyFun (TyVar "a") (TyFun (TyVar "a") (TyCon "Expectation")))))
(DFunDef false "expectAtLeast" ((PVar "floor") (PVar "actual")) (EBlock (DoLet false false (PVar "e") (EApp (EVar "debug") (EVar "floor"))) (DoLet false false (PVar "a") (EApp (EVar "debug") (EVar "actual"))) (DoExpr (EIf (EApp (EApp (EVar "gte") (EVar "actual")) (EVar "floor")) (EApp (EApp (EVar "Pass") (EVar "e")) (EVar "a")) (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "expected ")) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString " >= "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "")))) (EVar "e")) (EVar "a"))))))
(DTypeSig true "expectAtMost" (TyConstrained ((cstr "Ord" (TyVar "a")) (cstr "Debug" (TyVar "a"))) (TyFun (TyVar "a") (TyFun (TyVar "a") (TyCon "Expectation")))))
(DFunDef false "expectAtMost" ((PVar "ceiling") (PVar "actual")) (EBlock (DoLet false false (PVar "e") (EApp (EVar "debug") (EVar "ceiling"))) (DoLet false false (PVar "a") (EApp (EVar "debug") (EVar "actual"))) (DoExpr (EIf (EApp (EApp (EVar "lte") (EVar "actual")) (EVar "ceiling")) (EApp (EApp (EVar "Pass") (EVar "e")) (EVar "a")) (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "expected ")) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString " <= "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "")))) (EVar "e")) (EVar "a"))))))
(DTypeSig true "expectOk" (TyConstrained ((cstr "Debug" (TyVar "e")) (cstr "Debug" (TyVar "a"))) (TyFun (TyApp (TyApp (TyCon "Result") (TyVar "e")) (TyVar "a")) (TyCon "Expectation"))))
(DFunDef false "expectOk" ((PVar "r")) (EBlock (DoLet false false (PVar "a") (EApp (EVar "debug") (EVar "r"))) (DoExpr (EMatch (EVar "r") (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "Pass") (ELit (LString "Ok _"))) (EVar "a"))) (arm (PCon "Err" PWild) () (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (EBinOp "++" (ELit (LString "expected Ok but got ")) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString "")))) (ELit (LString "Ok _"))) (EVar "a")))))))
(DTypeSig true "expectErr" (TyConstrained ((cstr "Debug" (TyVar "e")) (cstr "Debug" (TyVar "a"))) (TyFun (TyApp (TyApp (TyCon "Result") (TyVar "e")) (TyVar "a")) (TyCon "Expectation"))))
(DFunDef false "expectErr" ((PVar "r")) (EBlock (DoLet false false (PVar "a") (EApp (EVar "debug") (EVar "r"))) (DoExpr (EMatch (EVar "r") (arm (PCon "Err" PWild) () (EApp (EApp (EVar "Pass") (ELit (LString "Err _"))) (EVar "a"))) (arm (PCon "Ok" PWild) () (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (EBinOp "++" (ELit (LString "expected Err but got ")) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString "")))) (ELit (LString "Err _"))) (EVar "a")))))))
(DTypeSig true "expectErrContains" (TyConstrained ((cstr "Debug" (TyVar "e")) (cstr "Debug" (TyVar "a")) (cstr "Display" (TyVar "e"))) (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Result") (TyVar "e")) (TyVar "a")) (TyCon "Expectation")))))
(DFunDef false "expectErrContains" ((PVar "needle") (PVar "r")) (EBlock (DoLet false false (PVar "want") (EBinOp "++" (EBinOp "++" (ELit (LString "Err containing ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "needle")))) (ELit (LString "")))) (DoLet false false (PVar "a") (EApp (EVar "debug") (EVar "r"))) (DoExpr (EMatch (EVar "r") (arm (PCon "Ok" PWild) () (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (EBinOp "++" (ELit (LString "expected Err but got ")) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString "")))) (EVar "want")) (EVar "a"))) (arm (PCon "Err" (PVar "e")) () (EIf (EApp (EApp (EVar "contains") (EVar "needle")) (EApp (EVar "display") (EVar "e"))) (EApp (EApp (EVar "Pass") (EVar "want")) (EVar "a")) (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "expected the error to contain ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "needle")))) (ELit (LString " but got "))) (EApp (EVar "$core.display") (EApp (EVar "debug") (EApp (EVar "display") (EVar "e"))))) (ELit (LString "")))) (EVar "want")) (EVar "a"))))))))
(DTypeSig true "expectOkThen" (TyConstrained ((cstr "Debug" (TyVar "x")) (cstr "Display" (TyVar "x"))) (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Expectation"))) (TyFun (TyApp (TyApp (TyCon "Result") (TyVar "x")) (TyVar "a")) (TyEffect () (Some "e") (TyCon "Expectation"))))))
(DFunDef false "expectOkThen" ((PVar "k") (PCon "Ok" (PVar "v"))) (EApp (EVar "k") (EVar "v")))
(DFunDef false "expectOkThen" (PWild (PCon "Err" (PVar "e"))) (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (EBinOp "++" (ELit (LString "expected Ok but got Err ")) (EApp (EVar "$core.display") (EApp (EVar "derivedDisplayWrap") (EApp (EVar "display") (EVar "e"))))) (ELit (LString "")))) (ELit (LString "Ok _"))) (EBinOp "++" (EBinOp "++" (ELit (LString "Err ")) (EApp (EVar "$core.display") (EApp (EVar "derivedDebugWrap") (EApp (EVar "debug") (EVar "e"))))) (ELit (LString "")))))
(DTypeSig true "expectSome" (TyConstrained ((cstr "Debug" (TyVar "a"))) (TyFun (TyApp (TyCon "Option") (TyVar "a")) (TyCon "Expectation"))))
(DFunDef false "expectSome" ((PVar "o")) (EBlock (DoLet false false (PVar "a") (EApp (EVar "debug") (EVar "o"))) (DoExpr (EMatch (EVar "o") (arm (PCon "Some" PWild) () (EApp (EApp (EVar "Pass") (ELit (LString "Some _"))) (EVar "a"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (EBinOp "++" (ELit (LString "expected Some but got ")) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString "")))) (ELit (LString "Some _"))) (EVar "a")))))))
(DTypeSig true "expectNone" (TyConstrained ((cstr "Debug" (TyVar "a"))) (TyFun (TyApp (TyCon "Option") (TyVar "a")) (TyCon "Expectation"))))
(DFunDef false "expectNone" ((PVar "o")) (EBlock (DoLet false false (PVar "a") (EApp (EVar "debug") (EVar "o"))) (DoExpr (EMatch (EVar "o") (arm (PCon "None") () (EApp (EApp (EVar "Pass") (ELit (LString "None"))) (EVar "a"))) (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (EBinOp "++" (ELit (LString "expected None but got ")) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString "")))) (ELit (LString "None"))) (EVar "a")))))))
(DTypeSig true "expectWithin" (TyFun (TyCon "Float") (TyFun (TyCon "Float") (TyFun (TyCon "Float") (TyCon "Expectation")))))
(DFunDef false "expectWithin" ((PVar "expected") (PVar "actual") (PVar "eps")) (EBlock (DoLet false false (PVar "e") (EApp (EVar "debug") (EVar "expected"))) (DoLet false false (PVar "a") (EApp (EVar "debug") (EVar "actual"))) (DoExpr (EIf (EApp (EApp (EApp (EVar "approxEq") (EVar "expected")) (EVar "actual")) (EVar "eps")) (EApp (EApp (EVar "Pass") (EVar "e")) (EVar "a")) (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "expected ")) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString " within "))) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "eps")))) (ELit (LString " of "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "")))) (EVar "e")) (EVar "a"))))))
(DTypeSig false "searchedShown" (TyCon "Int"))
(DFunDef false "searchedShown" () (ELit (LInt 1000)))
(DTypeSig false "searched" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "searched" ((PVar "text")) (EBlock (DoLet false false (PVar "extra") (EBinOp "-" (EApp (EVar "stringLength") (EVar "text")) (EVar "searchedShown"))) (DoExpr (EIf (EBinOp "<=" (EVar "extra") (ELit (LInt 0))) (EApp (EVar "debug") (EVar "text")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "searchedShown")) (EVar "text"))))) (ELit (LString " ["))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "extra")))) (ELit (LString " later characters omitted]")))))))
(DTypeSig false "missingTextNeedles" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "missingTextNeedles" ((PVar "needles") (PVar "actual")) (EApp (EApp (EVar "filter") (ELam ((PVar "needle")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "needle")) (EVar "actual"))))) (EVar "needles")))
(DTypeSig true "expectTextContainsAll" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "Expectation"))))
(DFunDef false "expectTextContainsAll" ((PVar "needles") (PVar "actual")) (EBlock (DoLet false false (PVar "expected") (EApp (EVar "debug") (EVar "needles"))) (DoExpr (EMatch (EApp (EApp (EVar "missingTextNeedles") (EVar "needles")) (EVar "actual")) (arm (PList) () (EApp (EApp (EVar "Pass") (EVar "expected")) (EVar "actual"))) (arm (PCons (PVar "missing") PWild) () (EApp (EApp (EApp (EVar "notContained") (EVar "missing")) (EVar "expected")) (EVar "actual")))))))
(DTypeSig false "notContained" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Expectation")))))
(DFunDef false "notContained" ((PVar "missing") (PVar "expected") (PVar "actual")) (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "expected text containing ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "missing")))) (ELit (LString " but got "))) (EApp (EVar "$core.display") (EApp (EVar "searched") (EVar "actual")))) (ELit (LString "")))) (EVar "expected")) (EVar "actual")))
(DTypeSig false "lineContainsAll" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "lineContainsAll" ((PVar "needles") (PVar "line")) (EMatch (EApp (EApp (EVar "missingTextNeedles") (EVar "needles")) (EVar "line")) (arm (PList) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig true "expectLineContainsAll" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "Expectation"))))
(DFunDef false "expectLineContainsAll" ((PVar "needles") (PVar "actual")) (EBlock (DoLet false false (PVar "expected") (EApp (EVar "debug") (EVar "needles"))) (DoExpr (EIf (EApp (EApp (EVar "any") (EApp (EVar "lineContainsAll") (EVar "needles"))) (EApp (EVar "lines") (EVar "actual"))) (EApp (EApp (EVar "Pass") (EVar "expected")) (EVar "actual")) (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "expected one line containing every string of ")) (EApp (EVar "$core.display") (EVar "expected"))) (ELit (LString " but got "))) (EApp (EVar "$core.display") (EApp (EVar "searched") (EVar "actual")))) (ELit (LString "")))) (EVar "expected")) (EVar "actual"))))))
(DTypeSig true "expectTextStartsWithAndContains" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "Expectation")))))
(DFunDef false "expectTextStartsWithAndContains" ((PVar "prefix") (PVar "needles") (PVar "actual")) (EBlock (DoLet false false (PVar "expected") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "prefix ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "prefix")))) (ELit (LString ", substrings "))) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "needles")))) (ELit (LString "")))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (EVar "prefix")) (EVar "actual"))) (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "expected text starting with ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "prefix")))) (ELit (LString " but got "))) (EApp (EVar "$core.display") (EApp (EVar "searched") (EVar "actual")))) (ELit (LString "")))) (EVar "expected")) (EVar "actual")) (EMatch (EApp (EApp (EVar "missingTextNeedles") (EVar "needles")) (EVar "actual")) (arm (PList) () (EApp (EApp (EVar "Pass") (EVar "expected")) (EVar "actual"))) (arm (PCons (PVar "missing") PWild) () (EApp (EApp (EApp (EVar "notContained") (EVar "missing")) (EVar "expected")) (EVar "actual"))))))))
(DTypeSig false "normalizeTrailingUnit" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "normalizeTrailingUnit" ((PVar "s")) (EMatch (EApp (EApp (EVar "stripSuffix") (ELit (LString "()"))) (EVar "s")) (arm (PCon "Some" (PVar "s2")) () (EVar "s2")) (arm (PCon "None") () (EMatch (EApp (EVar "last") (EApp (EVar "lines") (EVar "s"))) (arm (PCon "Some" (PLit (LString "0"))) () (EApp (EApp (EVar "optionOr") (EVar "s")) (EApp (EApp (EVar "stripSuffix") (ELit (LString "0"))) (EVar "s")))) (arm PWild () (EVar "s"))))))
(DTypeSig false "remainingCountMsg" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "remainingCountMsg" ((PVar "rest")) (EBlock (DoLet false false (PVar "n") (EBinOp "+" (ELit (LInt 1)) (EApp (EVar "length") (EVar "rest")))) (DoLet false false (PVar "noun") (EIf (EBinOp "==" (EVar "n") (ELit (LInt 1))) (ELit (LString "line")) (ELit (LString "lines")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "noun"))) (ELit (LString " remaining"))))))
(DTypeSig false "diffLineMsg" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))
(DFunDef false "diffLineMsg" ((PVar "_n") (PList) (PList)) (ELit (LString "expected and actual differ only outside their lines")))
(DFunDef false "diffLineMsg" ((PVar "n") (PList) (PCons (PVar "a") (PVar "rest"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "line ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ": expected nothing but got "))) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "a")))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EApp (EVar "remainingCountMsg") (EVar "rest")))) (ELit (LString ")"))))
(DFunDef false "diffLineMsg" ((PVar "n") (PCons (PVar "e") (PVar "rest")) (PList)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "line ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ": expected "))) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "e")))) (ELit (LString " but got nothing ("))) (EApp (EVar "$core.display") (EApp (EVar "remainingCountMsg") (EVar "rest")))) (ELit (LString ")"))))
(DFunDef false "diffLineMsg" ((PVar "n") (PCons (PVar "e") (PVar "es")) (PCons (PVar "a") (PVar "asL"))) (EIf (EBinOp "==" (EVar "e") (EVar "a")) (EApp (EApp (EApp (EVar "diffLineMsg") (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "es")) (EVar "asL")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "line ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ": expected "))) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "e")))) (ELit (LString " but got "))) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "a")))) (ELit (LString "")))))
(DTypeSig true "expectEqualText" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Expectation"))))
(DFunDef false "expectEqualText" ((PVar "expected") (PVar "actual")) (EBlock (DoLet false false (PVar "e") (EApp (EVar "normalizeTrailingUnit") (EVar "expected"))) (DoLet false false (PVar "a") (EApp (EVar "normalizeTrailingUnit") (EVar "actual"))) (DoExpr (EIf (EBinOp "==" (EVar "e") (EVar "a")) (EApp (EApp (EVar "Pass") (EVar "e")) (EVar "a")) (EApp (EApp (EApp (EVar "Fail") (EApp (EApp (EApp (EVar "diffLineMsg") (ELit (LInt 1))) (EApp (EVar "lines") (EVar "e"))) (EApp (EVar "lines") (EVar "a")))) (EVar "e")) (EVar "a"))))))
(DTypeSig true "expectEqualLines" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Expectation"))))
(DFunDef false "expectEqualLines" ((PVar "expected") (PVar "actual")) (EIf (EBinOp "==" (EVar "expected") (EVar "actual")) (EApp (EApp (EVar "Pass") (EVar "expected")) (EVar "actual")) (EApp (EApp (EApp (EVar "Fail") (EApp (EApp (EApp (EVar "diffLineMsg") (ELit (LInt 1))) (EApp (EVar "lines") (EVar "expected"))) (EApp (EVar "lines") (EVar "actual")))) (EVar "expected")) (EVar "actual"))))
(DTypeSig false "expectAllStep" (TyFun (TyCon "Expectation") (TyFun (TyCon "Expectation") (TyCon "Expectation"))))
(DFunDef false "expectAllStep" ((PCon "Fail" (PVar "msg") (PVar "e") (PVar "a")) PWild) (EApp (EApp (EApp (EVar "Fail") (EVar "msg")) (EVar "e")) (EVar "a")))
(DFunDef false "expectAllStep" ((PCon "Pass" PWild PWild) (PCon "Fail" (PVar "msg") (PVar "e") (PVar "a"))) (EApp (EApp (EApp (EVar "Fail") (EVar "msg")) (EVar "e")) (EVar "a")))
(DFunDef false "expectAllStep" ((PCon "Pass" PWild PWild) (PCon "Pass" PWild PWild)) (EVar "pass"))
(DTypeSig true "expectAll" (TyFun (TyApp (TyCon "List") (TyCon "Expectation")) (TyCon "Expectation")))
(DFunDef false "expectAll" ((PVar "es")) (EApp (EApp (EApp (EVar "expectAllAt") (ELit (LInt 1))) (EApp (EVar "length") (EVar "es"))) (EVar "es")))
(DTypeSig false "expectAllAt" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Expectation")) (TyCon "Expectation")))))
(DFunDef false "expectAllAt" (PWild PWild (PList)) (EVar "pass"))
(DFunDef false "expectAllAt" ((PVar "k") (PVar "n") (PCons (PCon "Pass" PWild PWild) (PVar "rest"))) (EApp (EApp (EApp (EVar "expectAllAt") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EVar "n")) (EVar "rest")))
(DFunDef false "expectAllAt" ((PVar "k") (PVar "n") (PCons (PCon "Fail" (PVar "msg") (PVar "e") (PVar "a")) PWild)) (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "member ")) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString " of "))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString "")))) (EVar "e")) (EVar "a")))
(DTypeSig true "labelFail" (TyFun (TyCon "String") (TyFun (TyCon "Expectation") (TyCon "Expectation"))))
(DFunDef false "labelFail" (PWild (PCon "Pass" (PVar "e") (PVar "a"))) (EApp (EApp (EVar "Pass") (EVar "e")) (EVar "a")))
(DFunDef false "labelFail" ((PVar "label") (PCon "Fail" (PVar "m") (PVar "e") (PVar "a"))) (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "")))) (EVar "e")) (EVar "a")))
(DTypeSig true "expectEach" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Expectation"))) (TyCon "Expectation")))
(DFunDef false "expectEach" ((PVar "rows")) (EApp (EApp (EApp (EVar "fold") (EVar "expectAllStep")) (EVar "pass")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "label") (PVar "e"))) (EApp (EApp (EVar "labelFail") (EVar "label")) (EVar "e")))) (EVar "rows"))))
(DTypeSig false "indentFinding" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "indentFinding" ((PVar "hit")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "hit"))) (ELit (LString ""))))
(DTypeSig true "expectNoFindings" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))) (TyCon "Expectation"))))
(DFunDef false "expectNoFindings" ((PVar "what") (PCon "Err" (PVar "e"))) (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "what"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "")))) (ELit (LString "no findings"))) (ELit (LString "the check could not run"))))
(DFunDef false "expectNoFindings" (PWild (PCon "Ok" (PList))) (EApp (EApp (EVar "Pass") (ELit (LString "no findings"))) (ELit (LString "no findings"))))
(DFunDef false "expectNoFindings" ((PVar "what") (PCon "Ok" (PVar "hits"))) (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "what"))) (ELit (LString ":\n"))) (EApp (EVar "$core.display") (EApp (EVar "unlines") (EApp (EApp (EVar "map") (EVar "indentFinding")) (EVar "hits"))))) (ELit (LString "")))) (ELit (LString "no findings"))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "length") (EVar "hits"))))) (ELit (LString " findings")))))
(DTypeSig true "expectFindings" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))) (TyCon "Expectation"))))
(DFunDef false "expectFindings" ((PVar "what") (PCon "Err" (PVar "e"))) (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "what"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "")))) (ELit (LString "a finding"))) (ELit (LString "the check could not run"))))
(DFunDef false "expectFindings" ((PVar "what") (PCon "Ok" (PList))) (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "what"))) (ELit (LString ": nothing was reported")))) (ELit (LString "a finding"))) (ELit (LString "no findings"))))
(DFunDef false "expectFindings" (PWild (PCon "Ok" (PVar "hits"))) (EApp (EApp (EVar "Pass") (ELit (LString "a finding"))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "length") (EVar "hits"))))) (ELit (LString " findings")))))
(DTypeSig true "holds" (TyFun (TyCon "Expectation") (TyCon "Bool")))
(DFunDef false "holds" ((PCon "Pass" PWild PWild)) (EVar "True"))
(DFunDef false "holds" ((PCon "Fail" PWild PWild PWild)) (EVar "False"))
(DTypeSig true "expectationTag" (TyFun (TyCon "Expectation") (TyCon "String")))
(DFunDef false "expectationTag" ((PCon "Pass" PWild PWild)) (ELit (LString "Pass")))
(DFunDef false "expectationTag" ((PCon "Fail" PWild PWild PWild)) (ELit (LString "Fail")))
(DTypeSig true "expectationMessage" (TyFun (TyCon "Expectation") (TyCon "String")))
(DFunDef false "expectationMessage" ((PCon "Pass" PWild PWild)) (ELit (LString "")))
(DFunDef false "expectationMessage" ((PCon "Fail" (PVar "m") PWild PWild)) (EVar "m"))
(DTypeSig true "expectationExpected" (TyFun (TyCon "Expectation") (TyCon "String")))
(DFunDef false "expectationExpected" ((PCon "Pass" (PVar "e") PWild)) (EVar "e"))
(DFunDef false "expectationExpected" ((PCon "Fail" PWild (PVar "e") PWild)) (EVar "e"))
(DTypeSig true "expectationActual" (TyFun (TyCon "Expectation") (TyCon "String")))
(DFunDef false "expectationActual" ((PCon "Pass" PWild (PVar "a"))) (EVar "a"))
(DFunDef false "expectationActual" ((PCon "Fail" PWild PWild (PVar "a"))) (EVar "a"))
(DTypeSig false "goTests" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyFun (TyCon "Unit") (TyCon "Expectation")))) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect ("Stdout") None (TyCon "Bool"))))))
(DFunDef false "goTests" ((PList) (PVar "passed") (PVar "failed")) (EBlock (DoExpr (EApp (EVar "println") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "\n")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "passed")))) (ELit (LString " passed, "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "failed")))) (ELit (LString " failed"))))) (DoExpr (EApp (EApp (EVar "eq") (EVar "failed")) (ELit (LInt 0))))))
(DFunDef false "goTests" ((PCons (PTuple (PVar "name") (PVar "thunk")) (PVar "rest")) (PVar "passed") (PVar "failed")) (EMatch (EApp (EVar "thunk") (ELit LUnit)) (arm (PCon "Pass" PWild PWild) () (EBlock (DoExpr (EApp (EVar "println") (EBinOp "++" (ELit (LString "  ok   ")) (EVar "name")))) (DoExpr (EApp (EApp (EApp (EVar "goTests") (EVar "rest")) (EBinOp "+" (EVar "passed") (ELit (LInt 1)))) (EVar "failed"))))) (arm (PCon "Fail" (PVar "msg") PWild PWild) () (EBlock (DoExpr (EApp (EVar "println") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  FAIL ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EApp (EVar "goTests") (EVar "rest")) (EVar "passed")) (EBinOp "+" (EVar "failed") (ELit (LInt 1)))))))))
(DTypeSig true "run" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyFun (TyCon "Unit") (TyCon "Expectation")))) (TyEffect ("Stdout") None (TyCon "Bool"))))
(DFunDef false "run" ((PVar "tests")) (EApp (EApp (EApp (EVar "goTests") (EVar "tests")) (ELit (LInt 0))) (ELit (LInt 0))))
(DTypeSig true "expectGolden" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyCon "String") (TyEffect ((atom "FileRead" (name "path"))) None (TyCon "Expectation")))))
(DFunDef false "expectGolden" ((PVar "path") (PVar "actual")) (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (EBinOp "++" (ELit (LString "expected golden: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "")))) (ELit (LString ""))) (EVar "actual"))) (arm (PCon "Ok" (PVar "golden")) () (EApp (EApp (EVar "expectEqualText") (EVar "golden")) (EVar "actual")))))
(DProp false "Eq Expectation separates constructors and payloads" ((pp "m" (TyCon "String"))) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "pass") (EVar "pass")) (EBinOp "==" (EApp (EVar "fail") (EVar "m")) (EApp (EVar "fail") (EVar "m")))) (EBinOp "==" (EBinOp "==" (EVar "pass") (EApp (EVar "fail") (EVar "m"))) (EVar "False"))) (EBinOp "==" (EBinOp "==" (EApp (EVar "fail") (EVar "m")) (EApp (EVar "fail") (EBinOp "++" (EVar "m") (ELit (LString "!"))))) (EVar "False"))))
(DProp false "a passing expectEqual carries both rendered operands" ((pp "n" (TyCon "Int"))) (EBinOp "==" (EApp (EApp (EVar "expectEqual") (EVar "n")) (EVar "n")) (EApp (EApp (EVar "Pass") (EApp (EVar "debug") (EVar "n"))) (EApp (EVar "debug") (EVar "n")))))
(DProp false "Debug Expectation agrees with Eq" ((pp "m" (TyCon "String"))) (EBinOp "&&" (EBinOp "==" (EApp (EVar "debug") (EApp (EVar "fail") (EVar "m"))) (EApp (EVar "debug") (EApp (EVar "fail") (EVar "m")))) (EBinOp "==" (EBinOp "==" (EApp (EVar "debug") (EApp (EVar "fail") (EVar "m"))) (EApp (EVar "debug") (EVar "pass"))) (EVar "False"))))
(DProp false "labelFail is identity on Pass and prefixes the message on Fail" ((pp "l" (TyCon "String")) (pp "m" (TyCon "String"))) (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "labelFail") (EVar "l")) (EVar "pass")) (EVar "pass")) (EBinOp "==" (EApp (EApp (EVar "labelFail") (EVar "l")) (EApp (EVar "fail") (EVar "m"))) (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "")))))))
(DProp false "expectAtLeast passes when actual equals the floor" ((pp "n" (TyCon "Int"))) (EBinOp "==" (EApp (EVar "expectationTag") (EApp (EApp (EVar "expectAtLeast") (EVar "n")) (EVar "n"))) (ELit (LString "Pass"))))
(DProp false "expectEqualText never conflates a value with that value plus a digit" ((pp "n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "intToString") (EApp (EVar "abs") (EVar "n")))) (DoExpr (EMatch (EApp (EApp (EVar "expectEqualText") (EVar "s")) (EBinOp "++" (EVar "s") (ELit (LString "0")))) (arm (PCon "Pass" PWild PWild) () (EVar "False")) (arm (PCon "Fail" PWild PWild PWild) () (EVar "True"))))))
(DProp false "holds is True for a pass and False for a fail" ((pp "n" (TyCon "Int")) (pp "m" (TyCon "String"))) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "holds") (EVar "pass")) (EApp (EVar "holds") (EApp (EApp (EVar "expectEqual") (EVar "n")) (EVar "n")))) (EApp (EVar "not") (EApp (EVar "holds") (EApp (EVar "fail") (EVar "m"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("list") ((mem "last" false))))
(DUse false (UseGroup ("math") ((mem "approxEq" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "lines" false) (mem "startsWith" false) (mem "stripSuffix" false) (mem "unlines" false))))
(DData Public "Expectation" () ((variant "Pass" (ConPos (TyCon "String") (TyCon "String"))) (variant "Fail" (ConPos (TyCon "String") (TyCon "String") (TyCon "String")))) ())
(DImpl true "Eq" ((TyCon "Expectation")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Pass" (PVar "$der$a0") (PVar "$der$a1")) (PCon "Pass" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "Fail" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) (PCon "Fail" (PVar "$der$b0") (PVar "$der$b1") (PVar "$der$b2"))) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2")))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "Expectation")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Pass" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Pass ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "Fail" (PVar "$der$a0") (PVar "$der$a1") (PVar "$der$a2")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Fail ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a2")))))))))
(DTypeSig true "pass" (TyCon "Expectation"))
(DFunDef false "pass" () (EApp (EApp (EVar "Pass") (ELit (LString ""))) (ELit (LString ""))))
(DTypeSig true "fail" (TyFun (TyCon "String") (TyCon "Expectation")))
(DFunDef false "fail" ((PVar "msg")) (EApp (EApp (EApp (EVar "Fail") (EVar "msg")) (ELit (LString ""))) (ELit (LString ""))))
(DTypeSig true "expectTrue" (TyFun (TyCon "Bool") (TyCon "Expectation")))
(DFunDef false "expectTrue" ((PCon "True")) (EApp (EApp (EVar "Pass") (ELit (LString "True"))) (ELit (LString "True"))))
(DFunDef false "expectTrue" ((PCon "False")) (EApp (EApp (EApp (EVar "Fail") (ELit (LString "expected True but got False"))) (ELit (LString "True"))) (ELit (LString "False"))))
(DTypeSig true "expectFalse" (TyFun (TyCon "Bool") (TyCon "Expectation")))
(DFunDef false "expectFalse" ((PCon "False")) (EApp (EApp (EVar "Pass") (ELit (LString "False"))) (ELit (LString "False"))))
(DFunDef false "expectFalse" ((PCon "True")) (EApp (EApp (EApp (EVar "Fail") (ELit (LString "expected False but got True"))) (ELit (LString "False"))) (ELit (LString "True"))))
(DTypeSig true "expectSatisfies" (TyConstrained ((cstr "Debug" (TyVar "a"))) (TyFun (TyCon "String") (TyFun (TyFun (TyVar "a") (TyCon "Bool")) (TyFun (TyVar "a") (TyCon "Expectation"))))))
(DFunDef false "expectSatisfies" ((PVar "what") (PVar "p") (PVar "x")) (EBlock (DoLet false false (PVar "a") (EApp (EMethodRef "debug") (EVar "x"))) (DoExpr (EIf (EApp (EVar "p") (EVar "x")) (EApp (EApp (EVar "Pass") (EVar "what")) (EVar "a")) (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "expected ")) (EApp (EVar "$core.display") (EVar "what"))) (ELit (LString " but got "))) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString "")))) (EVar "what")) (EVar "a"))))))
(DTypeSig true "expectEqual" (TyConstrained ((cstr "Eq" (TyVar "a")) (cstr "Debug" (TyVar "a"))) (TyFun (TyVar "a") (TyFun (TyVar "a") (TyCon "Expectation")))))
(DFunDef false "expectEqual" ((PVar "expected") (PVar "actual")) (EBlock (DoLet false false (PVar "e") (EApp (EMethodRef "debug") (EVar "expected"))) (DoLet false false (PVar "a") (EApp (EMethodRef "debug") (EVar "actual"))) (DoExpr (EIf (EApp (EApp (EMethodRef "eq") (EVar "expected")) (EVar "actual")) (EApp (EApp (EVar "Pass") (EVar "e")) (EVar "a")) (EApp (EApp (EApp (EVar "Fail") (EApp (EApp (EVar "equalFailure") (EVar "e")) (EVar "a"))) (EVar "e")) (EVar "a"))))))
(DTypeSig false "equalFailure" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "equalFailure" ((PVar "e") (PVar "a")) (EIf (EBinOp "==" (EVar "e") (EVar "a")) (EBinOp "++" (EBinOp "++" (ELit (LString "the two values are not equal, but both print as ")) (EApp (EVar "$core.display") (EApp (EVar "oneInFull") (EVar "e")))) (ELit (LString ""))) (EIf (EBinOp "<=" (EBinOp "+" (EApp (EVar "stringLength") (EVar "e")) (EApp (EVar "stringLength") (EVar "a"))) (ELit (LInt 160))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "expected ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString " but got "))) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString ""))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "k") (EApp (EApp (EVar "firstDifference") (EVar "e")) (EVar "a"))) (DoExpr (EApp (EVar "stringConcat") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "the printed forms first differ at character ")) (EApp (EVar "$core.display") (EBinOp "+" (EVar "k") (ELit (LInt 1))))) (ELit (LString ": expected "))) (EApp (EApp (EVar "around") (EVar "k")) (EVar "e")) (ELit (LString " but got ")) (EApp (EApp (EVar "around") (EVar "k")) (EVar "a")) (ELit (LString "\n")) (EApp (EApp (EVar "inFull") (EVar "e")) (EVar "a")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "inFullLimit" (TyCon "Int"))
(DFunDef false "inFullLimit" () (ELit (LInt 4000)))
(DTypeSig false "inFull" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "inFull" ((PVar "e") (PVar "a")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "stringLength") (EVar "e"))) (DoLet false false (PVar "m") (EApp (EVar "stringLength") (EVar "a"))) (DoExpr (EIf (EBinOp "<=" (EBinOp "+" (EVar "n") (EVar "m")) (EVar "inFullLimit")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "expected: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "\ngot: "))) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the printed forms are ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " and "))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString " characters long, too long to print whole")))))))
(DTypeSig false "oneInFull" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "oneInFull" ((PVar "e")) (EIf (EBinOp "<=" (EApp (EVar "stringLength") (EVar "e")) (EVar "inFullLimit")) (EVar "e") (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (ELit (LString "the same ")) (EApp (EVar "$core.display") (EApp (EVar "stringLength") (EVar "e")))) (ELit (LString " characters, too long to print whole"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "firstDifference" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "firstDifference" ((PVar "e") (PVar "a")) (ELetGroup ((lgb "ce" (clause () (EApp (EVar "stringToChars") (EVar "e")))) (lgb "ca" (clause () (EApp (EVar "stringToChars") (EVar "a")))) (lgb "n" (clause () (EApp (EApp (EMethodRef "min") (EApp (EVar "arrayLength") (EVar "ce"))) (EApp (EVar "arrayLength") (EVar "ca"))))) (lgb "go" (clause ((PVar "i")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "i") (EVar "n")) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "ce")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "ca")))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "i") (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig false "around" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "around" ((PVar "k") (PVar "s")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "stringLength") (EVar "s"))) (DoLet false false (PVar "lo") (EApp (EApp (EMethodRef "max") (ELit (LInt 0))) (EBinOp "-" (EVar "k") (ELit (LInt 40))))) (DoLet false false (PVar "hi") (EApp (EApp (EMethodRef "min") (EVar "n")) (EBinOp "+" (EVar "k") (ELit (LInt 40))))) (DoLet false false (PVar "before") (EIf (EBinOp ">" (EVar "lo") (ELit (LInt 0))) (ELit (LString "…")) (ELit (LString "")))) (DoLet false false (PVar "after") (EIf (EBinOp "<" (EVar "hi") (EVar "n")) (ELit (LString "…")) (ELit (LString "")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "before"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "stringSlice") (EVar "lo")) (EVar "hi")) (EVar "s")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "after"))) (ELit (LString "`"))))))
(DTypeSig true "expectNotEqual" (TyConstrained ((cstr "Eq" (TyVar "a")) (cstr "Debug" (TyVar "a"))) (TyFun (TyVar "a") (TyFun (TyVar "a") (TyCon "Expectation")))))
(DFunDef false "expectNotEqual" ((PVar "expected") (PVar "actual")) (EBlock (DoLet false false (PVar "e") (EApp (EMethodRef "debug") (EVar "expected"))) (DoLet false false (PVar "a") (EApp (EMethodRef "debug") (EVar "actual"))) (DoExpr (EIf (EApp (EApp (EDictApp "neq") (EVar "expected")) (EVar "actual")) (EApp (EApp (EVar "Pass") (EVar "e")) (EVar "a")) (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (ELit (LString "expected values to differ but both were ")) (EVar "a"))) (EVar "e")) (EVar "a"))))))
(DTypeSig true "expectLessThan" (TyConstrained ((cstr "Ord" (TyVar "a")) (cstr "Debug" (TyVar "a"))) (TyFun (TyVar "a") (TyFun (TyVar "a") (TyCon "Expectation")))))
(DFunDef false "expectLessThan" ((PVar "expected") (PVar "actual")) (EBlock (DoLet false false (PVar "e") (EApp (EMethodRef "debug") (EVar "expected"))) (DoLet false false (PVar "a") (EApp (EMethodRef "debug") (EVar "actual"))) (DoExpr (EIf (EApp (EApp (EMethodRef "lt") (EVar "actual")) (EVar "expected")) (EApp (EApp (EVar "Pass") (EVar "e")) (EVar "a")) (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "expected ")) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString " < "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "")))) (EVar "e")) (EVar "a"))))))
(DTypeSig true "expectGreaterThan" (TyConstrained ((cstr "Ord" (TyVar "a")) (cstr "Debug" (TyVar "a"))) (TyFun (TyVar "a") (TyFun (TyVar "a") (TyCon "Expectation")))))
(DFunDef false "expectGreaterThan" ((PVar "expected") (PVar "actual")) (EBlock (DoLet false false (PVar "e") (EApp (EMethodRef "debug") (EVar "expected"))) (DoLet false false (PVar "a") (EApp (EMethodRef "debug") (EVar "actual"))) (DoExpr (EIf (EApp (EApp (EMethodRef "gt") (EVar "actual")) (EVar "expected")) (EApp (EApp (EVar "Pass") (EVar "e")) (EVar "a")) (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "expected ")) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString " > "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "")))) (EVar "e")) (EVar "a"))))))
(DTypeSig true "expectAtLeast" (TyConstrained ((cstr "Ord" (TyVar "a")) (cstr "Debug" (TyVar "a"))) (TyFun (TyVar "a") (TyFun (TyVar "a") (TyCon "Expectation")))))
(DFunDef false "expectAtLeast" ((PVar "floor") (PVar "actual")) (EBlock (DoLet false false (PVar "e") (EApp (EMethodRef "debug") (EVar "floor"))) (DoLet false false (PVar "a") (EApp (EMethodRef "debug") (EVar "actual"))) (DoExpr (EIf (EApp (EApp (EMethodRef "gte") (EVar "actual")) (EVar "floor")) (EApp (EApp (EVar "Pass") (EVar "e")) (EVar "a")) (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "expected ")) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString " >= "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "")))) (EVar "e")) (EVar "a"))))))
(DTypeSig true "expectAtMost" (TyConstrained ((cstr "Ord" (TyVar "a")) (cstr "Debug" (TyVar "a"))) (TyFun (TyVar "a") (TyFun (TyVar "a") (TyCon "Expectation")))))
(DFunDef false "expectAtMost" ((PVar "ceiling") (PVar "actual")) (EBlock (DoLet false false (PVar "e") (EApp (EMethodRef "debug") (EVar "ceiling"))) (DoLet false false (PVar "a") (EApp (EMethodRef "debug") (EVar "actual"))) (DoExpr (EIf (EApp (EApp (EMethodRef "lte") (EVar "actual")) (EVar "ceiling")) (EApp (EApp (EVar "Pass") (EVar "e")) (EVar "a")) (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "expected ")) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString " <= "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "")))) (EVar "e")) (EVar "a"))))))
(DTypeSig true "expectOk" (TyConstrained ((cstr "Debug" (TyVar "e")) (cstr "Debug" (TyVar "a"))) (TyFun (TyApp (TyApp (TyCon "Result") (TyVar "e")) (TyVar "a")) (TyCon "Expectation"))))
(DFunDef false "expectOk" ((PVar "r")) (EBlock (DoLet false false (PVar "a") (EApp (EMethodRef "debug") (EVar "r"))) (DoExpr (EMatch (EVar "r") (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "Pass") (ELit (LString "Ok _"))) (EVar "a"))) (arm (PCon "Err" PWild) () (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (EBinOp "++" (ELit (LString "expected Ok but got ")) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString "")))) (ELit (LString "Ok _"))) (EVar "a")))))))
(DTypeSig true "expectErr" (TyConstrained ((cstr "Debug" (TyVar "e")) (cstr "Debug" (TyVar "a"))) (TyFun (TyApp (TyApp (TyCon "Result") (TyVar "e")) (TyVar "a")) (TyCon "Expectation"))))
(DFunDef false "expectErr" ((PVar "r")) (EBlock (DoLet false false (PVar "a") (EApp (EMethodRef "debug") (EVar "r"))) (DoExpr (EMatch (EVar "r") (arm (PCon "Err" PWild) () (EApp (EApp (EVar "Pass") (ELit (LString "Err _"))) (EVar "a"))) (arm (PCon "Ok" PWild) () (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (EBinOp "++" (ELit (LString "expected Err but got ")) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString "")))) (ELit (LString "Err _"))) (EVar "a")))))))
(DTypeSig true "expectErrContains" (TyConstrained ((cstr "Debug" (TyVar "e")) (cstr "Debug" (TyVar "a")) (cstr "Display" (TyVar "e"))) (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Result") (TyVar "e")) (TyVar "a")) (TyCon "Expectation")))))
(DFunDef false "expectErrContains" ((PVar "needle") (PVar "r")) (EBlock (DoLet false false (PVar "want") (EBinOp "++" (EBinOp "++" (ELit (LString "Err containing ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "needle")))) (ELit (LString "")))) (DoLet false false (PVar "a") (EApp (EMethodRef "debug") (EVar "r"))) (DoExpr (EMatch (EVar "r") (arm (PCon "Ok" PWild) () (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (EBinOp "++" (ELit (LString "expected Err but got ")) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString "")))) (EVar "want")) (EVar "a"))) (arm (PCon "Err" (PVar "e")) () (EIf (EApp (EApp (EVar "contains") (EVar "needle")) (EApp (EMethodRef "display") (EVar "e"))) (EApp (EApp (EVar "Pass") (EVar "want")) (EVar "a")) (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "expected the error to contain ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "needle")))) (ELit (LString " but got "))) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EApp (EMethodRef "display") (EVar "e"))))) (ELit (LString "")))) (EVar "want")) (EVar "a"))))))))
(DTypeSig true "expectOkThen" (TyConstrained ((cstr "Debug" (TyVar "x")) (cstr "Display" (TyVar "x"))) (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Expectation"))) (TyFun (TyApp (TyApp (TyCon "Result") (TyVar "x")) (TyVar "a")) (TyEffect () (Some "e") (TyCon "Expectation"))))))
(DFunDef false "expectOkThen" ((PVar "k") (PCon "Ok" (PVar "v"))) (EApp (EVar "k") (EVar "v")))
(DFunDef false "expectOkThen" (PWild (PCon "Err" (PVar "e"))) (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (EBinOp "++" (ELit (LString "expected Ok but got Err ")) (EApp (EVar "$core.display") (EApp (EVar "derivedDisplayWrap") (EApp (EMethodRef "display") (EVar "e"))))) (ELit (LString "")))) (ELit (LString "Ok _"))) (EBinOp "++" (EBinOp "++" (ELit (LString "Err ")) (EApp (EVar "$core.display") (EApp (EVar "derivedDebugWrap") (EApp (EMethodRef "debug") (EVar "e"))))) (ELit (LString "")))))
(DTypeSig true "expectSome" (TyConstrained ((cstr "Debug" (TyVar "a"))) (TyFun (TyApp (TyCon "Option") (TyVar "a")) (TyCon "Expectation"))))
(DFunDef false "expectSome" ((PVar "o")) (EBlock (DoLet false false (PVar "a") (EApp (EMethodRef "debug") (EVar "o"))) (DoExpr (EMatch (EVar "o") (arm (PCon "Some" PWild) () (EApp (EApp (EVar "Pass") (ELit (LString "Some _"))) (EVar "a"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (EBinOp "++" (ELit (LString "expected Some but got ")) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString "")))) (ELit (LString "Some _"))) (EVar "a")))))))
(DTypeSig true "expectNone" (TyConstrained ((cstr "Debug" (TyVar "a"))) (TyFun (TyApp (TyCon "Option") (TyVar "a")) (TyCon "Expectation"))))
(DFunDef false "expectNone" ((PVar "o")) (EBlock (DoLet false false (PVar "a") (EApp (EMethodRef "debug") (EVar "o"))) (DoExpr (EMatch (EVar "o") (arm (PCon "None") () (EApp (EApp (EVar "Pass") (ELit (LString "None"))) (EVar "a"))) (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (EBinOp "++" (ELit (LString "expected None but got ")) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString "")))) (ELit (LString "None"))) (EVar "a")))))))
(DTypeSig true "expectWithin" (TyFun (TyCon "Float") (TyFun (TyCon "Float") (TyFun (TyCon "Float") (TyCon "Expectation")))))
(DFunDef false "expectWithin" ((PVar "expected") (PVar "actual") (PVar "eps")) (EBlock (DoLet false false (PVar "e") (EApp (EMethodRef "debug") (EVar "expected"))) (DoLet false false (PVar "a") (EApp (EMethodRef "debug") (EVar "actual"))) (DoExpr (EIf (EApp (EApp (EApp (EVar "approxEq") (EVar "expected")) (EVar "actual")) (EVar "eps")) (EApp (EApp (EVar "Pass") (EVar "e")) (EVar "a")) (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "expected ")) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString " within "))) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "eps")))) (ELit (LString " of "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "")))) (EVar "e")) (EVar "a"))))))
(DTypeSig false "searchedShown" (TyCon "Int"))
(DFunDef false "searchedShown" () (ELit (LInt 1000)))
(DTypeSig false "searched" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "searched" ((PVar "text")) (EBlock (DoLet false false (PVar "extra") (EBinOp "-" (EApp (EVar "stringLength") (EVar "text")) (EVar "searchedShown"))) (DoExpr (EIf (EBinOp "<=" (EVar "extra") (ELit (LInt 0))) (EApp (EMethodRef "debug") (EVar "text")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "searchedShown")) (EVar "text"))))) (ELit (LString " ["))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "extra")))) (ELit (LString " later characters omitted]")))))))
(DTypeSig false "missingTextNeedles" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "missingTextNeedles" ((PVar "needles") (PVar "actual")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "needle")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (EVar "needle")) (EVar "actual"))))) (EVar "needles")))
(DTypeSig true "expectTextContainsAll" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "Expectation"))))
(DFunDef false "expectTextContainsAll" ((PVar "needles") (PVar "actual")) (EBlock (DoLet false false (PVar "expected") (EApp (EMethodRef "debug") (EVar "needles"))) (DoExpr (EMatch (EApp (EApp (EVar "missingTextNeedles") (EVar "needles")) (EVar "actual")) (arm (PList) () (EApp (EApp (EVar "Pass") (EVar "expected")) (EVar "actual"))) (arm (PCons (PVar "missing") PWild) () (EApp (EApp (EApp (EVar "notContained") (EVar "missing")) (EVar "expected")) (EVar "actual")))))))
(DTypeSig false "notContained" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Expectation")))))
(DFunDef false "notContained" ((PVar "missing") (PVar "expected") (PVar "actual")) (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "expected text containing ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "missing")))) (ELit (LString " but got "))) (EApp (EVar "$core.display") (EApp (EVar "searched") (EVar "actual")))) (ELit (LString "")))) (EVar "expected")) (EVar "actual")))
(DTypeSig false "lineContainsAll" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "lineContainsAll" ((PVar "needles") (PVar "line")) (EMatch (EApp (EApp (EVar "missingTextNeedles") (EVar "needles")) (EVar "line")) (arm (PList) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig true "expectLineContainsAll" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "Expectation"))))
(DFunDef false "expectLineContainsAll" ((PVar "needles") (PVar "actual")) (EBlock (DoLet false false (PVar "expected") (EApp (EMethodRef "debug") (EVar "needles"))) (DoExpr (EIf (EApp (EApp (EDictApp "any") (EApp (EVar "lineContainsAll") (EVar "needles"))) (EApp (EVar "lines") (EVar "actual"))) (EApp (EApp (EVar "Pass") (EVar "expected")) (EVar "actual")) (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "expected one line containing every string of ")) (EApp (EVar "$core.display") (EVar "expected"))) (ELit (LString " but got "))) (EApp (EVar "$core.display") (EApp (EVar "searched") (EVar "actual")))) (ELit (LString "")))) (EVar "expected")) (EVar "actual"))))))
(DTypeSig true "expectTextStartsWithAndContains" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "Expectation")))))
(DFunDef false "expectTextStartsWithAndContains" ((PVar "prefix") (PVar "needles") (PVar "actual")) (EBlock (DoLet false false (PVar "expected") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "prefix ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "prefix")))) (ELit (LString ", substrings "))) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "needles")))) (ELit (LString "")))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (EVar "prefix")) (EVar "actual"))) (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "expected text starting with ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "prefix")))) (ELit (LString " but got "))) (EApp (EVar "$core.display") (EApp (EVar "searched") (EVar "actual")))) (ELit (LString "")))) (EVar "expected")) (EVar "actual")) (EMatch (EApp (EApp (EVar "missingTextNeedles") (EVar "needles")) (EVar "actual")) (arm (PList) () (EApp (EApp (EVar "Pass") (EVar "expected")) (EVar "actual"))) (arm (PCons (PVar "missing") PWild) () (EApp (EApp (EApp (EVar "notContained") (EVar "missing")) (EVar "expected")) (EVar "actual"))))))))
(DTypeSig false "normalizeTrailingUnit" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "normalizeTrailingUnit" ((PVar "s")) (EMatch (EApp (EApp (EVar "stripSuffix") (ELit (LString "()"))) (EVar "s")) (arm (PCon "Some" (PVar "s2")) () (EVar "s2")) (arm (PCon "None") () (EMatch (EApp (EVar "last") (EApp (EVar "lines") (EVar "s"))) (arm (PCon "Some" (PLit (LString "0"))) () (EApp (EApp (EVar "optionOr") (EVar "s")) (EApp (EApp (EVar "stripSuffix") (ELit (LString "0"))) (EVar "s")))) (arm PWild () (EVar "s"))))))
(DTypeSig false "remainingCountMsg" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "remainingCountMsg" ((PVar "rest")) (EBlock (DoLet false false (PVar "n") (EBinOp "+" (ELit (LInt 1)) (EApp (EMethodRef "length") (EVar "rest")))) (DoLet false false (PVar "noun") (EIf (EBinOp "==" (EVar "n") (ELit (LInt 1))) (ELit (LString "line")) (ELit (LString "lines")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "noun"))) (ELit (LString " remaining"))))))
(DTypeSig false "diffLineMsg" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))
(DFunDef false "diffLineMsg" ((PVar "_n") (PList) (PList)) (ELit (LString "expected and actual differ only outside their lines")))
(DFunDef false "diffLineMsg" ((PVar "n") (PList) (PCons (PVar "a") (PVar "rest"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "line ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ": expected nothing but got "))) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "a")))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EApp (EVar "remainingCountMsg") (EVar "rest")))) (ELit (LString ")"))))
(DFunDef false "diffLineMsg" ((PVar "n") (PCons (PVar "e") (PVar "rest")) (PList)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "line ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ": expected "))) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "e")))) (ELit (LString " but got nothing ("))) (EApp (EVar "$core.display") (EApp (EVar "remainingCountMsg") (EVar "rest")))) (ELit (LString ")"))))
(DFunDef false "diffLineMsg" ((PVar "n") (PCons (PVar "e") (PVar "es")) (PCons (PVar "a") (PVar "asL"))) (EIf (EBinOp "==" (EVar "e") (EVar "a")) (EApp (EApp (EApp (EVar "diffLineMsg") (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "es")) (EVar "asL")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "line ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ": expected "))) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "e")))) (ELit (LString " but got "))) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "a")))) (ELit (LString "")))))
(DTypeSig true "expectEqualText" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Expectation"))))
(DFunDef false "expectEqualText" ((PVar "expected") (PVar "actual")) (EBlock (DoLet false false (PVar "e") (EApp (EVar "normalizeTrailingUnit") (EVar "expected"))) (DoLet false false (PVar "a") (EApp (EVar "normalizeTrailingUnit") (EVar "actual"))) (DoExpr (EIf (EBinOp "==" (EVar "e") (EVar "a")) (EApp (EApp (EVar "Pass") (EVar "e")) (EVar "a")) (EApp (EApp (EApp (EVar "Fail") (EApp (EApp (EApp (EVar "diffLineMsg") (ELit (LInt 1))) (EApp (EVar "lines") (EVar "e"))) (EApp (EVar "lines") (EVar "a")))) (EVar "e")) (EVar "a"))))))
(DTypeSig true "expectEqualLines" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Expectation"))))
(DFunDef false "expectEqualLines" ((PVar "expected") (PVar "actual")) (EIf (EBinOp "==" (EVar "expected") (EVar "actual")) (EApp (EApp (EVar "Pass") (EVar "expected")) (EVar "actual")) (EApp (EApp (EApp (EVar "Fail") (EApp (EApp (EApp (EVar "diffLineMsg") (ELit (LInt 1))) (EApp (EVar "lines") (EVar "expected"))) (EApp (EVar "lines") (EVar "actual")))) (EVar "expected")) (EVar "actual"))))
(DTypeSig false "expectAllStep" (TyFun (TyCon "Expectation") (TyFun (TyCon "Expectation") (TyCon "Expectation"))))
(DFunDef false "expectAllStep" ((PCon "Fail" (PVar "msg") (PVar "e") (PVar "a")) PWild) (EApp (EApp (EApp (EVar "Fail") (EVar "msg")) (EVar "e")) (EVar "a")))
(DFunDef false "expectAllStep" ((PCon "Pass" PWild PWild) (PCon "Fail" (PVar "msg") (PVar "e") (PVar "a"))) (EApp (EApp (EApp (EVar "Fail") (EVar "msg")) (EVar "e")) (EVar "a")))
(DFunDef false "expectAllStep" ((PCon "Pass" PWild PWild) (PCon "Pass" PWild PWild)) (EVar "pass"))
(DTypeSig true "expectAll" (TyFun (TyApp (TyCon "List") (TyCon "Expectation")) (TyCon "Expectation")))
(DFunDef false "expectAll" ((PVar "es")) (EApp (EApp (EApp (EVar "expectAllAt") (ELit (LInt 1))) (EApp (EMethodRef "length") (EVar "es"))) (EVar "es")))
(DTypeSig false "expectAllAt" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Expectation")) (TyCon "Expectation")))))
(DFunDef false "expectAllAt" (PWild PWild (PList)) (EVar "pass"))
(DFunDef false "expectAllAt" ((PVar "k") (PVar "n") (PCons (PCon "Pass" PWild PWild) (PVar "rest"))) (EApp (EApp (EApp (EVar "expectAllAt") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EVar "n")) (EVar "rest")))
(DFunDef false "expectAllAt" ((PVar "k") (PVar "n") (PCons (PCon "Fail" (PVar "msg") (PVar "e") (PVar "a")) PWild)) (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "member ")) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString " of "))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString "")))) (EVar "e")) (EVar "a")))
(DTypeSig true "labelFail" (TyFun (TyCon "String") (TyFun (TyCon "Expectation") (TyCon "Expectation"))))
(DFunDef false "labelFail" (PWild (PCon "Pass" (PVar "e") (PVar "a"))) (EApp (EApp (EVar "Pass") (EVar "e")) (EVar "a")))
(DFunDef false "labelFail" ((PVar "label") (PCon "Fail" (PVar "m") (PVar "e") (PVar "a"))) (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "")))) (EVar "e")) (EVar "a")))
(DTypeSig true "expectEach" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Expectation"))) (TyCon "Expectation")))
(DFunDef false "expectEach" ((PVar "rows")) (EApp (EApp (EApp (EMethodRef "fold") (EVar "expectAllStep")) (EVar "pass")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "label") (PVar "e"))) (EApp (EApp (EVar "labelFail") (EVar "label")) (EVar "e")))) (EVar "rows"))))
(DTypeSig false "indentFinding" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "indentFinding" ((PVar "hit")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "hit"))) (ELit (LString ""))))
(DTypeSig true "expectNoFindings" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))) (TyCon "Expectation"))))
(DFunDef false "expectNoFindings" ((PVar "what") (PCon "Err" (PVar "e"))) (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "what"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "")))) (ELit (LString "no findings"))) (ELit (LString "the check could not run"))))
(DFunDef false "expectNoFindings" (PWild (PCon "Ok" (PList))) (EApp (EApp (EVar "Pass") (ELit (LString "no findings"))) (ELit (LString "no findings"))))
(DFunDef false "expectNoFindings" ((PVar "what") (PCon "Ok" (PVar "hits"))) (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "what"))) (ELit (LString ":\n"))) (EApp (EVar "$core.display") (EApp (EVar "unlines") (EApp (EApp (EMethodRef "map") (EVar "indentFinding")) (EVar "hits"))))) (ELit (LString "")))) (ELit (LString "no findings"))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EMethodRef "length") (EVar "hits"))))) (ELit (LString " findings")))))
(DTypeSig true "expectFindings" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))) (TyCon "Expectation"))))
(DFunDef false "expectFindings" ((PVar "what") (PCon "Err" (PVar "e"))) (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "what"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "")))) (ELit (LString "a finding"))) (ELit (LString "the check could not run"))))
(DFunDef false "expectFindings" ((PVar "what") (PCon "Ok" (PList))) (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "what"))) (ELit (LString ": nothing was reported")))) (ELit (LString "a finding"))) (ELit (LString "no findings"))))
(DFunDef false "expectFindings" (PWild (PCon "Ok" (PVar "hits"))) (EApp (EApp (EVar "Pass") (ELit (LString "a finding"))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EMethodRef "length") (EVar "hits"))))) (ELit (LString " findings")))))
(DTypeSig true "holds" (TyFun (TyCon "Expectation") (TyCon "Bool")))
(DFunDef false "holds" ((PCon "Pass" PWild PWild)) (EVar "True"))
(DFunDef false "holds" ((PCon "Fail" PWild PWild PWild)) (EVar "False"))
(DTypeSig true "expectationTag" (TyFun (TyCon "Expectation") (TyCon "String")))
(DFunDef false "expectationTag" ((PCon "Pass" PWild PWild)) (ELit (LString "Pass")))
(DFunDef false "expectationTag" ((PCon "Fail" PWild PWild PWild)) (ELit (LString "Fail")))
(DTypeSig true "expectationMessage" (TyFun (TyCon "Expectation") (TyCon "String")))
(DFunDef false "expectationMessage" ((PCon "Pass" PWild PWild)) (ELit (LString "")))
(DFunDef false "expectationMessage" ((PCon "Fail" (PVar "m") PWild PWild)) (EVar "m"))
(DTypeSig true "expectationExpected" (TyFun (TyCon "Expectation") (TyCon "String")))
(DFunDef false "expectationExpected" ((PCon "Pass" (PVar "e") PWild)) (EVar "e"))
(DFunDef false "expectationExpected" ((PCon "Fail" PWild (PVar "e") PWild)) (EVar "e"))
(DTypeSig true "expectationActual" (TyFun (TyCon "Expectation") (TyCon "String")))
(DFunDef false "expectationActual" ((PCon "Pass" PWild (PVar "a"))) (EVar "a"))
(DFunDef false "expectationActual" ((PCon "Fail" PWild PWild (PVar "a"))) (EVar "a"))
(DTypeSig false "goTests" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyFun (TyCon "Unit") (TyCon "Expectation")))) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect ("Stdout") None (TyCon "Bool"))))))
(DFunDef false "goTests" ((PList) (PVar "passed") (PVar "failed")) (EBlock (DoExpr (EApp (EDictApp "println") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "\n")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "passed")))) (ELit (LString " passed, "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "failed")))) (ELit (LString " failed"))))) (DoExpr (EApp (EApp (EMethodRef "eq") (EVar "failed")) (ELit (LInt 0))))))
(DFunDef false "goTests" ((PCons (PTuple (PVar "name") (PVar "thunk")) (PVar "rest")) (PVar "passed") (PVar "failed")) (EMatch (EApp (EVar "thunk") (ELit LUnit)) (arm (PCon "Pass" PWild PWild) () (EBlock (DoExpr (EApp (EDictApp "println") (EBinOp "++" (ELit (LString "  ok   ")) (EVar "name")))) (DoExpr (EApp (EApp (EApp (EVar "goTests") (EVar "rest")) (EBinOp "+" (EVar "passed") (ELit (LInt 1)))) (EVar "failed"))))) (arm (PCon "Fail" (PVar "msg") PWild PWild) () (EBlock (DoExpr (EApp (EDictApp "println") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  FAIL ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EApp (EVar "goTests") (EVar "rest")) (EVar "passed")) (EBinOp "+" (EVar "failed") (ELit (LInt 1)))))))))
(DTypeSig true "run" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyFun (TyCon "Unit") (TyCon "Expectation")))) (TyEffect ("Stdout") None (TyCon "Bool"))))
(DFunDef false "run" ((PVar "tests")) (EApp (EApp (EApp (EVar "goTests") (EVar "tests")) (ELit (LInt 0))) (ELit (LInt 0))))
(DTypeSig true "expectGolden" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyCon "String") (TyEffect ((atom "FileRead" (name "path"))) None (TyCon "Expectation")))))
(DFunDef false "expectGolden" ((PVar "path") (PVar "actual")) (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Err" (PVar "e")) () (EApp (EApp (EApp (EVar "Fail") (EBinOp "++" (EBinOp "++" (ELit (LString "expected golden: ")) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString "")))) (ELit (LString ""))) (EVar "actual"))) (arm (PCon "Ok" (PVar "golden")) () (EApp (EApp (EVar "expectEqualText") (EVar "golden")) (EVar "actual")))))
(DProp false "Eq Expectation separates constructors and payloads" ((pp "m" (TyCon "String"))) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "pass") (EVar "pass")) (EBinOp "==" (EApp (EVar "fail") (EVar "m")) (EApp (EVar "fail") (EVar "m")))) (EBinOp "==" (EBinOp "==" (EVar "pass") (EApp (EVar "fail") (EVar "m"))) (EVar "False"))) (EBinOp "==" (EBinOp "==" (EApp (EVar "fail") (EVar "m")) (EApp (EVar "fail") (EBinOp "++" (EVar "m") (ELit (LString "!"))))) (EVar "False"))))
(DProp false "a passing expectEqual carries both rendered operands" ((pp "n" (TyCon "Int"))) (EBinOp "==" (EApp (EApp (EDictApp "expectEqual") (EVar "n")) (EVar "n")) (EApp (EApp (EVar "Pass") (EApp (EMethodRef "debug") (EVar "n"))) (EApp (EMethodRef "debug") (EVar "n")))))
(DProp false "Debug Expectation agrees with Eq" ((pp "m" (TyCon "String"))) (EBinOp "&&" (EBinOp "==" (EApp (EMethodRef "debug") (EApp (EVar "fail") (EVar "m"))) (EApp (EMethodRef "debug") (EApp (EVar "fail") (EVar "m")))) (EBinOp "==" (EBinOp "==" (EApp (EMethodRef "debug") (EApp (EVar "fail") (EVar "m"))) (EApp (EMethodRef "debug") (EVar "pass"))) (EVar "False"))))
(DProp false "labelFail is identity on Pass and prefixes the message on Fail" ((pp "l" (TyCon "String")) (pp "m" (TyCon "String"))) (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "labelFail") (EVar "l")) (EVar "pass")) (EVar "pass")) (EBinOp "==" (EApp (EApp (EVar "labelFail") (EVar "l")) (EApp (EVar "fail") (EVar "m"))) (EApp (EVar "fail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "l"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "m"))) (ELit (LString "")))))))
(DProp false "expectAtLeast passes when actual equals the floor" ((pp "n" (TyCon "Int"))) (EBinOp "==" (EApp (EVar "expectationTag") (EApp (EApp (EDictApp "expectAtLeast") (EVar "n")) (EVar "n"))) (ELit (LString "Pass"))))
(DProp false "expectEqualText never conflates a value with that value plus a digit" ((pp "n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "intToString") (EApp (EMethodRef "abs") (EVar "n")))) (DoExpr (EMatch (EApp (EApp (EVar "expectEqualText") (EVar "s")) (EBinOp "++" (EVar "s") (ELit (LString "0")))) (arm (PCon "Pass" PWild PWild) () (EVar "False")) (arm (PCon "Fail" PWild PWild PWild) () (EVar "True"))))))
(DProp false "holds is True for a pass and False for a fail" ((pp "n" (TyCon "Int")) (pp "m" (TyCon "String"))) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "holds") (EVar "pass")) (EApp (EVar "holds") (EApp (EApp (EDictApp "expectEqual") (EVar "n")) (EVar "n")))) (EApp (EVar "not") (EApp (EVar "holds") (EApp (EVar "fail") (EVar "m"))))))
