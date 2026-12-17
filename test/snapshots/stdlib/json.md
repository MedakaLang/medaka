# META
source_lines=1684
stages=DESUGAR,MARK
# SOURCE
{- | A JSON value type with a parser and a serializer.

   `parse` turns JSON text into a `Json` value and `stringify` turns a value
   back into compact text. Arrays and objects are stored in arrays, so
   indexing is `O(1)` and an object keeps its keys in source order. The
   accessors (`get`, `at`, `asString`, and the rest) take a value apart
   without pattern matching.

   Integers and floats are kept apart, so `3` parses as `JInt 3` and
   `3.0` as `JFloat 3.0`. Object equality is positional: two objects with the
   same pairs in a different order are not equal. -}

-- A from-scratch recursive-descent implementation over an `Array Char` and a
-- position, threading the `(value, position)` pair through each step with
-- `Thenable (Result e)` and `do` notation.  Objects are an `Array` of
-- `(key, value)` pairs (assoc-style, no `Map` dependency), so insertion
-- order is preserved and round-trips exactly; key lookup is linear.
-- Equality is hand-rolled element-wise so the `Json` `Eq` recurses through
-- the `Array` fields without an `Eq (Array a)` dependency.
--
-- Enforced as ECMA-404 requires: a number with a leading zero before another
-- digit (`01`, `-01`) is an error, a `.` or an exponent marker must be followed
-- by at least one digit (`1.`, `1.e5`, `1e` are errors), and so is an
-- unescaped code point below U+0020 inside a string.  `\uXXXX` surrogate pairs ARE handled: a valid high/low
-- pair decodes to its astral scalar value, and a lone surrogate is a parse
-- error, not silent corruption.

import core.{Ordering(..), Debug, Display, Option, Result, map}
import array
import string.{contains, isAlphaAscii, isDigit, join, repeat, toInt}

-- # The Json type

{- | A JSON value.

   `JArray` holds its elements in an array. `JObject` holds its members as
   an array of key and value pairs, in source order. -}
public export data Json =
  | JNull
  | JBool Bool
  | JInt Int
  | JFloat Float
  | JString String
  | JArray (Array Json)
  | JObject (Array (String, Json))

-- # Construction

{- | A `JArray` holding the elements of a list.

   > stringify (jArray [JInt 1, JInt 2, JInt 3])
   "[1,2,3]" -}
export
jArray : List Json -> Json
jArray xs = JArray (arrayFromList xs)

-- > stringify (jArray [])
-- "[]"

{- | A `JObject` holding the members of a list of key and value pairs, in
   order.

   > stringify (jObject [("a", JInt 1), ("b", JBool True)])
   "{\"a\":1,\"b\":true}" -}
export
jObject : List (String, Json) -> Json
jObject xs = JObject (arrayFromList xs)

-- > stringify (jObject [])
-- "{}"

-- A codepoint to a `Char`, for the backspace and form-feed escapes, whose codes
-- (8, 12) are valid scalar values, so the `None` arm is unreachable here; a
-- character literal would hold the raw control byte once `medaka fmt` runs.
-- NOT used for `\uXXXX` (see `parseUnicodeScalar`), which must reject an
-- invalid codepoint with an `Err` rather than substitute.
charOfCode : Int -> Char
charOfCode k = optionOr ' ' (charFromCode k)

-- # Width loops

-- A call chain past 25000 frames is a runtime error under `medaka run`, and a
-- tail call still costs a frame there, so a loop over the characters,
-- elements, members or lines of its input cannot be plain recursion. Such a
-- loop runs as direct recursion for at most `charChunk` (or `itemChunk`, when
-- a step descends into a value) steps, then answers `WideMore` with its state,
-- and `wideFinish` re-enters it from a driver whose call depth is the log of
-- the number of chunks, as `string.repeat` does. The first chunk runs before
-- the driver is entered, so a short input costs a nested value no extra frame.
-- `Result` would read as success and failure, which a `WideMore` is not.
-- lint-disable-next-line rule-clone-type
data WideStep s r = WideMore s | WideDone r

charChunk : Int
charChunk = 256

itemChunk : Int
itemChunk = 32

-- One chunk's result for the width loops below, by the state each resumes from.
type PieceStep = WideStep (Int, List String) (List String)

type StrStep = WideStep (Int, List String) (Result Fault (String, Int))

type LineStep = WideStep (Int, Int, List (Result String Json)) (List (Result String Json))
wideFinish : (s -> WideStep s r) -> WideStep s r -> r
wideFinish step first = wideOuter step 0 first

wideOuter : (s -> WideStep s r) -> Int -> WideStep s r -> r
wideOuter _ _ (WideDone r) = r
wideOuter step k (WideMore s) = wideOuter step (k + 1) (wideBurst step k s)

-- `2^k` steps from `s`, or fewer when one answers `WideDone`, at call depth `k`.
wideBurst : (s -> WideStep s r) -> Int -> s -> WideStep s r
wideBurst step k s
  | k == 0 = step s
  | otherwise = match wideBurst step (k - 1) s
    WideDone r => WideDone r
    WideMore s1 => wideBurst step (k - 1) s1

-- The index a scan stops at, from `i`: `up i k` is the index reached after at
-- most `k` steps, and a whole `charChunk` of steps says the run may go on.
wideScan : (Int -> Int -> Int) -> Int -> Int
wideScan up i =
  let j = up i charChunk
  if j - i == charChunk then wideFinish (wideScanStep up) (WideMore j) else j

wideScanStep : (Int -> Int -> Int) -> Int -> WideStep Int Int
wideScanStep up i =
  let j = up i charChunk
  if j - i == charChunk then WideMore j else WideDone j

-- `list.reverse` recurses once per element, so a list as long as the input
-- goes through here instead.
reverseWide : List a -> List a
-- lint-disable-next-line rule-stdlib-reimpl
reverseWide xs = wideFinish reverseStep (reverseUpTo xs [] charChunk)

reverseStep : (List a, List a) -> WideStep (List a, List a) (List a)
reverseStep (xs, acc) = reverseUpTo xs acc charChunk

reverseUpTo : List a -> List a -> Int -> WideStep (List a, List a) (List a)
reverseUpTo xs acc k
  | k == 0 = WideMore (xs, acc)
  | otherwise = match xs
    [] => WideDone acc
    y :: ys => reverseUpTo ys (y :: acc) (k - 1)

-- # Serialization

-- `floatToString` can emit a trailing-dot form (e.g. `1000.0` → "1000.") which
-- is not valid JSON (a number needs a digit after the point).  Append a `0` in
-- that case so serialized floats always re-parse. A non-finite float has no
-- JSON number, so it is written as `null`. `f - f` is zero only for a finite
-- `f`: it is NaN for an infinity and for a NaN.
renderFloat : Float -> String
renderFloat f
  | f - f == 0.0 = fixTrailingDot (floatToString f)
  | otherwise = "null"

fixTrailingDot : String -> String
fixTrailingDot s = fixTrailingDotGo s (stringToChars s)

fixTrailingDotGo : String -> Array Char -> String
fixTrailingDotGo s arr
  | arrayLength arr > 0
    && arrayGetUnsafe (arrayLength arr - 1) arr == '.' = stringConcat [s, "0"]
  | otherwise = s

hexDigit : Int -> String
hexDigit d = stringSlice d (d + 1) "0123456789abcdef"

-- A control char (< 0x20) as a `\u00XX` escape.
unicodeEscape : Int -> String
unicodeEscape code =
  stringConcat ["\\u00", hexDigit (code / 16), hexDigit (code % 16)]

-- One source char as its JSON-escaped piece.
escapeChar : Char -> String
escapeChar c
  | c == '"' = "\\\""
  | c == '\\' = "\\\\"
  | charCode c == 8 = "\\b"
  | c == '\t' = "\\t"
  | c == '\n' = "\\n"
  | charCode c == 12 = "\\f"
  | c == '\r' = "\\r"
  | c < ' ' = unicodeEscape (charCode c)
  | otherwise = charToStr c

-- The pieces of `arr[0..=i]`, escaped, ahead of `acc`; walks from the end so
-- the pieces come out in source order.
escapeGo : Array Char -> Int -> List String -> Int -> PieceStep
escapeGo arr i acc k
  | i < 0 = WideDone acc
  | k == 0 = WideMore (i, acc)
  | otherwise =
    escapeGo arr (i - 1) (escapeChar (arrayGetUnsafe i arr) :: acc) (k - 1)

escapeStep : Array Char -> (Int, List String) -> PieceStep
escapeStep arr (i, acc) = escapeGo arr i acc charChunk

-- A `String` as a quoted, escaped JSON string literal.
escapeString : String -> String
escapeString s =
  let arr = stringToChars s
  let pieces =
    wideFinish
      (escapeStep arr)
      (escapeGo arr (arrayLength arr - 1) ["\""] charChunk)
  stringConcat ("\"" :: pieces)

-- Writing arrays and objects.
--
-- `stringify`, `pretty` and `==` walk nested arrays and objects without
-- recursion, as `parse` reads them: the containers still open are a list,
-- innermost first, so neither the depth of a value nor the number of brackets
-- beside it costs a frame. The container being walked is a loop's own
-- arguments; it goes on the list only when one of its elements opens a
-- bracket.

-- An open container and the index of its next element.
data Walk = WalkArray (Array Json) Int | WalkObject (Array (String, Json)) Int

-- The state is the pieces so far and the open containers.
type WriteStep = WideStep (List String, List Walk) (List String)

-- The text of a value, as pieces pushed onto `acc` in reverse order and
-- joined once by the caller.
stringifyInto : Json -> List String -> List String
stringifyInto JNull acc = "null" :: acc
stringifyInto (JBool True) acc = "true" :: acc
stringifyInto (JBool False) acc = "false" :: acc
stringifyInto (JInt n) acc = intToString n :: acc
stringifyInto (JFloat f) acc = renderFloat f :: acc
stringifyInto (JString s) acc = escapeString s :: acc
stringifyInto (JArray arr) acc
  | arrayLength arr == 0 = "[]" :: acc
  | otherwise =
    wideFinish writeStep (writeElems arr 0 ("[" :: acc) [] itemChunk)
stringifyInto (JObject pairs) acc
  | arrayLength pairs == 0 = "{}" :: acc
  | otherwise =
    wideFinish writeStep (writeMembers pairs 0 ("{" :: acc) [] itemChunk)

writeStep : (List String, List Walk) -> WriteStep
writeStep (acc, open) = writeResume acc open itemChunk

-- The innermost open container goes on from its next element, or the value
-- is written when none is open.
writeResume : List String -> List Walk -> Int -> WriteStep
writeResume acc [] _ = WideDone acc
writeResume acc ((WalkArray arr i) :: rest) k = writeElems arr i acc rest k
writeResume acc ((WalkObject pairs i) :: rest) k =
  writeMembers pairs i acc rest k

-- Whether the value opens a bracket that holds something.
isNested : Json -> Bool
isNested (JArray arr) = arrayLength arr > 0
isNested (JObject pairs) = arrayLength pairs > 0
isNested _ = False

-- The pieces ahead of an element or member: a `,` before all but the first.
commaBefore : Int -> List String -> List String
commaBefore i acc = if i == 0 then acc else "," :: acc

-- The elements of `arr` from `i`, inside the containers of `open`.
writeElems : Array Json -> Int -> List String -> List Walk -> Int -> WriteStep
-- Bound: kept top-level: a where-local go on json's nesting path measured shallower on the Wasm target.
-- lint-disable-next-line rule-threaded-invariant
writeElems arr i acc open k
  | k == 0 = WideMore (acc, WalkArray arr i :: open)
  | i >= arrayLength arr = writeResume ("]" :: acc) open (k - 1)
  | isNested (arrayGetUnsafe i arr) =
    writeOpen
      (arrayGetUnsafe i arr)
      (commaBefore i acc)
      (WalkArray arr (i + 1) :: open)
      (k - 1)
  | otherwise =
    writeElems
      arr
      (i + 1)
      (stringifyInto (arrayGetUnsafe i arr) (commaBefore i acc))
      open
      (k - 1)

-- The members of `pairs` from `i`, inside the containers of `open`.
writeMembers : Array (String, Json) ->
  Int ->
  List String ->
  List Walk ->
  Int ->
  WriteStep
-- Bound: kept top-level: a where-local go on json's nesting path measured shallower on the Wasm target.
-- lint-disable-next-line rule-threaded-invariant
writeMembers pairs i acc open k
  | k == 0 = WideMore (acc, WalkObject pairs i :: open)
  | i >= arrayLength pairs = writeResume ("}" :: acc) open (k - 1)
  | otherwise =
    let p = arrayGetUnsafe i pairs
    let keyed = memberKey (fst p) (commaBefore i acc)
    if isNested (snd p) then
      writeOpen (snd p) keyed (WalkObject pairs (i + 1) :: open) (k - 1)
    else
      writeMembers pairs (i + 1) (stringifyInto (snd p) keyed) open (k - 1)

-- A value that opens a bracket: its first element or member comes next.
writeOpen : Json -> List String -> List Walk -> Int -> WriteStep
writeOpen (JArray arr) acc open k = writeElems arr 0 ("[" :: acc) open k
writeOpen (JObject pairs) acc open k = writeMembers pairs 0 ("{" :: acc) open k
writeOpen j acc open k = writeResume (stringifyInto j acc) open k

-- The pieces of a member's key and its `:`, ahead of its value.
memberKey : String -> List String -> List String
memberKey key acc = ":" :: escapeString key :: acc

{- | The value as compact JSON text, with no whitespace between tokens.

   Strings are escaped as JSON requires. A float always has a digit after
   its decimal point, so the text parses again. A non-finite float comes back
   as null, since JSON has no number for it.

   > stringify (jObject [("a", JInt 1), ("b", JString "hi")])
   "{\"a\":1,\"b\":\"hi\"}"
   > stringify (JFloat 1000.0)
   "1000.0"
   > stringify (jArray [JFloat (1.0 / 0.0), JFloat (0.0 / 0.0)])
   "[null,null]"
   > stringify (jObject [("a", jArray [JInt 1, jObject []]), ("b", JNull)])
   "{\"a\":[1,{}],\"b\":null}" -}
export
stringify : Json -> String
stringify j = stringConcat (reverseWide (stringifyInto j []))

-- > stringify JNull
-- "null"
-- > stringify (JArray (arrayFromList [JInt 1, JBool True]))
-- "[1,true]"

-- ── Parsing (over an Array Char and a position) ──────────────────────────

-- The deepest nesting of `[` and `{` that `parse` and `parseLines` accept,
-- and the message for a value nested deeper (RFC 8259 section 9 lets a parser
-- set a limit).
maxNesting : Int
maxNesting = 2048

nestingMessage : String
nestingMessage =
  stringConcat ["nesting deeper than ", intToString maxNesting, " levels"]

-- JSON whitespace is *exactly* space, tab, LF, CR (RFC 8259 section 2), a
-- subset of what `string.isSpace` accepts, so the predicate is spec-bound and
-- stays local.
isWs : Char -> Bool
-- lint-disable-next-line rule-duplicate-body
isWs c =
  charCode c == 32 || charCode c == 9 || charCode c == 10 || charCode c == 13

-- The first index at or after `i` that is not whitespace, stopping at `lim`.
-- At most `k` characters are skipped; `charChunk` skipped says the run may go on.
skipWsUpTo : Array Char -> Int -> Int -> Int -> Int
skipWsUpTo arr lim i0 k0 = go i0 k0
  where
    go i k
      | k > 0 && i < lim && isWs (arrayGetUnsafe i arr) = go (i + 1) (k - 1)
      | otherwise = i

skipWsLimit : Array Char -> Int -> Int -> Int
skipWsLimit arr i lim = wideScan (skipWsUpTo arr lim) i

-- Compact JSON puts no whitespace, or one space, between tokens, so those two
-- cases are answered without a scan.
skipWs : Array Char -> Int -> Int
skipWs arr i =
  let n = arrayLength arr
  if i >= n || not (isWs (arrayGetUnsafe i arr)) then
    i
  else if i + 1 >= n || not (isWs (arrayGetUnsafe (i + 1) arr)) then
    i + 1
  else
    skipWsLimit arr (i + 2) n

-- A fault in the text: the index of the character it is about, and the
-- message. `faultText` turns the index into a line and a column, only when
-- there is a fault.
data Fault = Fault Int String

-- String body (i points just past the opening quote). The state is the next
-- index and the pieces read so far, last first: each run of characters that
-- stand for themselves as one string, each escape as a one-character string.
-- A body with no escape is one run, copied once.
parseStr : Array Char -> Int -> Result Fault (String, Int)
parseStr arr i = wideFinish (parseStrStep arr) (parseStrGo arr i [] charChunk)

parseStrStep : Array Char -> (Int, List String) -> StrStep
parseStrStep arr (i, acc) = parseStrGo arr i acc charChunk

-- One run and what ends it, `k` times at most.
parseStrGo : Array Char -> Int -> List String -> Int -> StrStep
parseStrGo arr i acc k
  | k == 0 = WideMore (i, acc)
  | otherwise =
    let n = arrayLength arr
    let j = wideScan (plainUpTo arr n) i
    if j >= n then
      WideDone (Err (Fault n "unterminated string"))
    else
      parseStrStop arr i j acc k (arrayGetUnsafe j arr)

-- `c`, at `j`, ends the run that began at `i`.
parseStrStop : Array Char -> Int -> Int -> List String -> Int -> Char -> StrStep
parseStrStop arr i j acc k c
  | c == '"' = WideDone (Ok (strPieces (runBefore arr i j acc), j + 1))
  | c == '\\' = match parseEsc arr (j + 1)
    Ok (e, next) =>
      parseStrGo
        arr
        next
        (stringFromChars [|e|] :: runBefore arr i j acc)
        (k - 1)
    Err why => WideDone (Err why)
  | otherwise = WideDone (Err (Fault j "unescaped control character in string"))

-- The first index at or after `i` whose character does not stand for itself
-- in a string body (a quote, a backslash, a control character), stopping at
-- `lim`. At most `k` characters are passed; `charChunk` passed says the run
-- may go on.
plainUpTo : Array Char -> Int -> Int -> Int -> Int
plainUpTo arr lim i0 k0 = go i0 k0
  where
    go i k
      | k > 0 && i < lim && isPlain (arrayGetUnsafe i arr) = go (i + 1) (k - 1)
      | otherwise = i

-- The index of the closing quote of the string body at `i`, when the body is
-- shorter than `charChunk` and holds no escape: what `parseStr` reads as one
-- run. `-1` for any other body, an unterminated or an invalid one included.
plainBodyEnd : Array Char -> Int -> Int
plainBodyEnd arr i =
  let n = arrayLength arr
  let j = plainUpTo arr n i charChunk
  if j < n && j - i < charChunk && arrayGetUnsafe j arr == '"' then
    j
  else
    negate 1

isPlain : Char -> Bool
isPlain c = c /= '"' && c /= '\\' && c >= ' '

runBefore : Array Char -> Int -> Int -> List String -> List String
runBefore arr i j acc = if j == i then acc else subString arr i j :: acc

strPieces : List String -> String
strPieces [] = ""
strPieces [run] = run
strPieces pieces = stringConcat (reverseWide pieces)

-- The char an escape stands for and the index after it (`i` is just past the
-- backslash).
parseEsc : Array Char -> Int -> Result Fault (Char, Int)
parseEsc arr i
  | i >= arrayLength arr = Err (Fault (arrayLength arr) "unterminated escape")
  | otherwise = parseEscChar arr i (arrayGetUnsafe i arr)

parseEscChar : Array Char -> Int -> Char -> Result Fault (Char, Int)
parseEscChar arr i c
  | c == '"' = Ok (c, i + 1)
  | c == '\\' = Ok (c, i + 1)
  | c == '/' = Ok (c, i + 1)
  | c == 'n' = Ok ('\n', i + 1)
  | c == 't' = Ok ('\t', i + 1)
  | c == 'r' = Ok ('\r', i + 1)
  | c == 'b' = Ok (charOfCode 8, i + 1)
  | c == 'f' = Ok (charOfCode 12, i + 1)
  | c == 'u' = parseUnicode arr (i - 1)
  | otherwise = Err (Fault (i - 1) "invalid escape sequence")

hexVal : Char -> Option Int
hexVal c
  | c >= '0' && c <= '9' = Some (charCode c - 48)
  | c >= 'a' && c <= 'f' = Some (charCode c - 87)
  | c >= 'A' && c <= 'F' = Some (charCode c - 55)
  | otherwise = None

-- Four hex digits at [i, i+4) → a raw codepoint (may land inside the UTF-16
-- surrogate range — `parseUnicodeAt` below is what pairs or rejects those).
hex4 : Array Char -> Int -> Option Int
hex4 arr i = do
  h0 <- hexVal (arrayGetUnsafe i arr)
  hex4From arr i h0

hex4From : Array Char -> Int -> Int -> Option Int
hex4From arr i h0 = do
  h1 <- hexVal (arrayGetUnsafe (i + 1) arr)
  hex4From2 arr i (h0 * 16 + h1)

hex4From2 : Array Char -> Int -> Int -> Option Int
hex4From2 arr i acc = do
  h2 <- hexVal (arrayGetUnsafe (i + 2) arr)
  hex4From3 arr i (acc * 16 + h2)

hex4From3 : Array Char -> Int -> Int -> Option Int
hex4From3 arr i acc = map (acc * 16 + _) (hexVal (arrayGetUnsafe (i + 3) arr))

-- UTF-16 surrogate range bounds (the pair range `\uXXXX` escapes use to
-- encode an astral codepoint that doesn't fit in 16 bits).
isHighSurrogate : Int -> Bool
isHighSurrogate k = k >= 55296 && k <= 56319

isLowSurrogate : Int -> Bool
isLowSurrogate k = k >= 56320 && k <= 57343

-- Combine a high/low surrogate pair into the astral scalar value it encodes.
combineSurrogates : Int -> Int -> Int
combineSurrogates hi lo = 65536 + (hi - 55296) * 1024 + (lo - 56320)

-- `bs` is the index of the backslash that starts the escape, and the four
-- digits follow its `u`.
parseUnicode : Array Char -> Int -> Result Fault (Char, Int)
parseUnicode arr bs
  | bs + 6 > arrayLength arr = Err (badUnicode bs)
  | otherwise = parseUnicodeAt arr bs (hex4 arr (bs + 2))

badUnicode : Int -> Fault
badUnicode bs = Fault bs "invalid \\u escape"

parseUnicodeAt : Array Char -> Int -> Option Int -> Result Fault (Char, Int)
parseUnicodeAt _arr bs None = Err (badUnicode bs)
parseUnicodeAt arr bs (Some k)
  | isHighSurrogate k = parseLowSurrogate arr bs k
  | otherwise = parseUnicodeScalar bs (bs + 6) k

-- A high surrogate at [bs+2, bs+6) must be immediately followed by a `\uXXXX`
-- low surrogate at [bs+6, bs+12) to complete a valid astral codepoint; anything
-- else (EOF, no `\u`, or a `\u` that isn't a low surrogate) is a lone
-- surrogate, which is invalid JSON.
parseLowSurrogate : Array Char -> Int -> Int -> Result Fault (Char, Int)
parseLowSurrogate arr bs hi
  | bs + 12 > arrayLength arr = Err (badUnicode bs)
  | arrayGetUnsafe (bs + 6) arr /= '\\' = Err (badUnicode bs)
  | arrayGetUnsafe (bs + 7) arr /= 'u' = Err (badUnicode bs)
  | otherwise = parseLowSurrogateAt bs hi (hex4 arr (bs + 8))

parseLowSurrogateAt : Int -> Int -> Option Int -> Result Fault (Char, Int)
parseLowSurrogateAt bs hi (Some lo)
  | isLowSurrogate lo =
    parseUnicodeScalar bs (bs + 12) (combineSurrogates hi lo)
parseLowSurrogateAt bs _hi _ = Err (badUnicode bs)

-- A codepoint that isn't a surrogate (a lone low surrogate lands here too,
-- via the `otherwise` arm of `parseUnicodeAt` — `charFromCode` rejects it)
-- → the matching `Char`; the string scan resumes at `j`.
parseUnicodeScalar : Int -> Int -> Int -> Result Fault (Char, Int)
parseUnicodeScalar bs j k = match charFromCode k
  Some c => Ok (c, j)
  None => Err (badUnicode bs)

-- Numbers: scan the token, classify int vs float, build the value.
skipSign : Array Char -> Int -> Int
skipSign arr i
  | i < arrayLength arr && arrayGetUnsafe i arr == '-' = i + 1
  | otherwise = i

-- The first index at or after `i` that is not a digit; at most `k` digits are
-- skipped, and `charChunk` skipped says the run may go on.
skipDigitsUpTo : Array Char -> Int -> Int -> Int
skipDigitsUpTo arr i k
  | k > 0 && i < arrayLength arr && isDigit (arrayGetUnsafe i arr) =
    skipDigitsUpTo arr (i + 1) (k - 1)
  | otherwise = i

skipDigits : Array Char -> Int -> Int
skipDigits arr i = wideScan (skipDigitsUpTo arr) i

-- (newPosition, sawFraction)
skipFrac : Array Char -> Int -> (Int, Bool)
skipFrac arr i
  | i < arrayLength arr && arrayGetUnsafe i arr == '.' =
    (skipDigits arr (i + 1), True)
  | otherwise = (i, False)

-- Exponent sign only: RFC 8259 permits both '-' and '+' right after `e`/`E`
-- (`exp = ("e"/"E") ["-"/"+"] 1*DIGIT`). Kept separate from `skipSign` so the
-- leading sign at the START of a number stays '-'-only — a leading '+' there
-- is correctly invalid and must keep failing.
skipExpSign : Array Char -> Int -> Int
skipExpSign arr i
  | i < arrayLength arr
    && (arrayGetUnsafe i arr == '-' || arrayGetUnsafe i arr == '+') = i + 1
  | otherwise = i

skipExp : Array Char -> Int -> (Int, Bool)
skipExp arr i
  | i < arrayLength arr && isExpChar (arrayGetUnsafe i arr) =
    (skipDigits arr (skipExpSign arr (i + 1)), True)
  | otherwise = (i, False)

isExpChar : Char -> Bool
isExpChar c = c == 'e' || c == 'E'

-- The index after the number at `j`, when it is an integer of at most 18
-- digits with no leading zero, fraction or exponent: what `parseNumber` reads
-- as a `JInt` that cannot leave the `Int` range. `-1` for any other number, an
-- invalid one included.
plainIntEnd : Array Char -> Int -> Int
plainIntEnd arr j =
  let first = skipSign arr j
  let e = skipDigitsUpTo arr first 19
  let digits = e - first
  if digits < 1 || digits > 18 then
    negate 1
  else if digits > 1 && arrayGetUnsafe first arr == '0' then
    negate 1
  else if e < arrayLength arr && continuesNumber (arrayGetUnsafe e arr) then
    negate 1
  else
    e

continuesNumber : Char -> Bool
continuesNumber c = c == '.' || isExpChar c

-- The value of the digits from `first` up to `e`.
digitsValue : Array Char -> Int -> Int -> Int
digitsValue arr first e = go first 0
  where
    go i acc
      | i >= e = acc
      | otherwise =
        go (i + 1) (acc * 10 + (charCode (arrayGetUnsafe i arr) - 48))

subString : Array Char -> Int -> Int -> String
subString arr start end = stringFromChars (sliceChars arr start end)

parseNumber : Array Char -> Int -> Result Fault (Json, Int)
parseNumber arr start =
  let afterSign = skipSign arr start
  let afterInt = skipDigits arr afterSign
  let fracR = skipFrac arr afterInt
  let expR = skipExp arr (fst fracR)
  finishNumber
    arr
    start
    afterSign
    afterInt
    (fst fracR)
    (fst expR)
    (snd fracR || snd expR)

finishNumber : Array Char ->
  Int ->
  Int ->
  Int ->
  Int ->
  Int ->
  Bool ->
  Result Fault (Json, Int)
finishNumber arr start afterSign afterInt afterFrac end isFloat
  | afterInt == afterSign = Err (Fault start "invalid number: no digits")
  | afterFrac == afterInt + 1 && hasDot arr afterInt =
    Err (Fault start "invalid number: no digits after decimal point")
  | afterInt - afterSign > 1 && arrayGetUnsafe afterSign arr == '0' =
    Err (Fault start "invalid number: leading zero")
  | isFloat = finishFloat start (subString arr start end) end
  | otherwise = finishInt start (subString arr start end) end

hasDot : Array Char -> Int -> Bool
hasDot arr i = i < arrayLength arr && arrayGetUnsafe i arr == '.'

finishInt : Int -> String -> Int -> Result Fault (Json, Int)
finishInt start tok end = match toInt tok
  Some n => Ok (JInt n, end)
  None => Err (Fault start intOutOfRange)

-- An integer is read exactly or not at all: no float stands in for it.
intOutOfRange : String
intOutOfRange =
  "integer out of range: an integer is from -4611686018427387904 to 4611686018427387903"

-- A number with a fraction or an exponent is read as a float or not at all: one
-- too large for a float would read as an infinity, which `stringify` writes as
-- `null`. `f - f` is zero only for a finite `f`. One too small to tell from
-- zero reads as zero.
finishFloat : Int -> String -> Int -> Result Fault (Json, Int)
finishFloat start tok end = match stringToFloat tok
  Some f =>
    if f - f == 0.0 then
      Ok (JFloat f, end)
    else
      Err (Fault start floatOutOfRange)
  None => Err (Fault start "invalid number")

floatOutOfRange : String
floatOutOfRange =
  "number out of range: a number with a fraction or an exponent is at most 1.7976931348623157e308 in size"

-- Keyword literals (true/false/null).
matchLit : Array Char -> Int -> Array Char -> Int -> Int -> Bool
matchLit arr j litArr k0 m = go k0
  where
    go k
      | k >= m = True
      | j + k >= arrayLength arr = False
      | arrayGetUnsafe (j + k) arr == arrayGetUnsafe k litArr = go (k + 1)
      | otherwise = False

parseLit : Array Char -> Int -> String -> Json -> Result Fault (Json, Int)
parseLit arr j lit val =
  let litArr = stringToChars lit
  parseLitGo arr j litArr (arrayLength litArr) lit val

parseLitGo : Array Char ->
  Int ->
  Array Char ->
  Int ->
  String ->
  Json ->
  Result Fault (Json, Int)
parseLitGo arr j litArr m lit val
  | matchLit arr j litArr 0 m = Ok (val, j + m)
  | otherwise =
    let w = wordAt arr j
    if matchLit arr j litArr 0 (arrayLength w) && arrayLength w < m then
      Err (Fault j (stringConcat ["invalid literal, expected '", lit, "'"]))
    else
      Err (Fault j (unexpectedText arr j (arrayGetUnsafe j arr)))

-- The ASCII letters from `j` on, at most `wordShown` of them.  A word that
-- begins a literal and stops short (`tru`) is a misspelt literal; any other
-- word is not JSON at all and is named as read.
wordAt : Array Char -> Int -> Array Char
wordAt arr j = arrayFromList (go j [])
  where
    go k acc
      | k < arrayLength arr
        && k - j < wordShown
        && isAlphaAscii (arrayGetUnsafe k arr) =
        go (k + 1) (arrayGetUnsafe k arr :: acc)
      | otherwise = reverseWide acc

wordShown : Int
wordShown = 24

-- What starts no value at `j`: a word of two letters or more is named whole,
-- anything else by its first character.
unexpectedText : Array Char -> Int -> Char -> String
unexpectedText arr j c =
  let w = wordAt arr j
  if arrayLength w > 1 then
    stringConcat ["unexpected word '", stringFromChars w, "'"]
  else
    unexpectedChar j c

-- Arrays and objects are read without recursion: the brackets still open are
-- a list, innermost first, so neither the depth of a value nor the number of
-- brackets beside it costs a frame. An entry holds what its container has
-- read so far, last first; an object's entry also holds the key whose value
-- is being read.
data Open = OpenArray (List Json) | OpenObject (List (String, Json)) String

-- Where reading resumes after a chunk: a value starts at the index, or a
-- value ended before it.
data ReadAt = ValueStarts Int | ValueEnds Json Int

-- The state is where reading resumes, the number of open brackets and the
-- brackets.
type ReadStep = WideStep (ReadAt, Int, List Open) (Result Fault (Json, Int))

-- The value starting at `j` and the index after it.
readValue : Array Char -> Int -> Result Fault (Json, Int)
readValue arr j = wideFinish (readStep arr) (valueAt arr j 0 [] itemChunk)

readStep : Array Char -> (ReadAt, Int, List Open) -> ReadStep
readStep arr (ValueStarts j, d, open) = valueAt arr j d open itemChunk
readStep arr (ValueEnds v m, d, open) = valueEnds arr v m d open itemChunk

-- A value starts at `j`, inside the `d` brackets of `open`. The nesting
-- check runs before a bracket is opened.
valueAt : Array Char -> Int -> Int -> List Open -> Int -> ReadStep
valueAt arr j d open k
  | k == 0 = WideMore (ValueStarts j, d, open)
  | j >= arrayLength arr = WideDone (Err (Fault j "unexpected end of input"))
  | otherwise = valueAtChar arr j d open (k - 1) (arrayGetUnsafe j arr)

valueAtChar : Array Char -> Int -> Int -> List Open -> Int -> Char -> ReadStep
valueAtChar arr j d open k c
  | (c == '{' || c == '[') && d >= maxNesting =
    WideDone (Err (Fault j nestingMessage))
  | c == '[' = arrayOpens arr (skipWs arr (j + 1)) d open k
  | c == '{' = objectOpens arr (skipWs arr (j + 1)) d open k
  | c == '"' = stringAt arr j d open k (plainBodyEnd arr (j + 1))
  | c == '-' || isDigit c = numberAt arr j d open k (plainIntEnd arr j)
  | otherwise = scalarAt arr j d open k c

-- A string opens at `j`; `e` is what `plainBodyEnd` says of its body.
stringAt : Array Char -> Int -> Int -> List Open -> Int -> Int -> ReadStep
stringAt arr j d open k e
  | e >= 0 = valueEnds arr (JString (subString arr (j + 1) e)) (e + 1) d open k
  | otherwise = scalarAt arr j d open k '"'

-- A number starts at `j`; `e` is what `plainIntEnd` says of it.
numberAt : Array Char -> Int -> Int -> List Open -> Int -> Int -> ReadStep
numberAt arr j d open k e
  | e >= 0 =
    let first = skipSign arr j
    let n = digitsValue arr first e
    valueEnds arr (JInt (if first > j then negate n else n)) e d open k
  | otherwise = scalarAt arr j d open k (arrayGetUnsafe j arr)

scalarAt : Array Char -> Int -> Int -> List Open -> Int -> Char -> ReadStep
scalarAt arr j d open k c = match parseScalar arr j c
  Err why => WideDone (Err why)
  Ok (v, m) => valueEnds arr v m d open k

-- A `[` was read at depth `d`; its first element or its `]` is at `i`.
arrayOpens : Array Char -> Int -> Int -> List Open -> Int -> ReadStep
arrayOpens arr i d open k
  | i < arrayLength arr && arrayGetUnsafe i arr == ']' =
    valueEnds arr (JArray (arrayFromList [])) (i + 1) d open k
  | otherwise = valueAt arr i (d + 1) (OpenArray [] :: open) k

-- A `{` was read at depth `d`; its first member or its `}` is at `i`.
objectOpens : Array Char -> Int -> Int -> List Open -> Int -> ReadStep
objectOpens arr i d open k
  | i < arrayLength arr && arrayGetUnsafe i arr == '}' =
    valueEnds arr (JObject (arrayFromList [])) (i + 1) d open k
  | otherwise = memberAt arr i (d + 1) [] open k

-- The value `v` ended before `m`. It belongs to the innermost open bracket,
-- or is the whole value when none is open.
valueEnds : Array Char -> Json -> Int -> Int -> List Open -> Int -> ReadStep
valueEnds arr v m d open k
  | k == 0 = WideMore (ValueEnds v m, d, open)
  | otherwise = match open
    [] => WideDone (Ok (v, m))
    (OpenArray xs) :: rest =>
      arrayAfter arr (skipWs arr m) d (v :: xs) rest (k - 1)
    (OpenObject ms key) :: rest =>
      objectAfter arr (skipWs arr m) d ((key, v) :: ms) rest (k - 1)

-- An element of the innermost array, which holds `xs`, ended at `i`: another
-- follows, or the array closes.
arrayAfter : Array Char ->
  Int ->
  Int ->
  List Json ->
  List Open ->
  Int ->
  ReadStep
arrayAfter arr i d xs rest k
  | i >= arrayLength arr = WideDone (Err (Fault i "unterminated array"))
  | arrayGetUnsafe i arr == ',' =
    valueAt arr (skipWs arr (i + 1)) d (OpenArray xs :: rest) k
  | arrayGetUnsafe i arr == ']' =
    valueEnds
      arr
      (JArray (arrayFromList (reverseWide xs)))
      (i + 1)
      (d - 1)
      rest
      k
  | otherwise = WideDone (Err (Fault i "expected ',' or ']' in array"))

-- A member of the innermost object, which holds `ms`, starts at `i`.
memberAt : Array Char ->
  Int ->
  Int ->
  List (String, Json) ->
  List Open ->
  Int ->
  ReadStep
memberAt arr i d ms rest k
  | i >= arrayLength arr = WideDone (Err (Fault i "unterminated object"))
  | arrayGetUnsafe i arr == '"' =
    keyAt arr i d ms rest k (plainBodyEnd arr (i + 1))
  | otherwise = WideDone (Err (Fault i "expected string key in object"))

-- A key opens at `i`; `e` is what `plainBodyEnd` says of its body.
keyAt : Array Char ->
  Int ->
  Int ->
  List (String, Json) ->
  List Open ->
  Int ->
  Int ->
  ReadStep
keyAt arr i d ms rest k e
  | e >= 0 =
    memberColon
      arr
      (skipWs arr (e + 1))
      d
      (OpenObject ms (subString arr (i + 1) e) :: rest)
      k
  | otherwise = match parseStr arr (i + 1)
    Err why => WideDone (Err why)
    Ok (key, j) =>
      memberColon arr (skipWs arr j) d (OpenObject ms key :: rest) k

memberColon : Array Char -> Int -> Int -> List Open -> Int -> ReadStep
memberColon arr j d open k
  | j >= arrayLength arr = WideDone (Err (Fault j "unterminated object"))
  | arrayGetUnsafe j arr == ':' = valueAt arr (skipWs arr (j + 1)) d open k
  | otherwise = WideDone (Err (Fault j "expected ':' after object key"))

-- A member of the innermost object, which holds `ms`, ended at `i`: another
-- follows, or the object closes.
objectAfter : Array Char ->
  Int ->
  Int ->
  List (String, Json) ->
  List Open ->
  Int ->
  ReadStep
objectAfter arr i d ms rest k
  | i >= arrayLength arr = WideDone (Err (Fault i "unterminated object"))
  | arrayGetUnsafe i arr == ',' = memberAt arr (skipWs arr (i + 1)) d ms rest k
  | arrayGetUnsafe i arr == '}' =
    valueEnds
      arr
      (JObject (arrayFromList (reverseWide ms)))
      (i + 1)
      (d - 1)
      rest
      k
  | otherwise = WideDone (Err (Fault i "expected ',' or '}' in object"))

-- A value that is not an array or an object, starting with `c` at `j`.
parseScalar : Array Char -> Int -> Char -> Result Fault (Json, Int)
parseScalar arr j c
  | c == '"' = do
    (s, k) <- parseStr arr (j + 1)
    Ok (JString s, k)
  | c == 't' = parseLit arr j "true" (JBool True)
  | c == 'f' = parseLit arr j "false" (JBool False)
  | c == 'n' = parseLit arr j "null" JNull
  | c == '-' = parseNumber arr j
  | isDigit c = parseNumber arr j
  | otherwise = Err (Fault j (unexpectedText arr j c))

-- The message for a character at `j` that starts no value. A character with
-- no glyph is named by its code point, so the message shows what was read.
unexpectedChar : Int -> Char -> String
unexpectedChar j c
  | charCode c == byteOrderMark && j == 0 =
    "the text starts with a byte order mark (U+FEFF), which JSON does not allow"
  | charCode c < 32
    || charCode c == 127
    || charCode c == byteOrderMark =
    stringConcat ["unexpected character U+", codePointHex (charCode c)]
  | otherwise = stringConcat ["unexpected character '", charToStr c, "'"]

byteOrderMark : Int
byteOrderMark = 65279

-- A code point below 0x10000 as four uppercase hex digits.
codePointHex : Int -> String
codePointHex code =
  stringConcat
    (map (place => upperHexDigit (code / place % 16)) [4096, 256, 16, 1])

upperHexDigit : Int -> String
upperHexDigit d = stringSlice d (d + 1) "0123456789ABCDEF"

-- # Parsing

{- | The value written in JSON text, or `Err` with a message when the text
   is not valid JSON.

   Whitespace around the value is allowed. Anything after the value is an
   error. Unicode escapes, including surrogate pairs, are decoded; a lone
   surrogate is an error. A number with a leading zero and a string holding
   an unescaped control character (below U+0020) are errors, as in ECMA-404.
   A value nested more than 2048 levels deep in `[` and `{` is an error.
   An integer that does not fit in a `JInt` is an error; it is never rounded
   to a float. A number with a fraction or an exponent that is too large for
   a `Float`, such as `1e400`, is an error too; one too small to tell from
   zero is zero.

   An `Err` starts with the line and the column of the fault, both counted
   from 1, the column in characters. A line ends at a `\n`.

   > parse "[1, 2, 3]"
   Ok [1,2,3]
   > parse "nope"
   Err "line 1, column 1: unexpected word 'nope'"
   > parse "[1,\n 2 3]"
   Err "line 2, column 4: expected ',' or ']' in array" -}
export
parse : String -> Result String Json
parse s =
  let arr = stringToChars s
  parseTop (faultText arr 0 1) arr

-- > parse "null"
-- Ok null
-- > parse "  {\"k\": true}  "
-- Ok {"k":true}
-- > parse "\"a\\u0041b\""
-- Ok "aAb"
-- > parse "\"\\uD834\\uDD1E\""
-- Ok "𝄞"
-- > parse "\"\\uD834\""
-- Err "line 1, column 2: invalid \\u escape"
-- > parse "\"\\uDC00\""
-- Err "line 1, column 2: invalid \\u escape"
-- > parse "1e+5"
-- Ok 100000.0
-- > parse "6.022e+23"
-- Ok 6.022e+23
-- > parse (stringify (JFloat 1000000000000.0))
-- Ok 1e+12
-- > parse "1e+"
-- Err "line 1, column 1: invalid number"
-- > parse "1e"
-- Err "line 1, column 1: invalid number"

-- The value the text holds, or the message for a fault, as `render` writes it.
parseTop : (Fault -> String) -> Array Char -> Result String Json
parseTop render arr = match readValue arr (skipWs arr 0)
  Err fault => Err (render fault)
  Ok (v, j) => ensureEnd render arr (skipWs arr j) v

ensureEnd : (Fault -> String) -> Array Char -> Int -> Json -> Result String Json
ensureEnd render arr j v
  | j >= arrayLength arr = Ok v
  | otherwise = Err (render (Fault j "trailing characters after JSON value"))

-- The message for a fault: the line and column of the character it is about,
-- then what is wrong. `start` is the index in `arr` where the text read begins
-- and `lineNo` its line; the fault's index counts from `start`.
faultText : Array Char -> Int -> Int -> Fault -> String
faultText arr start lineNo (Fault i why) =
  let (line, column) = locate arr start lineNo (start + i)
  stringConcat [
    "line ",
    intToString line,
    ", column ",
    intToString column,
    ": ",
    why,
  ]

-- The line and the column, both from 1, of the character at `target`, which
-- may be one past the last: the walk starts at `from`, the first character of
-- line `lineNo`. Each `\n` starts the next line.
locate : Array Char -> Int -> Int -> Int -> (Int, Int)
locate arr from lineNo target = wideFinish step (go from lineNo from charChunk)
  where
    stop = min target (arrayLength arr)
    step (i, line, lineStart) = go i line lineStart charChunk
    go i line lineStart k
      | i >= stop = WideDone (line, target - lineStart + 1)
      | k == 0 = WideMore (i, line, lineStart)
      | arrayGetUnsafe i arr == '\n' = go (i + 1) (line + 1) (i + 1) (k - 1)
      | otherwise = go (i + 1) line lineStart (k - 1)

-- # Accessors

{- | The value at `key` in a `JObject`, or `None` when the key is absent or
   the value is not an object.

   The lookup scans the members in order.

   > get "b" (jObject [("a", JInt 1), ("b", JInt 2)])
   Some 2
   > get "z" (jObject [("a", JInt 1)])
   None -}
export
get : String -> Json -> Option Json
get key (JObject pairs) = lookupGo key pairs 0 (arrayLength pairs)
get _ _ = None

lookupGo : String -> Array (String, Json) -> Int -> Int -> Option Json
lookupGo key pairs i0 n = wideFinish step (go i0 charChunk)
  where
    step i = go i charChunk
    go i k
      | i >= n = WideDone None
      | k == 0 = WideMore i
      | fst (arrayGetUnsafe i pairs) == key =
        WideDone (Some (snd (arrayGetUnsafe i pairs)))
      | otherwise = go (i + 1) (k - 1)

{- | The element at index `k` of a `JArray`, or `None` when `k` is out of
   range or the value is not an array.

   > at 1 (jArray [JInt 10, JInt 20, JInt 30])
   Some 20
   > at 5 (jArray [JInt 10])
   None -}
export
at : Int -> Json -> Option Json
at k (JArray arr)
  | k >= 0 && k < arrayLength arr = Some (arrayGetUnsafe k arr)
  | otherwise = None
at _ _ = None

-- > at 0 (JInt 1)
-- None

{- | The string inside a `JString`, or `None` for any other value.

   > asString (JString "hi")
   Some "hi"
   > asString (JInt 1)
   None -}
export
asString : Json -> Option String
asString (JString s) = Some s
asString _ = None

{- | The integer inside a `JInt`, or `None` for any other value.

   > asInt (JInt 7)
   Some 7
   > asInt JNull
   None -}
export
asInt : Json -> Option Int
asInt (JInt n) = Some n
asInt _ = None

{- | The float inside a `JFloat`, or `None` for any other value.

   > asFloat (JFloat 1.5)
   Some 1.5
   > asFloat (JInt 1)
   None -}
export
asFloat : Json -> Option Float
asFloat (JFloat f) = Some f
asFloat _ = None

{- | The boolean inside a `JBool`, or `None` for any other value.

   > asBool (JBool True)
   Some True
   > asBool JNull
   None -}
export
asBool : Json -> Option Bool
asBool (JBool b) = Some b
asBool _ = None

{- | The elements of a `JArray`, or `None` for any other value.

   > map arrayLength (asArray (jArray [JInt 1, JInt 2]))
   Some 2
   > asArray (JInt 1)
   None -}
export
asArray : Json -> Option (Array Json)
asArray (JArray a) = Some a
asArray _ = None

-- > map JArray (asArray (jArray [JInt 1, JInt 2])) == Some (jArray [JInt 1, JInt 2])
-- True

{- | The members of a `JObject` as key and value pairs, or `None` for any
   other value.

   > map arrayLength (asObject (jObject [("a", JInt 1)]))
   Some 1
   > asObject (JInt 1)
   None -}
export
asObject : Json -> Option (Array (String, Json))
asObject (JObject pairs) = Some pairs
asObject _ = None

-- > map JObject (asObject (jObject [("a", JInt 1)])) == Some (jObject [("a", JInt 1)])
-- True

-- # Paths and numbers

{- | The float inside a `JFloat` or `JInt`, or `None` for any other value.

   An integer is converted to a float.

   > asNumber (JInt 3)
   Some 3.0
   > asNumber (JFloat 1.5)
   Some 1.5
   > asNumber (JString "3")
   None -}
export
asNumber : Json -> Option Float
asNumber (JInt n) = Some (intToFloat n)
asNumber (JFloat f) = Some f
asNumber _ = None

-- The step as an array index: a non-empty run of digits with no leading zero
-- (`"0"` itself is fine), as RFC 6901 requires.
indexOfStep : String -> Option Int
indexOfStep s =
  let cs = stringToChars s
  let n = arrayLength cs
  if n > 0 && allDigits cs 0 n then
    if n > 1 && arrayGetUnsafe 0 cs == '0' then None else toInt s
  else
    None

allDigits : Array Char -> Int -> Int -> Bool
allDigits cs i0 n = wideFinish step (go i0 charChunk)
  where
    step i = go i charChunk
    go i k
      | i >= n = WideDone True
      | k == 0 = WideMore i
      | isDigit (arrayGetUnsafe i cs) = go (i + 1) (k - 1)
      | otherwise = WideDone False

kindName : Json -> String
kindName JNull = "null"
kindName (JBool _) = "bool"
kindName (JInt _) = "int"
kindName (JFloat _) = "float"
kindName (JString _) = "string"
kindName (JArray _) = "array"
kindName (JObject _) = "object"

-- The failure text for a step, without the "at <path>: " prefix.
stepInto : String -> Json -> Result String Json
stepInto step (JObject pairs) = match lookupGo step pairs 0 (arrayLength pairs)
  Some v => Ok v
  None => Err (stringConcat ["no key ", escapeString step])
stepInto step (JArray arr) = match indexOfStep step
  None => Err (stringConcat ["invalid array index ", escapeString step])
  Some k => indexInto k arr
stepInto _ j =
  Err (stringConcat ["expected object or array, found ", kindName j])

indexInto : Int -> Array Json -> Result String Json
indexInto k arr
  | k < arrayLength arr = Ok (arrayGetUnsafe k arr)
  | otherwise =
    Err
      (stringConcat [
        "index ",
        intToString k,
        " out of range (",
        intToString (arrayLength arr),
        " elements)",
      ])

-- The walked steps (reversed) as the dotted path of an error message. A step
-- that is empty or holds a `.` is quoted, so two different paths never print
-- the same text.
walkedPath : List String -> String
walkedPath [] = "<root>"
walkedPath steps = join "." (map pathStep (reverseWide steps))

pathStep : String -> String
pathStep step
  | step == "" || contains "." step = escapeString step
  | otherwise = step

atPathGo : List String -> List String -> Json -> Result String Json
atPathGo _ [] j = Ok j
atPathGo walked (step :: rest) j = match stepInto step j
  Ok next => atPathGo (step :: walked) rest next
  Err why => Err (stringConcat ["at ", walkedPath walked, ": ", why])

{- | The value reached by following `steps` from the root, or `Err` saying
   which step failed.

   A step means what the node it lands on says: on an object it is a key
   (the first member with that name), on an array it is a decimal index.
   An index has no sign and no leading zero, so `"-1"` and `"01"` are
   errors. An empty path is the value itself.

   The error names the path walked so far, then the failure. A step that is
   empty or contains a `.` is written in quotes in that path.

   > atPath ["a", "items", "1"] (jObject [("a", jObject [("items", jArray [JInt 7, JInt 8])])])
   Ok 8
   > atPath ["a", "items", "5"] (jObject [("a", jObject [("items", jArray [JInt 7])])])
   Err "at a.items: index 5 out of range (1 elements)"
   > atPath ["a", "b"] (jObject [("a", jObject [])])
   Err "at a: no key \"b\""
   > atPath ["a", "b"] (jObject [("a", JString "x")])
   Err "at a: expected object or array, found string"
   > atPath ["a.b", "c"] (jObject [("a.b", jObject [])])
   Err "at \"a.b\": no key \"c\""
   > atPath ["", "c"] (jObject [("", jObject [])])
   Err "at \"\": no key \"c\"" -}
export
atPath : List String -> Json -> Result String Json
atPath steps j = atPathGo [] steps j

-- # Pretty printing

-- A newline and `n * level` spaces.
newlineAt : Int -> Int -> String
newlineAt n level = stringConcat ["\n", repeat (n * level) " "]

-- The text of a value spread over lines, walked as `stringifyInto` walks it.
prettyInto : Int -> Json -> List String -> List String
prettyInto n j acc
  | isNested j = wideFinish (prettyStep n) (prettyOpen n j 1 acc [] itemChunk)
  | otherwise = stringifyInto j acc

-- The state is the pieces so far, the indentation level of the innermost
-- open container's elements, and the open containers.
type PrettyStep = WideStep (List String, Int, List Walk) (List String)

prettyStep : Int -> (List String, Int, List Walk) -> PrettyStep
prettyStep n (acc, level, open) = prettyResume n level acc open itemChunk

-- As `writeResume`; the elements of the innermost open container sit at
-- `level`.
prettyResume : Int -> Int -> List String -> List Walk -> Int -> PrettyStep
prettyResume _ _ acc [] _ = WideDone acc
prettyResume n level acc ((WalkArray arr i) :: rest) k =
  prettyElems n level arr i acc rest k
prettyResume n level acc ((WalkObject pairs i) :: rest) k =
  prettyMembers n level pairs i acc rest k

-- As `writeOpen`, for a value whose elements sit at `level`.
prettyOpen : Int -> Json -> Int -> List String -> List Walk -> Int -> PrettyStep
prettyOpen n (JArray arr) level acc open k =
  prettyElems n level arr 0 ("[" :: acc) open k
prettyOpen n (JObject pairs) level acc open k =
  prettyMembers n level pairs 0 ("{" :: acc) open k
prettyOpen n j level acc open k =
  prettyResume n (level - 1) (stringifyInto j acc) open k

-- As `writeElems`, each element on its own line at `level`.
prettyElems : Int ->
  Int ->
  Array Json ->
  Int ->
  List String ->
  List Walk ->
  Int ->
  PrettyStep
-- Bound: kept top-level: a where-local go on json's nesting path measured shallower on the Wasm target.
-- lint-disable-next-line rule-threaded-invariant
prettyElems n level arr i acc open k
  | k == 0 = WideMore (acc, level, WalkArray arr i :: open)
  | i >= arrayLength arr =
    prettyResume
      n
      (level - 1)
      ("]" :: newlineAt n (level - 1) :: acc)
      open
      (k - 1)
  | isNested (arrayGetUnsafe i arr) =
    prettyOpen
      n
      (arrayGetUnsafe i arr)
      (level + 1)
      (elemHead n level i acc)
      (WalkArray arr (i + 1) :: open)
      (k - 1)
  | otherwise =
    let next = stringifyInto (arrayGetUnsafe i arr) (elemHead n level i acc)
    prettyElems n level arr (i + 1) next open (k - 1)

-- The pieces ahead of an element: the separator and the indentation.
elemHead : Int -> Int -> Int -> List String -> List String
elemHead n level i acc =
  newlineAt n level :: (if i == 0 then acc else "," :: acc)

-- As `writeMembers`, each member on its own line at `level`.
prettyMembers : Int ->
  Int ->
  Array (String, Json) ->
  Int ->
  List String ->
  List Walk ->
  Int ->
  PrettyStep
-- Bound: kept top-level: a where-local go on json's nesting path measured shallower on the Wasm target.
-- lint-disable-next-line rule-threaded-invariant
prettyMembers n level pairs i acc open k
  | k == 0 = WideMore (acc, level, WalkObject pairs i :: open)
  | i >= arrayLength pairs =
    prettyResume
      n
      (level - 1)
      ("}" :: newlineAt n (level - 1) :: acc)
      open
      (k - 1)
  | otherwise =
    let p = arrayGetUnsafe i pairs
    let keyed = memberHead n level (fst p) i acc
    if isNested (snd p) then
      prettyOpen
        n
        (snd p)
        (level + 1)
        keyed
        (WalkObject pairs (i + 1) :: open)
        (k - 1)
    else
      prettyMembers
        n
        level
        pairs
        (i + 1)
        (stringifyInto (snd p) keyed)
        open
        (k - 1)

-- The pieces ahead of a member's value: the separator, the indented key and `: `.
memberHead : Int -> Int -> String -> Int -> List String -> List String
memberHead n level key i acc =
  ": "
    :: escapeString key
    :: newlineAt n level
    :: (if i == 0 then acc else "," :: acc)

{- | The value as JSON text spread over lines, indented `n` spaces per level.

   Members keep their stored order, `": "` separates a key from its value,
   and empty arrays and objects stay on one line. The text has no trailing
   newline. An `n` of 0 still breaks lines, with no indentation. A non-finite
   float comes back as null, since JSON has no number for it. A float of
   magnitude `1e12` up to but not including `1e16` prints in exponent form
   (`1e+12`, `1.5e+13`) where Python prints `1000000000000.0`; `123456789012.0`
   and `999999999999.0` stay plain.

   > pretty 2 (jObject [("a", jArray [JInt 1, JInt 2]), ("b", jObject [])])
   "{\n  \"a\": [\n    1,\n    2\n  ],\n  \"b\": {}\n}" -}
export
pretty : Int -> Json -> String
pretty n j = stringConcat (reverseWide (prettyInto (max 0 n) j []))

-- # Lines of JSON

-- The index of the first `\n` at or after `i`, or the array length. At most
-- `k` characters are passed; `charChunk` passed says the line may go on.
lineEndUpTo : Array Char -> Int -> Int -> Int
lineEndUpTo arr i k
  | i >= arrayLength arr || arrayGetUnsafe i arr == '\n' = i
  | k == 0 = i
  | otherwise = lineEndUpTo arr (i + 1) (k - 1)

lineEnd : Array Char -> Int -> Int
lineEnd arr i = wideScan (lineEndUpTo arr) i

blankBetween : Array Char -> Int -> Int -> Bool
blankBetween arr i e = skipWsLimit arr i e >= e

parseLinesGo : Array Char ->
  Int ->
  Int ->
  List (Result String Json) ->
  Int ->
  LineStep
parseLinesGo arr start lineNo acc k
  | start > arrayLength arr = WideDone acc
  | k == 0 = WideMore (start, lineNo, acc)
  | otherwise =
    let e = lineEnd arr start
    let next = parseLinesGo arr (e + 1) (lineNo + 1)
    if blankBetween arr start e then
      next acc (k - 1)
    else
      next
        (parseTop (faultText arr start lineNo) (sliceChars arr start e) :: acc)
        (k - 1)

parseLinesStep : Array Char -> (Int, Int, List (Result String Json)) -> LineStep
parseLinesStep arr (start, lineNo, acc) =
  parseLinesGo arr start lineNo acc itemChunk

sliceChars : Array Char -> Int -> Int -> Array Char
sliceChars arr start end =
  if end <= start then
    [||]
  else
    let out = arrayMake (end - start) ' '
    arrayBlit arr start out 0 (end - start)
    out

{- | One result per non-blank line of `s`, in order: the value on that line,
   or `Err` with the line number (counting from 1, blank lines included).
   An `Err` starts with the line and the column of the fault, as in `parse`.

   A line ending `\r\n` is read like one ending `\n`. A last line cut short
   gives an `Err`, not a missing row. A line with `[` and `{` nested more than
   2048 levels deep gives an `Err`.

   > parseLines "{\"a\": 1}\n\n[2,\n"
   [Ok {"a":1}, Err "line 3, column 4: unexpected end of input"] -}
export
parseLines : String -> List (Result String Json)
parseLines s =
  let arr = stringToChars s
  reverseWide
    (wideFinish (parseLinesStep arr) (parseLinesGo arr 0 1 [] itemChunk))

{- | The values as compact JSON, each followed by a newline. The empty list
   gives `""`. `parseLines` reads the text back.

   > stringifyLines [JInt 1, jArray [JNull]]
   "1\n[null]\n" -}
export
stringifyLines : List Json -> String
stringifyLines js =
  stringifyLinesGo js [] itemChunk
    |> wideFinish stringifyLinesStep
    |> reverseWide
    |> stringConcat

stringifyLinesStep : (List Json, List String) ->
  WideStep (List Json, List String) (List String)
stringifyLinesStep (js, acc) = stringifyLinesGo js acc itemChunk

-- The lines' pieces ahead of `acc`, last first.
stringifyLinesGo : List Json ->
  List String ->
  Int ->
  WideStep (List Json, List String) (List String)
stringifyLinesGo js acc k
  | k == 0 = WideMore (js, acc)
  | otherwise = match js
    [] => WideDone acc
    j :: rest => stringifyLinesGo rest ("\n" :: stringify j :: acc) (k - 1)

-- ── Instances ───────────────────────────────────────────────────────────

-- Two arrays or objects of one length are equal, walked as `stringifyInto`
-- walks a value: the pairs of containers still open are a list. A pair of
-- elements that holds no bracket compares with `eq` directly.
data EqWalk =
  | EqArrays (Array Json) (Array Json) Int
  | EqObjects (Array (String, Json)) (Array (String, Json)) Int

type EqStep = WideStep (List EqWalk) Bool

arrEqJson : Array Json -> Array Json -> Bool
arrEqJson a b = wideFinish eqStep (eqElems a b 0 [] itemChunk)

objEqJson : Array (String, Json) -> Array (String, Json) -> Bool
objEqJson a b = wideFinish eqStep (eqMembers a b 0 [] itemChunk)

eqStep : List EqWalk -> EqStep
eqStep open = eqResume open itemChunk

eqResume : List EqWalk -> Int -> EqStep
eqResume [] _ = WideDone True
eqResume ((EqArrays a b i) :: rest) k = eqElems a b i rest k
eqResume ((EqObjects a b i) :: rest) k = eqMembers a b i rest k

-- The elements of `a` and `b` from `i`, inside the pairs of `open`.
eqElems : Array Json -> Array Json -> Int -> List EqWalk -> Int -> EqStep
-- Bound: kept top-level: a where-local go on json's nesting path measured shallower on the Wasm target.
-- lint-disable-next-line rule-threaded-invariant
eqElems a b i open k
  | k == 0 = WideMore (EqArrays a b i :: open)
  | i >= arrayLength a = eqResume open (k - 1)
  | isNested (arrayGetUnsafe i a) =
    eqOpen
      (arrayGetUnsafe i a)
      (arrayGetUnsafe i b)
      (EqArrays a b (i + 1) :: open)
      (k - 1)
  | eq (arrayGetUnsafe i a) (arrayGetUnsafe i b) =
    eqElems a b (i + 1) open (k - 1)
  | otherwise = WideDone False

-- The members of `a` and `b` from `i`, inside the pairs of `open`.
eqMembers : Array (String, Json) ->
  Array (String, Json) ->
  Int ->
  List EqWalk ->
  Int ->
  EqStep
-- Bound: kept top-level: a where-local go on json's nesting path measured shallower on the Wasm target.
-- lint-disable-next-line rule-threaded-invariant
eqMembers a b i open k
  | k == 0 = WideMore (EqObjects a b i :: open)
  | i >= arrayLength a = eqResume open (k - 1)
  | otherwise =
    let pa = arrayGetUnsafe i a
    let pb = arrayGetUnsafe i b
    if fst pa /= fst pb then
      WideDone False
    else if isNested (snd pa) then
      eqOpen (snd pa) (snd pb) (EqObjects a b (i + 1) :: open) (k - 1)
    else if eq (snd pa) (snd pb) then
      eqMembers a b (i + 1) open (k - 1)
    else
      WideDone False

-- Two values, the first opening a bracket: equal so far when the second is
-- the same kind of container with as many elements.
eqOpen : Json -> Json -> List EqWalk -> Int -> EqStep
eqOpen (JArray a) (JArray b) open k =
  if arrayLength a == arrayLength b then
    eqElems a b 0 open k
  else
    WideDone False
eqOpen (JObject a) (JObject b) open k =
  if arrayLength a == arrayLength b then
    eqMembers a b 0 open k
  else
    WideDone False
eqOpen _ _ _ _ = WideDone False

{- | Values are equal when they have the same structure. Objects compare
   member by member in order, so the same members in a different order are
   not equal.

   > eq (parse "[1, 2]") (Ok (jArray [JInt 1, JInt 2]))
   True -}
export impl Eq Json where
  eq JNull JNull = True
  eq (JBool a) (JBool b) = a == b
  eq (JInt a) (JInt b) = a == b
  eq (JFloat a) (JFloat b) = a == b
  eq (JString a) (JString b) = a == b
  eq (JArray a) (JArray b) = arrayLength a == arrayLength b && arrEqJson a b
  eq (JObject a) (JObject b) = arrayLength a == arrayLength b && objEqJson a b
  eq _ _ = False

-- | `debug` renders a value as compact JSON text, the same as `stringify`.
export impl Debug Json where
  debug j = stringify j

-- | `display` renders a value as compact JSON text, the same as `stringify`.
export impl Display Json where
  display j = stringify j

-- ── Property tests ───────────────────────────────────────────────────────
-- `parse` is a left inverse of `stringify` for every value `stringify` emits.
-- (`Json` has no `Arbitrary` instance, so each prop builds representative
-- values from generated `Int`/`String`/`Bool` inputs.)  A generative float
-- round-trip is intentionally omitted: `floatToString`/`stringToFloat` lose
-- subnormal floats (e.g. 1.7e-311), which is a number-formatting limitation,
-- not a JSON bug — fixed-float round-tripping is covered by the `1000.0` and
-- `1.5` doctests instead.

prop "parse-then-stringify round-trips a JInt" (n : Int) =
  parse (stringify (JInt n)) == Ok (JInt n)

prop "parse-then-stringify round-trips a JString (exercises escaping)" (s : String) =
  parse (stringify (JString s)) == Ok (JString s)

prop "parse-then-stringify round-trips a JBool" (b : Bool) =
  parse (stringify (JBool b)) == Ok (JBool b)

prop "parse-then-stringify round-trips an int JArray" (xs : List Int) =
  let j = jArray (map JInt xs)
  parse (stringify j) == Ok j

prop "parse-then-stringify round-trips a JObject" (xs : List Int) =
  let j = jObject (map (n => (intToString n, JInt n)) xs)
  parse (stringify j) == Ok j

prop "asInt (JInt n) == Some n" (n : Int) = asInt (JInt n) == Some n
prop "asString (JString s) == Some s" (s : String) =
  asString (JString s) == Some s
prop "asBool (JBool b) == Some b" (b : Bool) = asBool (JBool b) == Some b
prop "asFloat (JFloat f) == Some f" (f : Float) = asFloat (JFloat f) == Some f

prop "asArray recovers a built JArray" (xs : List Int) =
  let arr = map JInt xs
  map JArray (asArray (jArray arr)) == Some (jArray arr)

-- LAW: `asObject` is the exact left inverse of `jObject`, so re-wrapping the
-- recovered pairs must reproduce the original value; and it must reject every
-- other variant (partial-downcast law shared by the whole `asX` family).
prop "asObject recovers a built JObject" (xs : List Int) =
  let j = jObject (map (n => (intToString n, JInt n)) xs)
  map JObject (asObject j) == Some j

prop "asObject rejects every non-object variant" (n : Int) =
  asObject (JInt n) == None
    && asObject JNull == None
    && asObject (JString (intToString n)) == None
    && asObject (jArray [JInt n]) == None

prop "at k recovers the k-th element of a JArray" (n : Int) =
  let k = if n < 0 then 0 - n else n
  at k (jArray (map JInt [0..=k])) == Some (JInt k)

prop "get finds an inserted key" (k : Int) (v : Int) =
  get (intToString k) (jObject [(intToString k, JInt v)]) == Some (JInt v)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("core") ((mem "Ordering" true) (mem "Debug" false) (mem "Display" false) (mem "Option" false) (mem "Result" false) (mem "map" false))))
(DUse false (UseName ("array")))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "isAlphaAscii" false) (mem "isDigit" false) (mem "join" false) (mem "repeat" false) (mem "toInt" false))))
(DData Public "Json" () ((variant "JNull" (ConPos)) (variant "JBool" (ConPos (TyCon "Bool"))) (variant "JInt" (ConPos (TyCon "Int"))) (variant "JFloat" (ConPos (TyCon "Float"))) (variant "JString" (ConPos (TyCon "String"))) (variant "JArray" (ConPos (TyApp (TyCon "Array") (TyCon "Json")))) (variant "JObject" (ConPos (TyApp (TyCon "Array") (TyTuple (TyCon "String") (TyCon "Json")))))) ())
(DTypeSig true "jArray" (TyFun (TyApp (TyCon "List") (TyCon "Json")) (TyCon "Json")))
(DFunDef false "jArray" ((PVar "xs")) (EApp (EVar "JArray") (EApp (EVar "arrayFromList") (EVar "xs"))))
(DTypeSig true "jObject" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyCon "Json")))
(DFunDef false "jObject" ((PVar "xs")) (EApp (EVar "JObject") (EApp (EVar "arrayFromList") (EVar "xs"))))
(DTypeSig false "charOfCode" (TyFun (TyCon "Int") (TyCon "Char")))
(DFunDef false "charOfCode" ((PVar "k")) (EApp (EApp (EVar "optionOr") (ELit (LChar " "))) (EApp (EVar "charFromCode") (EVar "k"))))
(DData Private "WideStep" ("s" "r") ((variant "WideMore" (ConPos (TyVar "s"))) (variant "WideDone" (ConPos (TyVar "r")))) ())
(DTypeSig false "charChunk" (TyCon "Int"))
(DFunDef false "charChunk" () (ELit (LInt 256)))
(DTypeSig false "itemChunk" (TyCon "Int"))
(DFunDef false "itemChunk" () (ELit (LInt 32)))
(DTypeAlias false "PieceStep" () (TyApp (TyApp (TyCon "WideStep") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyCon "String"))))
(DTypeAlias false "StrStep" () (TyApp (TyApp (TyCon "WideStep") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyApp (TyCon "Result") (TyCon "Fault")) (TyTuple (TyCon "String") (TyCon "Int")))))
(DTypeAlias false "LineStep" () (TyApp (TyApp (TyCon "WideStep") (TyTuple (TyCon "Int") (TyCon "Int") (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json"))))) (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json")))))
(DTypeSig false "wideFinish" (TyFun (TyFun (TyVar "s") (TyApp (TyApp (TyCon "WideStep") (TyVar "s")) (TyVar "r"))) (TyFun (TyApp (TyApp (TyCon "WideStep") (TyVar "s")) (TyVar "r")) (TyVar "r"))))
(DFunDef false "wideFinish" ((PVar "step") (PVar "first")) (EApp (EApp (EApp (EVar "wideOuter") (EVar "step")) (ELit (LInt 0))) (EVar "first")))
(DTypeSig false "wideOuter" (TyFun (TyFun (TyVar "s") (TyApp (TyApp (TyCon "WideStep") (TyVar "s")) (TyVar "r"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "WideStep") (TyVar "s")) (TyVar "r")) (TyVar "r")))))
(DFunDef false "wideOuter" (PWild PWild (PCon "WideDone" (PVar "r"))) (EVar "r"))
(DFunDef false "wideOuter" ((PVar "step") (PVar "k") (PCon "WideMore" (PVar "s"))) (EApp (EApp (EApp (EVar "wideOuter") (EVar "step")) (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EApp (EApp (EApp (EVar "wideBurst") (EVar "step")) (EVar "k")) (EVar "s"))))
(DTypeSig false "wideBurst" (TyFun (TyFun (TyVar "s") (TyApp (TyApp (TyCon "WideStep") (TyVar "s")) (TyVar "r"))) (TyFun (TyCon "Int") (TyFun (TyVar "s") (TyApp (TyApp (TyCon "WideStep") (TyVar "s")) (TyVar "r"))))))
(DFunDef false "wideBurst" ((PVar "step") (PVar "k") (PVar "s")) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 0))) (EApp (EVar "step") (EVar "s")) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EVar "wideBurst") (EVar "step")) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EVar "s")) (arm (PCon "WideDone" (PVar "r")) () (EApp (EVar "WideDone") (EVar "r"))) (arm (PCon "WideMore" (PVar "s1")) () (EApp (EApp (EApp (EVar "wideBurst") (EVar "step")) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EVar "s1")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "wideScan" (TyFun (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "wideScan" ((PVar "up") (PVar "i")) (EBlock (DoLet false false (PVar "j") (EApp (EApp (EVar "up") (EVar "i")) (EVar "charChunk"))) (DoExpr (EIf (EBinOp "==" (EBinOp "-" (EVar "j") (EVar "i")) (EVar "charChunk")) (EApp (EApp (EVar "wideFinish") (EApp (EVar "wideScanStep") (EVar "up"))) (EApp (EVar "WideMore") (EVar "j"))) (EVar "j")))))
(DTypeSig false "wideScanStep" (TyFun (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "WideStep") (TyCon "Int")) (TyCon "Int")))))
(DFunDef false "wideScanStep" ((PVar "up") (PVar "i")) (EBlock (DoLet false false (PVar "j") (EApp (EApp (EVar "up") (EVar "i")) (EVar "charChunk"))) (DoExpr (EIf (EBinOp "==" (EBinOp "-" (EVar "j") (EVar "i")) (EVar "charChunk")) (EApp (EVar "WideMore") (EVar "j")) (EApp (EVar "WideDone") (EVar "j"))))))
(DTypeSig false "reverseWide" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "reverseWide" ((PVar "xs")) (EApp (EApp (EVar "wideFinish") (EVar "reverseStep")) (EApp (EApp (EApp (EVar "reverseUpTo") (EVar "xs")) (EListLit)) (EVar "charChunk"))))
(DTypeSig false "reverseStep" (TyFun (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))) (TyApp (TyApp (TyCon "WideStep") (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "reverseStep" ((PTuple (PVar "xs") (PVar "acc"))) (EApp (EApp (EApp (EVar "reverseUpTo") (EVar "xs")) (EVar "acc")) (EVar "charChunk")))
(DTypeSig false "reverseUpTo" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "WideStep") (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))) (TyApp (TyCon "List") (TyVar "a")))))))
(DFunDef false "reverseUpTo" ((PVar "xs") (PVar "acc") (PVar "k")) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 0))) (EApp (EVar "WideMore") (ETuple (EVar "xs") (EVar "acc"))) (EIf (EVar "otherwise") (EMatch (EVar "xs") (arm (PList) () (EApp (EVar "WideDone") (EVar "acc"))) (arm (PCons (PVar "y") (PVar "ys")) () (EApp (EApp (EApp (EVar "reverseUpTo") (EVar "ys")) (EBinOp "::" (EVar "y") (EVar "acc"))) (EBinOp "-" (EVar "k") (ELit (LInt 1)))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "renderFloat" (TyFun (TyCon "Float") (TyCon "String")))
(DFunDef false "renderFloat" ((PVar "f")) (EIf (EBinOp "==" (EBinOp "-" (EVar "f") (EVar "f")) (ELit (LFloat 0.0))) (EApp (EVar "fixTrailingDot") (EApp (EVar "floatToString") (EVar "f"))) (EIf (EVar "otherwise") (ELit (LString "null")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "fixTrailingDot" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "fixTrailingDot" ((PVar "s")) (EApp (EApp (EVar "fixTrailingDotGo") (EVar "s")) (EApp (EVar "stringToChars") (EVar "s"))))
(DTypeSig false "fixTrailingDotGo" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyCon "String"))))
(DFunDef false "fixTrailingDotGo" ((PVar "s") (PVar "arr")) (EIf (EBinOp "&&" (EBinOp ">" (EApp (EVar "arrayLength") (EVar "arr")) (ELit (LInt 0))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EApp (EVar "arrayLength") (EVar "arr")) (ELit (LInt 1)))) (EVar "arr")) (ELit (LChar ".")))) (EApp (EVar "stringConcat") (EListLit (EVar "s") (ELit (LString "0")))) (EIf (EVar "otherwise") (EVar "s") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "hexDigit" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "hexDigit" ((PVar "d")) (EApp (EApp (EApp (EVar "stringSlice") (EVar "d")) (EBinOp "+" (EVar "d") (ELit (LInt 1)))) (ELit (LString "0123456789abcdef"))))
(DTypeSig false "unicodeEscape" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "unicodeEscape" ((PVar "code")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "\\u00")) (EApp (EVar "hexDigit") (EBinOp "/" (EVar "code") (ELit (LInt 16)))) (EApp (EVar "hexDigit") (EBinOp "%" (EVar "code") (ELit (LInt 16)))))))
(DTypeSig false "escapeChar" (TyFun (TyCon "Char") (TyCon "String")))
(DFunDef false "escapeChar" ((PVar "c")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\""))) (ELit (LString "\\\"")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\\"))) (ELit (LString "\\\\")) (EIf (EBinOp "==" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 8))) (ELit (LString "\\b")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\t"))) (ELit (LString "\\t")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\n"))) (ELit (LString "\\n")) (EIf (EBinOp "==" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 12))) (ELit (LString "\\f")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\r"))) (ELit (LString "\\r")) (EIf (EBinOp "<" (EVar "c") (ELit (LChar " "))) (EApp (EVar "unicodeEscape") (EApp (EVar "charCode") (EVar "c"))) (EIf (EVar "otherwise") (EApp (EVar "charToStr") (EVar "c")) (EApp (EVar "$fallthrough") (ELit LUnit))))))))))))
(DTypeSig false "escapeGo" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyCon "PieceStep"))))))
(DFunDef false "escapeGo" ((PVar "arr") (PVar "i") (PVar "acc") (PVar "k")) (EIf (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EApp (EVar "WideDone") (EVar "acc")) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 0))) (EApp (EVar "WideMore") (ETuple (EVar "i") (EVar "acc"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "escapeGo") (EVar "arr")) (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EBinOp "::" (EApp (EVar "escapeChar") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (EVar "acc"))) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "escapeStep" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))) (TyCon "PieceStep"))))
(DFunDef false "escapeStep" ((PVar "arr") (PTuple (PVar "i") (PVar "acc"))) (EApp (EApp (EApp (EApp (EVar "escapeGo") (EVar "arr")) (EVar "i")) (EVar "acc")) (EVar "charChunk")))
(DTypeSig false "escapeString" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "escapeString" ((PVar "s")) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "stringToChars") (EVar "s"))) (DoLet false false (PVar "pieces") (EApp (EApp (EVar "wideFinish") (EApp (EVar "escapeStep") (EVar "arr"))) (EApp (EApp (EApp (EApp (EVar "escapeGo") (EVar "arr")) (EBinOp "-" (EApp (EVar "arrayLength") (EVar "arr")) (ELit (LInt 1)))) (EListLit (ELit (LString "\"")))) (EVar "charChunk")))) (DoExpr (EApp (EVar "stringConcat") (EBinOp "::" (ELit (LString "\"")) (EVar "pieces"))))))
(DData Private "Walk" () ((variant "WalkArray" (ConPos (TyApp (TyCon "Array") (TyCon "Json")) (TyCon "Int"))) (variant "WalkObject" (ConPos (TyApp (TyCon "Array") (TyTuple (TyCon "String") (TyCon "Json"))) (TyCon "Int")))) ())
(DTypeAlias false "WriteStep" () (TyApp (TyApp (TyCon "WideStep") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Walk")))) (TyApp (TyCon "List") (TyCon "String"))))
(DTypeSig false "stringifyInto" (TyFun (TyCon "Json") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "stringifyInto" ((PCon "JNull") (PVar "acc")) (EBinOp "::" (ELit (LString "null")) (EVar "acc")))
(DFunDef false "stringifyInto" ((PCon "JBool" (PCon "True")) (PVar "acc")) (EBinOp "::" (ELit (LString "true")) (EVar "acc")))
(DFunDef false "stringifyInto" ((PCon "JBool" (PCon "False")) (PVar "acc")) (EBinOp "::" (ELit (LString "false")) (EVar "acc")))
(DFunDef false "stringifyInto" ((PCon "JInt" (PVar "n")) (PVar "acc")) (EBinOp "::" (EApp (EVar "intToString") (EVar "n")) (EVar "acc")))
(DFunDef false "stringifyInto" ((PCon "JFloat" (PVar "f")) (PVar "acc")) (EBinOp "::" (EApp (EVar "renderFloat") (EVar "f")) (EVar "acc")))
(DFunDef false "stringifyInto" ((PCon "JString" (PVar "s")) (PVar "acc")) (EBinOp "::" (EApp (EVar "escapeString") (EVar "s")) (EVar "acc")))
(DFunDef false "stringifyInto" ((PCon "JArray" (PVar "arr")) (PVar "acc")) (EIf (EBinOp "==" (EApp (EVar "arrayLength") (EVar "arr")) (ELit (LInt 0))) (EBinOp "::" (ELit (LString "[]")) (EVar "acc")) (EIf (EVar "otherwise") (EApp (EApp (EVar "wideFinish") (EVar "writeStep")) (EApp (EApp (EApp (EApp (EApp (EVar "writeElems") (EVar "arr")) (ELit (LInt 0))) (EBinOp "::" (ELit (LString "[")) (EVar "acc"))) (EListLit)) (EVar "itemChunk"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "stringifyInto" ((PCon "JObject" (PVar "pairs")) (PVar "acc")) (EIf (EBinOp "==" (EApp (EVar "arrayLength") (EVar "pairs")) (ELit (LInt 0))) (EBinOp "::" (ELit (LString "{}")) (EVar "acc")) (EIf (EVar "otherwise") (EApp (EApp (EVar "wideFinish") (EVar "writeStep")) (EApp (EApp (EApp (EApp (EApp (EVar "writeMembers") (EVar "pairs")) (ELit (LInt 0))) (EBinOp "::" (ELit (LString "{")) (EVar "acc"))) (EListLit)) (EVar "itemChunk"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "writeStep" (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Walk"))) (TyCon "WriteStep")))
(DFunDef false "writeStep" ((PTuple (PVar "acc") (PVar "open"))) (EApp (EApp (EApp (EVar "writeResume") (EVar "acc")) (EVar "open")) (EVar "itemChunk")))
(DTypeSig false "writeResume" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Walk")) (TyFun (TyCon "Int") (TyCon "WriteStep")))))
(DFunDef false "writeResume" ((PVar "acc") (PList) PWild) (EApp (EVar "WideDone") (EVar "acc")))
(DFunDef false "writeResume" ((PVar "acc") (PCons (PCon "WalkArray" (PVar "arr") (PVar "i")) (PVar "rest")) (PVar "k")) (EApp (EApp (EApp (EApp (EApp (EVar "writeElems") (EVar "arr")) (EVar "i")) (EVar "acc")) (EVar "rest")) (EVar "k")))
(DFunDef false "writeResume" ((PVar "acc") (PCons (PCon "WalkObject" (PVar "pairs") (PVar "i")) (PVar "rest")) (PVar "k")) (EApp (EApp (EApp (EApp (EApp (EVar "writeMembers") (EVar "pairs")) (EVar "i")) (EVar "acc")) (EVar "rest")) (EVar "k")))
(DTypeSig false "isNested" (TyFun (TyCon "Json") (TyCon "Bool")))
(DFunDef false "isNested" ((PCon "JArray" (PVar "arr"))) (EBinOp ">" (EApp (EVar "arrayLength") (EVar "arr")) (ELit (LInt 0))))
(DFunDef false "isNested" ((PCon "JObject" (PVar "pairs"))) (EBinOp ">" (EApp (EVar "arrayLength") (EVar "pairs")) (ELit (LInt 0))))
(DFunDef false "isNested" (PWild) (EVar "False"))
(DTypeSig false "commaBefore" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "commaBefore" ((PVar "i") (PVar "acc")) (EIf (EBinOp "==" (EVar "i") (ELit (LInt 0))) (EVar "acc") (EBinOp "::" (ELit (LString ",")) (EVar "acc"))))
(DTypeSig false "writeElems" (TyFun (TyApp (TyCon "Array") (TyCon "Json")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Walk")) (TyFun (TyCon "Int") (TyCon "WriteStep")))))))
(DFunDef false "writeElems" ((PVar "arr") (PVar "i") (PVar "acc") (PVar "open") (PVar "k")) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 0))) (EApp (EVar "WideMore") (ETuple (EVar "acc") (EBinOp "::" (EApp (EApp (EVar "WalkArray") (EVar "arr")) (EVar "i")) (EVar "open")))) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EApp (EApp (EVar "writeResume") (EBinOp "::" (ELit (LString "]")) (EVar "acc"))) (EVar "open")) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EIf (EApp (EVar "isNested") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (EApp (EApp (EApp (EApp (EVar "writeOpen") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (EApp (EApp (EVar "commaBefore") (EVar "i")) (EVar "acc"))) (EBinOp "::" (EApp (EApp (EVar "WalkArray") (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "open"))) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EVar "writeElems") (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EApp (EVar "stringifyInto") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (EApp (EApp (EVar "commaBefore") (EVar "i")) (EVar "acc")))) (EVar "open")) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "writeMembers" (TyFun (TyApp (TyCon "Array") (TyTuple (TyCon "String") (TyCon "Json"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Walk")) (TyFun (TyCon "Int") (TyCon "WriteStep")))))))
(DFunDef false "writeMembers" ((PVar "pairs") (PVar "i") (PVar "acc") (PVar "open") (PVar "k")) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 0))) (EApp (EVar "WideMore") (ETuple (EVar "acc") (EBinOp "::" (EApp (EApp (EVar "WalkObject") (EVar "pairs")) (EVar "i")) (EVar "open")))) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "pairs"))) (EApp (EApp (EApp (EVar "writeResume") (EBinOp "::" (ELit (LString "}")) (EVar "acc"))) (EVar "open")) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "p") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "pairs"))) (DoLet false false (PVar "keyed") (EApp (EApp (EVar "memberKey") (EApp (EVar "fst") (EVar "p"))) (EApp (EApp (EVar "commaBefore") (EVar "i")) (EVar "acc")))) (DoExpr (EIf (EApp (EVar "isNested") (EApp (EVar "snd") (EVar "p"))) (EApp (EApp (EApp (EApp (EVar "writeOpen") (EApp (EVar "snd") (EVar "p"))) (EVar "keyed")) (EBinOp "::" (EApp (EApp (EVar "WalkObject") (EVar "pairs")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "open"))) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EApp (EApp (EApp (EApp (EApp (EVar "writeMembers") (EVar "pairs")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EApp (EVar "stringifyInto") (EApp (EVar "snd") (EVar "p"))) (EVar "keyed"))) (EVar "open")) (EBinOp "-" (EVar "k") (ELit (LInt 1))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "writeOpen" (TyFun (TyCon "Json") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Walk")) (TyFun (TyCon "Int") (TyCon "WriteStep"))))))
(DFunDef false "writeOpen" ((PCon "JArray" (PVar "arr")) (PVar "acc") (PVar "open") (PVar "k")) (EApp (EApp (EApp (EApp (EApp (EVar "writeElems") (EVar "arr")) (ELit (LInt 0))) (EBinOp "::" (ELit (LString "[")) (EVar "acc"))) (EVar "open")) (EVar "k")))
(DFunDef false "writeOpen" ((PCon "JObject" (PVar "pairs")) (PVar "acc") (PVar "open") (PVar "k")) (EApp (EApp (EApp (EApp (EApp (EVar "writeMembers") (EVar "pairs")) (ELit (LInt 0))) (EBinOp "::" (ELit (LString "{")) (EVar "acc"))) (EVar "open")) (EVar "k")))
(DFunDef false "writeOpen" ((PVar "j") (PVar "acc") (PVar "open") (PVar "k")) (EApp (EApp (EApp (EVar "writeResume") (EApp (EApp (EVar "stringifyInto") (EVar "j")) (EVar "acc"))) (EVar "open")) (EVar "k")))
(DTypeSig false "memberKey" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "memberKey" ((PVar "key") (PVar "acc")) (EBinOp "::" (ELit (LString ":")) (EBinOp "::" (EApp (EVar "escapeString") (EVar "key")) (EVar "acc"))))
(DTypeSig true "stringify" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "stringify" ((PVar "j")) (EApp (EVar "stringConcat") (EApp (EVar "reverseWide") (EApp (EApp (EVar "stringifyInto") (EVar "j")) (EListLit)))))
(DTypeSig false "maxNesting" (TyCon "Int"))
(DFunDef false "maxNesting" () (ELit (LInt 2048)))
(DTypeSig false "nestingMessage" (TyCon "String"))
(DFunDef false "nestingMessage" () (EApp (EVar "stringConcat") (EListLit (ELit (LString "nesting deeper than ")) (EApp (EVar "intToString") (EVar "maxNesting")) (ELit (LString " levels")))))
(DTypeSig false "isWs" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isWs" ((PVar "c")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 32))) (EBinOp "==" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 9)))) (EBinOp "==" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 10)))) (EBinOp "==" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 13)))))
(DTypeSig false "skipWsUpTo" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "skipWsUpTo" ((PVar "arr") (PVar "lim") (PVar "i0") (PVar "k0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "k")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EVar "k") (ELit (LInt 0))) (EBinOp "<" (EVar "i") (EVar "lim"))) (EApp (EVar "isWs") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "i") (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "k0"))))
(DTypeSig false "skipWsLimit" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "skipWsLimit" ((PVar "arr") (PVar "i") (PVar "lim")) (EApp (EApp (EVar "wideScan") (EApp (EApp (EVar "skipWsUpTo") (EVar "arr")) (EVar "lim"))) (EVar "i")))
(DTypeSig false "skipWs" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "skipWs" ((PVar "arr") (PVar "i")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "arr"))) (DoExpr (EIf (EBinOp "||" (EBinOp ">=" (EVar "i") (EVar "n")) (EApp (EVar "not") (EApp (EVar "isWs") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))))) (EVar "i") (EIf (EBinOp "||" (EBinOp ">=" (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EVar "n")) (EApp (EVar "not") (EApp (EVar "isWs") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "arr"))))) (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EApp (EApp (EApp (EVar "skipWsLimit") (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EVar "n")))))))
(DData Private "Fault" () ((variant "Fault" (ConPos (TyCon "Int") (TyCon "String")))) ())
(DTypeSig false "parseStr" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "Fault")) (TyTuple (TyCon "String") (TyCon "Int"))))))
(DFunDef false "parseStr" ((PVar "arr") (PVar "i")) (EApp (EApp (EVar "wideFinish") (EApp (EVar "parseStrStep") (EVar "arr"))) (EApp (EApp (EApp (EApp (EVar "parseStrGo") (EVar "arr")) (EVar "i")) (EListLit)) (EVar "charChunk"))))
(DTypeSig false "parseStrStep" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))) (TyCon "StrStep"))))
(DFunDef false "parseStrStep" ((PVar "arr") (PTuple (PVar "i") (PVar "acc"))) (EApp (EApp (EApp (EApp (EVar "parseStrGo") (EVar "arr")) (EVar "i")) (EVar "acc")) (EVar "charChunk")))
(DTypeSig false "parseStrGo" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyCon "StrStep"))))))
(DFunDef false "parseStrGo" ((PVar "arr") (PVar "i") (PVar "acc") (PVar "k")) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 0))) (EApp (EVar "WideMore") (ETuple (EVar "i") (EVar "acc"))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "arr"))) (DoLet false false (PVar "j") (EApp (EApp (EVar "wideScan") (EApp (EApp (EVar "plainUpTo") (EVar "arr")) (EVar "n"))) (EVar "i"))) (DoExpr (EIf (EBinOp ">=" (EVar "j") (EVar "n")) (EApp (EVar "WideDone") (EApp (EVar "Err") (EApp (EApp (EVar "Fault") (EVar "n")) (ELit (LString "unterminated string"))))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parseStrStop") (EVar "arr")) (EVar "i")) (EVar "j")) (EVar "acc")) (EVar "k")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "j")) (EVar "arr")))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "parseStrStop" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyCon "Char") (TyCon "StrStep"))))))))
(DFunDef false "parseStrStop" ((PVar "arr") (PVar "i") (PVar "j") (PVar "acc") (PVar "k") (PVar "c")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\""))) (EApp (EVar "WideDone") (EApp (EVar "Ok") (ETuple (EApp (EVar "strPieces") (EApp (EApp (EApp (EApp (EVar "runBefore") (EVar "arr")) (EVar "i")) (EVar "j")) (EVar "acc"))) (EBinOp "+" (EVar "j") (ELit (LInt 1)))))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\\"))) (EMatch (EApp (EApp (EVar "parseEsc") (EVar "arr")) (EBinOp "+" (EVar "j") (ELit (LInt 1)))) (arm (PCon "Ok" (PTuple (PVar "e") (PVar "next"))) () (EApp (EApp (EApp (EApp (EVar "parseStrGo") (EVar "arr")) (EVar "next")) (EBinOp "::" (EApp (EVar "stringFromChars") (EArrayLit (EVar "e"))) (EApp (EApp (EApp (EApp (EVar "runBefore") (EVar "arr")) (EVar "i")) (EVar "j")) (EVar "acc")))) (EBinOp "-" (EVar "k") (ELit (LInt 1))))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "WideDone") (EApp (EVar "Err") (EVar "why"))))) (EIf (EVar "otherwise") (EApp (EVar "WideDone") (EApp (EVar "Err") (EApp (EApp (EVar "Fault") (EVar "j")) (ELit (LString "unescaped control character in string"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "plainUpTo" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "plainUpTo" ((PVar "arr") (PVar "lim") (PVar "i0") (PVar "k0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "k")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EVar "k") (ELit (LInt 0))) (EBinOp "<" (EVar "i") (EVar "lim"))) (EApp (EVar "isPlain") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "i") (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "k0"))))
(DTypeSig false "plainBodyEnd" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "plainBodyEnd" ((PVar "arr") (PVar "i")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "arr"))) (DoLet false false (PVar "j") (EApp (EApp (EApp (EApp (EVar "plainUpTo") (EVar "arr")) (EVar "n")) (EVar "i")) (EVar "charChunk"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "<" (EVar "j") (EVar "n")) (EBinOp "<" (EBinOp "-" (EVar "j") (EVar "i")) (EVar "charChunk"))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "j")) (EVar "arr")) (ELit (LChar "\"")))) (EVar "j") (EApp (EVar "negate") (ELit (LInt 1)))))))
(DTypeSig false "isPlain" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isPlain" ((PVar "c")) (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EVar "c") (ELit (LChar "\""))) (EBinOp "/=" (EVar "c") (ELit (LChar "\\")))) (EBinOp ">=" (EVar "c") (ELit (LChar " ")))))
(DTypeSig false "runBefore" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "runBefore" ((PVar "arr") (PVar "i") (PVar "j") (PVar "acc")) (EIf (EBinOp "==" (EVar "j") (EVar "i")) (EVar "acc") (EBinOp "::" (EApp (EApp (EApp (EVar "subString") (EVar "arr")) (EVar "i")) (EVar "j")) (EVar "acc"))))
(DTypeSig false "strPieces" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "strPieces" ((PList)) (ELit (LString "")))
(DFunDef false "strPieces" ((PList (PVar "run"))) (EVar "run"))
(DFunDef false "strPieces" ((PVar "pieces")) (EApp (EVar "stringConcat") (EApp (EVar "reverseWide") (EVar "pieces"))))
(DTypeSig false "parseEsc" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "Fault")) (TyTuple (TyCon "Char") (TyCon "Int"))))))
(DFunDef false "parseEsc" ((PVar "arr") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EVar "Err") (EApp (EApp (EVar "Fault") (EApp (EVar "arrayLength") (EVar "arr"))) (ELit (LString "unterminated escape")))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "parseEscChar") (EVar "arr")) (EVar "i")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "parseEscChar" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Char") (TyApp (TyApp (TyCon "Result") (TyCon "Fault")) (TyTuple (TyCon "Char") (TyCon "Int")))))))
(DFunDef false "parseEscChar" ((PVar "arr") (PVar "i") (PVar "c")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\""))) (EApp (EVar "Ok") (ETuple (EVar "c") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\\"))) (EApp (EVar "Ok") (ETuple (EVar "c") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "/"))) (EApp (EVar "Ok") (ETuple (EVar "c") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "n"))) (EApp (EVar "Ok") (ETuple (ELit (LChar "\n")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "t"))) (EApp (EVar "Ok") (ETuple (ELit (LChar "\t")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "r"))) (EApp (EVar "Ok") (ETuple (ELit (LChar "\r")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "b"))) (EApp (EVar "Ok") (ETuple (EApp (EVar "charOfCode") (ELit (LInt 8))) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "f"))) (EApp (EVar "Ok") (ETuple (EApp (EVar "charOfCode") (ELit (LInt 12))) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "u"))) (EApp (EApp (EVar "parseUnicode") (EVar "arr")) (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EApp (EVar "Err") (EApp (EApp (EVar "Fault") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (ELit (LString "invalid escape sequence")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))))))))
(DTypeSig false "hexVal" (TyFun (TyCon "Char") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "hexVal" ((PVar "c")) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LChar "0"))) (EBinOp "<=" (EVar "c") (ELit (LChar "9")))) (EApp (EVar "Some") (EBinOp "-" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 48)))) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LChar "a"))) (EBinOp "<=" (EVar "c") (ELit (LChar "f")))) (EApp (EVar "Some") (EBinOp "-" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 87)))) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LChar "A"))) (EBinOp "<=" (EVar "c") (ELit (LChar "F")))) (EApp (EVar "Some") (EBinOp "-" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 55)))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "hex4" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "hex4" ((PVar "arr") (PVar "i")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "hexVal") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")))) (ELam ((PVar "h0")) (EApp (EApp (EApp (EVar "hex4From") (EVar "arr")) (EVar "i")) (EVar "h0")))))
(DTypeSig false "hex4From" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "hex4From" ((PVar "arr") (PVar "i") (PVar "h0")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "hexVal") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "arr")))) (ELam ((PVar "h1")) (EApp (EApp (EApp (EVar "hex4From2") (EVar "arr")) (EVar "i")) (EBinOp "+" (EBinOp "*" (EVar "h0") (ELit (LInt 16))) (EVar "h1"))))))
(DTypeSig false "hex4From2" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "hex4From2" ((PVar "arr") (PVar "i") (PVar "acc")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "hexVal") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EVar "arr")))) (ELam ((PVar "h2")) (EApp (EApp (EApp (EVar "hex4From3") (EVar "arr")) (EVar "i")) (EBinOp "+" (EBinOp "*" (EVar "acc") (ELit (LInt 16))) (EVar "h2"))))))
(DTypeSig false "hex4From3" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "hex4From3" ((PVar "arr") (PVar "i") (PVar "acc")) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "+" (EBinOp "*" (EVar "acc") (ELit (LInt 16))) (EVar "$sec$s")))) (EApp (EVar "hexVal") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 3)))) (EVar "arr")))))
(DTypeSig false "isHighSurrogate" (TyFun (TyCon "Int") (TyCon "Bool")))
(DFunDef false "isHighSurrogate" ((PVar "k")) (EBinOp "&&" (EBinOp ">=" (EVar "k") (ELit (LInt 55296))) (EBinOp "<=" (EVar "k") (ELit (LInt 56319)))))
(DTypeSig false "isLowSurrogate" (TyFun (TyCon "Int") (TyCon "Bool")))
(DFunDef false "isLowSurrogate" ((PVar "k")) (EBinOp "&&" (EBinOp ">=" (EVar "k") (ELit (LInt 56320))) (EBinOp "<=" (EVar "k") (ELit (LInt 57343)))))
(DTypeSig false "combineSurrogates" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "combineSurrogates" ((PVar "hi") (PVar "lo")) (EBinOp "+" (EBinOp "+" (ELit (LInt 65536)) (EBinOp "*" (EBinOp "-" (EVar "hi") (ELit (LInt 55296))) (ELit (LInt 1024)))) (EBinOp "-" (EVar "lo") (ELit (LInt 56320)))))
(DTypeSig false "parseUnicode" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "Fault")) (TyTuple (TyCon "Char") (TyCon "Int"))))))
(DFunDef false "parseUnicode" ((PVar "arr") (PVar "bs")) (EIf (EBinOp ">" (EBinOp "+" (EVar "bs") (ELit (LInt 6))) (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EVar "Err") (EApp (EVar "badUnicode") (EVar "bs"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "parseUnicodeAt") (EVar "arr")) (EVar "bs")) (EApp (EApp (EVar "hex4") (EVar "arr")) (EBinOp "+" (EVar "bs") (ELit (LInt 2))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "badUnicode" (TyFun (TyCon "Int") (TyCon "Fault")))
(DFunDef false "badUnicode" ((PVar "bs")) (EApp (EApp (EVar "Fault") (EVar "bs")) (ELit (LString "invalid \\u escape"))))
(DTypeSig false "parseUnicodeAt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyApp (TyApp (TyCon "Result") (TyCon "Fault")) (TyTuple (TyCon "Char") (TyCon "Int")))))))
(DFunDef false "parseUnicodeAt" ((PVar "_arr") (PVar "bs") (PCon "None")) (EApp (EVar "Err") (EApp (EVar "badUnicode") (EVar "bs"))))
(DFunDef false "parseUnicodeAt" ((PVar "arr") (PVar "bs") (PCon "Some" (PVar "k"))) (EIf (EApp (EVar "isHighSurrogate") (EVar "k")) (EApp (EApp (EApp (EVar "parseLowSurrogate") (EVar "arr")) (EVar "bs")) (EVar "k")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "parseUnicodeScalar") (EVar "bs")) (EBinOp "+" (EVar "bs") (ELit (LInt 6)))) (EVar "k")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "parseLowSurrogate" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "Fault")) (TyTuple (TyCon "Char") (TyCon "Int")))))))
(DFunDef false "parseLowSurrogate" ((PVar "arr") (PVar "bs") (PVar "hi")) (EIf (EBinOp ">" (EBinOp "+" (EVar "bs") (ELit (LInt 12))) (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EVar "Err") (EApp (EVar "badUnicode") (EVar "bs"))) (EIf (EBinOp "/=" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "bs") (ELit (LInt 6)))) (EVar "arr")) (ELit (LChar "\\"))) (EApp (EVar "Err") (EApp (EVar "badUnicode") (EVar "bs"))) (EIf (EBinOp "/=" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "bs") (ELit (LInt 7)))) (EVar "arr")) (ELit (LChar "u"))) (EApp (EVar "Err") (EApp (EVar "badUnicode") (EVar "bs"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "parseLowSurrogateAt") (EVar "bs")) (EVar "hi")) (EApp (EApp (EVar "hex4") (EVar "arr")) (EBinOp "+" (EVar "bs") (ELit (LInt 8))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "parseLowSurrogateAt" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyApp (TyApp (TyCon "Result") (TyCon "Fault")) (TyTuple (TyCon "Char") (TyCon "Int")))))))
(DFunDef false "parseLowSurrogateAt" ((PVar "bs") (PVar "hi") (PCon "Some" (PVar "lo"))) (EIf (EApp (EVar "isLowSurrogate") (EVar "lo")) (EApp (EApp (EApp (EVar "parseUnicodeScalar") (EVar "bs")) (EBinOp "+" (EVar "bs") (ELit (LInt 12)))) (EApp (EApp (EVar "combineSurrogates") (EVar "hi")) (EVar "lo"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "parseLowSurrogateAt" ((PVar "bs") (PVar "_hi") PWild) (EApp (EVar "Err") (EApp (EVar "badUnicode") (EVar "bs"))))
(DTypeSig false "parseUnicodeScalar" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "Fault")) (TyTuple (TyCon "Char") (TyCon "Int")))))))
(DFunDef false "parseUnicodeScalar" ((PVar "bs") (PVar "j") (PVar "k")) (EMatch (EApp (EVar "charFromCode") (EVar "k")) (arm (PCon "Some" (PVar "c")) () (EApp (EVar "Ok") (ETuple (EVar "c") (EVar "j")))) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EVar "badUnicode") (EVar "bs"))))))
(DTypeSig false "skipSign" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "skipSign" ((PVar "arr") (PVar "i")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "-")))) (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EIf (EVar "otherwise") (EVar "i") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "skipDigitsUpTo" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "skipDigitsUpTo" ((PVar "arr") (PVar "i") (PVar "k")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EVar "k") (ELit (LInt 0))) (EBinOp "<" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr")))) (EApp (EVar "isDigit") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")))) (EApp (EApp (EApp (EVar "skipDigitsUpTo") (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "i") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "skipDigits" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "skipDigits" ((PVar "arr") (PVar "i")) (EApp (EApp (EVar "wideScan") (EApp (EVar "skipDigitsUpTo") (EVar "arr"))) (EVar "i")))
(DTypeSig false "skipFrac" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyTuple (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "skipFrac" ((PVar "arr") (PVar "i")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar ".")))) (ETuple (EApp (EApp (EVar "skipDigits") (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "True")) (EIf (EVar "otherwise") (ETuple (EVar "i") (EVar "False")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "skipExpSign" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "skipExpSign" ((PVar "arr") (PVar "i")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (EBinOp "||" (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "-"))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "+"))))) (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EIf (EVar "otherwise") (EVar "i") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "skipExp" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyTuple (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "skipExp" ((PVar "arr") (PVar "i")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EVar "isExpChar") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")))) (ETuple (EApp (EApp (EVar "skipDigits") (EVar "arr")) (EApp (EApp (EVar "skipExpSign") (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EVar "True")) (EIf (EVar "otherwise") (ETuple (EVar "i") (EVar "False")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "isExpChar" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isExpChar" ((PVar "c")) (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar "e"))) (EBinOp "==" (EVar "c") (ELit (LChar "E")))))
(DTypeSig false "plainIntEnd" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "plainIntEnd" ((PVar "arr") (PVar "j")) (EBlock (DoLet false false (PVar "first") (EApp (EApp (EVar "skipSign") (EVar "arr")) (EVar "j"))) (DoLet false false (PVar "e") (EApp (EApp (EApp (EVar "skipDigitsUpTo") (EVar "arr")) (EVar "first")) (ELit (LInt 19)))) (DoLet false false (PVar "digits") (EBinOp "-" (EVar "e") (EVar "first"))) (DoExpr (EIf (EBinOp "||" (EBinOp "<" (EVar "digits") (ELit (LInt 1))) (EBinOp ">" (EVar "digits") (ELit (LInt 18)))) (EApp (EVar "negate") (ELit (LInt 1))) (EIf (EBinOp "&&" (EBinOp ">" (EVar "digits") (ELit (LInt 1))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "first")) (EVar "arr")) (ELit (LChar "0")))) (EApp (EVar "negate") (ELit (LInt 1))) (EIf (EBinOp "&&" (EBinOp "<" (EVar "e") (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EVar "continuesNumber") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "e")) (EVar "arr")))) (EApp (EVar "negate") (ELit (LInt 1))) (EVar "e")))))))
(DTypeSig false "continuesNumber" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "continuesNumber" ((PVar "c")) (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar "."))) (EApp (EVar "isExpChar") (EVar "c"))))
(DTypeSig false "digitsValue" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "digitsValue" ((PVar "arr") (PVar "first") (PVar "e")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EVar "e")) (EVar "acc") (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EBinOp "*" (EVar "acc") (ELit (LInt 10))) (EBinOp "-" (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (ELit (LInt 48))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "first")) (ELit (LInt 0)))))
(DTypeSig false "subString" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "subString" ((PVar "arr") (PVar "start") (PVar "end")) (EApp (EVar "stringFromChars") (EApp (EApp (EApp (EVar "sliceChars") (EVar "arr")) (EVar "start")) (EVar "end"))))
(DTypeSig false "parseNumber" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "Fault")) (TyTuple (TyCon "Json") (TyCon "Int"))))))
(DFunDef false "parseNumber" ((PVar "arr") (PVar "start")) (EBlock (DoLet false false (PVar "afterSign") (EApp (EApp (EVar "skipSign") (EVar "arr")) (EVar "start"))) (DoLet false false (PVar "afterInt") (EApp (EApp (EVar "skipDigits") (EVar "arr")) (EVar "afterSign"))) (DoLet false false (PVar "fracR") (EApp (EApp (EVar "skipFrac") (EVar "arr")) (EVar "afterInt"))) (DoLet false false (PVar "expR") (EApp (EApp (EVar "skipExp") (EVar "arr")) (EApp (EVar "fst") (EVar "fracR")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "finishNumber") (EVar "arr")) (EVar "start")) (EVar "afterSign")) (EVar "afterInt")) (EApp (EVar "fst") (EVar "fracR"))) (EApp (EVar "fst") (EVar "expR"))) (EBinOp "||" (EApp (EVar "snd") (EVar "fracR")) (EApp (EVar "snd") (EVar "expR")))))))
(DTypeSig false "finishNumber" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyApp (TyApp (TyCon "Result") (TyCon "Fault")) (TyTuple (TyCon "Json") (TyCon "Int")))))))))))
(DFunDef false "finishNumber" ((PVar "arr") (PVar "start") (PVar "afterSign") (PVar "afterInt") (PVar "afterFrac") (PVar "end") (PVar "isFloat")) (EIf (EBinOp "==" (EVar "afterInt") (EVar "afterSign")) (EApp (EVar "Err") (EApp (EApp (EVar "Fault") (EVar "start")) (ELit (LString "invalid number: no digits")))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "afterFrac") (EBinOp "+" (EVar "afterInt") (ELit (LInt 1)))) (EApp (EApp (EVar "hasDot") (EVar "arr")) (EVar "afterInt"))) (EApp (EVar "Err") (EApp (EApp (EVar "Fault") (EVar "start")) (ELit (LString "invalid number: no digits after decimal point")))) (EIf (EBinOp "&&" (EBinOp ">" (EBinOp "-" (EVar "afterInt") (EVar "afterSign")) (ELit (LInt 1))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "afterSign")) (EVar "arr")) (ELit (LChar "0")))) (EApp (EVar "Err") (EApp (EApp (EVar "Fault") (EVar "start")) (ELit (LString "invalid number: leading zero")))) (EIf (EVar "isFloat") (EApp (EApp (EApp (EVar "finishFloat") (EVar "start")) (EApp (EApp (EApp (EVar "subString") (EVar "arr")) (EVar "start")) (EVar "end"))) (EVar "end")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "finishInt") (EVar "start")) (EApp (EApp (EApp (EVar "subString") (EVar "arr")) (EVar "start")) (EVar "end"))) (EVar "end")) (EApp (EVar "$fallthrough") (ELit LUnit))))))))
(DTypeSig false "hasDot" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "hasDot" ((PVar "arr") (PVar "i")) (EBinOp "&&" (EBinOp "<" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar ".")))))
(DTypeSig false "finishInt" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "Fault")) (TyTuple (TyCon "Json") (TyCon "Int")))))))
(DFunDef false "finishInt" ((PVar "start") (PVar "tok") (PVar "end")) (EMatch (EApp (EVar "toInt") (EVar "tok")) (arm (PCon "Some" (PVar "n")) () (EApp (EVar "Ok") (ETuple (EApp (EVar "JInt") (EVar "n")) (EVar "end")))) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EApp (EVar "Fault") (EVar "start")) (EVar "intOutOfRange"))))))
(DTypeSig false "intOutOfRange" (TyCon "String"))
(DFunDef false "intOutOfRange" () (ELit (LString "integer out of range: an integer is from -4611686018427387904 to 4611686018427387903")))
(DTypeSig false "finishFloat" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "Fault")) (TyTuple (TyCon "Json") (TyCon "Int")))))))
(DFunDef false "finishFloat" ((PVar "start") (PVar "tok") (PVar "end")) (EMatch (EApp (EVar "stringToFloat") (EVar "tok")) (arm (PCon "Some" (PVar "f")) () (EIf (EBinOp "==" (EBinOp "-" (EVar "f") (EVar "f")) (ELit (LFloat 0.0))) (EApp (EVar "Ok") (ETuple (EApp (EVar "JFloat") (EVar "f")) (EVar "end"))) (EApp (EVar "Err") (EApp (EApp (EVar "Fault") (EVar "start")) (EVar "floatOutOfRange"))))) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EApp (EVar "Fault") (EVar "start")) (ELit (LString "invalid number")))))))
(DTypeSig false "floatOutOfRange" (TyCon "String"))
(DFunDef false "floatOutOfRange" () (ELit (LString "number out of range: a number with a fraction or an exponent is at most 1.7976931348623157e308 in size")))
(DTypeSig false "matchLit" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))))
(DFunDef false "matchLit" ((PVar "arr") (PVar "j") (PVar "litArr") (PVar "k0") (PVar "m")) (ELetGroup ((lgb "go" (clause ((PVar "k")) (EIf (EBinOp ">=" (EVar "k") (EVar "m")) (EVar "True") (EIf (EBinOp ">=" (EBinOp "+" (EVar "j") (EVar "k")) (EApp (EVar "arrayLength") (EVar "arr"))) (EVar "False") (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "j") (EVar "k"))) (EVar "arr")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "k")) (EVar "litArr"))) (EApp (EVar "go") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "False") (EApp (EVar "$fallthrough") (ELit LUnit))))))))) (EApp (EVar "go") (EVar "k0"))))
(DTypeSig false "parseLit" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyApp (TyCon "Result") (TyCon "Fault")) (TyTuple (TyCon "Json") (TyCon "Int"))))))))
(DFunDef false "parseLit" ((PVar "arr") (PVar "j") (PVar "lit") (PVar "val")) (EBlock (DoLet false false (PVar "litArr") (EApp (EVar "stringToChars") (EVar "lit"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parseLitGo") (EVar "arr")) (EVar "j")) (EVar "litArr")) (EApp (EVar "arrayLength") (EVar "litArr"))) (EVar "lit")) (EVar "val")))))
(DTypeSig false "parseLitGo" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyApp (TyCon "Result") (TyCon "Fault")) (TyTuple (TyCon "Json") (TyCon "Int"))))))))))
(DFunDef false "parseLitGo" ((PVar "arr") (PVar "j") (PVar "litArr") (PVar "m") (PVar "lit") (PVar "val")) (EIf (EApp (EApp (EApp (EApp (EApp (EVar "matchLit") (EVar "arr")) (EVar "j")) (EVar "litArr")) (ELit (LInt 0))) (EVar "m")) (EApp (EVar "Ok") (ETuple (EVar "val") (EBinOp "+" (EVar "j") (EVar "m")))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "w") (EApp (EApp (EVar "wordAt") (EVar "arr")) (EVar "j"))) (DoExpr (EIf (EBinOp "&&" (EApp (EApp (EApp (EApp (EApp (EVar "matchLit") (EVar "arr")) (EVar "j")) (EVar "litArr")) (ELit (LInt 0))) (EApp (EVar "arrayLength") (EVar "w"))) (EBinOp "<" (EApp (EVar "arrayLength") (EVar "w")) (EVar "m"))) (EApp (EVar "Err") (EApp (EApp (EVar "Fault") (EVar "j")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "invalid literal, expected '")) (EVar "lit") (ELit (LString "'")))))) (EApp (EVar "Err") (EApp (EApp (EVar "Fault") (EVar "j")) (EApp (EApp (EApp (EVar "unexpectedText") (EVar "arr")) (EVar "j")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "j")) (EVar "arr")))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "wordAt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyApp (TyCon "Array") (TyCon "Char")))))
(DFunDef false "wordAt" ((PVar "arr") (PVar "j")) (ELetGroup ((lgb "go" (clause ((PVar "k") (PVar "acc")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "<" (EVar "k") (EApp (EVar "arrayLength") (EVar "arr"))) (EBinOp "<" (EBinOp "-" (EVar "k") (EVar "j")) (EVar "wordShown"))) (EApp (EVar "isAlphaAscii") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "k")) (EVar "arr")))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EBinOp "::" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "k")) (EVar "arr")) (EVar "acc"))) (EIf (EVar "otherwise") (EApp (EVar "reverseWide") (EVar "acc")) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "arrayFromList") (EApp (EApp (EVar "go") (EVar "j")) (EListLit)))))
(DTypeSig false "wordShown" (TyCon "Int"))
(DFunDef false "wordShown" () (ELit (LInt 24)))
(DTypeSig false "unexpectedText" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Char") (TyCon "String")))))
(DFunDef false "unexpectedText" ((PVar "arr") (PVar "j") (PVar "c")) (EBlock (DoLet false false (PVar "w") (EApp (EApp (EVar "wordAt") (EVar "arr")) (EVar "j"))) (DoExpr (EIf (EBinOp ">" (EApp (EVar "arrayLength") (EVar "w")) (ELit (LInt 1))) (EApp (EVar "stringConcat") (EListLit (ELit (LString "unexpected word '")) (EApp (EVar "stringFromChars") (EVar "w")) (ELit (LString "'")))) (EApp (EApp (EVar "unexpectedChar") (EVar "j")) (EVar "c"))))))
(DData Private "Open" () ((variant "OpenArray" (ConPos (TyApp (TyCon "List") (TyCon "Json")))) (variant "OpenObject" (ConPos (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyCon "String")))) ())
(DData Private "ReadAt" () ((variant "ValueStarts" (ConPos (TyCon "Int"))) (variant "ValueEnds" (ConPos (TyCon "Json") (TyCon "Int")))) ())
(DTypeAlias false "ReadStep" () (TyApp (TyApp (TyCon "WideStep") (TyTuple (TyCon "ReadAt") (TyCon "Int") (TyApp (TyCon "List") (TyCon "Open")))) (TyApp (TyApp (TyCon "Result") (TyCon "Fault")) (TyTuple (TyCon "Json") (TyCon "Int")))))
(DTypeSig false "readValue" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "Fault")) (TyTuple (TyCon "Json") (TyCon "Int"))))))
(DFunDef false "readValue" ((PVar "arr") (PVar "j")) (EApp (EApp (EVar "wideFinish") (EApp (EVar "readStep") (EVar "arr"))) (EApp (EApp (EApp (EApp (EApp (EVar "valueAt") (EVar "arr")) (EVar "j")) (ELit (LInt 0))) (EListLit)) (EVar "itemChunk"))))
(DTypeSig false "readStep" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyTuple (TyCon "ReadAt") (TyCon "Int") (TyApp (TyCon "List") (TyCon "Open"))) (TyCon "ReadStep"))))
(DFunDef false "readStep" ((PVar "arr") (PTuple (PCon "ValueStarts" (PVar "j")) (PVar "d") (PVar "open"))) (EApp (EApp (EApp (EApp (EApp (EVar "valueAt") (EVar "arr")) (EVar "j")) (EVar "d")) (EVar "open")) (EVar "itemChunk")))
(DFunDef false "readStep" ((PVar "arr") (PTuple (PCon "ValueEnds" (PVar "v") (PVar "m")) (PVar "d") (PVar "open"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "valueEnds") (EVar "arr")) (EVar "v")) (EVar "m")) (EVar "d")) (EVar "open")) (EVar "itemChunk")))
(DTypeSig false "valueAt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Open")) (TyFun (TyCon "Int") (TyCon "ReadStep")))))))
(DFunDef false "valueAt" ((PVar "arr") (PVar "j") (PVar "d") (PVar "open") (PVar "k")) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 0))) (EApp (EVar "WideMore") (ETuple (EApp (EVar "ValueStarts") (EVar "j")) (EVar "d") (EVar "open"))) (EIf (EBinOp ">=" (EVar "j") (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EVar "WideDone") (EApp (EVar "Err") (EApp (EApp (EVar "Fault") (EVar "j")) (ELit (LString "unexpected end of input"))))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "valueAtChar") (EVar "arr")) (EVar "j")) (EVar "d")) (EVar "open")) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "j")) (EVar "arr"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "valueAtChar" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Open")) (TyFun (TyCon "Int") (TyFun (TyCon "Char") (TyCon "ReadStep"))))))))
(DFunDef false "valueAtChar" ((PVar "arr") (PVar "j") (PVar "d") (PVar "open") (PVar "k") (PVar "c")) (EIf (EBinOp "&&" (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar "{"))) (EBinOp "==" (EVar "c") (ELit (LChar "[")))) (EBinOp ">=" (EVar "d") (EVar "maxNesting"))) (EApp (EVar "WideDone") (EApp (EVar "Err") (EApp (EApp (EVar "Fault") (EVar "j")) (EVar "nestingMessage")))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "["))) (EApp (EApp (EApp (EApp (EApp (EVar "arrayOpens") (EVar "arr")) (EApp (EApp (EVar "skipWs") (EVar "arr")) (EBinOp "+" (EVar "j") (ELit (LInt 1))))) (EVar "d")) (EVar "open")) (EVar "k")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "{"))) (EApp (EApp (EApp (EApp (EApp (EVar "objectOpens") (EVar "arr")) (EApp (EApp (EVar "skipWs") (EVar "arr")) (EBinOp "+" (EVar "j") (ELit (LInt 1))))) (EVar "d")) (EVar "open")) (EVar "k")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\""))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "stringAt") (EVar "arr")) (EVar "j")) (EVar "d")) (EVar "open")) (EVar "k")) (EApp (EApp (EVar "plainBodyEnd") (EVar "arr")) (EBinOp "+" (EVar "j") (ELit (LInt 1))))) (EIf (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar "-"))) (EApp (EVar "isDigit") (EVar "c"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "numberAt") (EVar "arr")) (EVar "j")) (EVar "d")) (EVar "open")) (EVar "k")) (EApp (EApp (EVar "plainIntEnd") (EVar "arr")) (EVar "j"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "scalarAt") (EVar "arr")) (EVar "j")) (EVar "d")) (EVar "open")) (EVar "k")) (EVar "c")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))))
(DTypeSig false "stringAt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Open")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "ReadStep"))))))))
(DFunDef false "stringAt" ((PVar "arr") (PVar "j") (PVar "d") (PVar "open") (PVar "k") (PVar "e")) (EIf (EBinOp ">=" (EVar "e") (ELit (LInt 0))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "valueEnds") (EVar "arr")) (EApp (EVar "JString") (EApp (EApp (EApp (EVar "subString") (EVar "arr")) (EBinOp "+" (EVar "j") (ELit (LInt 1)))) (EVar "e")))) (EBinOp "+" (EVar "e") (ELit (LInt 1)))) (EVar "d")) (EVar "open")) (EVar "k")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "scalarAt") (EVar "arr")) (EVar "j")) (EVar "d")) (EVar "open")) (EVar "k")) (ELit (LChar "\""))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "numberAt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Open")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "ReadStep"))))))))
(DFunDef false "numberAt" ((PVar "arr") (PVar "j") (PVar "d") (PVar "open") (PVar "k") (PVar "e")) (EIf (EBinOp ">=" (EVar "e") (ELit (LInt 0))) (EBlock (DoLet false false (PVar "first") (EApp (EApp (EVar "skipSign") (EVar "arr")) (EVar "j"))) (DoLet false false (PVar "n") (EApp (EApp (EApp (EVar "digitsValue") (EVar "arr")) (EVar "first")) (EVar "e"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "valueEnds") (EVar "arr")) (EApp (EVar "JInt") (EIf (EBinOp ">" (EVar "first") (EVar "j")) (EApp (EVar "negate") (EVar "n")) (EVar "n")))) (EVar "e")) (EVar "d")) (EVar "open")) (EVar "k")))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "scalarAt") (EVar "arr")) (EVar "j")) (EVar "d")) (EVar "open")) (EVar "k")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "j")) (EVar "arr"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "scalarAt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Open")) (TyFun (TyCon "Int") (TyFun (TyCon "Char") (TyCon "ReadStep"))))))))
(DFunDef false "scalarAt" ((PVar "arr") (PVar "j") (PVar "d") (PVar "open") (PVar "k") (PVar "c")) (EMatch (EApp (EApp (EApp (EVar "parseScalar") (EVar "arr")) (EVar "j")) (EVar "c")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "WideDone") (EApp (EVar "Err") (EVar "why")))) (arm (PCon "Ok" (PTuple (PVar "v") (PVar "m"))) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "valueEnds") (EVar "arr")) (EVar "v")) (EVar "m")) (EVar "d")) (EVar "open")) (EVar "k")))))
(DTypeSig false "arrayOpens" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Open")) (TyFun (TyCon "Int") (TyCon "ReadStep")))))))
(DFunDef false "arrayOpens" ((PVar "arr") (PVar "i") (PVar "d") (PVar "open") (PVar "k")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "]")))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "valueEnds") (EVar "arr")) (EApp (EVar "JArray") (EApp (EVar "arrayFromList") (EListLit)))) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "d")) (EVar "open")) (EVar "k")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EVar "valueAt") (EVar "arr")) (EVar "i")) (EBinOp "+" (EVar "d") (ELit (LInt 1)))) (EBinOp "::" (EApp (EVar "OpenArray") (EListLit)) (EVar "open"))) (EVar "k")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "objectOpens" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Open")) (TyFun (TyCon "Int") (TyCon "ReadStep")))))))
(DFunDef false "objectOpens" ((PVar "arr") (PVar "i") (PVar "d") (PVar "open") (PVar "k")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "}")))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "valueEnds") (EVar "arr")) (EApp (EVar "JObject") (EApp (EVar "arrayFromList") (EListLit)))) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "d")) (EVar "open")) (EVar "k")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "memberAt") (EVar "arr")) (EVar "i")) (EBinOp "+" (EVar "d") (ELit (LInt 1)))) (EListLit)) (EVar "open")) (EVar "k")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "valueEnds" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Json") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Open")) (TyFun (TyCon "Int") (TyCon "ReadStep"))))))))
(DFunDef false "valueEnds" ((PVar "arr") (PVar "v") (PVar "m") (PVar "d") (PVar "open") (PVar "k")) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 0))) (EApp (EVar "WideMore") (ETuple (EApp (EApp (EVar "ValueEnds") (EVar "v")) (EVar "m")) (EVar "d") (EVar "open"))) (EIf (EVar "otherwise") (EMatch (EVar "open") (arm (PList) () (EApp (EVar "WideDone") (EApp (EVar "Ok") (ETuple (EVar "v") (EVar "m"))))) (arm (PCons (PCon "OpenArray" (PVar "xs")) (PVar "rest")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "arrayAfter") (EVar "arr")) (EApp (EApp (EVar "skipWs") (EVar "arr")) (EVar "m"))) (EVar "d")) (EBinOp "::" (EVar "v") (EVar "xs"))) (EVar "rest")) (EBinOp "-" (EVar "k") (ELit (LInt 1))))) (arm (PCons (PCon "OpenObject" (PVar "ms") (PVar "key")) (PVar "rest")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "objectAfter") (EVar "arr")) (EApp (EApp (EVar "skipWs") (EVar "arr")) (EVar "m"))) (EVar "d")) (EBinOp "::" (ETuple (EVar "key") (EVar "v")) (EVar "ms"))) (EVar "rest")) (EBinOp "-" (EVar "k") (ELit (LInt 1)))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "arrayAfter" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Json")) (TyFun (TyApp (TyCon "List") (TyCon "Open")) (TyFun (TyCon "Int") (TyCon "ReadStep"))))))))
(DFunDef false "arrayAfter" ((PVar "arr") (PVar "i") (PVar "d") (PVar "xs") (PVar "rest") (PVar "k")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EVar "WideDone") (EApp (EVar "Err") (EApp (EApp (EVar "Fault") (EVar "i")) (ELit (LString "unterminated array"))))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar ","))) (EApp (EApp (EApp (EApp (EApp (EVar "valueAt") (EVar "arr")) (EApp (EApp (EVar "skipWs") (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EVar "d")) (EBinOp "::" (EApp (EVar "OpenArray") (EVar "xs")) (EVar "rest"))) (EVar "k")) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "]"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "valueEnds") (EVar "arr")) (EApp (EVar "JArray") (EApp (EVar "arrayFromList") (EApp (EVar "reverseWide") (EVar "xs"))))) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "d") (ELit (LInt 1)))) (EVar "rest")) (EVar "k")) (EIf (EVar "otherwise") (EApp (EVar "WideDone") (EApp (EVar "Err") (EApp (EApp (EVar "Fault") (EVar "i")) (ELit (LString "expected ',' or ']' in array"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "memberAt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyFun (TyApp (TyCon "List") (TyCon "Open")) (TyFun (TyCon "Int") (TyCon "ReadStep"))))))))
(DFunDef false "memberAt" ((PVar "arr") (PVar "i") (PVar "d") (PVar "ms") (PVar "rest") (PVar "k")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EVar "WideDone") (EApp (EVar "Err") (EApp (EApp (EVar "Fault") (EVar "i")) (ELit (LString "unterminated object"))))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "\""))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "keyAt") (EVar "arr")) (EVar "i")) (EVar "d")) (EVar "ms")) (EVar "rest")) (EVar "k")) (EApp (EApp (EVar "plainBodyEnd") (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EVar "otherwise") (EApp (EVar "WideDone") (EApp (EVar "Err") (EApp (EApp (EVar "Fault") (EVar "i")) (ELit (LString "expected string key in object"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "keyAt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyFun (TyApp (TyCon "List") (TyCon "Open")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "ReadStep")))))))))
(DFunDef false "keyAt" ((PVar "arr") (PVar "i") (PVar "d") (PVar "ms") (PVar "rest") (PVar "k") (PVar "e")) (EIf (EBinOp ">=" (EVar "e") (ELit (LInt 0))) (EApp (EApp (EApp (EApp (EApp (EVar "memberColon") (EVar "arr")) (EApp (EApp (EVar "skipWs") (EVar "arr")) (EBinOp "+" (EVar "e") (ELit (LInt 1))))) (EVar "d")) (EBinOp "::" (EApp (EApp (EVar "OpenObject") (EVar "ms")) (EApp (EApp (EApp (EVar "subString") (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "e"))) (EVar "rest"))) (EVar "k")) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "parseStr") (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "WideDone") (EApp (EVar "Err") (EVar "why")))) (arm (PCon "Ok" (PTuple (PVar "key") (PVar "j"))) () (EApp (EApp (EApp (EApp (EApp (EVar "memberColon") (EVar "arr")) (EApp (EApp (EVar "skipWs") (EVar "arr")) (EVar "j"))) (EVar "d")) (EBinOp "::" (EApp (EApp (EVar "OpenObject") (EVar "ms")) (EVar "key")) (EVar "rest"))) (EVar "k")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "memberColon" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Open")) (TyFun (TyCon "Int") (TyCon "ReadStep")))))))
(DFunDef false "memberColon" ((PVar "arr") (PVar "j") (PVar "d") (PVar "open") (PVar "k")) (EIf (EBinOp ">=" (EVar "j") (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EVar "WideDone") (EApp (EVar "Err") (EApp (EApp (EVar "Fault") (EVar "j")) (ELit (LString "unterminated object"))))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "j")) (EVar "arr")) (ELit (LChar ":"))) (EApp (EApp (EApp (EApp (EApp (EVar "valueAt") (EVar "arr")) (EApp (EApp (EVar "skipWs") (EVar "arr")) (EBinOp "+" (EVar "j") (ELit (LInt 1))))) (EVar "d")) (EVar "open")) (EVar "k")) (EIf (EVar "otherwise") (EApp (EVar "WideDone") (EApp (EVar "Err") (EApp (EApp (EVar "Fault") (EVar "j")) (ELit (LString "expected ':' after object key"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "objectAfter" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyFun (TyApp (TyCon "List") (TyCon "Open")) (TyFun (TyCon "Int") (TyCon "ReadStep"))))))))
(DFunDef false "objectAfter" ((PVar "arr") (PVar "i") (PVar "d") (PVar "ms") (PVar "rest") (PVar "k")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EVar "WideDone") (EApp (EVar "Err") (EApp (EApp (EVar "Fault") (EVar "i")) (ELit (LString "unterminated object"))))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar ","))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "memberAt") (EVar "arr")) (EApp (EApp (EVar "skipWs") (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EVar "d")) (EVar "ms")) (EVar "rest")) (EVar "k")) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "}"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "valueEnds") (EVar "arr")) (EApp (EVar "JObject") (EApp (EVar "arrayFromList") (EApp (EVar "reverseWide") (EVar "ms"))))) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "d") (ELit (LInt 1)))) (EVar "rest")) (EVar "k")) (EIf (EVar "otherwise") (EApp (EVar "WideDone") (EApp (EVar "Err") (EApp (EApp (EVar "Fault") (EVar "i")) (ELit (LString "expected ',' or '}' in object"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "parseScalar" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Char") (TyApp (TyApp (TyCon "Result") (TyCon "Fault")) (TyTuple (TyCon "Json") (TyCon "Int")))))))
(DFunDef false "parseScalar" ((PVar "arr") (PVar "j") (PVar "c")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\""))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "parseStr") (EVar "arr")) (EBinOp "+" (EVar "j") (ELit (LInt 1))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "s") (PVar "k")) () (EApp (EVar "Ok") (ETuple (EApp (EVar "JString") (EVar "s")) (EVar "k"))))))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "t"))) (EApp (EApp (EApp (EApp (EVar "parseLit") (EVar "arr")) (EVar "j")) (ELit (LString "true"))) (EApp (EVar "JBool") (EVar "True"))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "f"))) (EApp (EApp (EApp (EApp (EVar "parseLit") (EVar "arr")) (EVar "j")) (ELit (LString "false"))) (EApp (EVar "JBool") (EVar "False"))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "n"))) (EApp (EApp (EApp (EApp (EVar "parseLit") (EVar "arr")) (EVar "j")) (ELit (LString "null"))) (EVar "JNull")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "-"))) (EApp (EApp (EVar "parseNumber") (EVar "arr")) (EVar "j")) (EIf (EApp (EVar "isDigit") (EVar "c")) (EApp (EApp (EVar "parseNumber") (EVar "arr")) (EVar "j")) (EIf (EVar "otherwise") (EApp (EVar "Err") (EApp (EApp (EVar "Fault") (EVar "j")) (EApp (EApp (EApp (EVar "unexpectedText") (EVar "arr")) (EVar "j")) (EVar "c")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))))))
(DTypeSig false "unexpectedChar" (TyFun (TyCon "Int") (TyFun (TyCon "Char") (TyCon "String"))))
(DFunDef false "unexpectedChar" ((PVar "j") (PVar "c")) (EIf (EBinOp "&&" (EBinOp "==" (EApp (EVar "charCode") (EVar "c")) (EVar "byteOrderMark")) (EBinOp "==" (EVar "j") (ELit (LInt 0)))) (ELit (LString "the text starts with a byte order mark (U+FEFF), which JSON does not allow")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "<" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 32))) (EBinOp "==" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 127)))) (EBinOp "==" (EApp (EVar "charCode") (EVar "c")) (EVar "byteOrderMark"))) (EApp (EVar "stringConcat") (EListLit (ELit (LString "unexpected character U+")) (EApp (EVar "codePointHex") (EApp (EVar "charCode") (EVar "c"))))) (EIf (EVar "otherwise") (EApp (EVar "stringConcat") (EListLit (ELit (LString "unexpected character '")) (EApp (EVar "charToStr") (EVar "c")) (ELit (LString "'")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "byteOrderMark" (TyCon "Int"))
(DFunDef false "byteOrderMark" () (ELit (LInt 65279)))
(DTypeSig false "codePointHex" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "codePointHex" ((PVar "code")) (EApp (EVar "stringConcat") (EApp (EApp (EVar "map") (ELam ((PVar "place")) (EApp (EVar "upperHexDigit") (EBinOp "%" (EBinOp "/" (EVar "code") (EVar "place")) (ELit (LInt 16)))))) (EListLit (ELit (LInt 4096)) (ELit (LInt 256)) (ELit (LInt 16)) (ELit (LInt 1))))))
(DTypeSig false "upperHexDigit" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "upperHexDigit" ((PVar "d")) (EApp (EApp (EApp (EVar "stringSlice") (EVar "d")) (EBinOp "+" (EVar "d") (ELit (LInt 1)))) (ELit (LString "0123456789ABCDEF"))))
(DTypeSig true "parse" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json"))))
(DFunDef false "parse" ((PVar "s")) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "stringToChars") (EVar "s"))) (DoExpr (EApp (EApp (EVar "parseTop") (EApp (EApp (EApp (EVar "faultText") (EVar "arr")) (ELit (LInt 0))) (ELit (LInt 1)))) (EVar "arr")))))
(DTypeSig false "parseTop" (TyFun (TyFun (TyCon "Fault") (TyCon "String")) (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json")))))
(DFunDef false "parseTop" ((PVar "render") (PVar "arr")) (EMatch (EApp (EApp (EVar "readValue") (EVar "arr")) (EApp (EApp (EVar "skipWs") (EVar "arr")) (ELit (LInt 0)))) (arm (PCon "Err" (PVar "fault")) () (EApp (EVar "Err") (EApp (EVar "render") (EVar "fault")))) (arm (PCon "Ok" (PTuple (PVar "v") (PVar "j"))) () (EApp (EApp (EApp (EApp (EVar "ensureEnd") (EVar "render")) (EVar "arr")) (EApp (EApp (EVar "skipWs") (EVar "arr")) (EVar "j"))) (EVar "v")))))
(DTypeSig false "ensureEnd" (TyFun (TyFun (TyCon "Fault") (TyCon "String")) (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Json") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json")))))))
(DFunDef false "ensureEnd" ((PVar "render") (PVar "arr") (PVar "j") (PVar "v")) (EIf (EBinOp ">=" (EVar "j") (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EVar "Ok") (EVar "v")) (EIf (EVar "otherwise") (EApp (EVar "Err") (EApp (EVar "render") (EApp (EApp (EVar "Fault") (EVar "j")) (ELit (LString "trailing characters after JSON value"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "faultText" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Fault") (TyCon "String"))))))
(DFunDef false "faultText" ((PVar "arr") (PVar "start") (PVar "lineNo") (PCon "Fault" (PVar "i") (PVar "why"))) (EBlock (DoLet false false (PTuple (PVar "line") (PVar "column")) (EApp (EApp (EApp (EApp (EVar "locate") (EVar "arr")) (EVar "start")) (EVar "lineNo")) (EBinOp "+" (EVar "start") (EVar "i")))) (DoExpr (EApp (EVar "stringConcat") (EListLit (ELit (LString "line ")) (EApp (EVar "intToString") (EVar "line")) (ELit (LString ", column ")) (EApp (EVar "intToString") (EVar "column")) (ELit (LString ": ")) (EVar "why"))))))
(DTypeSig false "locate" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyTuple (TyCon "Int") (TyCon "Int")))))))
(DFunDef false "locate" ((PVar "arr") (PVar "from") (PVar "lineNo") (PVar "target")) (ELetGroup ((lgb "stop" (clause () (EApp (EApp (EVar "min") (EVar "target")) (EApp (EVar "arrayLength") (EVar "arr"))))) (lgb "step" (clause ((PTuple (PVar "i") (PVar "line") (PVar "lineStart"))) (EApp (EApp (EApp (EApp (EVar "go") (EVar "i")) (EVar "line")) (EVar "lineStart")) (EVar "charChunk")))) (lgb "go" (clause ((PVar "i") (PVar "line") (PVar "lineStart") (PVar "k")) (EIf (EBinOp ">=" (EVar "i") (EVar "stop")) (EApp (EVar "WideDone") (ETuple (EVar "line") (EBinOp "+" (EBinOp "-" (EVar "target") (EVar "lineStart")) (ELit (LInt 1))))) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 0))) (EApp (EVar "WideMore") (ETuple (EVar "i") (EVar "line") (EVar "lineStart"))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "\n"))) (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "line") (ELit (LInt 1)))) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "line")) (EVar "lineStart")) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit))))))))) (EApp (EApp (EVar "wideFinish") (EVar "step")) (EApp (EApp (EApp (EApp (EVar "go") (EVar "from")) (EVar "lineNo")) (EVar "from")) (EVar "charChunk")))))
(DTypeSig true "get" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "Json")))))
(DFunDef false "get" ((PVar "key") (PCon "JObject" (PVar "pairs"))) (EApp (EApp (EApp (EApp (EVar "lookupGo") (EVar "key")) (EVar "pairs")) (ELit (LInt 0))) (EApp (EVar "arrayLength") (EVar "pairs"))))
(DFunDef false "get" (PWild PWild) (EVar "None"))
(DTypeSig false "lookupGo" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Array") (TyTuple (TyCon "String") (TyCon "Json"))) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Json")))))))
(DFunDef false "lookupGo" ((PVar "key") (PVar "pairs") (PVar "i0") (PVar "n")) (ELetGroup ((lgb "step" (clause ((PVar "i")) (EApp (EApp (EVar "go") (EVar "i")) (EVar "charChunk")))) (lgb "go" (clause ((PVar "i") (PVar "k")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EApp (EVar "WideDone") (EVar "None")) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 0))) (EApp (EVar "WideMore") (EVar "i")) (EIf (EBinOp "==" (EApp (EVar "fst") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "pairs"))) (EVar "key")) (EApp (EVar "WideDone") (EApp (EVar "Some") (EApp (EVar "snd") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "pairs"))))) (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit))))))))) (EApp (EApp (EVar "wideFinish") (EVar "step")) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "charChunk")))))
(DTypeSig true "at" (TyFun (TyCon "Int") (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "Json")))))
(DFunDef false "at" ((PVar "k") (PCon "JArray" (PVar "arr"))) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "k") (ELit (LInt 0))) (EBinOp "<" (EVar "k") (EApp (EVar "arrayLength") (EVar "arr")))) (EApp (EVar "Some") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "k")) (EVar "arr"))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "at" (PWild PWild) (EVar "None"))
(DTypeSig true "asString" (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "asString" ((PCon "JString" (PVar "s"))) (EApp (EVar "Some") (EVar "s")))
(DFunDef false "asString" (PWild) (EVar "None"))
(DTypeSig true "asInt" (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "asInt" ((PCon "JInt" (PVar "n"))) (EApp (EVar "Some") (EVar "n")))
(DFunDef false "asInt" (PWild) (EVar "None"))
(DTypeSig true "asFloat" (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "Float"))))
(DFunDef false "asFloat" ((PCon "JFloat" (PVar "f"))) (EApp (EVar "Some") (EVar "f")))
(DFunDef false "asFloat" (PWild) (EVar "None"))
(DTypeSig true "asBool" (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "Bool"))))
(DFunDef false "asBool" ((PCon "JBool" (PVar "b"))) (EApp (EVar "Some") (EVar "b")))
(DFunDef false "asBool" (PWild) (EVar "None"))
(DTypeSig true "asArray" (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyApp (TyCon "Array") (TyCon "Json")))))
(DFunDef false "asArray" ((PCon "JArray" (PVar "a"))) (EApp (EVar "Some") (EVar "a")))
(DFunDef false "asArray" (PWild) (EVar "None"))
(DTypeSig true "asObject" (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyApp (TyCon "Array") (TyTuple (TyCon "String") (TyCon "Json"))))))
(DFunDef false "asObject" ((PCon "JObject" (PVar "pairs"))) (EApp (EVar "Some") (EVar "pairs")))
(DFunDef false "asObject" (PWild) (EVar "None"))
(DTypeSig true "asNumber" (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "Float"))))
(DFunDef false "asNumber" ((PCon "JInt" (PVar "n"))) (EApp (EVar "Some") (EApp (EVar "intToFloat") (EVar "n"))))
(DFunDef false "asNumber" ((PCon "JFloat" (PVar "f"))) (EApp (EVar "Some") (EVar "f")))
(DFunDef false "asNumber" (PWild) (EVar "None"))
(DTypeSig false "indexOfStep" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "indexOfStep" ((PVar "s")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "s"))) (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "cs"))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">" (EVar "n") (ELit (LInt 0))) (EApp (EApp (EApp (EVar "allDigits") (EVar "cs")) (ELit (LInt 0))) (EVar "n"))) (EIf (EBinOp "&&" (EBinOp ">" (EVar "n") (ELit (LInt 1))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "cs")) (ELit (LChar "0")))) (EVar "None") (EApp (EVar "toInt") (EVar "s"))) (EVar "None")))))
(DTypeSig false "allDigits" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "allDigits" ((PVar "cs") (PVar "i0") (PVar "n")) (ELetGroup ((lgb "step" (clause ((PVar "i")) (EApp (EApp (EVar "go") (EVar "i")) (EVar "charChunk")))) (lgb "go" (clause ((PVar "i") (PVar "k")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EApp (EVar "WideDone") (EVar "True")) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 0))) (EApp (EVar "WideMore") (EVar "i")) (EIf (EApp (EVar "isDigit") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs"))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EApp (EVar "WideDone") (EVar "False")) (EApp (EVar "$fallthrough") (ELit LUnit))))))))) (EApp (EApp (EVar "wideFinish") (EVar "step")) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "charChunk")))))
(DTypeSig false "kindName" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "kindName" ((PCon "JNull")) (ELit (LString "null")))
(DFunDef false "kindName" ((PCon "JBool" PWild)) (ELit (LString "bool")))
(DFunDef false "kindName" ((PCon "JInt" PWild)) (ELit (LString "int")))
(DFunDef false "kindName" ((PCon "JFloat" PWild)) (ELit (LString "float")))
(DFunDef false "kindName" ((PCon "JString" PWild)) (ELit (LString "string")))
(DFunDef false "kindName" ((PCon "JArray" PWild)) (ELit (LString "array")))
(DFunDef false "kindName" ((PCon "JObject" PWild)) (ELit (LString "object")))
(DTypeSig false "stepInto" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json")))))
(DFunDef false "stepInto" ((PVar "step") (PCon "JObject" (PVar "pairs"))) (EMatch (EApp (EApp (EApp (EApp (EVar "lookupGo") (EVar "step")) (EVar "pairs")) (ELit (LInt 0))) (EApp (EVar "arrayLength") (EVar "pairs"))) (arm (PCon "Some" (PVar "v")) () (EApp (EVar "Ok") (EVar "v"))) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EVar "stringConcat") (EListLit (ELit (LString "no key ")) (EApp (EVar "escapeString") (EVar "step"))))))))
(DFunDef false "stepInto" ((PVar "step") (PCon "JArray" (PVar "arr"))) (EMatch (EApp (EVar "indexOfStep") (EVar "step")) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EVar "stringConcat") (EListLit (ELit (LString "invalid array index ")) (EApp (EVar "escapeString") (EVar "step")))))) (arm (PCon "Some" (PVar "k")) () (EApp (EApp (EVar "indexInto") (EVar "k")) (EVar "arr")))))
(DFunDef false "stepInto" (PWild (PVar "j")) (EApp (EVar "Err") (EApp (EVar "stringConcat") (EListLit (ELit (LString "expected object or array, found ")) (EApp (EVar "kindName") (EVar "j"))))))
(DTypeSig false "indexInto" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyCon "Json")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json")))))
(DFunDef false "indexInto" ((PVar "k") (PVar "arr")) (EIf (EBinOp "<" (EVar "k") (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EVar "Ok") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "k")) (EVar "arr"))) (EIf (EVar "otherwise") (EApp (EVar "Err") (EApp (EVar "stringConcat") (EListLit (ELit (LString "index ")) (EApp (EVar "intToString") (EVar "k")) (ELit (LString " out of range (")) (EApp (EVar "intToString") (EApp (EVar "arrayLength") (EVar "arr"))) (ELit (LString " elements)"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "walkedPath" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "walkedPath" ((PList)) (ELit (LString "<root>")))
(DFunDef false "walkedPath" ((PVar "steps")) (EApp (EApp (EVar "join") (ELit (LString "."))) (EApp (EApp (EVar "map") (EVar "pathStep")) (EApp (EVar "reverseWide") (EVar "steps")))))
(DTypeSig false "pathStep" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "pathStep" ((PVar "step")) (EIf (EBinOp "||" (EBinOp "==" (EVar "step") (ELit (LString ""))) (EApp (EApp (EVar "contains") (ELit (LString "."))) (EVar "step"))) (EApp (EVar "escapeString") (EVar "step")) (EIf (EVar "otherwise") (EVar "step") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "atPathGo" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Json") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json"))))))
(DFunDef false "atPathGo" (PWild (PList) (PVar "j")) (EApp (EVar "Ok") (EVar "j")))
(DFunDef false "atPathGo" ((PVar "walked") (PCons (PVar "step") (PVar "rest")) (PVar "j")) (EMatch (EApp (EApp (EVar "stepInto") (EVar "step")) (EVar "j")) (arm (PCon "Ok" (PVar "next")) () (EApp (EApp (EApp (EVar "atPathGo") (EBinOp "::" (EVar "step") (EVar "walked"))) (EVar "rest")) (EVar "next"))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EApp (EVar "stringConcat") (EListLit (ELit (LString "at ")) (EApp (EVar "walkedPath") (EVar "walked")) (ELit (LString ": ")) (EVar "why")))))))
(DTypeSig true "atPath" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Json") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json")))))
(DFunDef false "atPath" ((PVar "steps") (PVar "j")) (EApp (EApp (EApp (EVar "atPathGo") (EListLit)) (EVar "steps")) (EVar "j")))
(DTypeSig false "newlineAt" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "newlineAt" ((PVar "n") (PVar "level")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "\n")) (EApp (EApp (EVar "repeat") (EBinOp "*" (EVar "n") (EVar "level"))) (ELit (LString " "))))))
(DTypeSig false "prettyInto" (TyFun (TyCon "Int") (TyFun (TyCon "Json") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "prettyInto" ((PVar "n") (PVar "j") (PVar "acc")) (EIf (EApp (EVar "isNested") (EVar "j")) (EApp (EApp (EVar "wideFinish") (EApp (EVar "prettyStep") (EVar "n"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "prettyOpen") (EVar "n")) (EVar "j")) (ELit (LInt 1))) (EVar "acc")) (EListLit)) (EVar "itemChunk"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "stringifyInto") (EVar "j")) (EVar "acc")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeAlias false "PrettyStep" () (TyApp (TyApp (TyCon "WideStep") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Int") (TyApp (TyCon "List") (TyCon "Walk")))) (TyApp (TyCon "List") (TyCon "String"))))
(DTypeSig false "prettyStep" (TyFun (TyCon "Int") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Int") (TyApp (TyCon "List") (TyCon "Walk"))) (TyCon "PrettyStep"))))
(DFunDef false "prettyStep" ((PVar "n") (PTuple (PVar "acc") (PVar "level") (PVar "open"))) (EApp (EApp (EApp (EApp (EApp (EVar "prettyResume") (EVar "n")) (EVar "level")) (EVar "acc")) (EVar "open")) (EVar "itemChunk")))
(DTypeSig false "prettyResume" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Walk")) (TyFun (TyCon "Int") (TyCon "PrettyStep")))))))
(DFunDef false "prettyResume" (PWild PWild (PVar "acc") (PList) PWild) (EApp (EVar "WideDone") (EVar "acc")))
(DFunDef false "prettyResume" ((PVar "n") (PVar "level") (PVar "acc") (PCons (PCon "WalkArray" (PVar "arr") (PVar "i")) (PVar "rest")) (PVar "k")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "prettyElems") (EVar "n")) (EVar "level")) (EVar "arr")) (EVar "i")) (EVar "acc")) (EVar "rest")) (EVar "k")))
(DFunDef false "prettyResume" ((PVar "n") (PVar "level") (PVar "acc") (PCons (PCon "WalkObject" (PVar "pairs") (PVar "i")) (PVar "rest")) (PVar "k")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "prettyMembers") (EVar "n")) (EVar "level")) (EVar "pairs")) (EVar "i")) (EVar "acc")) (EVar "rest")) (EVar "k")))
(DTypeSig false "prettyOpen" (TyFun (TyCon "Int") (TyFun (TyCon "Json") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Walk")) (TyFun (TyCon "Int") (TyCon "PrettyStep"))))))))
(DFunDef false "prettyOpen" ((PVar "n") (PCon "JArray" (PVar "arr")) (PVar "level") (PVar "acc") (PVar "open") (PVar "k")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "prettyElems") (EVar "n")) (EVar "level")) (EVar "arr")) (ELit (LInt 0))) (EBinOp "::" (ELit (LString "[")) (EVar "acc"))) (EVar "open")) (EVar "k")))
(DFunDef false "prettyOpen" ((PVar "n") (PCon "JObject" (PVar "pairs")) (PVar "level") (PVar "acc") (PVar "open") (PVar "k")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "prettyMembers") (EVar "n")) (EVar "level")) (EVar "pairs")) (ELit (LInt 0))) (EBinOp "::" (ELit (LString "{")) (EVar "acc"))) (EVar "open")) (EVar "k")))
(DFunDef false "prettyOpen" ((PVar "n") (PVar "j") (PVar "level") (PVar "acc") (PVar "open") (PVar "k")) (EApp (EApp (EApp (EApp (EApp (EVar "prettyResume") (EVar "n")) (EBinOp "-" (EVar "level") (ELit (LInt 1)))) (EApp (EApp (EVar "stringifyInto") (EVar "j")) (EVar "acc"))) (EVar "open")) (EVar "k")))
(DTypeSig false "prettyElems" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyCon "Json")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Walk")) (TyFun (TyCon "Int") (TyCon "PrettyStep")))))))))
(DFunDef false "prettyElems" ((PVar "n") (PVar "level") (PVar "arr") (PVar "i") (PVar "acc") (PVar "open") (PVar "k")) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 0))) (EApp (EVar "WideMore") (ETuple (EVar "acc") (EVar "level") (EBinOp "::" (EApp (EApp (EVar "WalkArray") (EVar "arr")) (EVar "i")) (EVar "open")))) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EApp (EApp (EApp (EApp (EVar "prettyResume") (EVar "n")) (EBinOp "-" (EVar "level") (ELit (LInt 1)))) (EBinOp "::" (ELit (LString "]")) (EBinOp "::" (EApp (EApp (EVar "newlineAt") (EVar "n")) (EBinOp "-" (EVar "level") (ELit (LInt 1)))) (EVar "acc")))) (EVar "open")) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EIf (EApp (EVar "isNested") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "prettyOpen") (EVar "n")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (EBinOp "+" (EVar "level") (ELit (LInt 1)))) (EApp (EApp (EApp (EApp (EVar "elemHead") (EVar "n")) (EVar "level")) (EVar "i")) (EVar "acc"))) (EBinOp "::" (EApp (EApp (EVar "WalkArray") (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "open"))) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "next") (EApp (EApp (EVar "stringifyInto") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (EApp (EApp (EApp (EApp (EVar "elemHead") (EVar "n")) (EVar "level")) (EVar "i")) (EVar "acc")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "prettyElems") (EVar "n")) (EVar "level")) (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "next")) (EVar "open")) (EBinOp "-" (EVar "k") (ELit (LInt 1)))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "elemHead" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "elemHead" ((PVar "n") (PVar "level") (PVar "i") (PVar "acc")) (EBinOp "::" (EApp (EApp (EVar "newlineAt") (EVar "n")) (EVar "level")) (EIf (EBinOp "==" (EVar "i") (ELit (LInt 0))) (EVar "acc") (EBinOp "::" (ELit (LString ",")) (EVar "acc")))))
(DTypeSig false "prettyMembers" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyTuple (TyCon "String") (TyCon "Json"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Walk")) (TyFun (TyCon "Int") (TyCon "PrettyStep")))))))))
(DFunDef false "prettyMembers" ((PVar "n") (PVar "level") (PVar "pairs") (PVar "i") (PVar "acc") (PVar "open") (PVar "k")) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 0))) (EApp (EVar "WideMore") (ETuple (EVar "acc") (EVar "level") (EBinOp "::" (EApp (EApp (EVar "WalkObject") (EVar "pairs")) (EVar "i")) (EVar "open")))) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "pairs"))) (EApp (EApp (EApp (EApp (EApp (EVar "prettyResume") (EVar "n")) (EBinOp "-" (EVar "level") (ELit (LInt 1)))) (EBinOp "::" (ELit (LString "}")) (EBinOp "::" (EApp (EApp (EVar "newlineAt") (EVar "n")) (EBinOp "-" (EVar "level") (ELit (LInt 1)))) (EVar "acc")))) (EVar "open")) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "p") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "pairs"))) (DoLet false false (PVar "keyed") (EApp (EApp (EApp (EApp (EApp (EVar "memberHead") (EVar "n")) (EVar "level")) (EApp (EVar "fst") (EVar "p"))) (EVar "i")) (EVar "acc"))) (DoExpr (EIf (EApp (EVar "isNested") (EApp (EVar "snd") (EVar "p"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "prettyOpen") (EVar "n")) (EApp (EVar "snd") (EVar "p"))) (EBinOp "+" (EVar "level") (ELit (LInt 1)))) (EVar "keyed")) (EBinOp "::" (EApp (EApp (EVar "WalkObject") (EVar "pairs")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "open"))) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "prettyMembers") (EVar "n")) (EVar "level")) (EVar "pairs")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EApp (EVar "stringifyInto") (EApp (EVar "snd") (EVar "p"))) (EVar "keyed"))) (EVar "open")) (EBinOp "-" (EVar "k") (ELit (LInt 1))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "memberHead" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "memberHead" ((PVar "n") (PVar "level") (PVar "key") (PVar "i") (PVar "acc")) (EBinOp "::" (ELit (LString ": ")) (EBinOp "::" (EApp (EVar "escapeString") (EVar "key")) (EBinOp "::" (EApp (EApp (EVar "newlineAt") (EVar "n")) (EVar "level")) (EIf (EBinOp "==" (EVar "i") (ELit (LInt 0))) (EVar "acc") (EBinOp "::" (ELit (LString ",")) (EVar "acc")))))))
(DTypeSig true "pretty" (TyFun (TyCon "Int") (TyFun (TyCon "Json") (TyCon "String"))))
(DFunDef false "pretty" ((PVar "n") (PVar "j")) (EApp (EVar "stringConcat") (EApp (EVar "reverseWide") (EApp (EApp (EApp (EVar "prettyInto") (EApp (EApp (EVar "max") (ELit (LInt 0))) (EVar "n"))) (EVar "j")) (EListLit)))))
(DTypeSig false "lineEndUpTo" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "lineEndUpTo" ((PVar "arr") (PVar "i") (PVar "k")) (EIf (EBinOp "||" (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "\n")))) (EVar "i") (EIf (EBinOp "==" (EVar "k") (ELit (LInt 0))) (EVar "i") (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "lineEndUpTo") (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "lineEnd" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "lineEnd" ((PVar "arr") (PVar "i")) (EApp (EApp (EVar "wideScan") (EApp (EVar "lineEndUpTo") (EVar "arr"))) (EVar "i")))
(DTypeSig false "blankBetween" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "blankBetween" ((PVar "arr") (PVar "i") (PVar "e")) (EBinOp ">=" (EApp (EApp (EApp (EVar "skipWsLimit") (EVar "arr")) (EVar "i")) (EVar "e")) (EVar "e")))
(DTypeSig false "parseLinesGo" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json"))) (TyFun (TyCon "Int") (TyCon "LineStep")))))))
(DFunDef false "parseLinesGo" ((PVar "arr") (PVar "start") (PVar "lineNo") (PVar "acc") (PVar "k")) (EIf (EBinOp ">" (EVar "start") (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EVar "WideDone") (EVar "acc")) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 0))) (EApp (EVar "WideMore") (ETuple (EVar "start") (EVar "lineNo") (EVar "acc"))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "e") (EApp (EApp (EVar "lineEnd") (EVar "arr")) (EVar "start"))) (DoLet false false (PVar "next") (EApp (EApp (EApp (EVar "parseLinesGo") (EVar "arr")) (EBinOp "+" (EVar "e") (ELit (LInt 1)))) (EBinOp "+" (EVar "lineNo") (ELit (LInt 1))))) (DoExpr (EIf (EApp (EApp (EApp (EVar "blankBetween") (EVar "arr")) (EVar "start")) (EVar "e")) (EApp (EApp (EVar "next") (EVar "acc")) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EApp (EApp (EVar "next") (EBinOp "::" (EApp (EApp (EVar "parseTop") (EApp (EApp (EApp (EVar "faultText") (EVar "arr")) (EVar "start")) (EVar "lineNo"))) (EApp (EApp (EApp (EVar "sliceChars") (EVar "arr")) (EVar "start")) (EVar "e"))) (EVar "acc"))) (EBinOp "-" (EVar "k") (ELit (LInt 1))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "parseLinesStep" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json")))) (TyCon "LineStep"))))
(DFunDef false "parseLinesStep" ((PVar "arr") (PTuple (PVar "start") (PVar "lineNo") (PVar "acc"))) (EApp (EApp (EApp (EApp (EApp (EVar "parseLinesGo") (EVar "arr")) (EVar "start")) (EVar "lineNo")) (EVar "acc")) (EVar "itemChunk")))
(DTypeSig false "sliceChars" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Array") (TyCon "Char"))))))
(DFunDef false "sliceChars" ((PVar "arr") (PVar "start") (PVar "end")) (EIf (EBinOp "<=" (EVar "end") (EVar "start")) (EArrayLit) (EBlock (DoLet false false (PVar "out") (EApp (EApp (EVar "arrayMake") (EBinOp "-" (EVar "end") (EVar "start"))) (ELit (LChar " ")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "arrayBlit") (EVar "arr")) (EVar "start")) (EVar "out")) (ELit (LInt 0))) (EBinOp "-" (EVar "end") (EVar "start")))) (DoExpr (EVar "out")))))
(DTypeSig true "parseLines" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json")))))
(DFunDef false "parseLines" ((PVar "s")) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "stringToChars") (EVar "s"))) (DoExpr (EApp (EVar "reverseWide") (EApp (EApp (EVar "wideFinish") (EApp (EVar "parseLinesStep") (EVar "arr"))) (EApp (EApp (EApp (EApp (EApp (EVar "parseLinesGo") (EVar "arr")) (ELit (LInt 0))) (ELit (LInt 1))) (EListLit)) (EVar "itemChunk")))))))
(DTypeSig true "stringifyLines" (TyFun (TyApp (TyCon "List") (TyCon "Json")) (TyCon "String")))
(DFunDef false "stringifyLines" ((PVar "js")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EApp (EVar "stringifyLinesGo") (EVar "js")) (EListLit)) (EVar "itemChunk")) (EApp (EVar "wideFinish") (EVar "stringifyLinesStep"))) (EVar "reverseWide")) (EVar "stringConcat")))
(DTypeSig false "stringifyLinesStep" (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Json")) (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyApp (TyCon "WideStep") (TyTuple (TyApp (TyCon "List") (TyCon "Json")) (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "stringifyLinesStep" ((PTuple (PVar "js") (PVar "acc"))) (EApp (EApp (EApp (EVar "stringifyLinesGo") (EVar "js")) (EVar "acc")) (EVar "itemChunk")))
(DTypeSig false "stringifyLinesGo" (TyFun (TyApp (TyCon "List") (TyCon "Json")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "WideStep") (TyTuple (TyApp (TyCon "List") (TyCon "Json")) (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "stringifyLinesGo" ((PVar "js") (PVar "acc") (PVar "k")) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 0))) (EApp (EVar "WideMore") (ETuple (EVar "js") (EVar "acc"))) (EIf (EVar "otherwise") (EMatch (EVar "js") (arm (PList) () (EApp (EVar "WideDone") (EVar "acc"))) (arm (PCons (PVar "j") (PVar "rest")) () (EApp (EApp (EApp (EVar "stringifyLinesGo") (EVar "rest")) (EBinOp "::" (ELit (LString "\n")) (EBinOp "::" (EApp (EVar "stringify") (EVar "j")) (EVar "acc")))) (EBinOp "-" (EVar "k") (ELit (LInt 1)))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DData Private "EqWalk" () ((variant "EqArrays" (ConPos (TyApp (TyCon "Array") (TyCon "Json")) (TyApp (TyCon "Array") (TyCon "Json")) (TyCon "Int"))) (variant "EqObjects" (ConPos (TyApp (TyCon "Array") (TyTuple (TyCon "String") (TyCon "Json"))) (TyApp (TyCon "Array") (TyTuple (TyCon "String") (TyCon "Json"))) (TyCon "Int")))) ())
(DTypeAlias false "EqStep" () (TyApp (TyApp (TyCon "WideStep") (TyApp (TyCon "List") (TyCon "EqWalk"))) (TyCon "Bool")))
(DTypeSig false "arrEqJson" (TyFun (TyApp (TyCon "Array") (TyCon "Json")) (TyFun (TyApp (TyCon "Array") (TyCon "Json")) (TyCon "Bool"))))
(DFunDef false "arrEqJson" ((PVar "a") (PVar "b")) (EApp (EApp (EVar "wideFinish") (EVar "eqStep")) (EApp (EApp (EApp (EApp (EApp (EVar "eqElems") (EVar "a")) (EVar "b")) (ELit (LInt 0))) (EListLit)) (EVar "itemChunk"))))
(DTypeSig false "objEqJson" (TyFun (TyApp (TyCon "Array") (TyTuple (TyCon "String") (TyCon "Json"))) (TyFun (TyApp (TyCon "Array") (TyTuple (TyCon "String") (TyCon "Json"))) (TyCon "Bool"))))
(DFunDef false "objEqJson" ((PVar "a") (PVar "b")) (EApp (EApp (EVar "wideFinish") (EVar "eqStep")) (EApp (EApp (EApp (EApp (EApp (EVar "eqMembers") (EVar "a")) (EVar "b")) (ELit (LInt 0))) (EListLit)) (EVar "itemChunk"))))
(DTypeSig false "eqStep" (TyFun (TyApp (TyCon "List") (TyCon "EqWalk")) (TyCon "EqStep")))
(DFunDef false "eqStep" ((PVar "open")) (EApp (EApp (EVar "eqResume") (EVar "open")) (EVar "itemChunk")))
(DTypeSig false "eqResume" (TyFun (TyApp (TyCon "List") (TyCon "EqWalk")) (TyFun (TyCon "Int") (TyCon "EqStep"))))
(DFunDef false "eqResume" ((PList) PWild) (EApp (EVar "WideDone") (EVar "True")))
(DFunDef false "eqResume" ((PCons (PCon "EqArrays" (PVar "a") (PVar "b") (PVar "i")) (PVar "rest")) (PVar "k")) (EApp (EApp (EApp (EApp (EApp (EVar "eqElems") (EVar "a")) (EVar "b")) (EVar "i")) (EVar "rest")) (EVar "k")))
(DFunDef false "eqResume" ((PCons (PCon "EqObjects" (PVar "a") (PVar "b") (PVar "i")) (PVar "rest")) (PVar "k")) (EApp (EApp (EApp (EApp (EApp (EVar "eqMembers") (EVar "a")) (EVar "b")) (EVar "i")) (EVar "rest")) (EVar "k")))
(DTypeSig false "eqElems" (TyFun (TyApp (TyCon "Array") (TyCon "Json")) (TyFun (TyApp (TyCon "Array") (TyCon "Json")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "EqWalk")) (TyFun (TyCon "Int") (TyCon "EqStep")))))))
(DFunDef false "eqElems" ((PVar "a") (PVar "b") (PVar "i") (PVar "open") (PVar "k")) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 0))) (EApp (EVar "WideMore") (EBinOp "::" (EApp (EApp (EApp (EVar "EqArrays") (EVar "a")) (EVar "b")) (EVar "i")) (EVar "open"))) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "a"))) (EApp (EApp (EVar "eqResume") (EVar "open")) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EIf (EApp (EVar "isNested") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "a"))) (EApp (EApp (EApp (EApp (EVar "eqOpen") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "a"))) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "b"))) (EBinOp "::" (EApp (EApp (EApp (EVar "EqArrays") (EVar "a")) (EVar "b")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "open"))) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EIf (EApp (EApp (EVar "eq") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "a"))) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "b"))) (EApp (EApp (EApp (EApp (EApp (EVar "eqElems") (EVar "a")) (EVar "b")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "open")) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EApp (EVar "WideDone") (EVar "False")) (EApp (EVar "$fallthrough") (ELit LUnit))))))))
(DTypeSig false "eqMembers" (TyFun (TyApp (TyCon "Array") (TyTuple (TyCon "String") (TyCon "Json"))) (TyFun (TyApp (TyCon "Array") (TyTuple (TyCon "String") (TyCon "Json"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "EqWalk")) (TyFun (TyCon "Int") (TyCon "EqStep")))))))
(DFunDef false "eqMembers" ((PVar "a") (PVar "b") (PVar "i") (PVar "open") (PVar "k")) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 0))) (EApp (EVar "WideMore") (EBinOp "::" (EApp (EApp (EApp (EVar "EqObjects") (EVar "a")) (EVar "b")) (EVar "i")) (EVar "open"))) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "a"))) (EApp (EApp (EVar "eqResume") (EVar "open")) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "pa") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "a"))) (DoLet false false (PVar "pb") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "b"))) (DoExpr (EIf (EBinOp "/=" (EApp (EVar "fst") (EVar "pa")) (EApp (EVar "fst") (EVar "pb"))) (EApp (EVar "WideDone") (EVar "False")) (EIf (EApp (EVar "isNested") (EApp (EVar "snd") (EVar "pa"))) (EApp (EApp (EApp (EApp (EVar "eqOpen") (EApp (EVar "snd") (EVar "pa"))) (EApp (EVar "snd") (EVar "pb"))) (EBinOp "::" (EApp (EApp (EApp (EVar "EqObjects") (EVar "a")) (EVar "b")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "open"))) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EIf (EApp (EApp (EVar "eq") (EApp (EVar "snd") (EVar "pa"))) (EApp (EVar "snd") (EVar "pb"))) (EApp (EApp (EApp (EApp (EApp (EVar "eqMembers") (EVar "a")) (EVar "b")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "open")) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EApp (EVar "WideDone") (EVar "False"))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "eqOpen" (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyApp (TyCon "List") (TyCon "EqWalk")) (TyFun (TyCon "Int") (TyCon "EqStep"))))))
(DFunDef false "eqOpen" ((PCon "JArray" (PVar "a")) (PCon "JArray" (PVar "b")) (PVar "open") (PVar "k")) (EIf (EBinOp "==" (EApp (EVar "arrayLength") (EVar "a")) (EApp (EVar "arrayLength") (EVar "b"))) (EApp (EApp (EApp (EApp (EApp (EVar "eqElems") (EVar "a")) (EVar "b")) (ELit (LInt 0))) (EVar "open")) (EVar "k")) (EApp (EVar "WideDone") (EVar "False"))))
(DFunDef false "eqOpen" ((PCon "JObject" (PVar "a")) (PCon "JObject" (PVar "b")) (PVar "open") (PVar "k")) (EIf (EBinOp "==" (EApp (EVar "arrayLength") (EVar "a")) (EApp (EVar "arrayLength") (EVar "b"))) (EApp (EApp (EApp (EApp (EApp (EVar "eqMembers") (EVar "a")) (EVar "b")) (ELit (LInt 0))) (EVar "open")) (EVar "k")) (EApp (EVar "WideDone") (EVar "False"))))
(DFunDef false "eqOpen" (PWild PWild PWild PWild) (EApp (EVar "WideDone") (EVar "False")))
(DImpl true "Eq" ((TyCon "Json")) () ((im "eq" ((PCon "JNull") (PCon "JNull")) (EVar "True")) (im "eq" ((PCon "JBool" (PVar "a")) (PCon "JBool" (PVar "b"))) (EBinOp "==" (EVar "a") (EVar "b"))) (im "eq" ((PCon "JInt" (PVar "a")) (PCon "JInt" (PVar "b"))) (EBinOp "==" (EVar "a") (EVar "b"))) (im "eq" ((PCon "JFloat" (PVar "a")) (PCon "JFloat" (PVar "b"))) (EBinOp "==" (EVar "a") (EVar "b"))) (im "eq" ((PCon "JString" (PVar "a")) (PCon "JString" (PVar "b"))) (EBinOp "==" (EVar "a") (EVar "b"))) (im "eq" ((PCon "JArray" (PVar "a")) (PCon "JArray" (PVar "b"))) (EBinOp "&&" (EBinOp "==" (EApp (EVar "arrayLength") (EVar "a")) (EApp (EVar "arrayLength") (EVar "b"))) (EApp (EApp (EVar "arrEqJson") (EVar "a")) (EVar "b")))) (im "eq" ((PCon "JObject" (PVar "a")) (PCon "JObject" (PVar "b"))) (EBinOp "&&" (EBinOp "==" (EApp (EVar "arrayLength") (EVar "a")) (EApp (EVar "arrayLength") (EVar "b"))) (EApp (EApp (EVar "objEqJson") (EVar "a")) (EVar "b")))) (im "eq" (PWild PWild) (EVar "False"))))
(DImpl true "Debug" ((TyCon "Json")) () ((im "debug" ((PVar "j")) (EApp (EVar "stringify") (EVar "j")))))
(DImpl true "Display" ((TyCon "Json")) () ((im "display" ((PVar "j")) (EApp (EVar "stringify") (EVar "j")))))
(DProp false "parse-then-stringify round-trips a JInt" ((pp "n" (TyCon "Int"))) (EBinOp "==" (EApp (EVar "parse") (EApp (EVar "stringify") (EApp (EVar "JInt") (EVar "n")))) (EApp (EVar "Ok") (EApp (EVar "JInt") (EVar "n")))))
(DProp false "parse-then-stringify round-trips a JString (exercises escaping)" ((pp "s" (TyCon "String"))) (EBinOp "==" (EApp (EVar "parse") (EApp (EVar "stringify") (EApp (EVar "JString") (EVar "s")))) (EApp (EVar "Ok") (EApp (EVar "JString") (EVar "s")))))
(DProp false "parse-then-stringify round-trips a JBool" ((pp "b" (TyCon "Bool"))) (EBinOp "==" (EApp (EVar "parse") (EApp (EVar "stringify") (EApp (EVar "JBool") (EVar "b")))) (EApp (EVar "Ok") (EApp (EVar "JBool") (EVar "b")))))
(DProp false "parse-then-stringify round-trips an int JArray" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "j") (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EVar "JInt")) (EVar "xs")))) (DoExpr (EBinOp "==" (EApp (EVar "parse") (EApp (EVar "stringify") (EVar "j"))) (EApp (EVar "Ok") (EVar "j"))))))
(DProp false "parse-then-stringify round-trips a JObject" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "j") (EApp (EVar "jObject") (EApp (EApp (EVar "map") (ELam ((PVar "n")) (ETuple (EApp (EVar "intToString") (EVar "n")) (EApp (EVar "JInt") (EVar "n"))))) (EVar "xs")))) (DoExpr (EBinOp "==" (EApp (EVar "parse") (EApp (EVar "stringify") (EVar "j"))) (EApp (EVar "Ok") (EVar "j"))))))
(DProp false "asInt (JInt n) == Some n" ((pp "n" (TyCon "Int"))) (EBinOp "==" (EApp (EVar "asInt") (EApp (EVar "JInt") (EVar "n"))) (EApp (EVar "Some") (EVar "n"))))
(DProp false "asString (JString s) == Some s" ((pp "s" (TyCon "String"))) (EBinOp "==" (EApp (EVar "asString") (EApp (EVar "JString") (EVar "s"))) (EApp (EVar "Some") (EVar "s"))))
(DProp false "asBool (JBool b) == Some b" ((pp "b" (TyCon "Bool"))) (EBinOp "==" (EApp (EVar "asBool") (EApp (EVar "JBool") (EVar "b"))) (EApp (EVar "Some") (EVar "b"))))
(DProp false "asFloat (JFloat f) == Some f" ((pp "f" (TyCon "Float"))) (EBinOp "==" (EApp (EVar "asFloat") (EApp (EVar "JFloat") (EVar "f"))) (EApp (EVar "Some") (EVar "f"))))
(DProp false "asArray recovers a built JArray" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "arr") (EApp (EApp (EVar "map") (EVar "JInt")) (EVar "xs"))) (DoExpr (EBinOp "==" (EApp (EApp (EVar "map") (EVar "JArray")) (EApp (EVar "asArray") (EApp (EVar "jArray") (EVar "arr")))) (EApp (EVar "Some") (EApp (EVar "jArray") (EVar "arr")))))))
(DProp false "asObject recovers a built JObject" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "j") (EApp (EVar "jObject") (EApp (EApp (EVar "map") (ELam ((PVar "n")) (ETuple (EApp (EVar "intToString") (EVar "n")) (EApp (EVar "JInt") (EVar "n"))))) (EVar "xs")))) (DoExpr (EBinOp "==" (EApp (EApp (EVar "map") (EVar "JObject")) (EApp (EVar "asObject") (EVar "j"))) (EApp (EVar "Some") (EVar "j"))))))
(DProp false "asObject rejects every non-object variant" ((pp "n" (TyCon "Int"))) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "asObject") (EApp (EVar "JInt") (EVar "n"))) (EVar "None")) (EBinOp "==" (EApp (EVar "asObject") (EVar "JNull")) (EVar "None"))) (EBinOp "==" (EApp (EVar "asObject") (EApp (EVar "JString") (EApp (EVar "intToString") (EVar "n")))) (EVar "None"))) (EBinOp "==" (EApp (EVar "asObject") (EApp (EVar "jArray") (EListLit (EApp (EVar "JInt") (EVar "n"))))) (EVar "None"))))
(DProp false "at k recovers the k-th element of a JArray" ((pp "n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "k") (EIf (EBinOp "<" (EVar "n") (ELit (LInt 0))) (EBinOp "-" (ELit (LInt 0)) (EVar "n")) (EVar "n"))) (DoExpr (EBinOp "==" (EApp (EApp (EVar "at") (EVar "k")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EVar "JInt")) (ERangeList (ELit (LInt 0)) (EVar "k") true)))) (EApp (EVar "Some") (EApp (EVar "JInt") (EVar "k")))))))
(DProp false "get finds an inserted key" ((pp "k" (TyCon "Int")) (pp "v" (TyCon "Int"))) (EBinOp "==" (EApp (EApp (EVar "get") (EApp (EVar "intToString") (EVar "k"))) (EApp (EVar "jObject") (EListLit (ETuple (EApp (EVar "intToString") (EVar "k")) (EApp (EVar "JInt") (EVar "v")))))) (EApp (EVar "Some") (EApp (EVar "JInt") (EVar "v")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("core") ((mem "Ordering" true) (mem "Debug" false) (mem "Display" false) (mem "Option" false) (mem "Result" false) (mem "map" false))))
(DUse false (UseName ("array")))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "isAlphaAscii" false) (mem "isDigit" false) (mem "join" false) (mem "repeat" false) (mem "toInt" false))))
(DData Public "Json" () ((variant "JNull" (ConPos)) (variant "JBool" (ConPos (TyCon "Bool"))) (variant "JInt" (ConPos (TyCon "Int"))) (variant "JFloat" (ConPos (TyCon "Float"))) (variant "JString" (ConPos (TyCon "String"))) (variant "JArray" (ConPos (TyApp (TyCon "Array") (TyCon "Json")))) (variant "JObject" (ConPos (TyApp (TyCon "Array") (TyTuple (TyCon "String") (TyCon "Json")))))) ())
(DTypeSig true "jArray" (TyFun (TyApp (TyCon "List") (TyCon "Json")) (TyCon "Json")))
(DFunDef false "jArray" ((PVar "xs")) (EApp (EVar "JArray") (EApp (EVar "arrayFromList") (EVar "xs"))))
(DTypeSig true "jObject" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyCon "Json")))
(DFunDef false "jObject" ((PVar "xs")) (EApp (EVar "JObject") (EApp (EVar "arrayFromList") (EVar "xs"))))
(DTypeSig false "charOfCode" (TyFun (TyCon "Int") (TyCon "Char")))
(DFunDef false "charOfCode" ((PVar "k")) (EApp (EApp (EVar "optionOr") (ELit (LChar " "))) (EApp (EVar "charFromCode") (EVar "k"))))
(DData Private "WideStep" ("s" "r") ((variant "WideMore" (ConPos (TyVar "s"))) (variant "WideDone" (ConPos (TyVar "r")))) ())
(DTypeSig false "charChunk" (TyCon "Int"))
(DFunDef false "charChunk" () (ELit (LInt 256)))
(DTypeSig false "itemChunk" (TyCon "Int"))
(DFunDef false "itemChunk" () (ELit (LInt 32)))
(DTypeAlias false "PieceStep" () (TyApp (TyApp (TyCon "WideStep") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyCon "String"))))
(DTypeAlias false "StrStep" () (TyApp (TyApp (TyCon "WideStep") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyApp (TyCon "Result") (TyCon "Fault")) (TyTuple (TyCon "String") (TyCon "Int")))))
(DTypeAlias false "LineStep" () (TyApp (TyApp (TyCon "WideStep") (TyTuple (TyCon "Int") (TyCon "Int") (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json"))))) (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json")))))
(DTypeSig false "wideFinish" (TyFun (TyFun (TyVar "s") (TyApp (TyApp (TyCon "WideStep") (TyVar "s")) (TyVar "r"))) (TyFun (TyApp (TyApp (TyCon "WideStep") (TyVar "s")) (TyVar "r")) (TyVar "r"))))
(DFunDef false "wideFinish" ((PVar "step") (PVar "first")) (EApp (EApp (EApp (EVar "wideOuter") (EVar "step")) (ELit (LInt 0))) (EVar "first")))
(DTypeSig false "wideOuter" (TyFun (TyFun (TyVar "s") (TyApp (TyApp (TyCon "WideStep") (TyVar "s")) (TyVar "r"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "WideStep") (TyVar "s")) (TyVar "r")) (TyVar "r")))))
(DFunDef false "wideOuter" (PWild PWild (PCon "WideDone" (PVar "r"))) (EVar "r"))
(DFunDef false "wideOuter" ((PVar "step") (PVar "k") (PCon "WideMore" (PVar "s"))) (EApp (EApp (EApp (EVar "wideOuter") (EVar "step")) (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EApp (EApp (EApp (EVar "wideBurst") (EVar "step")) (EVar "k")) (EVar "s"))))
(DTypeSig false "wideBurst" (TyFun (TyFun (TyVar "s") (TyApp (TyApp (TyCon "WideStep") (TyVar "s")) (TyVar "r"))) (TyFun (TyCon "Int") (TyFun (TyVar "s") (TyApp (TyApp (TyCon "WideStep") (TyVar "s")) (TyVar "r"))))))
(DFunDef false "wideBurst" ((PVar "step") (PVar "k") (PVar "s")) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 0))) (EApp (EVar "step") (EVar "s")) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EVar "wideBurst") (EVar "step")) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EVar "s")) (arm (PCon "WideDone" (PVar "r")) () (EApp (EVar "WideDone") (EVar "r"))) (arm (PCon "WideMore" (PVar "s1")) () (EApp (EApp (EApp (EVar "wideBurst") (EVar "step")) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EVar "s1")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "wideScan" (TyFun (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "wideScan" ((PVar "up") (PVar "i")) (EBlock (DoLet false false (PVar "j") (EApp (EApp (EVar "up") (EVar "i")) (EVar "charChunk"))) (DoExpr (EIf (EBinOp "==" (EBinOp "-" (EVar "j") (EVar "i")) (EVar "charChunk")) (EApp (EApp (EVar "wideFinish") (EApp (EVar "wideScanStep") (EVar "up"))) (EApp (EVar "WideMore") (EVar "j"))) (EVar "j")))))
(DTypeSig false "wideScanStep" (TyFun (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "WideStep") (TyCon "Int")) (TyCon "Int")))))
(DFunDef false "wideScanStep" ((PVar "up") (PVar "i")) (EBlock (DoLet false false (PVar "j") (EApp (EApp (EVar "up") (EVar "i")) (EVar "charChunk"))) (DoExpr (EIf (EBinOp "==" (EBinOp "-" (EVar "j") (EVar "i")) (EVar "charChunk")) (EApp (EVar "WideMore") (EVar "j")) (EApp (EVar "WideDone") (EVar "j"))))))
(DTypeSig false "reverseWide" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "reverseWide" ((PVar "xs")) (EApp (EApp (EVar "wideFinish") (EVar "reverseStep")) (EApp (EApp (EApp (EVar "reverseUpTo") (EVar "xs")) (EListLit)) (EVar "charChunk"))))
(DTypeSig false "reverseStep" (TyFun (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))) (TyApp (TyApp (TyCon "WideStep") (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "reverseStep" ((PTuple (PVar "xs") (PVar "acc"))) (EApp (EApp (EApp (EVar "reverseUpTo") (EVar "xs")) (EVar "acc")) (EVar "charChunk")))
(DTypeSig false "reverseUpTo" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "WideStep") (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))) (TyApp (TyCon "List") (TyVar "a")))))))
(DFunDef false "reverseUpTo" ((PVar "xs") (PVar "acc") (PVar "k")) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 0))) (EApp (EVar "WideMore") (ETuple (EVar "xs") (EVar "acc"))) (EIf (EVar "otherwise") (EMatch (EVar "xs") (arm (PList) () (EApp (EVar "WideDone") (EVar "acc"))) (arm (PCons (PVar "y") (PVar "ys")) () (EApp (EApp (EApp (EVar "reverseUpTo") (EVar "ys")) (EBinOp "::" (EVar "y") (EVar "acc"))) (EBinOp "-" (EVar "k") (ELit (LInt 1)))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "renderFloat" (TyFun (TyCon "Float") (TyCon "String")))
(DFunDef false "renderFloat" ((PVar "f")) (EIf (EBinOp "==" (EBinOp "-" (EVar "f") (EVar "f")) (ELit (LFloat 0.0))) (EApp (EVar "fixTrailingDot") (EApp (EVar "floatToString") (EVar "f"))) (EIf (EVar "otherwise") (ELit (LString "null")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "fixTrailingDot" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "fixTrailingDot" ((PVar "s")) (EApp (EApp (EVar "fixTrailingDotGo") (EVar "s")) (EApp (EVar "stringToChars") (EVar "s"))))
(DTypeSig false "fixTrailingDotGo" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyCon "String"))))
(DFunDef false "fixTrailingDotGo" ((PVar "s") (PVar "arr")) (EIf (EBinOp "&&" (EBinOp ">" (EApp (EVar "arrayLength") (EVar "arr")) (ELit (LInt 0))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EApp (EVar "arrayLength") (EVar "arr")) (ELit (LInt 1)))) (EVar "arr")) (ELit (LChar ".")))) (EApp (EVar "stringConcat") (EListLit (EVar "s") (ELit (LString "0")))) (EIf (EVar "otherwise") (EVar "s") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "hexDigit" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "hexDigit" ((PVar "d")) (EApp (EApp (EApp (EVar "stringSlice") (EVar "d")) (EBinOp "+" (EVar "d") (ELit (LInt 1)))) (ELit (LString "0123456789abcdef"))))
(DTypeSig false "unicodeEscape" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "unicodeEscape" ((PVar "code")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "\\u00")) (EApp (EVar "hexDigit") (EBinOp "/" (EVar "code") (ELit (LInt 16)))) (EApp (EVar "hexDigit") (EBinOp "%" (EVar "code") (ELit (LInt 16)))))))
(DTypeSig false "escapeChar" (TyFun (TyCon "Char") (TyCon "String")))
(DFunDef false "escapeChar" ((PVar "c")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\""))) (ELit (LString "\\\"")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\\"))) (ELit (LString "\\\\")) (EIf (EBinOp "==" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 8))) (ELit (LString "\\b")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\t"))) (ELit (LString "\\t")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\n"))) (ELit (LString "\\n")) (EIf (EBinOp "==" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 12))) (ELit (LString "\\f")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\r"))) (ELit (LString "\\r")) (EIf (EBinOp "<" (EVar "c") (ELit (LChar " "))) (EApp (EVar "unicodeEscape") (EApp (EVar "charCode") (EVar "c"))) (EIf (EVar "otherwise") (EApp (EVar "charToStr") (EVar "c")) (EApp (EVar "$fallthrough") (ELit LUnit))))))))))))
(DTypeSig false "escapeGo" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyCon "PieceStep"))))))
(DFunDef false "escapeGo" ((PVar "arr") (PVar "i") (PVar "acc") (PVar "k")) (EIf (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EApp (EVar "WideDone") (EVar "acc")) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 0))) (EApp (EVar "WideMore") (ETuple (EVar "i") (EVar "acc"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "escapeGo") (EVar "arr")) (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EBinOp "::" (EApp (EVar "escapeChar") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (EVar "acc"))) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "escapeStep" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))) (TyCon "PieceStep"))))
(DFunDef false "escapeStep" ((PVar "arr") (PTuple (PVar "i") (PVar "acc"))) (EApp (EApp (EApp (EApp (EVar "escapeGo") (EVar "arr")) (EVar "i")) (EVar "acc")) (EVar "charChunk")))
(DTypeSig false "escapeString" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "escapeString" ((PVar "s")) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "stringToChars") (EVar "s"))) (DoLet false false (PVar "pieces") (EApp (EApp (EVar "wideFinish") (EApp (EVar "escapeStep") (EVar "arr"))) (EApp (EApp (EApp (EApp (EVar "escapeGo") (EVar "arr")) (EBinOp "-" (EApp (EVar "arrayLength") (EVar "arr")) (ELit (LInt 1)))) (EListLit (ELit (LString "\"")))) (EVar "charChunk")))) (DoExpr (EApp (EVar "stringConcat") (EBinOp "::" (ELit (LString "\"")) (EVar "pieces"))))))
(DData Private "Walk" () ((variant "WalkArray" (ConPos (TyApp (TyCon "Array") (TyCon "Json")) (TyCon "Int"))) (variant "WalkObject" (ConPos (TyApp (TyCon "Array") (TyTuple (TyCon "String") (TyCon "Json"))) (TyCon "Int")))) ())
(DTypeAlias false "WriteStep" () (TyApp (TyApp (TyCon "WideStep") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Walk")))) (TyApp (TyCon "List") (TyCon "String"))))
(DTypeSig false "stringifyInto" (TyFun (TyCon "Json") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "stringifyInto" ((PCon "JNull") (PVar "acc")) (EBinOp "::" (ELit (LString "null")) (EVar "acc")))
(DFunDef false "stringifyInto" ((PCon "JBool" (PCon "True")) (PVar "acc")) (EBinOp "::" (ELit (LString "true")) (EVar "acc")))
(DFunDef false "stringifyInto" ((PCon "JBool" (PCon "False")) (PVar "acc")) (EBinOp "::" (ELit (LString "false")) (EVar "acc")))
(DFunDef false "stringifyInto" ((PCon "JInt" (PVar "n")) (PVar "acc")) (EBinOp "::" (EApp (EVar "intToString") (EVar "n")) (EVar "acc")))
(DFunDef false "stringifyInto" ((PCon "JFloat" (PVar "f")) (PVar "acc")) (EBinOp "::" (EApp (EVar "renderFloat") (EVar "f")) (EVar "acc")))
(DFunDef false "stringifyInto" ((PCon "JString" (PVar "s")) (PVar "acc")) (EBinOp "::" (EApp (EVar "escapeString") (EVar "s")) (EVar "acc")))
(DFunDef false "stringifyInto" ((PCon "JArray" (PVar "arr")) (PVar "acc")) (EIf (EBinOp "==" (EApp (EVar "arrayLength") (EVar "arr")) (ELit (LInt 0))) (EBinOp "::" (ELit (LString "[]")) (EVar "acc")) (EIf (EVar "otherwise") (EApp (EApp (EVar "wideFinish") (EVar "writeStep")) (EApp (EApp (EApp (EApp (EApp (EVar "writeElems") (EVar "arr")) (ELit (LInt 0))) (EBinOp "::" (ELit (LString "[")) (EVar "acc"))) (EListLit)) (EVar "itemChunk"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "stringifyInto" ((PCon "JObject" (PVar "pairs")) (PVar "acc")) (EIf (EBinOp "==" (EApp (EVar "arrayLength") (EVar "pairs")) (ELit (LInt 0))) (EBinOp "::" (ELit (LString "{}")) (EVar "acc")) (EIf (EVar "otherwise") (EApp (EApp (EVar "wideFinish") (EVar "writeStep")) (EApp (EApp (EApp (EApp (EApp (EVar "writeMembers") (EVar "pairs")) (ELit (LInt 0))) (EBinOp "::" (ELit (LString "{")) (EVar "acc"))) (EListLit)) (EVar "itemChunk"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "writeStep" (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Walk"))) (TyCon "WriteStep")))
(DFunDef false "writeStep" ((PTuple (PVar "acc") (PVar "open"))) (EApp (EApp (EApp (EVar "writeResume") (EVar "acc")) (EVar "open")) (EVar "itemChunk")))
(DTypeSig false "writeResume" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Walk")) (TyFun (TyCon "Int") (TyCon "WriteStep")))))
(DFunDef false "writeResume" ((PVar "acc") (PList) PWild) (EApp (EVar "WideDone") (EVar "acc")))
(DFunDef false "writeResume" ((PVar "acc") (PCons (PCon "WalkArray" (PVar "arr") (PVar "i")) (PVar "rest")) (PVar "k")) (EApp (EApp (EApp (EApp (EApp (EVar "writeElems") (EVar "arr")) (EVar "i")) (EVar "acc")) (EVar "rest")) (EVar "k")))
(DFunDef false "writeResume" ((PVar "acc") (PCons (PCon "WalkObject" (PVar "pairs") (PVar "i")) (PVar "rest")) (PVar "k")) (EApp (EApp (EApp (EApp (EApp (EVar "writeMembers") (EVar "pairs")) (EVar "i")) (EVar "acc")) (EVar "rest")) (EVar "k")))
(DTypeSig false "isNested" (TyFun (TyCon "Json") (TyCon "Bool")))
(DFunDef false "isNested" ((PCon "JArray" (PVar "arr"))) (EBinOp ">" (EApp (EVar "arrayLength") (EVar "arr")) (ELit (LInt 0))))
(DFunDef false "isNested" ((PCon "JObject" (PVar "pairs"))) (EBinOp ">" (EApp (EVar "arrayLength") (EVar "pairs")) (ELit (LInt 0))))
(DFunDef false "isNested" (PWild) (EVar "False"))
(DTypeSig false "commaBefore" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "commaBefore" ((PVar "i") (PVar "acc")) (EIf (EBinOp "==" (EVar "i") (ELit (LInt 0))) (EVar "acc") (EBinOp "::" (ELit (LString ",")) (EVar "acc"))))
(DTypeSig false "writeElems" (TyFun (TyApp (TyCon "Array") (TyCon "Json")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Walk")) (TyFun (TyCon "Int") (TyCon "WriteStep")))))))
(DFunDef false "writeElems" ((PVar "arr") (PVar "i") (PVar "acc") (PVar "open") (PVar "k")) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 0))) (EApp (EVar "WideMore") (ETuple (EVar "acc") (EBinOp "::" (EApp (EApp (EVar "WalkArray") (EVar "arr")) (EVar "i")) (EVar "open")))) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EApp (EApp (EVar "writeResume") (EBinOp "::" (ELit (LString "]")) (EVar "acc"))) (EVar "open")) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EIf (EApp (EVar "isNested") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (EApp (EApp (EApp (EApp (EVar "writeOpen") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (EApp (EApp (EVar "commaBefore") (EVar "i")) (EVar "acc"))) (EBinOp "::" (EApp (EApp (EVar "WalkArray") (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "open"))) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EVar "writeElems") (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EApp (EVar "stringifyInto") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (EApp (EApp (EVar "commaBefore") (EVar "i")) (EVar "acc")))) (EVar "open")) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "writeMembers" (TyFun (TyApp (TyCon "Array") (TyTuple (TyCon "String") (TyCon "Json"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Walk")) (TyFun (TyCon "Int") (TyCon "WriteStep")))))))
(DFunDef false "writeMembers" ((PVar "pairs") (PVar "i") (PVar "acc") (PVar "open") (PVar "k")) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 0))) (EApp (EVar "WideMore") (ETuple (EVar "acc") (EBinOp "::" (EApp (EApp (EVar "WalkObject") (EVar "pairs")) (EVar "i")) (EVar "open")))) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "pairs"))) (EApp (EApp (EApp (EVar "writeResume") (EBinOp "::" (ELit (LString "}")) (EVar "acc"))) (EVar "open")) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "p") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "pairs"))) (DoLet false false (PVar "keyed") (EApp (EApp (EVar "memberKey") (EApp (EVar "fst") (EVar "p"))) (EApp (EApp (EVar "commaBefore") (EVar "i")) (EVar "acc")))) (DoExpr (EIf (EApp (EVar "isNested") (EApp (EVar "snd") (EVar "p"))) (EApp (EApp (EApp (EApp (EVar "writeOpen") (EApp (EVar "snd") (EVar "p"))) (EVar "keyed")) (EBinOp "::" (EApp (EApp (EVar "WalkObject") (EVar "pairs")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "open"))) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EApp (EApp (EApp (EApp (EApp (EVar "writeMembers") (EVar "pairs")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EApp (EVar "stringifyInto") (EApp (EVar "snd") (EVar "p"))) (EVar "keyed"))) (EVar "open")) (EBinOp "-" (EVar "k") (ELit (LInt 1))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "writeOpen" (TyFun (TyCon "Json") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Walk")) (TyFun (TyCon "Int") (TyCon "WriteStep"))))))
(DFunDef false "writeOpen" ((PCon "JArray" (PVar "arr")) (PVar "acc") (PVar "open") (PVar "k")) (EApp (EApp (EApp (EApp (EApp (EVar "writeElems") (EVar "arr")) (ELit (LInt 0))) (EBinOp "::" (ELit (LString "[")) (EVar "acc"))) (EVar "open")) (EVar "k")))
(DFunDef false "writeOpen" ((PCon "JObject" (PVar "pairs")) (PVar "acc") (PVar "open") (PVar "k")) (EApp (EApp (EApp (EApp (EApp (EVar "writeMembers") (EVar "pairs")) (ELit (LInt 0))) (EBinOp "::" (ELit (LString "{")) (EVar "acc"))) (EVar "open")) (EVar "k")))
(DFunDef false "writeOpen" ((PVar "j") (PVar "acc") (PVar "open") (PVar "k")) (EApp (EApp (EApp (EVar "writeResume") (EApp (EApp (EVar "stringifyInto") (EVar "j")) (EVar "acc"))) (EVar "open")) (EVar "k")))
(DTypeSig false "memberKey" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "memberKey" ((PVar "key") (PVar "acc")) (EBinOp "::" (ELit (LString ":")) (EBinOp "::" (EApp (EVar "escapeString") (EVar "key")) (EVar "acc"))))
(DTypeSig true "stringify" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "stringify" ((PVar "j")) (EApp (EVar "stringConcat") (EApp (EVar "reverseWide") (EApp (EApp (EVar "stringifyInto") (EVar "j")) (EListLit)))))
(DTypeSig false "maxNesting" (TyCon "Int"))
(DFunDef false "maxNesting" () (ELit (LInt 2048)))
(DTypeSig false "nestingMessage" (TyCon "String"))
(DFunDef false "nestingMessage" () (EApp (EVar "stringConcat") (EListLit (ELit (LString "nesting deeper than ")) (EApp (EVar "intToString") (EVar "maxNesting")) (ELit (LString " levels")))))
(DTypeSig false "isWs" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isWs" ((PVar "c")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 32))) (EBinOp "==" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 9)))) (EBinOp "==" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 10)))) (EBinOp "==" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 13)))))
(DTypeSig false "skipWsUpTo" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "skipWsUpTo" ((PVar "arr") (PVar "lim") (PVar "i0") (PVar "k0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "k")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EVar "k") (ELit (LInt 0))) (EBinOp "<" (EVar "i") (EVar "lim"))) (EApp (EVar "isWs") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "i") (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "k0"))))
(DTypeSig false "skipWsLimit" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "skipWsLimit" ((PVar "arr") (PVar "i") (PVar "lim")) (EApp (EApp (EVar "wideScan") (EApp (EApp (EVar "skipWsUpTo") (EVar "arr")) (EVar "lim"))) (EVar "i")))
(DTypeSig false "skipWs" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "skipWs" ((PVar "arr") (PVar "i")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "arr"))) (DoExpr (EIf (EBinOp "||" (EBinOp ">=" (EVar "i") (EVar "n")) (EApp (EVar "not") (EApp (EVar "isWs") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))))) (EVar "i") (EIf (EBinOp "||" (EBinOp ">=" (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EVar "n")) (EApp (EVar "not") (EApp (EVar "isWs") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "arr"))))) (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EApp (EApp (EApp (EVar "skipWsLimit") (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EVar "n")))))))
(DData Private "Fault" () ((variant "Fault" (ConPos (TyCon "Int") (TyCon "String")))) ())
(DTypeSig false "parseStr" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "Fault")) (TyTuple (TyCon "String") (TyCon "Int"))))))
(DFunDef false "parseStr" ((PVar "arr") (PVar "i")) (EApp (EApp (EVar "wideFinish") (EApp (EVar "parseStrStep") (EVar "arr"))) (EApp (EApp (EApp (EApp (EVar "parseStrGo") (EVar "arr")) (EVar "i")) (EListLit)) (EVar "charChunk"))))
(DTypeSig false "parseStrStep" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))) (TyCon "StrStep"))))
(DFunDef false "parseStrStep" ((PVar "arr") (PTuple (PVar "i") (PVar "acc"))) (EApp (EApp (EApp (EApp (EVar "parseStrGo") (EVar "arr")) (EVar "i")) (EVar "acc")) (EVar "charChunk")))
(DTypeSig false "parseStrGo" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyCon "StrStep"))))))
(DFunDef false "parseStrGo" ((PVar "arr") (PVar "i") (PVar "acc") (PVar "k")) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 0))) (EApp (EVar "WideMore") (ETuple (EVar "i") (EVar "acc"))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "arr"))) (DoLet false false (PVar "j") (EApp (EApp (EVar "wideScan") (EApp (EApp (EVar "plainUpTo") (EVar "arr")) (EVar "n"))) (EVar "i"))) (DoExpr (EIf (EBinOp ">=" (EVar "j") (EVar "n")) (EApp (EVar "WideDone") (EApp (EVar "Err") (EApp (EApp (EVar "Fault") (EVar "n")) (ELit (LString "unterminated string"))))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parseStrStop") (EVar "arr")) (EVar "i")) (EVar "j")) (EVar "acc")) (EVar "k")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "j")) (EVar "arr")))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "parseStrStop" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyCon "Char") (TyCon "StrStep"))))))))
(DFunDef false "parseStrStop" ((PVar "arr") (PVar "i") (PVar "j") (PVar "acc") (PVar "k") (PVar "c")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\""))) (EApp (EVar "WideDone") (EApp (EVar "Ok") (ETuple (EApp (EVar "strPieces") (EApp (EApp (EApp (EApp (EVar "runBefore") (EVar "arr")) (EVar "i")) (EVar "j")) (EVar "acc"))) (EBinOp "+" (EVar "j") (ELit (LInt 1)))))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\\"))) (EMatch (EApp (EApp (EVar "parseEsc") (EVar "arr")) (EBinOp "+" (EVar "j") (ELit (LInt 1)))) (arm (PCon "Ok" (PTuple (PVar "e") (PVar "next"))) () (EApp (EApp (EApp (EApp (EVar "parseStrGo") (EVar "arr")) (EVar "next")) (EBinOp "::" (EApp (EVar "stringFromChars") (EArrayLit (EVar "e"))) (EApp (EApp (EApp (EApp (EVar "runBefore") (EVar "arr")) (EVar "i")) (EVar "j")) (EVar "acc")))) (EBinOp "-" (EVar "k") (ELit (LInt 1))))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "WideDone") (EApp (EVar "Err") (EVar "why"))))) (EIf (EVar "otherwise") (EApp (EVar "WideDone") (EApp (EVar "Err") (EApp (EApp (EVar "Fault") (EVar "j")) (ELit (LString "unescaped control character in string"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "plainUpTo" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "plainUpTo" ((PVar "arr") (PVar "lim") (PVar "i0") (PVar "k0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "k")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EVar "k") (ELit (LInt 0))) (EBinOp "<" (EVar "i") (EVar "lim"))) (EApp (EVar "isPlain") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "i") (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "k0"))))
(DTypeSig false "plainBodyEnd" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "plainBodyEnd" ((PVar "arr") (PVar "i")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "arr"))) (DoLet false false (PVar "j") (EApp (EApp (EApp (EApp (EVar "plainUpTo") (EVar "arr")) (EVar "n")) (EVar "i")) (EVar "charChunk"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "<" (EVar "j") (EVar "n")) (EBinOp "<" (EBinOp "-" (EVar "j") (EVar "i")) (EVar "charChunk"))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "j")) (EVar "arr")) (ELit (LChar "\"")))) (EVar "j") (EApp (EMethodRef "negate") (ELit (LInt 1)))))))
(DTypeSig false "isPlain" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isPlain" ((PVar "c")) (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EVar "c") (ELit (LChar "\""))) (EBinOp "/=" (EVar "c") (ELit (LChar "\\")))) (EBinOp ">=" (EVar "c") (ELit (LChar " ")))))
(DTypeSig false "runBefore" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "runBefore" ((PVar "arr") (PVar "i") (PVar "j") (PVar "acc")) (EIf (EBinOp "==" (EVar "j") (EVar "i")) (EVar "acc") (EBinOp "::" (EApp (EApp (EApp (EVar "subString") (EVar "arr")) (EVar "i")) (EVar "j")) (EVar "acc"))))
(DTypeSig false "strPieces" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "strPieces" ((PList)) (ELit (LString "")))
(DFunDef false "strPieces" ((PList (PVar "run"))) (EVar "run"))
(DFunDef false "strPieces" ((PVar "pieces")) (EApp (EVar "stringConcat") (EApp (EVar "reverseWide") (EVar "pieces"))))
(DTypeSig false "parseEsc" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "Fault")) (TyTuple (TyCon "Char") (TyCon "Int"))))))
(DFunDef false "parseEsc" ((PVar "arr") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EVar "Err") (EApp (EApp (EVar "Fault") (EApp (EVar "arrayLength") (EVar "arr"))) (ELit (LString "unterminated escape")))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "parseEscChar") (EVar "arr")) (EVar "i")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "parseEscChar" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Char") (TyApp (TyApp (TyCon "Result") (TyCon "Fault")) (TyTuple (TyCon "Char") (TyCon "Int")))))))
(DFunDef false "parseEscChar" ((PVar "arr") (PVar "i") (PVar "c")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\""))) (EApp (EVar "Ok") (ETuple (EVar "c") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\\"))) (EApp (EVar "Ok") (ETuple (EVar "c") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "/"))) (EApp (EVar "Ok") (ETuple (EVar "c") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "n"))) (EApp (EVar "Ok") (ETuple (ELit (LChar "\n")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "t"))) (EApp (EVar "Ok") (ETuple (ELit (LChar "\t")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "r"))) (EApp (EVar "Ok") (ETuple (ELit (LChar "\r")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "b"))) (EApp (EVar "Ok") (ETuple (EApp (EVar "charOfCode") (ELit (LInt 8))) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "f"))) (EApp (EVar "Ok") (ETuple (EApp (EVar "charOfCode") (ELit (LInt 12))) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "u"))) (EApp (EApp (EVar "parseUnicode") (EVar "arr")) (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EApp (EVar "Err") (EApp (EApp (EVar "Fault") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (ELit (LString "invalid escape sequence")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))))))))
(DTypeSig false "hexVal" (TyFun (TyCon "Char") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "hexVal" ((PVar "c")) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LChar "0"))) (EBinOp "<=" (EVar "c") (ELit (LChar "9")))) (EApp (EVar "Some") (EBinOp "-" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 48)))) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LChar "a"))) (EBinOp "<=" (EVar "c") (ELit (LChar "f")))) (EApp (EVar "Some") (EBinOp "-" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 87)))) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LChar "A"))) (EBinOp "<=" (EVar "c") (ELit (LChar "F")))) (EApp (EVar "Some") (EBinOp "-" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 55)))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "hex4" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "hex4" ((PVar "arr") (PVar "i")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "hexVal") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")))) (ELam ((PVar "h0")) (EApp (EApp (EApp (EVar "hex4From") (EVar "arr")) (EVar "i")) (EVar "h0")))))
(DTypeSig false "hex4From" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "hex4From" ((PVar "arr") (PVar "i") (PVar "h0")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "hexVal") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "arr")))) (ELam ((PVar "h1")) (EApp (EApp (EApp (EVar "hex4From2") (EVar "arr")) (EVar "i")) (EBinOp "+" (EBinOp "*" (EVar "h0") (ELit (LInt 16))) (EVar "h1"))))))
(DTypeSig false "hex4From2" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "hex4From2" ((PVar "arr") (PVar "i") (PVar "acc")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "hexVal") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EVar "arr")))) (ELam ((PVar "h2")) (EApp (EApp (EApp (EVar "hex4From3") (EVar "arr")) (EVar "i")) (EBinOp "+" (EBinOp "*" (EVar "acc") (ELit (LInt 16))) (EVar "h2"))))))
(DTypeSig false "hex4From3" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "hex4From3" ((PVar "arr") (PVar "i") (PVar "acc")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "+" (EBinOp "*" (EVar "acc") (ELit (LInt 16))) (EVar "$sec$s")))) (EApp (EVar "hexVal") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 3)))) (EVar "arr")))))
(DTypeSig false "isHighSurrogate" (TyFun (TyCon "Int") (TyCon "Bool")))
(DFunDef false "isHighSurrogate" ((PVar "k")) (EBinOp "&&" (EBinOp ">=" (EVar "k") (ELit (LInt 55296))) (EBinOp "<=" (EVar "k") (ELit (LInt 56319)))))
(DTypeSig false "isLowSurrogate" (TyFun (TyCon "Int") (TyCon "Bool")))
(DFunDef false "isLowSurrogate" ((PVar "k")) (EBinOp "&&" (EBinOp ">=" (EVar "k") (ELit (LInt 56320))) (EBinOp "<=" (EVar "k") (ELit (LInt 57343)))))
(DTypeSig false "combineSurrogates" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "combineSurrogates" ((PVar "hi") (PVar "lo")) (EBinOp "+" (EBinOp "+" (ELit (LInt 65536)) (EBinOp "*" (EBinOp "-" (EVar "hi") (ELit (LInt 55296))) (ELit (LInt 1024)))) (EBinOp "-" (EVar "lo") (ELit (LInt 56320)))))
(DTypeSig false "parseUnicode" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "Fault")) (TyTuple (TyCon "Char") (TyCon "Int"))))))
(DFunDef false "parseUnicode" ((PVar "arr") (PVar "bs")) (EIf (EBinOp ">" (EBinOp "+" (EVar "bs") (ELit (LInt 6))) (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EVar "Err") (EApp (EVar "badUnicode") (EVar "bs"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "parseUnicodeAt") (EVar "arr")) (EVar "bs")) (EApp (EApp (EVar "hex4") (EVar "arr")) (EBinOp "+" (EVar "bs") (ELit (LInt 2))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "badUnicode" (TyFun (TyCon "Int") (TyCon "Fault")))
(DFunDef false "badUnicode" ((PVar "bs")) (EApp (EApp (EVar "Fault") (EVar "bs")) (ELit (LString "invalid \\u escape"))))
(DTypeSig false "parseUnicodeAt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyApp (TyApp (TyCon "Result") (TyCon "Fault")) (TyTuple (TyCon "Char") (TyCon "Int")))))))
(DFunDef false "parseUnicodeAt" ((PVar "_arr") (PVar "bs") (PCon "None")) (EApp (EVar "Err") (EApp (EVar "badUnicode") (EVar "bs"))))
(DFunDef false "parseUnicodeAt" ((PVar "arr") (PVar "bs") (PCon "Some" (PVar "k"))) (EIf (EApp (EVar "isHighSurrogate") (EVar "k")) (EApp (EApp (EApp (EVar "parseLowSurrogate") (EVar "arr")) (EVar "bs")) (EVar "k")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "parseUnicodeScalar") (EVar "bs")) (EBinOp "+" (EVar "bs") (ELit (LInt 6)))) (EVar "k")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "parseLowSurrogate" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "Fault")) (TyTuple (TyCon "Char") (TyCon "Int")))))))
(DFunDef false "parseLowSurrogate" ((PVar "arr") (PVar "bs") (PVar "hi")) (EIf (EBinOp ">" (EBinOp "+" (EVar "bs") (ELit (LInt 12))) (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EVar "Err") (EApp (EVar "badUnicode") (EVar "bs"))) (EIf (EBinOp "/=" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "bs") (ELit (LInt 6)))) (EVar "arr")) (ELit (LChar "\\"))) (EApp (EVar "Err") (EApp (EVar "badUnicode") (EVar "bs"))) (EIf (EBinOp "/=" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "bs") (ELit (LInt 7)))) (EVar "arr")) (ELit (LChar "u"))) (EApp (EVar "Err") (EApp (EVar "badUnicode") (EVar "bs"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "parseLowSurrogateAt") (EVar "bs")) (EVar "hi")) (EApp (EApp (EVar "hex4") (EVar "arr")) (EBinOp "+" (EVar "bs") (ELit (LInt 8))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "parseLowSurrogateAt" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyApp (TyApp (TyCon "Result") (TyCon "Fault")) (TyTuple (TyCon "Char") (TyCon "Int")))))))
(DFunDef false "parseLowSurrogateAt" ((PVar "bs") (PVar "hi") (PCon "Some" (PVar "lo"))) (EIf (EApp (EVar "isLowSurrogate") (EVar "lo")) (EApp (EApp (EApp (EVar "parseUnicodeScalar") (EVar "bs")) (EBinOp "+" (EVar "bs") (ELit (LInt 12)))) (EApp (EApp (EVar "combineSurrogates") (EVar "hi")) (EVar "lo"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "parseLowSurrogateAt" ((PVar "bs") (PVar "_hi") PWild) (EApp (EVar "Err") (EApp (EVar "badUnicode") (EVar "bs"))))
(DTypeSig false "parseUnicodeScalar" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "Fault")) (TyTuple (TyCon "Char") (TyCon "Int")))))))
(DFunDef false "parseUnicodeScalar" ((PVar "bs") (PVar "j") (PVar "k")) (EMatch (EApp (EVar "charFromCode") (EVar "k")) (arm (PCon "Some" (PVar "c")) () (EApp (EVar "Ok") (ETuple (EVar "c") (EVar "j")))) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EVar "badUnicode") (EVar "bs"))))))
(DTypeSig false "skipSign" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "skipSign" ((PVar "arr") (PVar "i")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "-")))) (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EIf (EVar "otherwise") (EVar "i") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "skipDigitsUpTo" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "skipDigitsUpTo" ((PVar "arr") (PVar "i") (PVar "k")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EVar "k") (ELit (LInt 0))) (EBinOp "<" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr")))) (EApp (EVar "isDigit") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")))) (EApp (EApp (EApp (EVar "skipDigitsUpTo") (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "i") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "skipDigits" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "skipDigits" ((PVar "arr") (PVar "i")) (EApp (EApp (EVar "wideScan") (EApp (EVar "skipDigitsUpTo") (EVar "arr"))) (EVar "i")))
(DTypeSig false "skipFrac" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyTuple (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "skipFrac" ((PVar "arr") (PVar "i")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar ".")))) (ETuple (EApp (EApp (EVar "skipDigits") (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "True")) (EIf (EVar "otherwise") (ETuple (EVar "i") (EVar "False")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "skipExpSign" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "skipExpSign" ((PVar "arr") (PVar "i")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (EBinOp "||" (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "-"))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "+"))))) (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EIf (EVar "otherwise") (EVar "i") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "skipExp" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyTuple (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "skipExp" ((PVar "arr") (PVar "i")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EVar "isExpChar") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")))) (ETuple (EApp (EApp (EVar "skipDigits") (EVar "arr")) (EApp (EApp (EVar "skipExpSign") (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EVar "True")) (EIf (EVar "otherwise") (ETuple (EVar "i") (EVar "False")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "isExpChar" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isExpChar" ((PVar "c")) (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar "e"))) (EBinOp "==" (EVar "c") (ELit (LChar "E")))))
(DTypeSig false "plainIntEnd" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "plainIntEnd" ((PVar "arr") (PVar "j")) (EBlock (DoLet false false (PVar "first") (EApp (EApp (EVar "skipSign") (EVar "arr")) (EVar "j"))) (DoLet false false (PVar "e") (EApp (EApp (EApp (EVar "skipDigitsUpTo") (EVar "arr")) (EVar "first")) (ELit (LInt 19)))) (DoLet false false (PVar "digits") (EBinOp "-" (EVar "e") (EVar "first"))) (DoExpr (EIf (EBinOp "||" (EBinOp "<" (EVar "digits") (ELit (LInt 1))) (EBinOp ">" (EVar "digits") (ELit (LInt 18)))) (EApp (EMethodRef "negate") (ELit (LInt 1))) (EIf (EBinOp "&&" (EBinOp ">" (EVar "digits") (ELit (LInt 1))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "first")) (EVar "arr")) (ELit (LChar "0")))) (EApp (EMethodRef "negate") (ELit (LInt 1))) (EIf (EBinOp "&&" (EBinOp "<" (EVar "e") (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EVar "continuesNumber") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "e")) (EVar "arr")))) (EApp (EMethodRef "negate") (ELit (LInt 1))) (EVar "e")))))))
(DTypeSig false "continuesNumber" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "continuesNumber" ((PVar "c")) (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar "."))) (EApp (EVar "isExpChar") (EVar "c"))))
(DTypeSig false "digitsValue" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "digitsValue" ((PVar "arr") (PVar "first") (PVar "e")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EVar "e")) (EVar "acc") (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EBinOp "*" (EVar "acc") (ELit (LInt 10))) (EBinOp "-" (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (ELit (LInt 48))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "first")) (ELit (LInt 0)))))
(DTypeSig false "subString" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "subString" ((PVar "arr") (PVar "start") (PVar "end")) (EApp (EVar "stringFromChars") (EApp (EApp (EApp (EVar "sliceChars") (EVar "arr")) (EVar "start")) (EVar "end"))))
(DTypeSig false "parseNumber" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "Fault")) (TyTuple (TyCon "Json") (TyCon "Int"))))))
(DFunDef false "parseNumber" ((PVar "arr") (PVar "start")) (EBlock (DoLet false false (PVar "afterSign") (EApp (EApp (EVar "skipSign") (EVar "arr")) (EVar "start"))) (DoLet false false (PVar "afterInt") (EApp (EApp (EVar "skipDigits") (EVar "arr")) (EVar "afterSign"))) (DoLet false false (PVar "fracR") (EApp (EApp (EVar "skipFrac") (EVar "arr")) (EVar "afterInt"))) (DoLet false false (PVar "expR") (EApp (EApp (EVar "skipExp") (EVar "arr")) (EApp (EVar "fst") (EVar "fracR")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "finishNumber") (EVar "arr")) (EVar "start")) (EVar "afterSign")) (EVar "afterInt")) (EApp (EVar "fst") (EVar "fracR"))) (EApp (EVar "fst") (EVar "expR"))) (EBinOp "||" (EApp (EVar "snd") (EVar "fracR")) (EApp (EVar "snd") (EVar "expR")))))))
(DTypeSig false "finishNumber" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyApp (TyApp (TyCon "Result") (TyCon "Fault")) (TyTuple (TyCon "Json") (TyCon "Int")))))))))))
(DFunDef false "finishNumber" ((PVar "arr") (PVar "start") (PVar "afterSign") (PVar "afterInt") (PVar "afterFrac") (PVar "end") (PVar "isFloat")) (EIf (EBinOp "==" (EVar "afterInt") (EVar "afterSign")) (EApp (EVar "Err") (EApp (EApp (EVar "Fault") (EVar "start")) (ELit (LString "invalid number: no digits")))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "afterFrac") (EBinOp "+" (EVar "afterInt") (ELit (LInt 1)))) (EApp (EApp (EVar "hasDot") (EVar "arr")) (EVar "afterInt"))) (EApp (EVar "Err") (EApp (EApp (EVar "Fault") (EVar "start")) (ELit (LString "invalid number: no digits after decimal point")))) (EIf (EBinOp "&&" (EBinOp ">" (EBinOp "-" (EVar "afterInt") (EVar "afterSign")) (ELit (LInt 1))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "afterSign")) (EVar "arr")) (ELit (LChar "0")))) (EApp (EVar "Err") (EApp (EApp (EVar "Fault") (EVar "start")) (ELit (LString "invalid number: leading zero")))) (EIf (EVar "isFloat") (EApp (EApp (EApp (EVar "finishFloat") (EVar "start")) (EApp (EApp (EApp (EVar "subString") (EVar "arr")) (EVar "start")) (EVar "end"))) (EVar "end")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "finishInt") (EVar "start")) (EApp (EApp (EApp (EVar "subString") (EVar "arr")) (EVar "start")) (EVar "end"))) (EVar "end")) (EApp (EVar "$fallthrough") (ELit LUnit))))))))
(DTypeSig false "hasDot" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "hasDot" ((PVar "arr") (PVar "i")) (EBinOp "&&" (EBinOp "<" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar ".")))))
(DTypeSig false "finishInt" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "Fault")) (TyTuple (TyCon "Json") (TyCon "Int")))))))
(DFunDef false "finishInt" ((PVar "start") (PVar "tok") (PVar "end")) (EMatch (EApp (EVar "toInt") (EVar "tok")) (arm (PCon "Some" (PVar "n")) () (EApp (EVar "Ok") (ETuple (EApp (EVar "JInt") (EVar "n")) (EVar "end")))) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EApp (EVar "Fault") (EVar "start")) (EVar "intOutOfRange"))))))
(DTypeSig false "intOutOfRange" (TyCon "String"))
(DFunDef false "intOutOfRange" () (ELit (LString "integer out of range: an integer is from -4611686018427387904 to 4611686018427387903")))
(DTypeSig false "finishFloat" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "Fault")) (TyTuple (TyCon "Json") (TyCon "Int")))))))
(DFunDef false "finishFloat" ((PVar "start") (PVar "tok") (PVar "end")) (EMatch (EApp (EVar "stringToFloat") (EVar "tok")) (arm (PCon "Some" (PVar "f")) () (EIf (EBinOp "==" (EBinOp "-" (EVar "f") (EVar "f")) (ELit (LFloat 0.0))) (EApp (EVar "Ok") (ETuple (EApp (EVar "JFloat") (EVar "f")) (EVar "end"))) (EApp (EVar "Err") (EApp (EApp (EVar "Fault") (EVar "start")) (EVar "floatOutOfRange"))))) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EApp (EVar "Fault") (EVar "start")) (ELit (LString "invalid number")))))))
(DTypeSig false "floatOutOfRange" (TyCon "String"))
(DFunDef false "floatOutOfRange" () (ELit (LString "number out of range: a number with a fraction or an exponent is at most 1.7976931348623157e308 in size")))
(DTypeSig false "matchLit" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))))
(DFunDef false "matchLit" ((PVar "arr") (PVar "j") (PVar "litArr") (PVar "k0") (PVar "m")) (ELetGroup ((lgb "go" (clause ((PVar "k")) (EIf (EBinOp ">=" (EVar "k") (EVar "m")) (EVar "True") (EIf (EBinOp ">=" (EBinOp "+" (EVar "j") (EVar "k")) (EApp (EVar "arrayLength") (EVar "arr"))) (EVar "False") (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "j") (EVar "k"))) (EVar "arr")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "k")) (EVar "litArr"))) (EApp (EVar "go") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "False") (EApp (EVar "$fallthrough") (ELit LUnit))))))))) (EApp (EVar "go") (EVar "k0"))))
(DTypeSig false "parseLit" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyApp (TyCon "Result") (TyCon "Fault")) (TyTuple (TyCon "Json") (TyCon "Int"))))))))
(DFunDef false "parseLit" ((PVar "arr") (PVar "j") (PVar "lit") (PVar "val")) (EBlock (DoLet false false (PVar "litArr") (EApp (EVar "stringToChars") (EVar "lit"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parseLitGo") (EVar "arr")) (EVar "j")) (EVar "litArr")) (EApp (EVar "arrayLength") (EVar "litArr"))) (EVar "lit")) (EVar "val")))))
(DTypeSig false "parseLitGo" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyApp (TyCon "Result") (TyCon "Fault")) (TyTuple (TyCon "Json") (TyCon "Int"))))))))))
(DFunDef false "parseLitGo" ((PVar "arr") (PVar "j") (PVar "litArr") (PVar "m") (PVar "lit") (PVar "val")) (EIf (EApp (EApp (EApp (EApp (EApp (EVar "matchLit") (EVar "arr")) (EVar "j")) (EVar "litArr")) (ELit (LInt 0))) (EVar "m")) (EApp (EVar "Ok") (ETuple (EVar "val") (EBinOp "+" (EVar "j") (EVar "m")))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "w") (EApp (EApp (EVar "wordAt") (EVar "arr")) (EVar "j"))) (DoExpr (EIf (EBinOp "&&" (EApp (EApp (EApp (EApp (EApp (EVar "matchLit") (EVar "arr")) (EVar "j")) (EVar "litArr")) (ELit (LInt 0))) (EApp (EVar "arrayLength") (EVar "w"))) (EBinOp "<" (EApp (EVar "arrayLength") (EVar "w")) (EVar "m"))) (EApp (EVar "Err") (EApp (EApp (EVar "Fault") (EVar "j")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "invalid literal, expected '")) (EVar "lit") (ELit (LString "'")))))) (EApp (EVar "Err") (EApp (EApp (EVar "Fault") (EVar "j")) (EApp (EApp (EApp (EVar "unexpectedText") (EVar "arr")) (EVar "j")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "j")) (EVar "arr")))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "wordAt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyApp (TyCon "Array") (TyCon "Char")))))
(DFunDef false "wordAt" ((PVar "arr") (PVar "j")) (ELetGroup ((lgb "go" (clause ((PVar "k") (PVar "acc")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "<" (EVar "k") (EApp (EVar "arrayLength") (EVar "arr"))) (EBinOp "<" (EBinOp "-" (EVar "k") (EVar "j")) (EVar "wordShown"))) (EApp (EVar "isAlphaAscii") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "k")) (EVar "arr")))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EBinOp "::" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "k")) (EVar "arr")) (EVar "acc"))) (EIf (EVar "otherwise") (EApp (EVar "reverseWide") (EVar "acc")) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "arrayFromList") (EApp (EApp (EVar "go") (EVar "j")) (EListLit)))))
(DTypeSig false "wordShown" (TyCon "Int"))
(DFunDef false "wordShown" () (ELit (LInt 24)))
(DTypeSig false "unexpectedText" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Char") (TyCon "String")))))
(DFunDef false "unexpectedText" ((PVar "arr") (PVar "j") (PVar "c")) (EBlock (DoLet false false (PVar "w") (EApp (EApp (EVar "wordAt") (EVar "arr")) (EVar "j"))) (DoExpr (EIf (EBinOp ">" (EApp (EVar "arrayLength") (EVar "w")) (ELit (LInt 1))) (EApp (EVar "stringConcat") (EListLit (ELit (LString "unexpected word '")) (EApp (EVar "stringFromChars") (EVar "w")) (ELit (LString "'")))) (EApp (EApp (EVar "unexpectedChar") (EVar "j")) (EVar "c"))))))
(DData Private "Open" () ((variant "OpenArray" (ConPos (TyApp (TyCon "List") (TyCon "Json")))) (variant "OpenObject" (ConPos (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyCon "String")))) ())
(DData Private "ReadAt" () ((variant "ValueStarts" (ConPos (TyCon "Int"))) (variant "ValueEnds" (ConPos (TyCon "Json") (TyCon "Int")))) ())
(DTypeAlias false "ReadStep" () (TyApp (TyApp (TyCon "WideStep") (TyTuple (TyCon "ReadAt") (TyCon "Int") (TyApp (TyCon "List") (TyCon "Open")))) (TyApp (TyApp (TyCon "Result") (TyCon "Fault")) (TyTuple (TyCon "Json") (TyCon "Int")))))
(DTypeSig false "readValue" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "Fault")) (TyTuple (TyCon "Json") (TyCon "Int"))))))
(DFunDef false "readValue" ((PVar "arr") (PVar "j")) (EApp (EApp (EVar "wideFinish") (EApp (EVar "readStep") (EVar "arr"))) (EApp (EApp (EApp (EApp (EApp (EVar "valueAt") (EVar "arr")) (EVar "j")) (ELit (LInt 0))) (EListLit)) (EVar "itemChunk"))))
(DTypeSig false "readStep" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyTuple (TyCon "ReadAt") (TyCon "Int") (TyApp (TyCon "List") (TyCon "Open"))) (TyCon "ReadStep"))))
(DFunDef false "readStep" ((PVar "arr") (PTuple (PCon "ValueStarts" (PVar "j")) (PVar "d") (PVar "open"))) (EApp (EApp (EApp (EApp (EApp (EVar "valueAt") (EVar "arr")) (EVar "j")) (EVar "d")) (EVar "open")) (EVar "itemChunk")))
(DFunDef false "readStep" ((PVar "arr") (PTuple (PCon "ValueEnds" (PVar "v") (PVar "m")) (PVar "d") (PVar "open"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "valueEnds") (EVar "arr")) (EVar "v")) (EVar "m")) (EVar "d")) (EVar "open")) (EVar "itemChunk")))
(DTypeSig false "valueAt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Open")) (TyFun (TyCon "Int") (TyCon "ReadStep")))))))
(DFunDef false "valueAt" ((PVar "arr") (PVar "j") (PVar "d") (PVar "open") (PVar "k")) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 0))) (EApp (EVar "WideMore") (ETuple (EApp (EVar "ValueStarts") (EVar "j")) (EVar "d") (EVar "open"))) (EIf (EBinOp ">=" (EVar "j") (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EVar "WideDone") (EApp (EVar "Err") (EApp (EApp (EVar "Fault") (EVar "j")) (ELit (LString "unexpected end of input"))))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "valueAtChar") (EVar "arr")) (EVar "j")) (EVar "d")) (EVar "open")) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "j")) (EVar "arr"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "valueAtChar" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Open")) (TyFun (TyCon "Int") (TyFun (TyCon "Char") (TyCon "ReadStep"))))))))
(DFunDef false "valueAtChar" ((PVar "arr") (PVar "j") (PVar "d") (PVar "open") (PVar "k") (PVar "c")) (EIf (EBinOp "&&" (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar "{"))) (EBinOp "==" (EVar "c") (ELit (LChar "[")))) (EBinOp ">=" (EVar "d") (EVar "maxNesting"))) (EApp (EVar "WideDone") (EApp (EVar "Err") (EApp (EApp (EVar "Fault") (EVar "j")) (EVar "nestingMessage")))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "["))) (EApp (EApp (EApp (EApp (EApp (EVar "arrayOpens") (EVar "arr")) (EApp (EApp (EVar "skipWs") (EVar "arr")) (EBinOp "+" (EVar "j") (ELit (LInt 1))))) (EVar "d")) (EVar "open")) (EVar "k")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "{"))) (EApp (EApp (EApp (EApp (EApp (EVar "objectOpens") (EVar "arr")) (EApp (EApp (EVar "skipWs") (EVar "arr")) (EBinOp "+" (EVar "j") (ELit (LInt 1))))) (EVar "d")) (EVar "open")) (EVar "k")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\""))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "stringAt") (EVar "arr")) (EVar "j")) (EVar "d")) (EVar "open")) (EVar "k")) (EApp (EApp (EVar "plainBodyEnd") (EVar "arr")) (EBinOp "+" (EVar "j") (ELit (LInt 1))))) (EIf (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar "-"))) (EApp (EVar "isDigit") (EVar "c"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "numberAt") (EVar "arr")) (EVar "j")) (EVar "d")) (EVar "open")) (EVar "k")) (EApp (EApp (EVar "plainIntEnd") (EVar "arr")) (EVar "j"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "scalarAt") (EVar "arr")) (EVar "j")) (EVar "d")) (EVar "open")) (EVar "k")) (EVar "c")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))))
(DTypeSig false "stringAt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Open")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "ReadStep"))))))))
(DFunDef false "stringAt" ((PVar "arr") (PVar "j") (PVar "d") (PVar "open") (PVar "k") (PVar "e")) (EIf (EBinOp ">=" (EVar "e") (ELit (LInt 0))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "valueEnds") (EVar "arr")) (EApp (EVar "JString") (EApp (EApp (EApp (EVar "subString") (EVar "arr")) (EBinOp "+" (EVar "j") (ELit (LInt 1)))) (EVar "e")))) (EBinOp "+" (EVar "e") (ELit (LInt 1)))) (EVar "d")) (EVar "open")) (EVar "k")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "scalarAt") (EVar "arr")) (EVar "j")) (EVar "d")) (EVar "open")) (EVar "k")) (ELit (LChar "\""))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "numberAt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Open")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "ReadStep"))))))))
(DFunDef false "numberAt" ((PVar "arr") (PVar "j") (PVar "d") (PVar "open") (PVar "k") (PVar "e")) (EIf (EBinOp ">=" (EVar "e") (ELit (LInt 0))) (EBlock (DoLet false false (PVar "first") (EApp (EApp (EVar "skipSign") (EVar "arr")) (EVar "j"))) (DoLet false false (PVar "n") (EApp (EApp (EApp (EVar "digitsValue") (EVar "arr")) (EVar "first")) (EVar "e"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "valueEnds") (EVar "arr")) (EApp (EVar "JInt") (EIf (EBinOp ">" (EVar "first") (EVar "j")) (EApp (EMethodRef "negate") (EVar "n")) (EVar "n")))) (EVar "e")) (EVar "d")) (EVar "open")) (EVar "k")))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "scalarAt") (EVar "arr")) (EVar "j")) (EVar "d")) (EVar "open")) (EVar "k")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "j")) (EVar "arr"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "scalarAt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Open")) (TyFun (TyCon "Int") (TyFun (TyCon "Char") (TyCon "ReadStep"))))))))
(DFunDef false "scalarAt" ((PVar "arr") (PVar "j") (PVar "d") (PVar "open") (PVar "k") (PVar "c")) (EMatch (EApp (EApp (EApp (EVar "parseScalar") (EVar "arr")) (EVar "j")) (EVar "c")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "WideDone") (EApp (EVar "Err") (EVar "why")))) (arm (PCon "Ok" (PTuple (PVar "v") (PVar "m"))) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "valueEnds") (EVar "arr")) (EVar "v")) (EVar "m")) (EVar "d")) (EVar "open")) (EVar "k")))))
(DTypeSig false "arrayOpens" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Open")) (TyFun (TyCon "Int") (TyCon "ReadStep")))))))
(DFunDef false "arrayOpens" ((PVar "arr") (PVar "i") (PVar "d") (PVar "open") (PVar "k")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "]")))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "valueEnds") (EVar "arr")) (EApp (EVar "JArray") (EApp (EVar "arrayFromList") (EListLit)))) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "d")) (EVar "open")) (EVar "k")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EVar "valueAt") (EVar "arr")) (EVar "i")) (EBinOp "+" (EVar "d") (ELit (LInt 1)))) (EBinOp "::" (EApp (EVar "OpenArray") (EListLit)) (EVar "open"))) (EVar "k")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "objectOpens" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Open")) (TyFun (TyCon "Int") (TyCon "ReadStep")))))))
(DFunDef false "objectOpens" ((PVar "arr") (PVar "i") (PVar "d") (PVar "open") (PVar "k")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "}")))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "valueEnds") (EVar "arr")) (EApp (EVar "JObject") (EApp (EVar "arrayFromList") (EListLit)))) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "d")) (EVar "open")) (EVar "k")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "memberAt") (EVar "arr")) (EVar "i")) (EBinOp "+" (EVar "d") (ELit (LInt 1)))) (EListLit)) (EVar "open")) (EVar "k")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "valueEnds" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Json") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Open")) (TyFun (TyCon "Int") (TyCon "ReadStep"))))))))
(DFunDef false "valueEnds" ((PVar "arr") (PVar "v") (PVar "m") (PVar "d") (PVar "open") (PVar "k")) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 0))) (EApp (EVar "WideMore") (ETuple (EApp (EApp (EVar "ValueEnds") (EVar "v")) (EVar "m")) (EVar "d") (EVar "open"))) (EIf (EVar "otherwise") (EMatch (EVar "open") (arm (PList) () (EApp (EVar "WideDone") (EApp (EVar "Ok") (ETuple (EVar "v") (EVar "m"))))) (arm (PCons (PCon "OpenArray" (PVar "xs")) (PVar "rest")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "arrayAfter") (EVar "arr")) (EApp (EApp (EVar "skipWs") (EVar "arr")) (EVar "m"))) (EVar "d")) (EBinOp "::" (EVar "v") (EVar "xs"))) (EVar "rest")) (EBinOp "-" (EVar "k") (ELit (LInt 1))))) (arm (PCons (PCon "OpenObject" (PVar "ms") (PVar "key")) (PVar "rest")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "objectAfter") (EVar "arr")) (EApp (EApp (EVar "skipWs") (EVar "arr")) (EVar "m"))) (EVar "d")) (EBinOp "::" (ETuple (EVar "key") (EVar "v")) (EVar "ms"))) (EVar "rest")) (EBinOp "-" (EVar "k") (ELit (LInt 1)))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "arrayAfter" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Json")) (TyFun (TyApp (TyCon "List") (TyCon "Open")) (TyFun (TyCon "Int") (TyCon "ReadStep"))))))))
(DFunDef false "arrayAfter" ((PVar "arr") (PVar "i") (PVar "d") (PVar "xs") (PVar "rest") (PVar "k")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EVar "WideDone") (EApp (EVar "Err") (EApp (EApp (EVar "Fault") (EVar "i")) (ELit (LString "unterminated array"))))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar ","))) (EApp (EApp (EApp (EApp (EApp (EVar "valueAt") (EVar "arr")) (EApp (EApp (EVar "skipWs") (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EVar "d")) (EBinOp "::" (EApp (EVar "OpenArray") (EVar "xs")) (EVar "rest"))) (EVar "k")) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "]"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "valueEnds") (EVar "arr")) (EApp (EVar "JArray") (EApp (EVar "arrayFromList") (EApp (EVar "reverseWide") (EVar "xs"))))) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "d") (ELit (LInt 1)))) (EVar "rest")) (EVar "k")) (EIf (EVar "otherwise") (EApp (EVar "WideDone") (EApp (EVar "Err") (EApp (EApp (EVar "Fault") (EVar "i")) (ELit (LString "expected ',' or ']' in array"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "memberAt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyFun (TyApp (TyCon "List") (TyCon "Open")) (TyFun (TyCon "Int") (TyCon "ReadStep"))))))))
(DFunDef false "memberAt" ((PVar "arr") (PVar "i") (PVar "d") (PVar "ms") (PVar "rest") (PVar "k")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EVar "WideDone") (EApp (EVar "Err") (EApp (EApp (EVar "Fault") (EVar "i")) (ELit (LString "unterminated object"))))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "\""))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "keyAt") (EVar "arr")) (EVar "i")) (EVar "d")) (EVar "ms")) (EVar "rest")) (EVar "k")) (EApp (EApp (EVar "plainBodyEnd") (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EVar "otherwise") (EApp (EVar "WideDone") (EApp (EVar "Err") (EApp (EApp (EVar "Fault") (EVar "i")) (ELit (LString "expected string key in object"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "keyAt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyFun (TyApp (TyCon "List") (TyCon "Open")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "ReadStep")))))))))
(DFunDef false "keyAt" ((PVar "arr") (PVar "i") (PVar "d") (PVar "ms") (PVar "rest") (PVar "k") (PVar "e")) (EIf (EBinOp ">=" (EVar "e") (ELit (LInt 0))) (EApp (EApp (EApp (EApp (EApp (EVar "memberColon") (EVar "arr")) (EApp (EApp (EVar "skipWs") (EVar "arr")) (EBinOp "+" (EVar "e") (ELit (LInt 1))))) (EVar "d")) (EBinOp "::" (EApp (EApp (EVar "OpenObject") (EVar "ms")) (EApp (EApp (EApp (EVar "subString") (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "e"))) (EVar "rest"))) (EVar "k")) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "parseStr") (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "WideDone") (EApp (EVar "Err") (EVar "why")))) (arm (PCon "Ok" (PTuple (PVar "key") (PVar "j"))) () (EApp (EApp (EApp (EApp (EApp (EVar "memberColon") (EVar "arr")) (EApp (EApp (EVar "skipWs") (EVar "arr")) (EVar "j"))) (EVar "d")) (EBinOp "::" (EApp (EApp (EVar "OpenObject") (EVar "ms")) (EVar "key")) (EVar "rest"))) (EVar "k")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "memberColon" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Open")) (TyFun (TyCon "Int") (TyCon "ReadStep")))))))
(DFunDef false "memberColon" ((PVar "arr") (PVar "j") (PVar "d") (PVar "open") (PVar "k")) (EIf (EBinOp ">=" (EVar "j") (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EVar "WideDone") (EApp (EVar "Err") (EApp (EApp (EVar "Fault") (EVar "j")) (ELit (LString "unterminated object"))))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "j")) (EVar "arr")) (ELit (LChar ":"))) (EApp (EApp (EApp (EApp (EApp (EVar "valueAt") (EVar "arr")) (EApp (EApp (EVar "skipWs") (EVar "arr")) (EBinOp "+" (EVar "j") (ELit (LInt 1))))) (EVar "d")) (EVar "open")) (EVar "k")) (EIf (EVar "otherwise") (EApp (EVar "WideDone") (EApp (EVar "Err") (EApp (EApp (EVar "Fault") (EVar "j")) (ELit (LString "expected ':' after object key"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "objectAfter" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyFun (TyApp (TyCon "List") (TyCon "Open")) (TyFun (TyCon "Int") (TyCon "ReadStep"))))))))
(DFunDef false "objectAfter" ((PVar "arr") (PVar "i") (PVar "d") (PVar "ms") (PVar "rest") (PVar "k")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EVar "WideDone") (EApp (EVar "Err") (EApp (EApp (EVar "Fault") (EVar "i")) (ELit (LString "unterminated object"))))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar ","))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "memberAt") (EVar "arr")) (EApp (EApp (EVar "skipWs") (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EVar "d")) (EVar "ms")) (EVar "rest")) (EVar "k")) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "}"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "valueEnds") (EVar "arr")) (EApp (EVar "JObject") (EApp (EVar "arrayFromList") (EApp (EVar "reverseWide") (EVar "ms"))))) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "d") (ELit (LInt 1)))) (EVar "rest")) (EVar "k")) (EIf (EVar "otherwise") (EApp (EVar "WideDone") (EApp (EVar "Err") (EApp (EApp (EVar "Fault") (EVar "i")) (ELit (LString "expected ',' or '}' in object"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "parseScalar" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Char") (TyApp (TyApp (TyCon "Result") (TyCon "Fault")) (TyTuple (TyCon "Json") (TyCon "Int")))))))
(DFunDef false "parseScalar" ((PVar "arr") (PVar "j") (PVar "c")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\""))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "parseStr") (EVar "arr")) (EBinOp "+" (EVar "j") (ELit (LInt 1))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "s") (PVar "k")) () (EApp (EVar "Ok") (ETuple (EApp (EVar "JString") (EVar "s")) (EVar "k"))))))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "t"))) (EApp (EApp (EApp (EApp (EVar "parseLit") (EVar "arr")) (EVar "j")) (ELit (LString "true"))) (EApp (EVar "JBool") (EVar "True"))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "f"))) (EApp (EApp (EApp (EApp (EVar "parseLit") (EVar "arr")) (EVar "j")) (ELit (LString "false"))) (EApp (EVar "JBool") (EVar "False"))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "n"))) (EApp (EApp (EApp (EApp (EVar "parseLit") (EVar "arr")) (EVar "j")) (ELit (LString "null"))) (EVar "JNull")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "-"))) (EApp (EApp (EVar "parseNumber") (EVar "arr")) (EVar "j")) (EIf (EApp (EVar "isDigit") (EVar "c")) (EApp (EApp (EVar "parseNumber") (EVar "arr")) (EVar "j")) (EIf (EVar "otherwise") (EApp (EVar "Err") (EApp (EApp (EVar "Fault") (EVar "j")) (EApp (EApp (EApp (EVar "unexpectedText") (EVar "arr")) (EVar "j")) (EVar "c")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))))))
(DTypeSig false "unexpectedChar" (TyFun (TyCon "Int") (TyFun (TyCon "Char") (TyCon "String"))))
(DFunDef false "unexpectedChar" ((PVar "j") (PVar "c")) (EIf (EBinOp "&&" (EBinOp "==" (EApp (EVar "charCode") (EVar "c")) (EVar "byteOrderMark")) (EBinOp "==" (EVar "j") (ELit (LInt 0)))) (ELit (LString "the text starts with a byte order mark (U+FEFF), which JSON does not allow")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "<" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 32))) (EBinOp "==" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 127)))) (EBinOp "==" (EApp (EVar "charCode") (EVar "c")) (EVar "byteOrderMark"))) (EApp (EVar "stringConcat") (EListLit (ELit (LString "unexpected character U+")) (EApp (EVar "codePointHex") (EApp (EVar "charCode") (EVar "c"))))) (EIf (EVar "otherwise") (EApp (EVar "stringConcat") (EListLit (ELit (LString "unexpected character '")) (EApp (EVar "charToStr") (EVar "c")) (ELit (LString "'")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "byteOrderMark" (TyCon "Int"))
(DFunDef false "byteOrderMark" () (ELit (LInt 65279)))
(DTypeSig false "codePointHex" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "codePointHex" ((PVar "code")) (EApp (EVar "stringConcat") (EApp (EApp (EMethodRef "map") (ELam ((PVar "place")) (EApp (EVar "upperHexDigit") (EBinOp "%" (EBinOp "/" (EVar "code") (EVar "place")) (ELit (LInt 16)))))) (EListLit (ELit (LInt 4096)) (ELit (LInt 256)) (ELit (LInt 16)) (ELit (LInt 1))))))
(DTypeSig false "upperHexDigit" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "upperHexDigit" ((PVar "d")) (EApp (EApp (EApp (EVar "stringSlice") (EVar "d")) (EBinOp "+" (EVar "d") (ELit (LInt 1)))) (ELit (LString "0123456789ABCDEF"))))
(DTypeSig true "parse" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json"))))
(DFunDef false "parse" ((PVar "s")) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "stringToChars") (EVar "s"))) (DoExpr (EApp (EApp (EVar "parseTop") (EApp (EApp (EApp (EVar "faultText") (EVar "arr")) (ELit (LInt 0))) (ELit (LInt 1)))) (EVar "arr")))))
(DTypeSig false "parseTop" (TyFun (TyFun (TyCon "Fault") (TyCon "String")) (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json")))))
(DFunDef false "parseTop" ((PVar "render") (PVar "arr")) (EMatch (EApp (EApp (EVar "readValue") (EVar "arr")) (EApp (EApp (EVar "skipWs") (EVar "arr")) (ELit (LInt 0)))) (arm (PCon "Err" (PVar "fault")) () (EApp (EVar "Err") (EApp (EVar "render") (EVar "fault")))) (arm (PCon "Ok" (PTuple (PVar "v") (PVar "j"))) () (EApp (EApp (EApp (EApp (EVar "ensureEnd") (EVar "render")) (EVar "arr")) (EApp (EApp (EVar "skipWs") (EVar "arr")) (EVar "j"))) (EVar "v")))))
(DTypeSig false "ensureEnd" (TyFun (TyFun (TyCon "Fault") (TyCon "String")) (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Json") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json")))))))
(DFunDef false "ensureEnd" ((PVar "render") (PVar "arr") (PVar "j") (PVar "v")) (EIf (EBinOp ">=" (EVar "j") (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EVar "Ok") (EVar "v")) (EIf (EVar "otherwise") (EApp (EVar "Err") (EApp (EVar "render") (EApp (EApp (EVar "Fault") (EVar "j")) (ELit (LString "trailing characters after JSON value"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "faultText" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Fault") (TyCon "String"))))))
(DFunDef false "faultText" ((PVar "arr") (PVar "start") (PVar "lineNo") (PCon "Fault" (PVar "i") (PVar "why"))) (EBlock (DoLet false false (PTuple (PVar "line") (PVar "column")) (EApp (EApp (EApp (EApp (EVar "locate") (EVar "arr")) (EVar "start")) (EVar "lineNo")) (EBinOp "+" (EVar "start") (EVar "i")))) (DoExpr (EApp (EVar "stringConcat") (EListLit (ELit (LString "line ")) (EApp (EVar "intToString") (EVar "line")) (ELit (LString ", column ")) (EApp (EVar "intToString") (EVar "column")) (ELit (LString ": ")) (EVar "why"))))))
(DTypeSig false "locate" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyTuple (TyCon "Int") (TyCon "Int")))))))
(DFunDef false "locate" ((PVar "arr") (PVar "from") (PVar "lineNo") (PVar "target")) (ELetGroup ((lgb "stop" (clause () (EApp (EApp (EMethodRef "min") (EVar "target")) (EApp (EVar "arrayLength") (EVar "arr"))))) (lgb "step" (clause ((PTuple (PVar "i") (PVar "line") (PVar "lineStart"))) (EApp (EApp (EApp (EApp (EVar "go") (EVar "i")) (EVar "line")) (EVar "lineStart")) (EVar "charChunk")))) (lgb "go" (clause ((PVar "i") (PVar "line") (PVar "lineStart") (PVar "k")) (EIf (EBinOp ">=" (EVar "i") (EVar "stop")) (EApp (EVar "WideDone") (ETuple (EVar "line") (EBinOp "+" (EBinOp "-" (EVar "target") (EVar "lineStart")) (ELit (LInt 1))))) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 0))) (EApp (EVar "WideMore") (ETuple (EVar "i") (EVar "line") (EVar "lineStart"))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "\n"))) (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "line") (ELit (LInt 1)))) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "line")) (EVar "lineStart")) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit))))))))) (EApp (EApp (EVar "wideFinish") (EVar "step")) (EApp (EApp (EApp (EApp (EVar "go") (EVar "from")) (EVar "lineNo")) (EVar "from")) (EVar "charChunk")))))
(DTypeSig true "get" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "Json")))))
(DFunDef false "get" ((PVar "key") (PCon "JObject" (PVar "pairs"))) (EApp (EApp (EApp (EApp (EVar "lookupGo") (EVar "key")) (EVar "pairs")) (ELit (LInt 0))) (EApp (EVar "arrayLength") (EVar "pairs"))))
(DFunDef false "get" (PWild PWild) (EVar "None"))
(DTypeSig false "lookupGo" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Array") (TyTuple (TyCon "String") (TyCon "Json"))) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Json")))))))
(DFunDef false "lookupGo" ((PVar "key") (PVar "pairs") (PVar "i0") (PVar "n")) (ELetGroup ((lgb "step" (clause ((PVar "i")) (EApp (EApp (EVar "go") (EVar "i")) (EVar "charChunk")))) (lgb "go" (clause ((PVar "i") (PVar "k")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EApp (EVar "WideDone") (EVar "None")) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 0))) (EApp (EVar "WideMore") (EVar "i")) (EIf (EBinOp "==" (EApp (EVar "fst") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "pairs"))) (EVar "key")) (EApp (EVar "WideDone") (EApp (EVar "Some") (EApp (EVar "snd") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "pairs"))))) (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit))))))))) (EApp (EApp (EVar "wideFinish") (EVar "step")) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "charChunk")))))
(DTypeSig true "at" (TyFun (TyCon "Int") (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "Json")))))
(DFunDef false "at" ((PVar "k") (PCon "JArray" (PVar "arr"))) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "k") (ELit (LInt 0))) (EBinOp "<" (EVar "k") (EApp (EVar "arrayLength") (EVar "arr")))) (EApp (EVar "Some") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "k")) (EVar "arr"))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "at" (PWild PWild) (EVar "None"))
(DTypeSig true "asString" (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "asString" ((PCon "JString" (PVar "s"))) (EApp (EVar "Some") (EVar "s")))
(DFunDef false "asString" (PWild) (EVar "None"))
(DTypeSig true "asInt" (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "asInt" ((PCon "JInt" (PVar "n"))) (EApp (EVar "Some") (EVar "n")))
(DFunDef false "asInt" (PWild) (EVar "None"))
(DTypeSig true "asFloat" (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "Float"))))
(DFunDef false "asFloat" ((PCon "JFloat" (PVar "f"))) (EApp (EVar "Some") (EVar "f")))
(DFunDef false "asFloat" (PWild) (EVar "None"))
(DTypeSig true "asBool" (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "Bool"))))
(DFunDef false "asBool" ((PCon "JBool" (PVar "b"))) (EApp (EVar "Some") (EVar "b")))
(DFunDef false "asBool" (PWild) (EVar "None"))
(DTypeSig true "asArray" (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyApp (TyCon "Array") (TyCon "Json")))))
(DFunDef false "asArray" ((PCon "JArray" (PVar "a"))) (EApp (EVar "Some") (EVar "a")))
(DFunDef false "asArray" (PWild) (EVar "None"))
(DTypeSig true "asObject" (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyApp (TyCon "Array") (TyTuple (TyCon "String") (TyCon "Json"))))))
(DFunDef false "asObject" ((PCon "JObject" (PVar "pairs"))) (EApp (EVar "Some") (EVar "pairs")))
(DFunDef false "asObject" (PWild) (EVar "None"))
(DTypeSig true "asNumber" (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "Float"))))
(DFunDef false "asNumber" ((PCon "JInt" (PVar "n"))) (EApp (EVar "Some") (EApp (EVar "intToFloat") (EVar "n"))))
(DFunDef false "asNumber" ((PCon "JFloat" (PVar "f"))) (EApp (EVar "Some") (EVar "f")))
(DFunDef false "asNumber" (PWild) (EVar "None"))
(DTypeSig false "indexOfStep" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "indexOfStep" ((PVar "s")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "s"))) (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "cs"))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">" (EVar "n") (ELit (LInt 0))) (EApp (EApp (EApp (EVar "allDigits") (EVar "cs")) (ELit (LInt 0))) (EVar "n"))) (EIf (EBinOp "&&" (EBinOp ">" (EVar "n") (ELit (LInt 1))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "cs")) (ELit (LChar "0")))) (EVar "None") (EApp (EVar "toInt") (EVar "s"))) (EVar "None")))))
(DTypeSig false "allDigits" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "allDigits" ((PVar "cs") (PVar "i0") (PVar "n")) (ELetGroup ((lgb "step" (clause ((PVar "i")) (EApp (EApp (EVar "go") (EVar "i")) (EVar "charChunk")))) (lgb "go" (clause ((PVar "i") (PVar "k")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EApp (EVar "WideDone") (EVar "True")) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 0))) (EApp (EVar "WideMore") (EVar "i")) (EIf (EApp (EVar "isDigit") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs"))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EApp (EVar "WideDone") (EVar "False")) (EApp (EVar "$fallthrough") (ELit LUnit))))))))) (EApp (EApp (EVar "wideFinish") (EVar "step")) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "charChunk")))))
(DTypeSig false "kindName" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "kindName" ((PCon "JNull")) (ELit (LString "null")))
(DFunDef false "kindName" ((PCon "JBool" PWild)) (ELit (LString "bool")))
(DFunDef false "kindName" ((PCon "JInt" PWild)) (ELit (LString "int")))
(DFunDef false "kindName" ((PCon "JFloat" PWild)) (ELit (LString "float")))
(DFunDef false "kindName" ((PCon "JString" PWild)) (ELit (LString "string")))
(DFunDef false "kindName" ((PCon "JArray" PWild)) (ELit (LString "array")))
(DFunDef false "kindName" ((PCon "JObject" PWild)) (ELit (LString "object")))
(DTypeSig false "stepInto" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json")))))
(DFunDef false "stepInto" ((PVar "step") (PCon "JObject" (PVar "pairs"))) (EMatch (EApp (EApp (EApp (EApp (EVar "lookupGo") (EVar "step")) (EVar "pairs")) (ELit (LInt 0))) (EApp (EVar "arrayLength") (EVar "pairs"))) (arm (PCon "Some" (PVar "v")) () (EApp (EVar "Ok") (EVar "v"))) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EVar "stringConcat") (EListLit (ELit (LString "no key ")) (EApp (EVar "escapeString") (EVar "step"))))))))
(DFunDef false "stepInto" ((PVar "step") (PCon "JArray" (PVar "arr"))) (EMatch (EApp (EVar "indexOfStep") (EVar "step")) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EVar "stringConcat") (EListLit (ELit (LString "invalid array index ")) (EApp (EVar "escapeString") (EVar "step")))))) (arm (PCon "Some" (PVar "k")) () (EApp (EApp (EVar "indexInto") (EVar "k")) (EVar "arr")))))
(DFunDef false "stepInto" (PWild (PVar "j")) (EApp (EVar "Err") (EApp (EVar "stringConcat") (EListLit (ELit (LString "expected object or array, found ")) (EApp (EVar "kindName") (EVar "j"))))))
(DTypeSig false "indexInto" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyCon "Json")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json")))))
(DFunDef false "indexInto" ((PVar "k") (PVar "arr")) (EIf (EBinOp "<" (EVar "k") (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EVar "Ok") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "k")) (EVar "arr"))) (EIf (EVar "otherwise") (EApp (EVar "Err") (EApp (EVar "stringConcat") (EListLit (ELit (LString "index ")) (EApp (EVar "intToString") (EVar "k")) (ELit (LString " out of range (")) (EApp (EVar "intToString") (EApp (EVar "arrayLength") (EVar "arr"))) (ELit (LString " elements)"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "walkedPath" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "walkedPath" ((PList)) (ELit (LString "<root>")))
(DFunDef false "walkedPath" ((PVar "steps")) (EApp (EApp (EVar "join") (ELit (LString "."))) (EApp (EApp (EMethodRef "map") (EVar "pathStep")) (EApp (EVar "reverseWide") (EVar "steps")))))
(DTypeSig false "pathStep" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "pathStep" ((PVar "step")) (EIf (EBinOp "||" (EBinOp "==" (EVar "step") (ELit (LString ""))) (EApp (EApp (EVar "contains") (ELit (LString "."))) (EVar "step"))) (EApp (EVar "escapeString") (EVar "step")) (EIf (EVar "otherwise") (EVar "step") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "atPathGo" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Json") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json"))))))
(DFunDef false "atPathGo" (PWild (PList) (PVar "j")) (EApp (EVar "Ok") (EVar "j")))
(DFunDef false "atPathGo" ((PVar "walked") (PCons (PVar "step") (PVar "rest")) (PVar "j")) (EMatch (EApp (EApp (EVar "stepInto") (EVar "step")) (EVar "j")) (arm (PCon "Ok" (PVar "next")) () (EApp (EApp (EApp (EVar "atPathGo") (EBinOp "::" (EVar "step") (EVar "walked"))) (EVar "rest")) (EVar "next"))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EApp (EVar "stringConcat") (EListLit (ELit (LString "at ")) (EApp (EVar "walkedPath") (EVar "walked")) (ELit (LString ": ")) (EVar "why")))))))
(DTypeSig true "atPath" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Json") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json")))))
(DFunDef false "atPath" ((PVar "steps") (PVar "j")) (EApp (EApp (EApp (EVar "atPathGo") (EListLit)) (EVar "steps")) (EVar "j")))
(DTypeSig false "newlineAt" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "newlineAt" ((PVar "n") (PVar "level")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "\n")) (EApp (EApp (EVar "repeat") (EBinOp "*" (EVar "n") (EVar "level"))) (ELit (LString " "))))))
(DTypeSig false "prettyInto" (TyFun (TyCon "Int") (TyFun (TyCon "Json") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "prettyInto" ((PVar "n") (PVar "j") (PVar "acc")) (EIf (EApp (EVar "isNested") (EVar "j")) (EApp (EApp (EVar "wideFinish") (EApp (EVar "prettyStep") (EVar "n"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "prettyOpen") (EVar "n")) (EVar "j")) (ELit (LInt 1))) (EVar "acc")) (EListLit)) (EVar "itemChunk"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "stringifyInto") (EVar "j")) (EVar "acc")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeAlias false "PrettyStep" () (TyApp (TyApp (TyCon "WideStep") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Int") (TyApp (TyCon "List") (TyCon "Walk")))) (TyApp (TyCon "List") (TyCon "String"))))
(DTypeSig false "prettyStep" (TyFun (TyCon "Int") (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Int") (TyApp (TyCon "List") (TyCon "Walk"))) (TyCon "PrettyStep"))))
(DFunDef false "prettyStep" ((PVar "n") (PTuple (PVar "acc") (PVar "level") (PVar "open"))) (EApp (EApp (EApp (EApp (EApp (EVar "prettyResume") (EVar "n")) (EVar "level")) (EVar "acc")) (EVar "open")) (EVar "itemChunk")))
(DTypeSig false "prettyResume" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Walk")) (TyFun (TyCon "Int") (TyCon "PrettyStep")))))))
(DFunDef false "prettyResume" (PWild PWild (PVar "acc") (PList) PWild) (EApp (EVar "WideDone") (EVar "acc")))
(DFunDef false "prettyResume" ((PVar "n") (PVar "level") (PVar "acc") (PCons (PCon "WalkArray" (PVar "arr") (PVar "i")) (PVar "rest")) (PVar "k")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "prettyElems") (EVar "n")) (EVar "level")) (EVar "arr")) (EVar "i")) (EVar "acc")) (EVar "rest")) (EVar "k")))
(DFunDef false "prettyResume" ((PVar "n") (PVar "level") (PVar "acc") (PCons (PCon "WalkObject" (PVar "pairs") (PVar "i")) (PVar "rest")) (PVar "k")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "prettyMembers") (EVar "n")) (EVar "level")) (EVar "pairs")) (EVar "i")) (EVar "acc")) (EVar "rest")) (EVar "k")))
(DTypeSig false "prettyOpen" (TyFun (TyCon "Int") (TyFun (TyCon "Json") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Walk")) (TyFun (TyCon "Int") (TyCon "PrettyStep"))))))))
(DFunDef false "prettyOpen" ((PVar "n") (PCon "JArray" (PVar "arr")) (PVar "level") (PVar "acc") (PVar "open") (PVar "k")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "prettyElems") (EVar "n")) (EVar "level")) (EVar "arr")) (ELit (LInt 0))) (EBinOp "::" (ELit (LString "[")) (EVar "acc"))) (EVar "open")) (EVar "k")))
(DFunDef false "prettyOpen" ((PVar "n") (PCon "JObject" (PVar "pairs")) (PVar "level") (PVar "acc") (PVar "open") (PVar "k")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "prettyMembers") (EVar "n")) (EVar "level")) (EVar "pairs")) (ELit (LInt 0))) (EBinOp "::" (ELit (LString "{")) (EVar "acc"))) (EVar "open")) (EVar "k")))
(DFunDef false "prettyOpen" ((PVar "n") (PVar "j") (PVar "level") (PVar "acc") (PVar "open") (PVar "k")) (EApp (EApp (EApp (EApp (EApp (EVar "prettyResume") (EVar "n")) (EBinOp "-" (EVar "level") (ELit (LInt 1)))) (EApp (EApp (EVar "stringifyInto") (EVar "j")) (EVar "acc"))) (EVar "open")) (EVar "k")))
(DTypeSig false "prettyElems" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyCon "Json")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Walk")) (TyFun (TyCon "Int") (TyCon "PrettyStep")))))))))
(DFunDef false "prettyElems" ((PVar "n") (PVar "level") (PVar "arr") (PVar "i") (PVar "acc") (PVar "open") (PVar "k")) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 0))) (EApp (EVar "WideMore") (ETuple (EVar "acc") (EVar "level") (EBinOp "::" (EApp (EApp (EVar "WalkArray") (EVar "arr")) (EVar "i")) (EVar "open")))) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EApp (EApp (EApp (EApp (EVar "prettyResume") (EVar "n")) (EBinOp "-" (EVar "level") (ELit (LInt 1)))) (EBinOp "::" (ELit (LString "]")) (EBinOp "::" (EApp (EApp (EVar "newlineAt") (EVar "n")) (EBinOp "-" (EVar "level") (ELit (LInt 1)))) (EVar "acc")))) (EVar "open")) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EIf (EApp (EVar "isNested") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "prettyOpen") (EVar "n")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (EBinOp "+" (EVar "level") (ELit (LInt 1)))) (EApp (EApp (EApp (EApp (EVar "elemHead") (EVar "n")) (EVar "level")) (EVar "i")) (EVar "acc"))) (EBinOp "::" (EApp (EApp (EVar "WalkArray") (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "open"))) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "next") (EApp (EApp (EVar "stringifyInto") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (EApp (EApp (EApp (EApp (EVar "elemHead") (EVar "n")) (EVar "level")) (EVar "i")) (EVar "acc")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "prettyElems") (EVar "n")) (EVar "level")) (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "next")) (EVar "open")) (EBinOp "-" (EVar "k") (ELit (LInt 1)))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "elemHead" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "elemHead" ((PVar "n") (PVar "level") (PVar "i") (PVar "acc")) (EBinOp "::" (EApp (EApp (EVar "newlineAt") (EVar "n")) (EVar "level")) (EIf (EBinOp "==" (EVar "i") (ELit (LInt 0))) (EVar "acc") (EBinOp "::" (ELit (LString ",")) (EVar "acc")))))
(DTypeSig false "prettyMembers" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyTuple (TyCon "String") (TyCon "Json"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Walk")) (TyFun (TyCon "Int") (TyCon "PrettyStep")))))))))
(DFunDef false "prettyMembers" ((PVar "n") (PVar "level") (PVar "pairs") (PVar "i") (PVar "acc") (PVar "open") (PVar "k")) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 0))) (EApp (EVar "WideMore") (ETuple (EVar "acc") (EVar "level") (EBinOp "::" (EApp (EApp (EVar "WalkObject") (EVar "pairs")) (EVar "i")) (EVar "open")))) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "pairs"))) (EApp (EApp (EApp (EApp (EApp (EVar "prettyResume") (EVar "n")) (EBinOp "-" (EVar "level") (ELit (LInt 1)))) (EBinOp "::" (ELit (LString "}")) (EBinOp "::" (EApp (EApp (EVar "newlineAt") (EVar "n")) (EBinOp "-" (EVar "level") (ELit (LInt 1)))) (EVar "acc")))) (EVar "open")) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "p") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "pairs"))) (DoLet false false (PVar "keyed") (EApp (EApp (EApp (EApp (EApp (EVar "memberHead") (EVar "n")) (EVar "level")) (EApp (EVar "fst") (EVar "p"))) (EVar "i")) (EVar "acc"))) (DoExpr (EIf (EApp (EVar "isNested") (EApp (EVar "snd") (EVar "p"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "prettyOpen") (EVar "n")) (EApp (EVar "snd") (EVar "p"))) (EBinOp "+" (EVar "level") (ELit (LInt 1)))) (EVar "keyed")) (EBinOp "::" (EApp (EApp (EVar "WalkObject") (EVar "pairs")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "open"))) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "prettyMembers") (EVar "n")) (EVar "level")) (EVar "pairs")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EApp (EVar "stringifyInto") (EApp (EVar "snd") (EVar "p"))) (EVar "keyed"))) (EVar "open")) (EBinOp "-" (EVar "k") (ELit (LInt 1))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "memberHead" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "memberHead" ((PVar "n") (PVar "level") (PVar "key") (PVar "i") (PVar "acc")) (EBinOp "::" (ELit (LString ": ")) (EBinOp "::" (EApp (EVar "escapeString") (EVar "key")) (EBinOp "::" (EApp (EApp (EVar "newlineAt") (EVar "n")) (EVar "level")) (EIf (EBinOp "==" (EVar "i") (ELit (LInt 0))) (EVar "acc") (EBinOp "::" (ELit (LString ",")) (EVar "acc")))))))
(DTypeSig true "pretty" (TyFun (TyCon "Int") (TyFun (TyCon "Json") (TyCon "String"))))
(DFunDef false "pretty" ((PVar "n") (PVar "j")) (EApp (EVar "stringConcat") (EApp (EVar "reverseWide") (EApp (EApp (EApp (EVar "prettyInto") (EApp (EApp (EMethodRef "max") (ELit (LInt 0))) (EVar "n"))) (EVar "j")) (EListLit)))))
(DTypeSig false "lineEndUpTo" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "lineEndUpTo" ((PVar "arr") (PVar "i") (PVar "k")) (EIf (EBinOp "||" (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "\n")))) (EVar "i") (EIf (EBinOp "==" (EVar "k") (ELit (LInt 0))) (EVar "i") (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "lineEndUpTo") (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "lineEnd" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "lineEnd" ((PVar "arr") (PVar "i")) (EApp (EApp (EVar "wideScan") (EApp (EVar "lineEndUpTo") (EVar "arr"))) (EVar "i")))
(DTypeSig false "blankBetween" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "blankBetween" ((PVar "arr") (PVar "i") (PVar "e")) (EBinOp ">=" (EApp (EApp (EApp (EVar "skipWsLimit") (EVar "arr")) (EVar "i")) (EVar "e")) (EVar "e")))
(DTypeSig false "parseLinesGo" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json"))) (TyFun (TyCon "Int") (TyCon "LineStep")))))))
(DFunDef false "parseLinesGo" ((PVar "arr") (PVar "start") (PVar "lineNo") (PVar "acc") (PVar "k")) (EIf (EBinOp ">" (EVar "start") (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EVar "WideDone") (EVar "acc")) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 0))) (EApp (EVar "WideMore") (ETuple (EVar "start") (EVar "lineNo") (EVar "acc"))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "e") (EApp (EApp (EVar "lineEnd") (EVar "arr")) (EVar "start"))) (DoLet false false (PVar "next") (EApp (EApp (EApp (EVar "parseLinesGo") (EVar "arr")) (EBinOp "+" (EVar "e") (ELit (LInt 1)))) (EBinOp "+" (EVar "lineNo") (ELit (LInt 1))))) (DoExpr (EIf (EApp (EApp (EApp (EVar "blankBetween") (EVar "arr")) (EVar "start")) (EVar "e")) (EApp (EApp (EVar "next") (EVar "acc")) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EApp (EApp (EVar "next") (EBinOp "::" (EApp (EApp (EVar "parseTop") (EApp (EApp (EApp (EVar "faultText") (EVar "arr")) (EVar "start")) (EVar "lineNo"))) (EApp (EApp (EApp (EVar "sliceChars") (EVar "arr")) (EVar "start")) (EVar "e"))) (EVar "acc"))) (EBinOp "-" (EVar "k") (ELit (LInt 1))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "parseLinesStep" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json")))) (TyCon "LineStep"))))
(DFunDef false "parseLinesStep" ((PVar "arr") (PTuple (PVar "start") (PVar "lineNo") (PVar "acc"))) (EApp (EApp (EApp (EApp (EApp (EVar "parseLinesGo") (EVar "arr")) (EVar "start")) (EVar "lineNo")) (EVar "acc")) (EVar "itemChunk")))
(DTypeSig false "sliceChars" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Array") (TyCon "Char"))))))
(DFunDef false "sliceChars" ((PVar "arr") (PVar "start") (PVar "end")) (EIf (EBinOp "<=" (EVar "end") (EVar "start")) (EArrayLit) (EBlock (DoLet false false (PVar "out") (EApp (EApp (EVar "arrayMake") (EBinOp "-" (EVar "end") (EVar "start"))) (ELit (LChar " ")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "arrayBlit") (EVar "arr")) (EVar "start")) (EVar "out")) (ELit (LInt 0))) (EBinOp "-" (EVar "end") (EVar "start")))) (DoExpr (EVar "out")))))
(DTypeSig true "parseLines" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json")))))
(DFunDef false "parseLines" ((PVar "s")) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "stringToChars") (EVar "s"))) (DoExpr (EApp (EVar "reverseWide") (EApp (EApp (EVar "wideFinish") (EApp (EVar "parseLinesStep") (EVar "arr"))) (EApp (EApp (EApp (EApp (EApp (EVar "parseLinesGo") (EVar "arr")) (ELit (LInt 0))) (ELit (LInt 1))) (EListLit)) (EVar "itemChunk")))))))
(DTypeSig true "stringifyLines" (TyFun (TyApp (TyCon "List") (TyCon "Json")) (TyCon "String")))
(DFunDef false "stringifyLines" ((PVar "js")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EApp (EApp (EVar "stringifyLinesGo") (EVar "js")) (EListLit)) (EVar "itemChunk")) (EApp (EVar "wideFinish") (EVar "stringifyLinesStep"))) (EVar "reverseWide")) (EVar "stringConcat")))
(DTypeSig false "stringifyLinesStep" (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Json")) (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyApp (TyCon "WideStep") (TyTuple (TyApp (TyCon "List") (TyCon "Json")) (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "stringifyLinesStep" ((PTuple (PVar "js") (PVar "acc"))) (EApp (EApp (EApp (EVar "stringifyLinesGo") (EVar "js")) (EVar "acc")) (EVar "itemChunk")))
(DTypeSig false "stringifyLinesGo" (TyFun (TyApp (TyCon "List") (TyCon "Json")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "WideStep") (TyTuple (TyApp (TyCon "List") (TyCon "Json")) (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "stringifyLinesGo" ((PVar "js") (PVar "acc") (PVar "k")) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 0))) (EApp (EVar "WideMore") (ETuple (EVar "js") (EVar "acc"))) (EIf (EVar "otherwise") (EMatch (EVar "js") (arm (PList) () (EApp (EVar "WideDone") (EVar "acc"))) (arm (PCons (PVar "j") (PVar "rest")) () (EApp (EApp (EApp (EVar "stringifyLinesGo") (EVar "rest")) (EBinOp "::" (ELit (LString "\n")) (EBinOp "::" (EApp (EVar "stringify") (EVar "j")) (EVar "acc")))) (EBinOp "-" (EVar "k") (ELit (LInt 1)))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DData Private "EqWalk" () ((variant "EqArrays" (ConPos (TyApp (TyCon "Array") (TyCon "Json")) (TyApp (TyCon "Array") (TyCon "Json")) (TyCon "Int"))) (variant "EqObjects" (ConPos (TyApp (TyCon "Array") (TyTuple (TyCon "String") (TyCon "Json"))) (TyApp (TyCon "Array") (TyTuple (TyCon "String") (TyCon "Json"))) (TyCon "Int")))) ())
(DTypeAlias false "EqStep" () (TyApp (TyApp (TyCon "WideStep") (TyApp (TyCon "List") (TyCon "EqWalk"))) (TyCon "Bool")))
(DTypeSig false "arrEqJson" (TyFun (TyApp (TyCon "Array") (TyCon "Json")) (TyFun (TyApp (TyCon "Array") (TyCon "Json")) (TyCon "Bool"))))
(DFunDef false "arrEqJson" ((PVar "a") (PVar "b")) (EApp (EApp (EVar "wideFinish") (EVar "eqStep")) (EApp (EApp (EApp (EApp (EApp (EVar "eqElems") (EVar "a")) (EVar "b")) (ELit (LInt 0))) (EListLit)) (EVar "itemChunk"))))
(DTypeSig false "objEqJson" (TyFun (TyApp (TyCon "Array") (TyTuple (TyCon "String") (TyCon "Json"))) (TyFun (TyApp (TyCon "Array") (TyTuple (TyCon "String") (TyCon "Json"))) (TyCon "Bool"))))
(DFunDef false "objEqJson" ((PVar "a") (PVar "b")) (EApp (EApp (EVar "wideFinish") (EVar "eqStep")) (EApp (EApp (EApp (EApp (EApp (EVar "eqMembers") (EVar "a")) (EVar "b")) (ELit (LInt 0))) (EListLit)) (EVar "itemChunk"))))
(DTypeSig false "eqStep" (TyFun (TyApp (TyCon "List") (TyCon "EqWalk")) (TyCon "EqStep")))
(DFunDef false "eqStep" ((PVar "open")) (EApp (EApp (EVar "eqResume") (EVar "open")) (EVar "itemChunk")))
(DTypeSig false "eqResume" (TyFun (TyApp (TyCon "List") (TyCon "EqWalk")) (TyFun (TyCon "Int") (TyCon "EqStep"))))
(DFunDef false "eqResume" ((PList) PWild) (EApp (EVar "WideDone") (EVar "True")))
(DFunDef false "eqResume" ((PCons (PCon "EqArrays" (PVar "a") (PVar "b") (PVar "i")) (PVar "rest")) (PVar "k")) (EApp (EApp (EApp (EApp (EApp (EVar "eqElems") (EVar "a")) (EVar "b")) (EVar "i")) (EVar "rest")) (EVar "k")))
(DFunDef false "eqResume" ((PCons (PCon "EqObjects" (PVar "a") (PVar "b") (PVar "i")) (PVar "rest")) (PVar "k")) (EApp (EApp (EApp (EApp (EApp (EVar "eqMembers") (EVar "a")) (EVar "b")) (EVar "i")) (EVar "rest")) (EVar "k")))
(DTypeSig false "eqElems" (TyFun (TyApp (TyCon "Array") (TyCon "Json")) (TyFun (TyApp (TyCon "Array") (TyCon "Json")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "EqWalk")) (TyFun (TyCon "Int") (TyCon "EqStep")))))))
(DFunDef false "eqElems" ((PVar "a") (PVar "b") (PVar "i") (PVar "open") (PVar "k")) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 0))) (EApp (EVar "WideMore") (EBinOp "::" (EApp (EApp (EApp (EVar "EqArrays") (EVar "a")) (EVar "b")) (EVar "i")) (EVar "open"))) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "a"))) (EApp (EApp (EVar "eqResume") (EVar "open")) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EIf (EApp (EVar "isNested") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "a"))) (EApp (EApp (EApp (EApp (EVar "eqOpen") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "a"))) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "b"))) (EBinOp "::" (EApp (EApp (EApp (EVar "EqArrays") (EVar "a")) (EVar "b")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "open"))) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EIf (EApp (EApp (EMethodRef "eq") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "a"))) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "b"))) (EApp (EApp (EApp (EApp (EApp (EVar "eqElems") (EVar "a")) (EVar "b")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "open")) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EApp (EVar "WideDone") (EVar "False")) (EApp (EVar "$fallthrough") (ELit LUnit))))))))
(DTypeSig false "eqMembers" (TyFun (TyApp (TyCon "Array") (TyTuple (TyCon "String") (TyCon "Json"))) (TyFun (TyApp (TyCon "Array") (TyTuple (TyCon "String") (TyCon "Json"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "EqWalk")) (TyFun (TyCon "Int") (TyCon "EqStep")))))))
(DFunDef false "eqMembers" ((PVar "a") (PVar "b") (PVar "i") (PVar "open") (PVar "k")) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 0))) (EApp (EVar "WideMore") (EBinOp "::" (EApp (EApp (EApp (EVar "EqObjects") (EVar "a")) (EVar "b")) (EVar "i")) (EVar "open"))) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "a"))) (EApp (EApp (EVar "eqResume") (EVar "open")) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "pa") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "a"))) (DoLet false false (PVar "pb") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "b"))) (DoExpr (EIf (EBinOp "/=" (EApp (EVar "fst") (EVar "pa")) (EApp (EVar "fst") (EVar "pb"))) (EApp (EVar "WideDone") (EVar "False")) (EIf (EApp (EVar "isNested") (EApp (EVar "snd") (EVar "pa"))) (EApp (EApp (EApp (EApp (EVar "eqOpen") (EApp (EVar "snd") (EVar "pa"))) (EApp (EVar "snd") (EVar "pb"))) (EBinOp "::" (EApp (EApp (EApp (EVar "EqObjects") (EVar "a")) (EVar "b")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "open"))) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EIf (EApp (EApp (EMethodRef "eq") (EApp (EVar "snd") (EVar "pa"))) (EApp (EVar "snd") (EVar "pb"))) (EApp (EApp (EApp (EApp (EApp (EVar "eqMembers") (EVar "a")) (EVar "b")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "open")) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EApp (EVar "WideDone") (EVar "False"))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "eqOpen" (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyFun (TyApp (TyCon "List") (TyCon "EqWalk")) (TyFun (TyCon "Int") (TyCon "EqStep"))))))
(DFunDef false "eqOpen" ((PCon "JArray" (PVar "a")) (PCon "JArray" (PVar "b")) (PVar "open") (PVar "k")) (EIf (EBinOp "==" (EApp (EVar "arrayLength") (EVar "a")) (EApp (EVar "arrayLength") (EVar "b"))) (EApp (EApp (EApp (EApp (EApp (EVar "eqElems") (EVar "a")) (EVar "b")) (ELit (LInt 0))) (EVar "open")) (EVar "k")) (EApp (EVar "WideDone") (EVar "False"))))
(DFunDef false "eqOpen" ((PCon "JObject" (PVar "a")) (PCon "JObject" (PVar "b")) (PVar "open") (PVar "k")) (EIf (EBinOp "==" (EApp (EVar "arrayLength") (EVar "a")) (EApp (EVar "arrayLength") (EVar "b"))) (EApp (EApp (EApp (EApp (EApp (EVar "eqMembers") (EVar "a")) (EVar "b")) (ELit (LInt 0))) (EVar "open")) (EVar "k")) (EApp (EVar "WideDone") (EVar "False"))))
(DFunDef false "eqOpen" (PWild PWild PWild PWild) (EApp (EVar "WideDone") (EVar "False")))
(DImpl true "Eq" ((TyCon "Json")) () ((im "eq" ((PCon "JNull") (PCon "JNull")) (EVar "True")) (im "eq" ((PCon "JBool" (PVar "a")) (PCon "JBool" (PVar "b"))) (EBinOp "==" (EVar "a") (EVar "b"))) (im "eq" ((PCon "JInt" (PVar "a")) (PCon "JInt" (PVar "b"))) (EBinOp "==" (EVar "a") (EVar "b"))) (im "eq" ((PCon "JFloat" (PVar "a")) (PCon "JFloat" (PVar "b"))) (EBinOp "==" (EVar "a") (EVar "b"))) (im "eq" ((PCon "JString" (PVar "a")) (PCon "JString" (PVar "b"))) (EBinOp "==" (EVar "a") (EVar "b"))) (im "eq" ((PCon "JArray" (PVar "a")) (PCon "JArray" (PVar "b"))) (EBinOp "&&" (EBinOp "==" (EApp (EVar "arrayLength") (EVar "a")) (EApp (EVar "arrayLength") (EVar "b"))) (EApp (EApp (EVar "arrEqJson") (EVar "a")) (EVar "b")))) (im "eq" ((PCon "JObject" (PVar "a")) (PCon "JObject" (PVar "b"))) (EBinOp "&&" (EBinOp "==" (EApp (EVar "arrayLength") (EVar "a")) (EApp (EVar "arrayLength") (EVar "b"))) (EApp (EApp (EVar "objEqJson") (EVar "a")) (EVar "b")))) (im "eq" (PWild PWild) (EVar "False"))))
(DImpl true "Debug" ((TyCon "Json")) () ((im "debug" ((PVar "j")) (EApp (EVar "stringify") (EVar "j")))))
(DImpl true "Display" ((TyCon "Json")) () ((im "display" ((PVar "j")) (EApp (EVar "stringify") (EVar "j")))))
(DProp false "parse-then-stringify round-trips a JInt" ((pp "n" (TyCon "Int"))) (EBinOp "==" (EApp (EVar "parse") (EApp (EVar "stringify") (EApp (EVar "JInt") (EVar "n")))) (EApp (EVar "Ok") (EApp (EVar "JInt") (EVar "n")))))
(DProp false "parse-then-stringify round-trips a JString (exercises escaping)" ((pp "s" (TyCon "String"))) (EBinOp "==" (EApp (EVar "parse") (EApp (EVar "stringify") (EApp (EVar "JString") (EVar "s")))) (EApp (EVar "Ok") (EApp (EVar "JString") (EVar "s")))))
(DProp false "parse-then-stringify round-trips a JBool" ((pp "b" (TyCon "Bool"))) (EBinOp "==" (EApp (EVar "parse") (EApp (EVar "stringify") (EApp (EVar "JBool") (EVar "b")))) (EApp (EVar "Ok") (EApp (EVar "JBool") (EVar "b")))))
(DProp false "parse-then-stringify round-trips an int JArray" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "j") (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EVar "JInt")) (EVar "xs")))) (DoExpr (EBinOp "==" (EApp (EVar "parse") (EApp (EVar "stringify") (EVar "j"))) (EApp (EVar "Ok") (EVar "j"))))))
(DProp false "parse-then-stringify round-trips a JObject" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "j") (EApp (EVar "jObject") (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (ETuple (EApp (EVar "intToString") (EVar "n")) (EApp (EVar "JInt") (EVar "n"))))) (EVar "xs")))) (DoExpr (EBinOp "==" (EApp (EVar "parse") (EApp (EVar "stringify") (EVar "j"))) (EApp (EVar "Ok") (EVar "j"))))))
(DProp false "asInt (JInt n) == Some n" ((pp "n" (TyCon "Int"))) (EBinOp "==" (EApp (EVar "asInt") (EApp (EVar "JInt") (EVar "n"))) (EApp (EVar "Some") (EVar "n"))))
(DProp false "asString (JString s) == Some s" ((pp "s" (TyCon "String"))) (EBinOp "==" (EApp (EVar "asString") (EApp (EVar "JString") (EVar "s"))) (EApp (EVar "Some") (EVar "s"))))
(DProp false "asBool (JBool b) == Some b" ((pp "b" (TyCon "Bool"))) (EBinOp "==" (EApp (EVar "asBool") (EApp (EVar "JBool") (EVar "b"))) (EApp (EVar "Some") (EVar "b"))))
(DProp false "asFloat (JFloat f) == Some f" ((pp "f" (TyCon "Float"))) (EBinOp "==" (EApp (EVar "asFloat") (EApp (EVar "JFloat") (EVar "f"))) (EApp (EVar "Some") (EVar "f"))))
(DProp false "asArray recovers a built JArray" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "arr") (EApp (EApp (EMethodRef "map") (EVar "JInt")) (EVar "xs"))) (DoExpr (EBinOp "==" (EApp (EApp (EMethodRef "map") (EVar "JArray")) (EApp (EVar "asArray") (EApp (EVar "jArray") (EVar "arr")))) (EApp (EVar "Some") (EApp (EVar "jArray") (EVar "arr")))))))
(DProp false "asObject recovers a built JObject" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "j") (EApp (EVar "jObject") (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (ETuple (EApp (EVar "intToString") (EVar "n")) (EApp (EVar "JInt") (EVar "n"))))) (EVar "xs")))) (DoExpr (EBinOp "==" (EApp (EApp (EMethodRef "map") (EVar "JObject")) (EApp (EVar "asObject") (EVar "j"))) (EApp (EVar "Some") (EVar "j"))))))
(DProp false "asObject rejects every non-object variant" ((pp "n" (TyCon "Int"))) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "asObject") (EApp (EVar "JInt") (EVar "n"))) (EVar "None")) (EBinOp "==" (EApp (EVar "asObject") (EVar "JNull")) (EVar "None"))) (EBinOp "==" (EApp (EVar "asObject") (EApp (EVar "JString") (EApp (EVar "intToString") (EVar "n")))) (EVar "None"))) (EBinOp "==" (EApp (EVar "asObject") (EApp (EVar "jArray") (EListLit (EApp (EVar "JInt") (EVar "n"))))) (EVar "None"))))
(DProp false "at k recovers the k-th element of a JArray" ((pp "n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "k") (EIf (EBinOp "<" (EVar "n") (ELit (LInt 0))) (EBinOp "-" (ELit (LInt 0)) (EVar "n")) (EVar "n"))) (DoExpr (EBinOp "==" (EApp (EApp (EVar "at") (EVar "k")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EVar "JInt")) (ERangeList (ELit (LInt 0)) (EVar "k") true)))) (EApp (EVar "Some") (EApp (EVar "JInt") (EVar "k")))))))
(DProp false "get finds an inserted key" ((pp "k" (TyCon "Int")) (pp "v" (TyCon "Int"))) (EBinOp "==" (EApp (EApp (EVar "get") (EApp (EVar "intToString") (EVar "k"))) (EApp (EVar "jObject") (EListLit (ETuple (EApp (EVar "intToString") (EVar "k")) (EApp (EVar "JInt") (EVar "v")))))) (EApp (EVar "Some") (EApp (EVar "JInt") (EVar "v")))))
