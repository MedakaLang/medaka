# META
source_lines=1281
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
import string.{contains, fromChars, isDigit, join, repeat, toInt}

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

-- A codepoint to a `Char`, for the fixed control-char escapes below (`\n`
-- `\t` `\r` `\b` `\f`) whose codes (10, 9, 13, 8, 12) are always valid scalar
-- values, so the `None` arm is unreachable for these callers. NOT used for
-- `\uXXXX` (see `parseUnicodeScalar`), which must reject an invalid codepoint
-- (e.g. a lone surrogate) with an `Err` rather than silently substituting.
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

itemChunk : Unit -> Int
itemChunk () = 32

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
    && charCode (arrayGetUnsafe (arrayLength arr - 1) arr)
      == 46 = stringConcat [s, "0"]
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
  | charCode c == 34 = "\\\""
  | charCode c == 92 = "\\\\"
  | charCode c == 8 = "\\b"
  | charCode c == 9 = "\\t"
  | charCode c == 10 = "\\n"
  | charCode c == 12 = "\\f"
  | charCode c == 13 = "\\r"
  | charCode c < 32 = unicodeEscape (charCode c)
  | otherwise = charToStr c

-- The pieces of `arr[0..=i]`, escaped, ahead of `acc`; walks from the end so
-- the pieces come out in source order.
escapeGo : Array Char ->
  Int ->
  List String ->
  Int ->
  WideStep (Int, List String) (List String)
escapeGo arr i acc k
  | i < 0 = WideDone acc
  | k == 0 = WideMore (i, acc)
  | otherwise =
    escapeGo arr (i - 1) (escapeChar (arrayGetUnsafe i arr) :: acc) (k - 1)

escapeStep : Array Char ->
  (Int, List String) ->
  WideStep (Int, List String) (List String)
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

-- The text of a value, as pieces pushed onto `acc` in reverse order and
-- joined once by the caller.
stringifyInto : Json -> List String -> List String
stringifyInto JNull acc = "null" :: acc
stringifyInto (JBool True) acc = "true" :: acc
stringifyInto (JBool False) acc = "false" :: acc
stringifyInto (JInt n) acc = intToString n :: acc
stringifyInto (JFloat f) acc = renderFloat f :: acc
stringifyInto (JString s) acc = escapeString s :: acc
stringifyInto (JArray arr) acc =
  let pieces =
    wideFinish
      (arrayPiecesStep arr)
      (arrayPiecesInto arr 0 ("[" :: acc) (itemChunk ()))
  "]" :: pieces
stringifyInto (JObject pairs) acc =
  let pieces =
    wideFinish
      (objectPiecesStep pairs)
      (objectPiecesInto pairs 0 ("{" :: acc) (itemChunk ()))
  "}" :: pieces

-- Elements from index `i` on, with a `,` before every element but the first.
arrayPiecesInto : Array Json ->
  Int ->
  List String ->
  Int ->
  WideStep (Int, List String) (List String)
arrayPiecesInto arr i acc k
  | i >= arrayLength arr = WideDone acc
  | k == 0 = WideMore (i, acc)
  | otherwise =
    let sep = if i == 0 then acc else "," :: acc
    arrayPiecesInto
      arr
      (i + 1)
      (stringifyInto (arrayGetUnsafe i arr) sep)
      (k - 1)

arrayPiecesStep : Array Json ->
  (Int, List String) ->
  WideStep (Int, List String) (List String)
arrayPiecesStep arr (i, acc) = arrayPiecesInto arr i acc (itemChunk ())

objectPiecesInto : Array (String, Json) ->
  Int ->
  List String ->
  Int ->
  WideStep (Int, List String) (List String)
objectPiecesInto pairs i acc k
  | i >= arrayLength pairs = WideDone acc
  | k == 0 = WideMore (i, acc)
  | otherwise =
    let p = arrayGetUnsafe i pairs
    let sep = if i == 0 then acc else "," :: acc
    let keyed = ":" :: escapeString (fst p) :: sep
    objectPiecesInto pairs (i + 1) (stringifyInto (snd p) keyed) (k - 1)

objectPiecesStep : Array (String, Json) ->
  (Int, List String) ->
  WideStep (Int, List String) (List String)
objectPiecesStep pairs (i, acc) = objectPiecesInto pairs i acc (itemChunk ())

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

-- ── Parsing (recursive descent over an Array Char + position) ────────────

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
-- Bound: hot loop, one call per token: the where-go form allocates a closure per call until the lambda-lift pass (#4878); convert then.
-- lint-disable-next-line rule-threaded-invariant
skipWsUpTo arr i lim k
  | k > 0 && i < lim && isWs (arrayGetUnsafe i arr) =
    skipWsUpTo arr (i + 1) lim (k - 1)
  | otherwise = i

skipWsLimit : Array Char -> Int -> Int -> Int
skipWsLimit arr i lim =
  let j = skipWsUpTo arr i lim charChunk
  if j - i == charChunk then wideFinish (skipWsStep arr lim) (WideMore j) else j

skipWsStep : Array Char -> Int -> Int -> WideStep Int Int
skipWsStep arr lim i =
  let j = skipWsUpTo arr i lim charChunk
  if j - i == charChunk then WideMore j else WideDone j

skipWs : Array Char -> Int -> Int
skipWs arr i = skipWsLimit arr i (arrayLength arr)

-- String body (i points just past the opening quote). The state is the next
-- index and the chars read so far, last first.
parseStr : Array Char -> Int -> Result String (String, Int)
parseStr arr i = wideFinish (parseStrStep arr) (parseStrGo arr i [] charChunk)

parseStrStep : Array Char ->
  (Int, List Char) ->
  WideStep (Int, List Char) (Result String (String, Int))
parseStrStep arr (i, acc) = parseStrGo arr i acc charChunk

parseStrGo : Array Char ->
  Int ->
  List Char ->
  Int ->
  WideStep (Int, List Char) (Result String (String, Int))
parseStrGo arr i acc k
  | i >= arrayLength arr = WideDone (Err "unterminated string")
  | k == 0 = WideMore (i, acc)
  | otherwise = parseStrChar arr i acc k (arrayGetUnsafe i arr)

parseStrChar : Array Char ->
  Int ->
  List Char ->
  Int ->
  Char ->
  WideStep (Int, List Char) (Result String (String, Int))
parseStrChar arr i acc k c
  | charCode c == 34 = WideDone (Ok (fromChars (reverseWide acc), i + 1))
  | charCode c == 92 = match parseEsc arr (i + 1)
    Ok (e, j) => parseStrGo arr j (e :: acc) (k - 1)
    Err why => WideDone (Err why)
  | charCode c < 32 = WideDone (Err "unescaped control character in string")
  | otherwise = parseStrGo arr (i + 1) (c :: acc) (k - 1)

-- The char an escape stands for and the index after it (`i` is just past the
-- backslash).
parseEsc : Array Char -> Int -> Result String (Char, Int)
parseEsc arr i
  | i >= arrayLength arr = Err "unterminated escape"
  | otherwise = parseEscChar arr i (arrayGetUnsafe i arr)

parseEscChar : Array Char -> Int -> Char -> Result String (Char, Int)
parseEscChar arr i c
  | charCode c == 34 = Ok (c, i + 1)
  | charCode c == 92 = Ok (c, i + 1)
  | charCode c == 47 = Ok (c, i + 1)
  | c == 'n' = Ok (charOfCode 10, i + 1)
  | c == 't' = Ok (charOfCode 9, i + 1)
  | c == 'r' = Ok (charOfCode 13, i + 1)
  | c == 'b' = Ok (charOfCode 8, i + 1)
  | c == 'f' = Ok (charOfCode 12, i + 1)
  | c == 'u' = parseUnicode arr (i + 1)
  | otherwise = Err "invalid escape sequence"

hexVal : Char -> Option Int
hexVal c
  | charCode c >= 48 && charCode c <= 57 = Some (charCode c - 48)
  | charCode c >= 97 && charCode c <= 102 = Some (charCode c - 87)
  | charCode c >= 65 && charCode c <= 70 = Some (charCode c - 55)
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

parseUnicode : Array Char -> Int -> Result String (Char, Int)
parseUnicode arr i
  | i + 4 > arrayLength arr = Err "invalid \\u escape"
  | otherwise = parseUnicodeAt arr i (hex4 arr i)

parseUnicodeAt : Array Char -> Int -> Option Int -> Result String (Char, Int)
parseUnicodeAt _arr _i None = Err "invalid \\u escape"
parseUnicodeAt arr i (Some k)
  | isHighSurrogate k = parseLowSurrogate arr i k
  | otherwise = parseUnicodeScalar (i + 4) k

-- A high surrogate at [i, i+4) must be immediately followed by a `\uXXXX`
-- low surrogate at [i+4, i+10) to complete a valid astral codepoint; anything
-- else (EOF, no `\u`, or a `\u` that isn't a low surrogate) is a lone
-- surrogate, which is invalid JSON.
parseLowSurrogate : Array Char -> Int -> Int -> Result String (Char, Int)
parseLowSurrogate arr i hi
  | i + 10 > arrayLength arr = Err "invalid \\u escape"
  | arrayGetUnsafe (i + 4) arr /= '\\' = Err "invalid \\u escape"
  | arrayGetUnsafe (i + 5) arr /= 'u' = Err "invalid \\u escape"
  | otherwise = parseLowSurrogateAt i hi (hex4 arr (i + 6))

parseLowSurrogateAt : Int -> Int -> Option Int -> Result String (Char, Int)
parseLowSurrogateAt i hi (Some lo)
  | isLowSurrogate lo = parseUnicodeScalar (i + 10) (combineSurrogates hi lo)
parseLowSurrogateAt _i _hi _ = Err "invalid \\u escape"

-- A codepoint that isn't a surrogate (a lone low surrogate lands here too,
-- via the `otherwise` arm of `parseUnicodeAt` — `charFromCode` rejects it)
-- → the matching `Char`; the string scan resumes at `j`.
parseUnicodeScalar : Int -> Int -> Result String (Char, Int)
parseUnicodeScalar j k = match charFromCode k
  Some c => Ok (c, j)
  None => Err "invalid \\u escape"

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

skipDigitsStep : Array Char -> Int -> WideStep Int Int
skipDigitsStep arr i =
  let j = skipDigitsUpTo arr i charChunk
  if j - i == charChunk then WideMore j else WideDone j

skipDigits : Array Char -> Int -> Int
skipDigits arr i =
  let j = skipDigitsUpTo arr i charChunk
  if j - i == charChunk then wideFinish (skipDigitsStep arr) (WideMore j) else j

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

subString : Array Char -> Int -> Int -> String
subString arr start end = stringFromChars (sliceChars arr start end)

parseNumber : Array Char -> Int -> Result String (Json, Int)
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
  Result String (Json, Int)
finishNumber arr start afterSign afterInt afterFrac end isFloat
  | afterInt == afterSign = Err "invalid number: no digits"
  | afterFrac == afterInt + 1 && hasDot arr afterInt =
    Err "invalid number: no digits after decimal point"
  | afterInt - afterSign > 1 && arrayGetUnsafe afterSign arr == '0' =
    Err "invalid number: leading zero"
  | isFloat = finishFloat (subString arr start end) end
  | otherwise = finishInt (subString arr start end) end

hasDot : Array Char -> Int -> Bool
hasDot arr i = i < arrayLength arr && arrayGetUnsafe i arr == '.'

finishInt : String -> Int -> Result String (Json, Int)
finishInt tok end = match toInt tok
  Some n => Ok (JInt n, end)
  None => Err "invalid number"

finishFloat : String -> Int -> Result String (Json, Int)
finishFloat tok end = match stringToFloat tok
  Some f => Ok (JFloat f, end)
  None => Err "invalid number"

-- Keyword literals (true/false/null).
matchLit : Array Char -> Int -> Array Char -> Int -> Int -> Bool
matchLit arr j litArr k0 m = go k0
  where
    go k
      | k >= m = True
      | j + k >= arrayLength arr = False
      | arrayGetUnsafe (j + k) arr == arrayGetUnsafe k litArr = go (k + 1)
      | otherwise = False

parseLit : Array Char -> Int -> String -> Json -> Result String (Json, Int)
parseLit arr j lit val =
  let litArr = stringToChars lit
  parseLitGo arr j litArr (arrayLength litArr) lit val

parseLitGo : Array Char ->
  Int ->
  Array Char ->
  Int ->
  String ->
  Json ->
  Result String (Json, Int)
parseLitGo arr j litArr m lit val
  | matchLit arr j litArr 0 m = Ok (val, j + m)
  | otherwise = Err (stringConcat ["invalid literal, expected '", lit, "'"])

-- Arrays and objects. Their `d` counts the enclosing brackets including their own.
parseArray : Array Char -> Int -> Int -> Result String (Json, Int)
parseArray arr d i = parseArrayAt arr d (skipWs arr i)

parseArrayAt : Array Char -> Int -> Int -> Result String (Json, Int)
parseArrayAt arr d j
  | j < arrayLength arr && arrayGetUnsafe j arr == ']' =
    Ok (JArray (arrayFromList []), j + 1)
  | otherwise = do
    (xs, k) <- wideFinish
      (parseElemsStep arr d)
      (parseElems arr d j [] (itemChunk ()))
    Ok (JArray (arrayFromList (reverseWide xs)), k)

-- The elements read so far, last first, and the index after the closing `]`.
-- A chunk stops after `k` elements with the state to resume from.
parseElems : Array Char ->
  Int ->
  Int ->
  List Json ->
  Int ->
  WideStep (Int, List Json) (Result String (List Json, Int))
parseElems arr d i acc k = match parseValue arr d i
  Err why => WideDone (Err why)
  Ok (v, j) => parseElemsCont arr d (skipWs arr j) (v :: acc) k

parseElemsStep : Array Char ->
  Int ->
  (Int, List Json) ->
  WideStep (Int, List Json) (Result String (List Json, Int))
parseElemsStep arr d (i, acc) = parseElems arr d i acc (itemChunk ())

parseElemsCont : Array Char ->
  Int ->
  Int ->
  List Json ->
  Int ->
  WideStep (Int, List Json) (Result String (List Json, Int))
parseElemsCont arr d k acc budget
  | k >= arrayLength arr = WideDone (Err "unterminated array")
  | arrayGetUnsafe k arr == ',' =
    if budget == 0 then
      WideMore (k + 1, acc)
    else
      parseElems arr d (k + 1) acc (budget - 1)
  | arrayGetUnsafe k arr == ']' = WideDone (Ok (acc, k + 1))
  | otherwise = WideDone (Err "expected ',' or ']' in array")

parseObject : Array Char -> Int -> Int -> Result String (Json, Int)
parseObject arr d i = parseObjectAt arr d (skipWs arr i)

parseObjectAt : Array Char -> Int -> Int -> Result String (Json, Int)
parseObjectAt arr d j
  | j < arrayLength arr && arrayGetUnsafe j arr == '}' =
    Ok (JObject (arrayFromList []), j + 1)
  | otherwise = do
    (ms, k) <- wideFinish
      (parseMembersStep arr d)
      (parseMembers arr d j [] (itemChunk ()))
    Ok (JObject (arrayFromList (reverseWide ms)), k)

-- The members read so far, last first, and the index after the closing `}`.
parseMembers : Array Char ->
  Int ->
  Int ->
  List (String, Json) ->
  Int ->
  WideStep (Int, List (String, Json)) (Result String (List (String, Json), Int))
parseMembers arr d i acc k = parseMemberStart arr d (skipWs arr i) acc k

parseMembersStep : Array Char ->
  Int ->
  (Int, List (String, Json)) ->
  WideStep (Int, List (String, Json)) (Result String (List (String, Json), Int))
parseMembersStep arr d (i, acc) = parseMembers arr d i acc (itemChunk ())

parseMemberStart : Array Char ->
  Int ->
  Int ->
  List (String, Json) ->
  Int ->
  WideStep (Int, List (String, Json)) (Result String (List (String, Json), Int))
parseMemberStart arr d j acc budget
  | j >= arrayLength arr = WideDone (Err "unterminated object")
  | arrayGetUnsafe j arr == '"' = match parseStr arr (j + 1)
    Err why => WideDone (Err why)
    Ok (key, k) => parseAfterKey arr d (skipWs arr k) key acc budget
  | otherwise = WideDone (Err "expected string key in object")

parseAfterKey : Array Char ->
  Int ->
  Int ->
  String ->
  List (String, Json) ->
  Int ->
  WideStep (Int, List (String, Json)) (Result String (List (String, Json), Int))
parseAfterKey arr d k key acc budget
  | k >= arrayLength arr = WideDone (Err "unterminated object")
  | arrayGetUnsafe k arr == ':' = match parseValue arr d (k + 1)
    Err why => WideDone (Err why)
    Ok (v, m) => parseMemberCont arr d (skipWs arr m) ((key, v) :: acc) budget
  | otherwise = WideDone (Err "expected ':' after object key")

parseMemberCont : Array Char ->
  Int ->
  Int ->
  List (String, Json) ->
  Int ->
  WideStep (Int, List (String, Json)) (Result String (List (String, Json), Int))
parseMemberCont arr d m acc budget
  | m >= arrayLength arr = WideDone (Err "unterminated object")
  | arrayGetUnsafe m arr == ',' =
    if budget == 0 then
      WideMore (m + 1, acc)
    else
      parseMembers arr d (m + 1) acc (budget - 1)
  | arrayGetUnsafe m arr == '}' = WideDone (Ok (acc, m + 1))
  | otherwise = WideDone (Err "expected ',' or '}' in object")

-- Value dispatch. `d` is the number of enclosing `[` and `{` around the value
-- being read; the check runs before a bracket is descended into, so the
-- parser's own recursion stays bounded.
parseValue : Array Char -> Int -> Int -> Result String (Json, Int)
parseValue arr d i = parseValueAt arr d (skipWs arr i)

parseValueAt : Array Char -> Int -> Int -> Result String (Json, Int)
parseValueAt arr d j
  | j >= arrayLength arr = Err "unexpected end of input"
  | otherwise = dispatchValue arr d j (arrayGetUnsafe j arr)

dispatchValue : Array Char -> Int -> Int -> Char -> Result String (Json, Int)
dispatchValue arr d j c
  | (c == '{' || c == '[') && d >= maxNesting = Err nestingMessage
  | c == '{' = parseObject arr (d + 1) (j + 1)
  | c == '[' = parseArray arr (d + 1) (j + 1)
  | c == '"' = do
    (s, k) <- parseStr arr (j + 1)
    Ok (JString s, k)
  | c == 't' = parseLit arr j "true" (JBool True)
  | c == 'f' = parseLit arr j "false" (JBool False)
  | c == 'n' = parseLit arr j "null" JNull
  | c == '-' = parseNumber arr j
  | isDigit c = parseNumber arr j
  | otherwise = Err (stringConcat ["unexpected character '", charToStr c, "'"])

-- # Parsing

{- | The value written in JSON text, or `Err` with a message when the text
   is not valid JSON.

   Whitespace around the value is allowed. Anything after the value is an
   error. Unicode escapes, including surrogate pairs, are decoded; a lone
   surrogate is an error. A number with a leading zero and a string holding
   an unescaped control character (below U+0020) are errors, as in ECMA-404.
   A value nested more than 2048 levels deep in `[` and `{` is an error.

   > parse "[1, 2, 3]"
   Ok [1,2,3]
   > parse "nope"
   Err "invalid literal, expected 'null'" -}
export
parse : String -> Result String Json
parse s = parseTop (stringToChars s)

-- > parse "null"
-- Ok null
-- > parse "  {\"k\": true}  "
-- Ok {"k":true}
-- > parse "\"a\\u0041b\""
-- Ok "aAb"
-- > parse "\"\\uD834\\uDD1E\""
-- Ok "𝄞"
-- > parse "\"\\uD834\""
-- Err "invalid \\u escape"
-- > parse "\"\\uDC00\""
-- Err "invalid \\u escape"
-- > parse "1e+5"
-- Ok 100000.0
-- > parse "6.022e+23"
-- Ok 6.022e+23
-- > parse (stringify (JFloat 1000000000000.0))
-- Ok 1e+12
-- > parse "1e+"
-- Err "invalid number"
-- > parse "1e"
-- Err "invalid number"

parseTop : Array Char -> Result String Json
parseTop arr = do
  (v, j) <- parseValue arr 0 0
  ensureEnd arr (skipWs arr j) v

ensureEnd : Array Char -> Int -> Json -> Result String Json
ensureEnd arr j v
  | j >= arrayLength arr = Ok v
  | otherwise = Err "trailing characters after JSON value"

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

prettyInto : Int -> Int -> Json -> List String -> List String
prettyInto n level (JArray arr) acc
  | arrayLength arr == 0 = "[]" :: acc
  | otherwise =
    let pieces = prettyElems n (level + 1) arr ("[" :: acc)
    "]" :: newlineAt n level :: pieces
prettyInto n level (JObject pairs) acc
  | arrayLength pairs == 0 = "{}" :: acc
  | otherwise =
    let pieces = prettyMembers n (level + 1) pairs ("{" :: acc)
    "}" :: newlineAt n level :: pieces
prettyInto _ _ j acc = stringifyInto j acc

prettyElems : Int -> Int -> Array Json -> List String -> List String
prettyElems n level arr acc0 = wideFinish step (go 0 acc0 (itemChunk ()))
  where
    step (i, acc) = go i acc (itemChunk ())
    go i acc k
      | i >= arrayLength arr = WideDone acc
      | k == 0 = WideMore (i, acc)
      | otherwise =
        let sep = if i == 0 then acc else "," :: acc
        go
          (i + 1)
          (prettyInto n level (arrayGetUnsafe i arr) (newlineAt n level :: sep))
          (k - 1)

prettyMembers : Int -> Int -> Array (String, Json) -> List String -> List String
prettyMembers n level pairs acc0 = wideFinish step (go 0 acc0 (itemChunk ()))
  where
    step (i, acc) = go i acc (itemChunk ())
    go i acc k
      | i >= arrayLength pairs = WideDone acc
      | k == 0 = WideMore (i, acc)
      | otherwise =
        let p = arrayGetUnsafe i pairs
        let sep = if i == 0 then acc else "," :: acc
        let keyed = ": " :: escapeString (fst p) :: newlineAt n level :: sep
        go (i + 1) (prettyInto n level (snd p) keyed) (k - 1)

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
pretty n j = stringConcat (reverseWide (prettyInto (max 0 n) 0 j []))

-- # Lines of JSON

-- The index of the first `\n` at or after `i`, or the array length. At most
-- `k` characters are passed; `charChunk` passed says the line may go on.
lineEndUpTo : Array Char -> Int -> Int -> Int
lineEndUpTo arr i k
  | i >= arrayLength arr || arrayGetUnsafe i arr == '\n' = i
  | k == 0 = i
  | otherwise = lineEndUpTo arr (i + 1) (k - 1)

lineEndStep : Array Char -> Int -> WideStep Int Int
lineEndStep arr i =
  let j = lineEndUpTo arr i charChunk
  if j - i == charChunk then WideMore j else WideDone j

lineEnd : Array Char -> Int -> Int
lineEnd arr i =
  let j = lineEndUpTo arr i charChunk
  if j - i == charChunk then wideFinish (lineEndStep arr) (WideMore j) else j

blankBetween : Array Char -> Int -> Int -> Bool
blankBetween arr i e = skipWsLimit arr i e >= e

parseLinesGo : Array Char ->
  Int ->
  Int ->
  List (Result String Json) ->
  Int ->
  WideStep (Int, Int, List (Result String Json)) (List (Result String Json))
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
        (lineResult lineNo (parseTop (sliceChars arr start e)) :: acc)
        (k - 1)

parseLinesStep : Array Char ->
  (Int, Int, List (Result String Json)) ->
  WideStep (Int, Int, List (Result String Json)) (List (Result String Json))
parseLinesStep arr (start, lineNo, acc) =
  parseLinesGo arr start lineNo acc (itemChunk ())

sliceChars : Array Char -> Int -> Int -> Array Char
sliceChars arr start end =
  arrayMakeWith (end - start) (k => arrayGetUnsafe (start + k) arr)

lineResult : Int -> Result String Json -> Result String Json
lineResult _ (Ok j) = Ok j
lineResult lineNo (Err e) =
  Err (stringConcat ["line ", intToString lineNo, ": ", e])

{- | One result per non-blank line of `s`, in order: the value on that line,
   or `Err` with the line number (counting from 1, blank lines included).

   A line ending `\r\n` is read like one ending `\n`. A last line cut short
   gives an `Err`, not a missing row. A line with `[` and `{` nested more than
   2048 levels deep gives an `Err`.

   > parseLines "{\"a\": 1}\n\n[2,\n"
   [Ok {"a":1}, Err "line 3: unexpected end of input"] -}
export
parseLines : String -> List (Result String Json)
parseLines s =
  let arr = stringToChars s
  reverseWide
    (wideFinish (parseLinesStep arr) (parseLinesGo arr 0 1 [] (itemChunk ())))

{- | The values as compact JSON, each followed by a newline. The empty list
   gives `""`. `parseLines` reads the text back.

   > stringifyLines [JInt 1, jArray [JNull]]
   "1\n[null]\n" -}
export
stringifyLines : List Json -> String
stringifyLines js =
  stringConcat
    (reverseWide
      (wideFinish stringifyLinesStep (stringifyLinesGo js [] (itemChunk ()))))

stringifyLinesStep : (List Json, List String) ->
  WideStep (List Json, List String) (List String)
stringifyLinesStep (js, acc) = stringifyLinesGo js acc (itemChunk ())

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

arrEqJson : Array Json -> Array Json -> Int -> Bool
arrEqJson a b i0 = wideFinish step (go i0 (itemChunk ()))
  where
    step i = go i (itemChunk ())
    go i k
      | i >= arrayLength a = WideDone True
      | k == 0 = WideMore i
      | eq (arrayGetUnsafe i a) (arrayGetUnsafe i b) = go (i + 1) (k - 1)
      | otherwise = WideDone False

objEqJson : Array (String, Json) -> Array (String, Json) -> Int -> Bool
objEqJson a b i0 = wideFinish step (go i0 (itemChunk ()))
  where
    step i = go i (itemChunk ())
    go i k
      | i >= arrayLength a = WideDone True
      | k == 0 = WideMore i
      | otherwise =
        let pa = arrayGetUnsafe i a
        let pb = arrayGetUnsafe i b
        if fst pa == fst pb && eq (snd pa) (snd pb) then
          go (i + 1) (k - 1)
        else
          WideDone False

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
  eq (JArray a) (JArray b) = arrayLength a == arrayLength b && arrEqJson a b 0
  eq (JObject a) (JObject b) = arrayLength a == arrayLength b && objEqJson a b 0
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
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "fromChars" false) (mem "isDigit" false) (mem "join" false) (mem "repeat" false) (mem "toInt" false))))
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
(DTypeSig false "itemChunk" (TyFun (TyCon "Unit") (TyCon "Int")))
(DFunDef false "itemChunk" ((PLit LUnit)) (ELit (LInt 32)))
(DTypeSig false "wideFinish" (TyFun (TyFun (TyVar "s") (TyApp (TyApp (TyCon "WideStep") (TyVar "s")) (TyVar "r"))) (TyFun (TyApp (TyApp (TyCon "WideStep") (TyVar "s")) (TyVar "r")) (TyVar "r"))))
(DFunDef false "wideFinish" ((PVar "step") (PVar "first")) (EApp (EApp (EApp (EVar "wideOuter") (EVar "step")) (ELit (LInt 0))) (EVar "first")))
(DTypeSig false "wideOuter" (TyFun (TyFun (TyVar "s") (TyApp (TyApp (TyCon "WideStep") (TyVar "s")) (TyVar "r"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "WideStep") (TyVar "s")) (TyVar "r")) (TyVar "r")))))
(DFunDef false "wideOuter" (PWild PWild (PCon "WideDone" (PVar "r"))) (EVar "r"))
(DFunDef false "wideOuter" ((PVar "step") (PVar "k") (PCon "WideMore" (PVar "s"))) (EApp (EApp (EApp (EVar "wideOuter") (EVar "step")) (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EApp (EApp (EApp (EVar "wideBurst") (EVar "step")) (EVar "k")) (EVar "s"))))
(DTypeSig false "wideBurst" (TyFun (TyFun (TyVar "s") (TyApp (TyApp (TyCon "WideStep") (TyVar "s")) (TyVar "r"))) (TyFun (TyCon "Int") (TyFun (TyVar "s") (TyApp (TyApp (TyCon "WideStep") (TyVar "s")) (TyVar "r"))))))
(DFunDef false "wideBurst" ((PVar "step") (PVar "k") (PVar "s")) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 0))) (EApp (EVar "step") (EVar "s")) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EVar "wideBurst") (EVar "step")) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EVar "s")) (arm (PCon "WideDone" (PVar "r")) () (EApp (EVar "WideDone") (EVar "r"))) (arm (PCon "WideMore" (PVar "s1")) () (EApp (EApp (EApp (EVar "wideBurst") (EVar "step")) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EVar "s1")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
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
(DFunDef false "fixTrailingDotGo" ((PVar "s") (PVar "arr")) (EIf (EBinOp "&&" (EBinOp ">" (EApp (EVar "arrayLength") (EVar "arr")) (ELit (LInt 0))) (EBinOp "==" (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EApp (EVar "arrayLength") (EVar "arr")) (ELit (LInt 1)))) (EVar "arr"))) (ELit (LInt 46)))) (EApp (EVar "stringConcat") (EListLit (EVar "s") (ELit (LString "0")))) (EIf (EVar "otherwise") (EVar "s") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "hexDigit" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "hexDigit" ((PVar "d")) (EApp (EApp (EApp (EVar "stringSlice") (EVar "d")) (EBinOp "+" (EVar "d") (ELit (LInt 1)))) (ELit (LString "0123456789abcdef"))))
(DTypeSig false "unicodeEscape" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "unicodeEscape" ((PVar "code")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "\\u00")) (EApp (EVar "hexDigit") (EBinOp "/" (EVar "code") (ELit (LInt 16)))) (EApp (EVar "hexDigit") (EBinOp "%" (EVar "code") (ELit (LInt 16)))))))
(DTypeSig false "escapeChar" (TyFun (TyCon "Char") (TyCon "String")))
(DFunDef false "escapeChar" ((PVar "c")) (EIf (EBinOp "==" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 34))) (ELit (LString "\\\"")) (EIf (EBinOp "==" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 92))) (ELit (LString "\\\\")) (EIf (EBinOp "==" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 8))) (ELit (LString "\\b")) (EIf (EBinOp "==" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 9))) (ELit (LString "\\t")) (EIf (EBinOp "==" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 10))) (ELit (LString "\\n")) (EIf (EBinOp "==" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 12))) (ELit (LString "\\f")) (EIf (EBinOp "==" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 13))) (ELit (LString "\\r")) (EIf (EBinOp "<" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 32))) (EApp (EVar "unicodeEscape") (EApp (EVar "charCode") (EVar "c"))) (EIf (EVar "otherwise") (EApp (EVar "charToStr") (EVar "c")) (EApp (EVar "$fallthrough") (ELit LUnit))))))))))))
(DTypeSig false "escapeGo" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "WideStep") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "escapeGo" ((PVar "arr") (PVar "i") (PVar "acc") (PVar "k")) (EIf (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EApp (EVar "WideDone") (EVar "acc")) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 0))) (EApp (EVar "WideMore") (ETuple (EVar "i") (EVar "acc"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "escapeGo") (EVar "arr")) (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EBinOp "::" (EApp (EVar "escapeChar") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (EVar "acc"))) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "escapeStep" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyApp (TyCon "WideStep") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "escapeStep" ((PVar "arr") (PTuple (PVar "i") (PVar "acc"))) (EApp (EApp (EApp (EApp (EVar "escapeGo") (EVar "arr")) (EVar "i")) (EVar "acc")) (EVar "charChunk")))
(DTypeSig false "escapeString" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "escapeString" ((PVar "s")) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "stringToChars") (EVar "s"))) (DoLet false false (PVar "pieces") (EApp (EApp (EVar "wideFinish") (EApp (EVar "escapeStep") (EVar "arr"))) (EApp (EApp (EApp (EApp (EVar "escapeGo") (EVar "arr")) (EBinOp "-" (EApp (EVar "arrayLength") (EVar "arr")) (ELit (LInt 1)))) (EListLit (ELit (LString "\"")))) (EVar "charChunk")))) (DoExpr (EApp (EVar "stringConcat") (EBinOp "::" (ELit (LString "\"")) (EVar "pieces"))))))
(DTypeSig false "stringifyInto" (TyFun (TyCon "Json") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "stringifyInto" ((PCon "JNull") (PVar "acc")) (EBinOp "::" (ELit (LString "null")) (EVar "acc")))
(DFunDef false "stringifyInto" ((PCon "JBool" (PCon "True")) (PVar "acc")) (EBinOp "::" (ELit (LString "true")) (EVar "acc")))
(DFunDef false "stringifyInto" ((PCon "JBool" (PCon "False")) (PVar "acc")) (EBinOp "::" (ELit (LString "false")) (EVar "acc")))
(DFunDef false "stringifyInto" ((PCon "JInt" (PVar "n")) (PVar "acc")) (EBinOp "::" (EApp (EVar "intToString") (EVar "n")) (EVar "acc")))
(DFunDef false "stringifyInto" ((PCon "JFloat" (PVar "f")) (PVar "acc")) (EBinOp "::" (EApp (EVar "renderFloat") (EVar "f")) (EVar "acc")))
(DFunDef false "stringifyInto" ((PCon "JString" (PVar "s")) (PVar "acc")) (EBinOp "::" (EApp (EVar "escapeString") (EVar "s")) (EVar "acc")))
(DFunDef false "stringifyInto" ((PCon "JArray" (PVar "arr")) (PVar "acc")) (EBlock (DoLet false false (PVar "pieces") (EApp (EApp (EVar "wideFinish") (EApp (EVar "arrayPiecesStep") (EVar "arr"))) (EApp (EApp (EApp (EApp (EVar "arrayPiecesInto") (EVar "arr")) (ELit (LInt 0))) (EBinOp "::" (ELit (LString "[")) (EVar "acc"))) (EApp (EVar "itemChunk") (ELit LUnit))))) (DoExpr (EBinOp "::" (ELit (LString "]")) (EVar "pieces")))))
(DFunDef false "stringifyInto" ((PCon "JObject" (PVar "pairs")) (PVar "acc")) (EBlock (DoLet false false (PVar "pieces") (EApp (EApp (EVar "wideFinish") (EApp (EVar "objectPiecesStep") (EVar "pairs"))) (EApp (EApp (EApp (EApp (EVar "objectPiecesInto") (EVar "pairs")) (ELit (LInt 0))) (EBinOp "::" (ELit (LString "{")) (EVar "acc"))) (EApp (EVar "itemChunk") (ELit LUnit))))) (DoExpr (EBinOp "::" (ELit (LString "}")) (EVar "pieces")))))
(DTypeSig false "arrayPiecesInto" (TyFun (TyApp (TyCon "Array") (TyCon "Json")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "WideStep") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "arrayPiecesInto" ((PVar "arr") (PVar "i") (PVar "acc") (PVar "k")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EVar "WideDone") (EVar "acc")) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 0))) (EApp (EVar "WideMore") (ETuple (EVar "i") (EVar "acc"))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "sep") (EIf (EBinOp "==" (EVar "i") (ELit (LInt 0))) (EVar "acc") (EBinOp "::" (ELit (LString ",")) (EVar "acc")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "arrayPiecesInto") (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EApp (EVar "stringifyInto") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (EVar "sep"))) (EBinOp "-" (EVar "k") (ELit (LInt 1)))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "arrayPiecesStep" (TyFun (TyApp (TyCon "Array") (TyCon "Json")) (TyFun (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyApp (TyCon "WideStep") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "arrayPiecesStep" ((PVar "arr") (PTuple (PVar "i") (PVar "acc"))) (EApp (EApp (EApp (EApp (EVar "arrayPiecesInto") (EVar "arr")) (EVar "i")) (EVar "acc")) (EApp (EVar "itemChunk") (ELit LUnit))))
(DTypeSig false "objectPiecesInto" (TyFun (TyApp (TyCon "Array") (TyTuple (TyCon "String") (TyCon "Json"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "WideStep") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "objectPiecesInto" ((PVar "pairs") (PVar "i") (PVar "acc") (PVar "k")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "pairs"))) (EApp (EVar "WideDone") (EVar "acc")) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 0))) (EApp (EVar "WideMore") (ETuple (EVar "i") (EVar "acc"))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "p") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "pairs"))) (DoLet false false (PVar "sep") (EIf (EBinOp "==" (EVar "i") (ELit (LInt 0))) (EVar "acc") (EBinOp "::" (ELit (LString ",")) (EVar "acc")))) (DoLet false false (PVar "keyed") (EBinOp "::" (ELit (LString ":")) (EBinOp "::" (EApp (EVar "escapeString") (EApp (EVar "fst") (EVar "p"))) (EVar "sep")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "objectPiecesInto") (EVar "pairs")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EApp (EVar "stringifyInto") (EApp (EVar "snd") (EVar "p"))) (EVar "keyed"))) (EBinOp "-" (EVar "k") (ELit (LInt 1)))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "objectPiecesStep" (TyFun (TyApp (TyCon "Array") (TyTuple (TyCon "String") (TyCon "Json"))) (TyFun (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyApp (TyCon "WideStep") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "objectPiecesStep" ((PVar "pairs") (PTuple (PVar "i") (PVar "acc"))) (EApp (EApp (EApp (EApp (EVar "objectPiecesInto") (EVar "pairs")) (EVar "i")) (EVar "acc")) (EApp (EVar "itemChunk") (ELit LUnit))))
(DTypeSig true "stringify" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "stringify" ((PVar "j")) (EApp (EVar "stringConcat") (EApp (EVar "reverseWide") (EApp (EApp (EVar "stringifyInto") (EVar "j")) (EListLit)))))
(DTypeSig false "maxNesting" (TyCon "Int"))
(DFunDef false "maxNesting" () (ELit (LInt 2048)))
(DTypeSig false "nestingMessage" (TyCon "String"))
(DFunDef false "nestingMessage" () (EApp (EVar "stringConcat") (EListLit (ELit (LString "nesting deeper than ")) (EApp (EVar "intToString") (EVar "maxNesting")) (ELit (LString " levels")))))
(DTypeSig false "isWs" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isWs" ((PVar "c")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 32))) (EBinOp "==" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 9)))) (EBinOp "==" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 10)))) (EBinOp "==" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 13)))))
(DTypeSig false "skipWsUpTo" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "skipWsUpTo" ((PVar "arr") (PVar "i") (PVar "lim") (PVar "k")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EVar "k") (ELit (LInt 0))) (EBinOp "<" (EVar "i") (EVar "lim"))) (EApp (EVar "isWs") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")))) (EApp (EApp (EApp (EApp (EVar "skipWsUpTo") (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "lim")) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "i") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "skipWsLimit" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "skipWsLimit" ((PVar "arr") (PVar "i") (PVar "lim")) (EBlock (DoLet false false (PVar "j") (EApp (EApp (EApp (EApp (EVar "skipWsUpTo") (EVar "arr")) (EVar "i")) (EVar "lim")) (EVar "charChunk"))) (DoExpr (EIf (EBinOp "==" (EBinOp "-" (EVar "j") (EVar "i")) (EVar "charChunk")) (EApp (EApp (EVar "wideFinish") (EApp (EApp (EVar "skipWsStep") (EVar "arr")) (EVar "lim"))) (EApp (EVar "WideMore") (EVar "j"))) (EVar "j")))))
(DTypeSig false "skipWsStep" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "WideStep") (TyCon "Int")) (TyCon "Int"))))))
(DFunDef false "skipWsStep" ((PVar "arr") (PVar "lim") (PVar "i")) (EBlock (DoLet false false (PVar "j") (EApp (EApp (EApp (EApp (EVar "skipWsUpTo") (EVar "arr")) (EVar "i")) (EVar "lim")) (EVar "charChunk"))) (DoExpr (EIf (EBinOp "==" (EBinOp "-" (EVar "j") (EVar "i")) (EVar "charChunk")) (EApp (EVar "WideMore") (EVar "j")) (EApp (EVar "WideDone") (EVar "j"))))))
(DTypeSig false "skipWs" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "skipWs" ((PVar "arr") (PVar "i")) (EApp (EApp (EApp (EVar "skipWsLimit") (EVar "arr")) (EVar "i")) (EApp (EVar "arrayLength") (EVar "arr"))))
(DTypeSig false "parseStr" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "Int"))))))
(DFunDef false "parseStr" ((PVar "arr") (PVar "i")) (EApp (EApp (EVar "wideFinish") (EApp (EVar "parseStrStep") (EVar "arr"))) (EApp (EApp (EApp (EApp (EVar "parseStrGo") (EVar "arr")) (EVar "i")) (EListLit)) (EVar "charChunk"))))
(DTypeSig false "parseStrStep" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Char"))) (TyApp (TyApp (TyCon "WideStep") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Char")))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "Int")))))))
(DFunDef false "parseStrStep" ((PVar "arr") (PTuple (PVar "i") (PVar "acc"))) (EApp (EApp (EApp (EApp (EVar "parseStrGo") (EVar "arr")) (EVar "i")) (EVar "acc")) (EVar "charChunk")))
(DTypeSig false "parseStrGo" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "WideStep") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Char")))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "Int")))))))))
(DFunDef false "parseStrGo" ((PVar "arr") (PVar "i") (PVar "acc") (PVar "k")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EVar "WideDone") (EApp (EVar "Err") (ELit (LString "unterminated string")))) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 0))) (EApp (EVar "WideMore") (ETuple (EVar "i") (EVar "acc"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EVar "parseStrChar") (EVar "arr")) (EVar "i")) (EVar "acc")) (EVar "k")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "parseStrChar" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Char") (TyApp (TyApp (TyCon "WideStep") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Char")))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "Int"))))))))))
(DFunDef false "parseStrChar" ((PVar "arr") (PVar "i") (PVar "acc") (PVar "k") (PVar "c")) (EIf (EBinOp "==" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 34))) (EApp (EVar "WideDone") (EApp (EVar "Ok") (ETuple (EApp (EVar "fromChars") (EApp (EVar "reverseWide") (EVar "acc"))) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (EIf (EBinOp "==" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 92))) (EMatch (EApp (EApp (EVar "parseEsc") (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (arm (PCon "Ok" (PTuple (PVar "e") (PVar "j"))) () (EApp (EApp (EApp (EApp (EVar "parseStrGo") (EVar "arr")) (EVar "j")) (EBinOp "::" (EVar "e") (EVar "acc"))) (EBinOp "-" (EVar "k") (ELit (LInt 1))))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "WideDone") (EApp (EVar "Err") (EVar "why"))))) (EIf (EBinOp "<" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 32))) (EApp (EVar "WideDone") (EApp (EVar "Err") (ELit (LString "unescaped control character in string")))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "parseStrGo") (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "::" (EVar "c") (EVar "acc"))) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "parseEsc" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Char") (TyCon "Int"))))))
(DFunDef false "parseEsc" ((PVar "arr") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EVar "Err") (ELit (LString "unterminated escape"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "parseEscChar") (EVar "arr")) (EVar "i")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "parseEscChar" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Char") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Char") (TyCon "Int")))))))
(DFunDef false "parseEscChar" ((PVar "arr") (PVar "i") (PVar "c")) (EIf (EBinOp "==" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 34))) (EApp (EVar "Ok") (ETuple (EVar "c") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EBinOp "==" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 92))) (EApp (EVar "Ok") (ETuple (EVar "c") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EBinOp "==" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 47))) (EApp (EVar "Ok") (ETuple (EVar "c") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "n"))) (EApp (EVar "Ok") (ETuple (EApp (EVar "charOfCode") (ELit (LInt 10))) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "t"))) (EApp (EVar "Ok") (ETuple (EApp (EVar "charOfCode") (ELit (LInt 9))) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "r"))) (EApp (EVar "Ok") (ETuple (EApp (EVar "charOfCode") (ELit (LInt 13))) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "b"))) (EApp (EVar "Ok") (ETuple (EApp (EVar "charOfCode") (ELit (LInt 8))) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "f"))) (EApp (EVar "Ok") (ETuple (EApp (EVar "charOfCode") (ELit (LInt 12))) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "u"))) (EApp (EApp (EVar "parseUnicode") (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EApp (EVar "Err") (ELit (LString "invalid escape sequence"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))))))))
(DTypeSig false "hexVal" (TyFun (TyCon "Char") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "hexVal" ((PVar "c")) (EIf (EBinOp "&&" (EBinOp ">=" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 48))) (EBinOp "<=" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 57)))) (EApp (EVar "Some") (EBinOp "-" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 48)))) (EIf (EBinOp "&&" (EBinOp ">=" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 97))) (EBinOp "<=" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 102)))) (EApp (EVar "Some") (EBinOp "-" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 87)))) (EIf (EBinOp "&&" (EBinOp ">=" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 65))) (EBinOp "<=" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 70)))) (EApp (EVar "Some") (EBinOp "-" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 55)))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))))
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
(DTypeSig false "parseUnicode" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Char") (TyCon "Int"))))))
(DFunDef false "parseUnicode" ((PVar "arr") (PVar "i")) (EIf (EBinOp ">" (EBinOp "+" (EVar "i") (ELit (LInt 4))) (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EVar "Err") (ELit (LString "invalid \\u escape"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "parseUnicodeAt") (EVar "arr")) (EVar "i")) (EApp (EApp (EVar "hex4") (EVar "arr")) (EVar "i"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "parseUnicodeAt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Char") (TyCon "Int")))))))
(DFunDef false "parseUnicodeAt" ((PVar "_arr") (PVar "_i") (PCon "None")) (EApp (EVar "Err") (ELit (LString "invalid \\u escape"))))
(DFunDef false "parseUnicodeAt" ((PVar "arr") (PVar "i") (PCon "Some" (PVar "k"))) (EIf (EApp (EVar "isHighSurrogate") (EVar "k")) (EApp (EApp (EApp (EVar "parseLowSurrogate") (EVar "arr")) (EVar "i")) (EVar "k")) (EIf (EVar "otherwise") (EApp (EApp (EVar "parseUnicodeScalar") (EBinOp "+" (EVar "i") (ELit (LInt 4)))) (EVar "k")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "parseLowSurrogate" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Char") (TyCon "Int")))))))
(DFunDef false "parseLowSurrogate" ((PVar "arr") (PVar "i") (PVar "hi")) (EIf (EBinOp ">" (EBinOp "+" (EVar "i") (ELit (LInt 10))) (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EVar "Err") (ELit (LString "invalid \\u escape"))) (EIf (EBinOp "/=" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 4)))) (EVar "arr")) (ELit (LChar "\\"))) (EApp (EVar "Err") (ELit (LString "invalid \\u escape"))) (EIf (EBinOp "/=" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 5)))) (EVar "arr")) (ELit (LChar "u"))) (EApp (EVar "Err") (ELit (LString "invalid \\u escape"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "parseLowSurrogateAt") (EVar "i")) (EVar "hi")) (EApp (EApp (EVar "hex4") (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 6))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "parseLowSurrogateAt" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Char") (TyCon "Int")))))))
(DFunDef false "parseLowSurrogateAt" ((PVar "i") (PVar "hi") (PCon "Some" (PVar "lo"))) (EIf (EApp (EVar "isLowSurrogate") (EVar "lo")) (EApp (EApp (EVar "parseUnicodeScalar") (EBinOp "+" (EVar "i") (ELit (LInt 10)))) (EApp (EApp (EVar "combineSurrogates") (EVar "hi")) (EVar "lo"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "parseLowSurrogateAt" ((PVar "_i") (PVar "_hi") PWild) (EApp (EVar "Err") (ELit (LString "invalid \\u escape"))))
(DTypeSig false "parseUnicodeScalar" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Char") (TyCon "Int"))))))
(DFunDef false "parseUnicodeScalar" ((PVar "j") (PVar "k")) (EMatch (EApp (EVar "charFromCode") (EVar "k")) (arm (PCon "Some" (PVar "c")) () (EApp (EVar "Ok") (ETuple (EVar "c") (EVar "j")))) (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "invalid \\u escape"))))))
(DTypeSig false "skipSign" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "skipSign" ((PVar "arr") (PVar "i")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "-")))) (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EIf (EVar "otherwise") (EVar "i") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "skipDigitsUpTo" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "skipDigitsUpTo" ((PVar "arr") (PVar "i") (PVar "k")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EVar "k") (ELit (LInt 0))) (EBinOp "<" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr")))) (EApp (EVar "isDigit") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")))) (EApp (EApp (EApp (EVar "skipDigitsUpTo") (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "i") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "skipDigitsStep" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "WideStep") (TyCon "Int")) (TyCon "Int")))))
(DFunDef false "skipDigitsStep" ((PVar "arr") (PVar "i")) (EBlock (DoLet false false (PVar "j") (EApp (EApp (EApp (EVar "skipDigitsUpTo") (EVar "arr")) (EVar "i")) (EVar "charChunk"))) (DoExpr (EIf (EBinOp "==" (EBinOp "-" (EVar "j") (EVar "i")) (EVar "charChunk")) (EApp (EVar "WideMore") (EVar "j")) (EApp (EVar "WideDone") (EVar "j"))))))
(DTypeSig false "skipDigits" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "skipDigits" ((PVar "arr") (PVar "i")) (EBlock (DoLet false false (PVar "j") (EApp (EApp (EApp (EVar "skipDigitsUpTo") (EVar "arr")) (EVar "i")) (EVar "charChunk"))) (DoExpr (EIf (EBinOp "==" (EBinOp "-" (EVar "j") (EVar "i")) (EVar "charChunk")) (EApp (EApp (EVar "wideFinish") (EApp (EVar "skipDigitsStep") (EVar "arr"))) (EApp (EVar "WideMore") (EVar "j"))) (EVar "j")))))
(DTypeSig false "skipFrac" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyTuple (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "skipFrac" ((PVar "arr") (PVar "i")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar ".")))) (ETuple (EApp (EApp (EVar "skipDigits") (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "True")) (EIf (EVar "otherwise") (ETuple (EVar "i") (EVar "False")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "skipExpSign" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "skipExpSign" ((PVar "arr") (PVar "i")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (EBinOp "||" (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "-"))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "+"))))) (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EIf (EVar "otherwise") (EVar "i") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "skipExp" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyTuple (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "skipExp" ((PVar "arr") (PVar "i")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EVar "isExpChar") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")))) (ETuple (EApp (EApp (EVar "skipDigits") (EVar "arr")) (EApp (EApp (EVar "skipExpSign") (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EVar "True")) (EIf (EVar "otherwise") (ETuple (EVar "i") (EVar "False")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "isExpChar" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isExpChar" ((PVar "c")) (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar "e"))) (EBinOp "==" (EVar "c") (ELit (LChar "E")))))
(DTypeSig false "subString" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "subString" ((PVar "arr") (PVar "start") (PVar "end")) (EApp (EVar "stringFromChars") (EApp (EApp (EApp (EVar "sliceChars") (EVar "arr")) (EVar "start")) (EVar "end"))))
(DTypeSig false "parseNumber" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Json") (TyCon "Int"))))))
(DFunDef false "parseNumber" ((PVar "arr") (PVar "start")) (EBlock (DoLet false false (PVar "afterSign") (EApp (EApp (EVar "skipSign") (EVar "arr")) (EVar "start"))) (DoLet false false (PVar "afterInt") (EApp (EApp (EVar "skipDigits") (EVar "arr")) (EVar "afterSign"))) (DoLet false false (PVar "fracR") (EApp (EApp (EVar "skipFrac") (EVar "arr")) (EVar "afterInt"))) (DoLet false false (PVar "expR") (EApp (EApp (EVar "skipExp") (EVar "arr")) (EApp (EVar "fst") (EVar "fracR")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "finishNumber") (EVar "arr")) (EVar "start")) (EVar "afterSign")) (EVar "afterInt")) (EApp (EVar "fst") (EVar "fracR"))) (EApp (EVar "fst") (EVar "expR"))) (EBinOp "||" (EApp (EVar "snd") (EVar "fracR")) (EApp (EVar "snd") (EVar "expR")))))))
(DTypeSig false "finishNumber" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Json") (TyCon "Int")))))))))))
(DFunDef false "finishNumber" ((PVar "arr") (PVar "start") (PVar "afterSign") (PVar "afterInt") (PVar "afterFrac") (PVar "end") (PVar "isFloat")) (EIf (EBinOp "==" (EVar "afterInt") (EVar "afterSign")) (EApp (EVar "Err") (ELit (LString "invalid number: no digits"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "afterFrac") (EBinOp "+" (EVar "afterInt") (ELit (LInt 1)))) (EApp (EApp (EVar "hasDot") (EVar "arr")) (EVar "afterInt"))) (EApp (EVar "Err") (ELit (LString "invalid number: no digits after decimal point"))) (EIf (EBinOp "&&" (EBinOp ">" (EBinOp "-" (EVar "afterInt") (EVar "afterSign")) (ELit (LInt 1))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "afterSign")) (EVar "arr")) (ELit (LChar "0")))) (EApp (EVar "Err") (ELit (LString "invalid number: leading zero"))) (EIf (EVar "isFloat") (EApp (EApp (EVar "finishFloat") (EApp (EApp (EApp (EVar "subString") (EVar "arr")) (EVar "start")) (EVar "end"))) (EVar "end")) (EIf (EVar "otherwise") (EApp (EApp (EVar "finishInt") (EApp (EApp (EApp (EVar "subString") (EVar "arr")) (EVar "start")) (EVar "end"))) (EVar "end")) (EApp (EVar "$fallthrough") (ELit LUnit))))))))
(DTypeSig false "hasDot" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "hasDot" ((PVar "arr") (PVar "i")) (EBinOp "&&" (EBinOp "<" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar ".")))))
(DTypeSig false "finishInt" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Json") (TyCon "Int"))))))
(DFunDef false "finishInt" ((PVar "tok") (PVar "end")) (EMatch (EApp (EVar "toInt") (EVar "tok")) (arm (PCon "Some" (PVar "n")) () (EApp (EVar "Ok") (ETuple (EApp (EVar "JInt") (EVar "n")) (EVar "end")))) (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "invalid number"))))))
(DTypeSig false "finishFloat" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Json") (TyCon "Int"))))))
(DFunDef false "finishFloat" ((PVar "tok") (PVar "end")) (EMatch (EApp (EVar "stringToFloat") (EVar "tok")) (arm (PCon "Some" (PVar "f")) () (EApp (EVar "Ok") (ETuple (EApp (EVar "JFloat") (EVar "f")) (EVar "end")))) (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "invalid number"))))))
(DTypeSig false "matchLit" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))))
(DFunDef false "matchLit" ((PVar "arr") (PVar "j") (PVar "litArr") (PVar "k0") (PVar "m")) (ELetGroup ((lgb "go" (clause ((PVar "k")) (EIf (EBinOp ">=" (EVar "k") (EVar "m")) (EVar "True") (EIf (EBinOp ">=" (EBinOp "+" (EVar "j") (EVar "k")) (EApp (EVar "arrayLength") (EVar "arr"))) (EVar "False") (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "j") (EVar "k"))) (EVar "arr")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "k")) (EVar "litArr"))) (EApp (EVar "go") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "False") (EApp (EVar "$fallthrough") (ELit LUnit))))))))) (EApp (EVar "go") (EVar "k0"))))
(DTypeSig false "parseLit" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Json") (TyCon "Int"))))))))
(DFunDef false "parseLit" ((PVar "arr") (PVar "j") (PVar "lit") (PVar "val")) (EBlock (DoLet false false (PVar "litArr") (EApp (EVar "stringToChars") (EVar "lit"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parseLitGo") (EVar "arr")) (EVar "j")) (EVar "litArr")) (EApp (EVar "arrayLength") (EVar "litArr"))) (EVar "lit")) (EVar "val")))))
(DTypeSig false "parseLitGo" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Json") (TyCon "Int"))))))))))
(DFunDef false "parseLitGo" ((PVar "arr") (PVar "j") (PVar "litArr") (PVar "m") (PVar "lit") (PVar "val")) (EIf (EApp (EApp (EApp (EApp (EApp (EVar "matchLit") (EVar "arr")) (EVar "j")) (EVar "litArr")) (ELit (LInt 0))) (EVar "m")) (EApp (EVar "Ok") (ETuple (EVar "val") (EBinOp "+" (EVar "j") (EVar "m")))) (EIf (EVar "otherwise") (EApp (EVar "Err") (EApp (EVar "stringConcat") (EListLit (ELit (LString "invalid literal, expected '")) (EVar "lit") (ELit (LString "'"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "parseArray" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Json") (TyCon "Int")))))))
(DFunDef false "parseArray" ((PVar "arr") (PVar "d") (PVar "i")) (EApp (EApp (EApp (EVar "parseArrayAt") (EVar "arr")) (EVar "d")) (EApp (EApp (EVar "skipWs") (EVar "arr")) (EVar "i"))))
(DTypeSig false "parseArrayAt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Json") (TyCon "Int")))))))
(DFunDef false "parseArrayAt" ((PVar "arr") (PVar "d") (PVar "j")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "j") (EApp (EVar "arrayLength") (EVar "arr"))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "j")) (EVar "arr")) (ELit (LChar "]")))) (EApp (EVar "Ok") (ETuple (EApp (EVar "JArray") (EApp (EVar "arrayFromList") (EListLit))) (EBinOp "+" (EVar "j") (ELit (LInt 1))))) (EIf (EVar "otherwise") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "wideFinish") (EApp (EApp (EVar "parseElemsStep") (EVar "arr")) (EVar "d"))) (EApp (EApp (EApp (EApp (EApp (EVar "parseElems") (EVar "arr")) (EVar "d")) (EVar "j")) (EListLit)) (EApp (EVar "itemChunk") (ELit LUnit))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "xs") (PVar "k")) () (EApp (EVar "Ok") (ETuple (EApp (EVar "JArray") (EApp (EVar "arrayFromList") (EApp (EVar "reverseWide") (EVar "xs")))) (EVar "k"))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "parseElems" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Json")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "WideStep") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Json")))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "Json")) (TyCon "Int"))))))))))
(DFunDef false "parseElems" ((PVar "arr") (PVar "d") (PVar "i") (PVar "acc") (PVar "k")) (EMatch (EApp (EApp (EApp (EVar "parseValue") (EVar "arr")) (EVar "d")) (EVar "i")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "WideDone") (EApp (EVar "Err") (EVar "why")))) (arm (PCon "Ok" (PTuple (PVar "v") (PVar "j"))) () (EApp (EApp (EApp (EApp (EApp (EVar "parseElemsCont") (EVar "arr")) (EVar "d")) (EApp (EApp (EVar "skipWs") (EVar "arr")) (EVar "j"))) (EBinOp "::" (EVar "v") (EVar "acc"))) (EVar "k")))))
(DTypeSig false "parseElemsStep" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Json"))) (TyApp (TyApp (TyCon "WideStep") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Json")))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "Json")) (TyCon "Int"))))))))
(DFunDef false "parseElemsStep" ((PVar "arr") (PVar "d") (PTuple (PVar "i") (PVar "acc"))) (EApp (EApp (EApp (EApp (EApp (EVar "parseElems") (EVar "arr")) (EVar "d")) (EVar "i")) (EVar "acc")) (EApp (EVar "itemChunk") (ELit LUnit))))
(DTypeSig false "parseElemsCont" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Json")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "WideStep") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Json")))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "Json")) (TyCon "Int"))))))))))
(DFunDef false "parseElemsCont" ((PVar "arr") (PVar "d") (PVar "k") (PVar "acc") (PVar "budget")) (EIf (EBinOp ">=" (EVar "k") (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EVar "WideDone") (EApp (EVar "Err") (ELit (LString "unterminated array")))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "k")) (EVar "arr")) (ELit (LChar ","))) (EIf (EBinOp "==" (EVar "budget") (ELit (LInt 0))) (EApp (EVar "WideMore") (ETuple (EBinOp "+" (EVar "k") (ELit (LInt 1))) (EVar "acc"))) (EApp (EApp (EApp (EApp (EApp (EVar "parseElems") (EVar "arr")) (EVar "d")) (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EVar "acc")) (EBinOp "-" (EVar "budget") (ELit (LInt 1))))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "k")) (EVar "arr")) (ELit (LChar "]"))) (EApp (EVar "WideDone") (EApp (EVar "Ok") (ETuple (EVar "acc") (EBinOp "+" (EVar "k") (ELit (LInt 1)))))) (EIf (EVar "otherwise") (EApp (EVar "WideDone") (EApp (EVar "Err") (ELit (LString "expected ',' or ']' in array")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "parseObject" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Json") (TyCon "Int")))))))
(DFunDef false "parseObject" ((PVar "arr") (PVar "d") (PVar "i")) (EApp (EApp (EApp (EVar "parseObjectAt") (EVar "arr")) (EVar "d")) (EApp (EApp (EVar "skipWs") (EVar "arr")) (EVar "i"))))
(DTypeSig false "parseObjectAt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Json") (TyCon "Int")))))))
(DFunDef false "parseObjectAt" ((PVar "arr") (PVar "d") (PVar "j")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "j") (EApp (EVar "arrayLength") (EVar "arr"))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "j")) (EVar "arr")) (ELit (LChar "}")))) (EApp (EVar "Ok") (ETuple (EApp (EVar "JObject") (EApp (EVar "arrayFromList") (EListLit))) (EBinOp "+" (EVar "j") (ELit (LInt 1))))) (EIf (EVar "otherwise") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "wideFinish") (EApp (EApp (EVar "parseMembersStep") (EVar "arr")) (EVar "d"))) (EApp (EApp (EApp (EApp (EApp (EVar "parseMembers") (EVar "arr")) (EVar "d")) (EVar "j")) (EListLit)) (EApp (EVar "itemChunk") (ELit LUnit))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "ms") (PVar "k")) () (EApp (EVar "Ok") (ETuple (EApp (EVar "JObject") (EApp (EVar "arrayFromList") (EApp (EVar "reverseWide") (EVar "ms")))) (EVar "k"))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "parseMembers" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "WideStep") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyCon "Int"))))))))))
(DFunDef false "parseMembers" ((PVar "arr") (PVar "d") (PVar "i") (PVar "acc") (PVar "k")) (EApp (EApp (EApp (EApp (EApp (EVar "parseMemberStart") (EVar "arr")) (EVar "d")) (EApp (EApp (EVar "skipWs") (EVar "arr")) (EVar "i"))) (EVar "acc")) (EVar "k")))
(DTypeSig false "parseMembersStep" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json")))) (TyApp (TyApp (TyCon "WideStep") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyCon "Int"))))))))
(DFunDef false "parseMembersStep" ((PVar "arr") (PVar "d") (PTuple (PVar "i") (PVar "acc"))) (EApp (EApp (EApp (EApp (EApp (EVar "parseMembers") (EVar "arr")) (EVar "d")) (EVar "i")) (EVar "acc")) (EApp (EVar "itemChunk") (ELit LUnit))))
(DTypeSig false "parseMemberStart" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "WideStep") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyCon "Int"))))))))))
(DFunDef false "parseMemberStart" ((PVar "arr") (PVar "d") (PVar "j") (PVar "acc") (PVar "budget")) (EIf (EBinOp ">=" (EVar "j") (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EVar "WideDone") (EApp (EVar "Err") (ELit (LString "unterminated object")))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "j")) (EVar "arr")) (ELit (LChar "\""))) (EMatch (EApp (EApp (EVar "parseStr") (EVar "arr")) (EBinOp "+" (EVar "j") (ELit (LInt 1)))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "WideDone") (EApp (EVar "Err") (EVar "why")))) (arm (PCon "Ok" (PTuple (PVar "key") (PVar "k"))) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parseAfterKey") (EVar "arr")) (EVar "d")) (EApp (EApp (EVar "skipWs") (EVar "arr")) (EVar "k"))) (EVar "key")) (EVar "acc")) (EVar "budget")))) (EIf (EVar "otherwise") (EApp (EVar "WideDone") (EApp (EVar "Err") (ELit (LString "expected string key in object")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "parseAfterKey" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "WideStep") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyCon "Int")))))))))))
(DFunDef false "parseAfterKey" ((PVar "arr") (PVar "d") (PVar "k") (PVar "key") (PVar "acc") (PVar "budget")) (EIf (EBinOp ">=" (EVar "k") (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EVar "WideDone") (EApp (EVar "Err") (ELit (LString "unterminated object")))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "k")) (EVar "arr")) (ELit (LChar ":"))) (EMatch (EApp (EApp (EApp (EVar "parseValue") (EVar "arr")) (EVar "d")) (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "WideDone") (EApp (EVar "Err") (EVar "why")))) (arm (PCon "Ok" (PTuple (PVar "v") (PVar "m"))) () (EApp (EApp (EApp (EApp (EApp (EVar "parseMemberCont") (EVar "arr")) (EVar "d")) (EApp (EApp (EVar "skipWs") (EVar "arr")) (EVar "m"))) (EBinOp "::" (ETuple (EVar "key") (EVar "v")) (EVar "acc"))) (EVar "budget")))) (EIf (EVar "otherwise") (EApp (EVar "WideDone") (EApp (EVar "Err") (ELit (LString "expected ':' after object key")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "parseMemberCont" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "WideStep") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyCon "Int"))))))))))
(DFunDef false "parseMemberCont" ((PVar "arr") (PVar "d") (PVar "m") (PVar "acc") (PVar "budget")) (EIf (EBinOp ">=" (EVar "m") (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EVar "WideDone") (EApp (EVar "Err") (ELit (LString "unterminated object")))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "m")) (EVar "arr")) (ELit (LChar ","))) (EIf (EBinOp "==" (EVar "budget") (ELit (LInt 0))) (EApp (EVar "WideMore") (ETuple (EBinOp "+" (EVar "m") (ELit (LInt 1))) (EVar "acc"))) (EApp (EApp (EApp (EApp (EApp (EVar "parseMembers") (EVar "arr")) (EVar "d")) (EBinOp "+" (EVar "m") (ELit (LInt 1)))) (EVar "acc")) (EBinOp "-" (EVar "budget") (ELit (LInt 1))))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "m")) (EVar "arr")) (ELit (LChar "}"))) (EApp (EVar "WideDone") (EApp (EVar "Ok") (ETuple (EVar "acc") (EBinOp "+" (EVar "m") (ELit (LInt 1)))))) (EIf (EVar "otherwise") (EApp (EVar "WideDone") (EApp (EVar "Err") (ELit (LString "expected ',' or '}' in object")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "parseValue" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Json") (TyCon "Int")))))))
(DFunDef false "parseValue" ((PVar "arr") (PVar "d") (PVar "i")) (EApp (EApp (EApp (EVar "parseValueAt") (EVar "arr")) (EVar "d")) (EApp (EApp (EVar "skipWs") (EVar "arr")) (EVar "i"))))
(DTypeSig false "parseValueAt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Json") (TyCon "Int")))))))
(DFunDef false "parseValueAt" ((PVar "arr") (PVar "d") (PVar "j")) (EIf (EBinOp ">=" (EVar "j") (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EVar "Err") (ELit (LString "unexpected end of input"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "dispatchValue") (EVar "arr")) (EVar "d")) (EVar "j")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "j")) (EVar "arr"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "dispatchValue" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Char") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Json") (TyCon "Int"))))))))
(DFunDef false "dispatchValue" ((PVar "arr") (PVar "d") (PVar "j") (PVar "c")) (EIf (EBinOp "&&" (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar "{"))) (EBinOp "==" (EVar "c") (ELit (LChar "[")))) (EBinOp ">=" (EVar "d") (EVar "maxNesting"))) (EApp (EVar "Err") (EVar "nestingMessage")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "{"))) (EApp (EApp (EApp (EVar "parseObject") (EVar "arr")) (EBinOp "+" (EVar "d") (ELit (LInt 1)))) (EBinOp "+" (EVar "j") (ELit (LInt 1)))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "["))) (EApp (EApp (EApp (EVar "parseArray") (EVar "arr")) (EBinOp "+" (EVar "d") (ELit (LInt 1)))) (EBinOp "+" (EVar "j") (ELit (LInt 1)))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\""))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "parseStr") (EVar "arr")) (EBinOp "+" (EVar "j") (ELit (LInt 1))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "s") (PVar "k")) () (EApp (EVar "Ok") (ETuple (EApp (EVar "JString") (EVar "s")) (EVar "k"))))))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "t"))) (EApp (EApp (EApp (EApp (EVar "parseLit") (EVar "arr")) (EVar "j")) (ELit (LString "true"))) (EApp (EVar "JBool") (EVar "True"))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "f"))) (EApp (EApp (EApp (EApp (EVar "parseLit") (EVar "arr")) (EVar "j")) (ELit (LString "false"))) (EApp (EVar "JBool") (EVar "False"))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "n"))) (EApp (EApp (EApp (EApp (EVar "parseLit") (EVar "arr")) (EVar "j")) (ELit (LString "null"))) (EVar "JNull")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "-"))) (EApp (EApp (EVar "parseNumber") (EVar "arr")) (EVar "j")) (EIf (EApp (EVar "isDigit") (EVar "c")) (EApp (EApp (EVar "parseNumber") (EVar "arr")) (EVar "j")) (EIf (EVar "otherwise") (EApp (EVar "Err") (EApp (EVar "stringConcat") (EListLit (ELit (LString "unexpected character '")) (EApp (EVar "charToStr") (EVar "c")) (ELit (LString "'"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))))))))
(DTypeSig true "parse" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json"))))
(DFunDef false "parse" ((PVar "s")) (EApp (EVar "parseTop") (EApp (EVar "stringToChars") (EVar "s"))))
(DTypeSig false "parseTop" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json"))))
(DFunDef false "parseTop" ((PVar "arr")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "parseValue") (EVar "arr")) (ELit (LInt 0))) (ELit (LInt 0)))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "v") (PVar "j")) () (EApp (EApp (EApp (EVar "ensureEnd") (EVar "arr")) (EApp (EApp (EVar "skipWs") (EVar "arr")) (EVar "j"))) (EVar "v")))))))
(DTypeSig false "ensureEnd" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Json") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json"))))))
(DFunDef false "ensureEnd" ((PVar "arr") (PVar "j") (PVar "v")) (EIf (EBinOp ">=" (EVar "j") (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EVar "Ok") (EVar "v")) (EIf (EVar "otherwise") (EApp (EVar "Err") (ELit (LString "trailing characters after JSON value"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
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
(DTypeSig false "prettyInto" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Json") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "prettyInto" ((PVar "n") (PVar "level") (PCon "JArray" (PVar "arr")) (PVar "acc")) (EIf (EBinOp "==" (EApp (EVar "arrayLength") (EVar "arr")) (ELit (LInt 0))) (EBinOp "::" (ELit (LString "[]")) (EVar "acc")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "pieces") (EApp (EApp (EApp (EApp (EVar "prettyElems") (EVar "n")) (EBinOp "+" (EVar "level") (ELit (LInt 1)))) (EVar "arr")) (EBinOp "::" (ELit (LString "[")) (EVar "acc")))) (DoExpr (EBinOp "::" (ELit (LString "]")) (EBinOp "::" (EApp (EApp (EVar "newlineAt") (EVar "n")) (EVar "level")) (EVar "pieces"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "prettyInto" ((PVar "n") (PVar "level") (PCon "JObject" (PVar "pairs")) (PVar "acc")) (EIf (EBinOp "==" (EApp (EVar "arrayLength") (EVar "pairs")) (ELit (LInt 0))) (EBinOp "::" (ELit (LString "{}")) (EVar "acc")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "pieces") (EApp (EApp (EApp (EApp (EVar "prettyMembers") (EVar "n")) (EBinOp "+" (EVar "level") (ELit (LInt 1)))) (EVar "pairs")) (EBinOp "::" (ELit (LString "{")) (EVar "acc")))) (DoExpr (EBinOp "::" (ELit (LString "}")) (EBinOp "::" (EApp (EApp (EVar "newlineAt") (EVar "n")) (EVar "level")) (EVar "pieces"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "prettyInto" (PWild PWild (PVar "j") (PVar "acc")) (EApp (EApp (EVar "stringifyInto") (EVar "j")) (EVar "acc")))
(DTypeSig false "prettyElems" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyCon "Json")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "prettyElems" ((PVar "n") (PVar "level") (PVar "arr") (PVar "acc0")) (ELetGroup ((lgb "step" (clause ((PTuple (PVar "i") (PVar "acc"))) (EApp (EApp (EApp (EVar "go") (EVar "i")) (EVar "acc")) (EApp (EVar "itemChunk") (ELit LUnit))))) (lgb "go" (clause ((PVar "i") (PVar "acc") (PVar "k")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EVar "WideDone") (EVar "acc")) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 0))) (EApp (EVar "WideMore") (ETuple (EVar "i") (EVar "acc"))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "sep") (EIf (EBinOp "==" (EVar "i") (ELit (LInt 0))) (EVar "acc") (EBinOp "::" (ELit (LString ",")) (EVar "acc")))) (DoExpr (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EApp (EApp (EApp (EVar "prettyInto") (EVar "n")) (EVar "level")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (EBinOp "::" (EApp (EApp (EVar "newlineAt") (EVar "n")) (EVar "level")) (EVar "sep")))) (EBinOp "-" (EVar "k") (ELit (LInt 1)))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EApp (EVar "wideFinish") (EVar "step")) (EApp (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "acc0")) (EApp (EVar "itemChunk") (ELit LUnit))))))
(DTypeSig false "prettyMembers" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyTuple (TyCon "String") (TyCon "Json"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "prettyMembers" ((PVar "n") (PVar "level") (PVar "pairs") (PVar "acc0")) (ELetGroup ((lgb "step" (clause ((PTuple (PVar "i") (PVar "acc"))) (EApp (EApp (EApp (EVar "go") (EVar "i")) (EVar "acc")) (EApp (EVar "itemChunk") (ELit LUnit))))) (lgb "go" (clause ((PVar "i") (PVar "acc") (PVar "k")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "pairs"))) (EApp (EVar "WideDone") (EVar "acc")) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 0))) (EApp (EVar "WideMore") (ETuple (EVar "i") (EVar "acc"))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "p") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "pairs"))) (DoLet false false (PVar "sep") (EIf (EBinOp "==" (EVar "i") (ELit (LInt 0))) (EVar "acc") (EBinOp "::" (ELit (LString ",")) (EVar "acc")))) (DoLet false false (PVar "keyed") (EBinOp "::" (ELit (LString ": ")) (EBinOp "::" (EApp (EVar "escapeString") (EApp (EVar "fst") (EVar "p"))) (EBinOp "::" (EApp (EApp (EVar "newlineAt") (EVar "n")) (EVar "level")) (EVar "sep"))))) (DoExpr (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EApp (EApp (EApp (EVar "prettyInto") (EVar "n")) (EVar "level")) (EApp (EVar "snd") (EVar "p"))) (EVar "keyed"))) (EBinOp "-" (EVar "k") (ELit (LInt 1)))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EApp (EVar "wideFinish") (EVar "step")) (EApp (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "acc0")) (EApp (EVar "itemChunk") (ELit LUnit))))))
(DTypeSig true "pretty" (TyFun (TyCon "Int") (TyFun (TyCon "Json") (TyCon "String"))))
(DFunDef false "pretty" ((PVar "n") (PVar "j")) (EApp (EVar "stringConcat") (EApp (EVar "reverseWide") (EApp (EApp (EApp (EApp (EVar "prettyInto") (EApp (EApp (EVar "max") (ELit (LInt 0))) (EVar "n"))) (ELit (LInt 0))) (EVar "j")) (EListLit)))))
(DTypeSig false "lineEndUpTo" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "lineEndUpTo" ((PVar "arr") (PVar "i") (PVar "k")) (EIf (EBinOp "||" (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "\n")))) (EVar "i") (EIf (EBinOp "==" (EVar "k") (ELit (LInt 0))) (EVar "i") (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "lineEndUpTo") (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "lineEndStep" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "WideStep") (TyCon "Int")) (TyCon "Int")))))
(DFunDef false "lineEndStep" ((PVar "arr") (PVar "i")) (EBlock (DoLet false false (PVar "j") (EApp (EApp (EApp (EVar "lineEndUpTo") (EVar "arr")) (EVar "i")) (EVar "charChunk"))) (DoExpr (EIf (EBinOp "==" (EBinOp "-" (EVar "j") (EVar "i")) (EVar "charChunk")) (EApp (EVar "WideMore") (EVar "j")) (EApp (EVar "WideDone") (EVar "j"))))))
(DTypeSig false "lineEnd" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "lineEnd" ((PVar "arr") (PVar "i")) (EBlock (DoLet false false (PVar "j") (EApp (EApp (EApp (EVar "lineEndUpTo") (EVar "arr")) (EVar "i")) (EVar "charChunk"))) (DoExpr (EIf (EBinOp "==" (EBinOp "-" (EVar "j") (EVar "i")) (EVar "charChunk")) (EApp (EApp (EVar "wideFinish") (EApp (EVar "lineEndStep") (EVar "arr"))) (EApp (EVar "WideMore") (EVar "j"))) (EVar "j")))))
(DTypeSig false "blankBetween" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "blankBetween" ((PVar "arr") (PVar "i") (PVar "e")) (EBinOp ">=" (EApp (EApp (EApp (EVar "skipWsLimit") (EVar "arr")) (EVar "i")) (EVar "e")) (EVar "e")))
(DTypeSig false "parseLinesGo" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json"))) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "WideStep") (TyTuple (TyCon "Int") (TyCon "Int") (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json"))))) (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json"))))))))))
(DFunDef false "parseLinesGo" ((PVar "arr") (PVar "start") (PVar "lineNo") (PVar "acc") (PVar "k")) (EIf (EBinOp ">" (EVar "start") (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EVar "WideDone") (EVar "acc")) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 0))) (EApp (EVar "WideMore") (ETuple (EVar "start") (EVar "lineNo") (EVar "acc"))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "e") (EApp (EApp (EVar "lineEnd") (EVar "arr")) (EVar "start"))) (DoLet false false (PVar "next") (EApp (EApp (EApp (EVar "parseLinesGo") (EVar "arr")) (EBinOp "+" (EVar "e") (ELit (LInt 1)))) (EBinOp "+" (EVar "lineNo") (ELit (LInt 1))))) (DoExpr (EIf (EApp (EApp (EApp (EVar "blankBetween") (EVar "arr")) (EVar "start")) (EVar "e")) (EApp (EApp (EVar "next") (EVar "acc")) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EApp (EApp (EVar "next") (EBinOp "::" (EApp (EApp (EVar "lineResult") (EVar "lineNo")) (EApp (EVar "parseTop") (EApp (EApp (EApp (EVar "sliceChars") (EVar "arr")) (EVar "start")) (EVar "e")))) (EVar "acc"))) (EBinOp "-" (EVar "k") (ELit (LInt 1))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "parseLinesStep" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json")))) (TyApp (TyApp (TyCon "WideStep") (TyTuple (TyCon "Int") (TyCon "Int") (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json"))))) (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json")))))))
(DFunDef false "parseLinesStep" ((PVar "arr") (PTuple (PVar "start") (PVar "lineNo") (PVar "acc"))) (EApp (EApp (EApp (EApp (EApp (EVar "parseLinesGo") (EVar "arr")) (EVar "start")) (EVar "lineNo")) (EVar "acc")) (EApp (EVar "itemChunk") (ELit LUnit))))
(DTypeSig false "sliceChars" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Array") (TyCon "Char"))))))
(DFunDef false "sliceChars" ((PVar "arr") (PVar "start") (PVar "end")) (EApp (EApp (EVar "arrayMakeWith") (EBinOp "-" (EVar "end") (EVar "start"))) (ELam ((PVar "k")) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "start") (EVar "k"))) (EVar "arr")))))
(DTypeSig false "lineResult" (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json")))))
(DFunDef false "lineResult" (PWild (PCon "Ok" (PVar "j"))) (EApp (EVar "Ok") (EVar "j")))
(DFunDef false "lineResult" ((PVar "lineNo") (PCon "Err" (PVar "e"))) (EApp (EVar "Err") (EApp (EVar "stringConcat") (EListLit (ELit (LString "line ")) (EApp (EVar "intToString") (EVar "lineNo")) (ELit (LString ": ")) (EVar "e")))))
(DTypeSig true "parseLines" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json")))))
(DFunDef false "parseLines" ((PVar "s")) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "stringToChars") (EVar "s"))) (DoExpr (EApp (EVar "reverseWide") (EApp (EApp (EVar "wideFinish") (EApp (EVar "parseLinesStep") (EVar "arr"))) (EApp (EApp (EApp (EApp (EApp (EVar "parseLinesGo") (EVar "arr")) (ELit (LInt 0))) (ELit (LInt 1))) (EListLit)) (EApp (EVar "itemChunk") (ELit LUnit))))))))
(DTypeSig true "stringifyLines" (TyFun (TyApp (TyCon "List") (TyCon "Json")) (TyCon "String")))
(DFunDef false "stringifyLines" ((PVar "js")) (EApp (EVar "stringConcat") (EApp (EVar "reverseWide") (EApp (EApp (EVar "wideFinish") (EVar "stringifyLinesStep")) (EApp (EApp (EApp (EVar "stringifyLinesGo") (EVar "js")) (EListLit)) (EApp (EVar "itemChunk") (ELit LUnit)))))))
(DTypeSig false "stringifyLinesStep" (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Json")) (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyApp (TyCon "WideStep") (TyTuple (TyApp (TyCon "List") (TyCon "Json")) (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "stringifyLinesStep" ((PTuple (PVar "js") (PVar "acc"))) (EApp (EApp (EApp (EVar "stringifyLinesGo") (EVar "js")) (EVar "acc")) (EApp (EVar "itemChunk") (ELit LUnit))))
(DTypeSig false "stringifyLinesGo" (TyFun (TyApp (TyCon "List") (TyCon "Json")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "WideStep") (TyTuple (TyApp (TyCon "List") (TyCon "Json")) (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "stringifyLinesGo" ((PVar "js") (PVar "acc") (PVar "k")) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 0))) (EApp (EVar "WideMore") (ETuple (EVar "js") (EVar "acc"))) (EIf (EVar "otherwise") (EMatch (EVar "js") (arm (PList) () (EApp (EVar "WideDone") (EVar "acc"))) (arm (PCons (PVar "j") (PVar "rest")) () (EApp (EApp (EApp (EVar "stringifyLinesGo") (EVar "rest")) (EBinOp "::" (ELit (LString "\n")) (EBinOp "::" (EApp (EVar "stringify") (EVar "j")) (EVar "acc")))) (EBinOp "-" (EVar "k") (ELit (LInt 1)))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "arrEqJson" (TyFun (TyApp (TyCon "Array") (TyCon "Json")) (TyFun (TyApp (TyCon "Array") (TyCon "Json")) (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "arrEqJson" ((PVar "a") (PVar "b") (PVar "i0")) (ELetGroup ((lgb "step" (clause ((PVar "i")) (EApp (EApp (EVar "go") (EVar "i")) (EApp (EVar "itemChunk") (ELit LUnit))))) (lgb "go" (clause ((PVar "i") (PVar "k")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "a"))) (EApp (EVar "WideDone") (EVar "True")) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 0))) (EApp (EVar "WideMore") (EVar "i")) (EIf (EApp (EApp (EVar "eq") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "a"))) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "b"))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EApp (EVar "WideDone") (EVar "False")) (EApp (EVar "$fallthrough") (ELit LUnit))))))))) (EApp (EApp (EVar "wideFinish") (EVar "step")) (EApp (EApp (EVar "go") (EVar "i0")) (EApp (EVar "itemChunk") (ELit LUnit))))))
(DTypeSig false "objEqJson" (TyFun (TyApp (TyCon "Array") (TyTuple (TyCon "String") (TyCon "Json"))) (TyFun (TyApp (TyCon "Array") (TyTuple (TyCon "String") (TyCon "Json"))) (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "objEqJson" ((PVar "a") (PVar "b") (PVar "i0")) (ELetGroup ((lgb "step" (clause ((PVar "i")) (EApp (EApp (EVar "go") (EVar "i")) (EApp (EVar "itemChunk") (ELit LUnit))))) (lgb "go" (clause ((PVar "i") (PVar "k")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "a"))) (EApp (EVar "WideDone") (EVar "True")) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 0))) (EApp (EVar "WideMore") (EVar "i")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "pa") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "a"))) (DoLet false false (PVar "pb") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "b"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "==" (EApp (EVar "fst") (EVar "pa")) (EApp (EVar "fst") (EVar "pb"))) (EApp (EApp (EVar "eq") (EApp (EVar "snd") (EVar "pa"))) (EApp (EVar "snd") (EVar "pb")))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EApp (EVar "WideDone") (EVar "False"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EApp (EVar "wideFinish") (EVar "step")) (EApp (EApp (EVar "go") (EVar "i0")) (EApp (EVar "itemChunk") (ELit LUnit))))))
(DImpl true "Eq" ((TyCon "Json")) () ((im "eq" ((PCon "JNull") (PCon "JNull")) (EVar "True")) (im "eq" ((PCon "JBool" (PVar "a")) (PCon "JBool" (PVar "b"))) (EBinOp "==" (EVar "a") (EVar "b"))) (im "eq" ((PCon "JInt" (PVar "a")) (PCon "JInt" (PVar "b"))) (EBinOp "==" (EVar "a") (EVar "b"))) (im "eq" ((PCon "JFloat" (PVar "a")) (PCon "JFloat" (PVar "b"))) (EBinOp "==" (EVar "a") (EVar "b"))) (im "eq" ((PCon "JString" (PVar "a")) (PCon "JString" (PVar "b"))) (EBinOp "==" (EVar "a") (EVar "b"))) (im "eq" ((PCon "JArray" (PVar "a")) (PCon "JArray" (PVar "b"))) (EBinOp "&&" (EBinOp "==" (EApp (EVar "arrayLength") (EVar "a")) (EApp (EVar "arrayLength") (EVar "b"))) (EApp (EApp (EApp (EVar "arrEqJson") (EVar "a")) (EVar "b")) (ELit (LInt 0))))) (im "eq" ((PCon "JObject" (PVar "a")) (PCon "JObject" (PVar "b"))) (EBinOp "&&" (EBinOp "==" (EApp (EVar "arrayLength") (EVar "a")) (EApp (EVar "arrayLength") (EVar "b"))) (EApp (EApp (EApp (EVar "objEqJson") (EVar "a")) (EVar "b")) (ELit (LInt 0))))) (im "eq" (PWild PWild) (EVar "False"))))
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
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "fromChars" false) (mem "isDigit" false) (mem "join" false) (mem "repeat" false) (mem "toInt" false))))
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
(DTypeSig false "itemChunk" (TyFun (TyCon "Unit") (TyCon "Int")))
(DFunDef false "itemChunk" ((PLit LUnit)) (ELit (LInt 32)))
(DTypeSig false "wideFinish" (TyFun (TyFun (TyVar "s") (TyApp (TyApp (TyCon "WideStep") (TyVar "s")) (TyVar "r"))) (TyFun (TyApp (TyApp (TyCon "WideStep") (TyVar "s")) (TyVar "r")) (TyVar "r"))))
(DFunDef false "wideFinish" ((PVar "step") (PVar "first")) (EApp (EApp (EApp (EVar "wideOuter") (EVar "step")) (ELit (LInt 0))) (EVar "first")))
(DTypeSig false "wideOuter" (TyFun (TyFun (TyVar "s") (TyApp (TyApp (TyCon "WideStep") (TyVar "s")) (TyVar "r"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "WideStep") (TyVar "s")) (TyVar "r")) (TyVar "r")))))
(DFunDef false "wideOuter" (PWild PWild (PCon "WideDone" (PVar "r"))) (EVar "r"))
(DFunDef false "wideOuter" ((PVar "step") (PVar "k") (PCon "WideMore" (PVar "s"))) (EApp (EApp (EApp (EVar "wideOuter") (EVar "step")) (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EApp (EApp (EApp (EVar "wideBurst") (EVar "step")) (EVar "k")) (EVar "s"))))
(DTypeSig false "wideBurst" (TyFun (TyFun (TyVar "s") (TyApp (TyApp (TyCon "WideStep") (TyVar "s")) (TyVar "r"))) (TyFun (TyCon "Int") (TyFun (TyVar "s") (TyApp (TyApp (TyCon "WideStep") (TyVar "s")) (TyVar "r"))))))
(DFunDef false "wideBurst" ((PVar "step") (PVar "k") (PVar "s")) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 0))) (EApp (EVar "step") (EVar "s")) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EVar "wideBurst") (EVar "step")) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EVar "s")) (arm (PCon "WideDone" (PVar "r")) () (EApp (EVar "WideDone") (EVar "r"))) (arm (PCon "WideMore" (PVar "s1")) () (EApp (EApp (EApp (EVar "wideBurst") (EVar "step")) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EVar "s1")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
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
(DFunDef false "fixTrailingDotGo" ((PVar "s") (PVar "arr")) (EIf (EBinOp "&&" (EBinOp ">" (EApp (EVar "arrayLength") (EVar "arr")) (ELit (LInt 0))) (EBinOp "==" (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EApp (EVar "arrayLength") (EVar "arr")) (ELit (LInt 1)))) (EVar "arr"))) (ELit (LInt 46)))) (EApp (EVar "stringConcat") (EListLit (EVar "s") (ELit (LString "0")))) (EIf (EVar "otherwise") (EVar "s") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "hexDigit" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "hexDigit" ((PVar "d")) (EApp (EApp (EApp (EVar "stringSlice") (EVar "d")) (EBinOp "+" (EVar "d") (ELit (LInt 1)))) (ELit (LString "0123456789abcdef"))))
(DTypeSig false "unicodeEscape" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "unicodeEscape" ((PVar "code")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "\\u00")) (EApp (EVar "hexDigit") (EBinOp "/" (EVar "code") (ELit (LInt 16)))) (EApp (EVar "hexDigit") (EBinOp "%" (EVar "code") (ELit (LInt 16)))))))
(DTypeSig false "escapeChar" (TyFun (TyCon "Char") (TyCon "String")))
(DFunDef false "escapeChar" ((PVar "c")) (EIf (EBinOp "==" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 34))) (ELit (LString "\\\"")) (EIf (EBinOp "==" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 92))) (ELit (LString "\\\\")) (EIf (EBinOp "==" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 8))) (ELit (LString "\\b")) (EIf (EBinOp "==" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 9))) (ELit (LString "\\t")) (EIf (EBinOp "==" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 10))) (ELit (LString "\\n")) (EIf (EBinOp "==" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 12))) (ELit (LString "\\f")) (EIf (EBinOp "==" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 13))) (ELit (LString "\\r")) (EIf (EBinOp "<" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 32))) (EApp (EVar "unicodeEscape") (EApp (EVar "charCode") (EVar "c"))) (EIf (EVar "otherwise") (EApp (EVar "charToStr") (EVar "c")) (EApp (EVar "$fallthrough") (ELit LUnit))))))))))))
(DTypeSig false "escapeGo" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "WideStep") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "escapeGo" ((PVar "arr") (PVar "i") (PVar "acc") (PVar "k")) (EIf (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EApp (EVar "WideDone") (EVar "acc")) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 0))) (EApp (EVar "WideMore") (ETuple (EVar "i") (EVar "acc"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "escapeGo") (EVar "arr")) (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EBinOp "::" (EApp (EVar "escapeChar") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (EVar "acc"))) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "escapeStep" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyApp (TyCon "WideStep") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "escapeStep" ((PVar "arr") (PTuple (PVar "i") (PVar "acc"))) (EApp (EApp (EApp (EApp (EVar "escapeGo") (EVar "arr")) (EVar "i")) (EVar "acc")) (EVar "charChunk")))
(DTypeSig false "escapeString" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "escapeString" ((PVar "s")) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "stringToChars") (EVar "s"))) (DoLet false false (PVar "pieces") (EApp (EApp (EVar "wideFinish") (EApp (EVar "escapeStep") (EVar "arr"))) (EApp (EApp (EApp (EApp (EVar "escapeGo") (EVar "arr")) (EBinOp "-" (EApp (EVar "arrayLength") (EVar "arr")) (ELit (LInt 1)))) (EListLit (ELit (LString "\"")))) (EVar "charChunk")))) (DoExpr (EApp (EVar "stringConcat") (EBinOp "::" (ELit (LString "\"")) (EVar "pieces"))))))
(DTypeSig false "stringifyInto" (TyFun (TyCon "Json") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "stringifyInto" ((PCon "JNull") (PVar "acc")) (EBinOp "::" (ELit (LString "null")) (EVar "acc")))
(DFunDef false "stringifyInto" ((PCon "JBool" (PCon "True")) (PVar "acc")) (EBinOp "::" (ELit (LString "true")) (EVar "acc")))
(DFunDef false "stringifyInto" ((PCon "JBool" (PCon "False")) (PVar "acc")) (EBinOp "::" (ELit (LString "false")) (EVar "acc")))
(DFunDef false "stringifyInto" ((PCon "JInt" (PVar "n")) (PVar "acc")) (EBinOp "::" (EApp (EVar "intToString") (EVar "n")) (EVar "acc")))
(DFunDef false "stringifyInto" ((PCon "JFloat" (PVar "f")) (PVar "acc")) (EBinOp "::" (EApp (EVar "renderFloat") (EVar "f")) (EVar "acc")))
(DFunDef false "stringifyInto" ((PCon "JString" (PVar "s")) (PVar "acc")) (EBinOp "::" (EApp (EVar "escapeString") (EVar "s")) (EVar "acc")))
(DFunDef false "stringifyInto" ((PCon "JArray" (PVar "arr")) (PVar "acc")) (EBlock (DoLet false false (PVar "pieces") (EApp (EApp (EVar "wideFinish") (EApp (EVar "arrayPiecesStep") (EVar "arr"))) (EApp (EApp (EApp (EApp (EVar "arrayPiecesInto") (EVar "arr")) (ELit (LInt 0))) (EBinOp "::" (ELit (LString "[")) (EVar "acc"))) (EApp (EVar "itemChunk") (ELit LUnit))))) (DoExpr (EBinOp "::" (ELit (LString "]")) (EVar "pieces")))))
(DFunDef false "stringifyInto" ((PCon "JObject" (PVar "pairs")) (PVar "acc")) (EBlock (DoLet false false (PVar "pieces") (EApp (EApp (EVar "wideFinish") (EApp (EVar "objectPiecesStep") (EVar "pairs"))) (EApp (EApp (EApp (EApp (EVar "objectPiecesInto") (EVar "pairs")) (ELit (LInt 0))) (EBinOp "::" (ELit (LString "{")) (EVar "acc"))) (EApp (EVar "itemChunk") (ELit LUnit))))) (DoExpr (EBinOp "::" (ELit (LString "}")) (EVar "pieces")))))
(DTypeSig false "arrayPiecesInto" (TyFun (TyApp (TyCon "Array") (TyCon "Json")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "WideStep") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "arrayPiecesInto" ((PVar "arr") (PVar "i") (PVar "acc") (PVar "k")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EVar "WideDone") (EVar "acc")) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 0))) (EApp (EVar "WideMore") (ETuple (EVar "i") (EVar "acc"))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "sep") (EIf (EBinOp "==" (EVar "i") (ELit (LInt 0))) (EVar "acc") (EBinOp "::" (ELit (LString ",")) (EVar "acc")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "arrayPiecesInto") (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EApp (EVar "stringifyInto") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (EVar "sep"))) (EBinOp "-" (EVar "k") (ELit (LInt 1)))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "arrayPiecesStep" (TyFun (TyApp (TyCon "Array") (TyCon "Json")) (TyFun (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyApp (TyCon "WideStep") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "arrayPiecesStep" ((PVar "arr") (PTuple (PVar "i") (PVar "acc"))) (EApp (EApp (EApp (EApp (EVar "arrayPiecesInto") (EVar "arr")) (EVar "i")) (EVar "acc")) (EApp (EVar "itemChunk") (ELit LUnit))))
(DTypeSig false "objectPiecesInto" (TyFun (TyApp (TyCon "Array") (TyTuple (TyCon "String") (TyCon "Json"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "WideStep") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "objectPiecesInto" ((PVar "pairs") (PVar "i") (PVar "acc") (PVar "k")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "pairs"))) (EApp (EVar "WideDone") (EVar "acc")) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 0))) (EApp (EVar "WideMore") (ETuple (EVar "i") (EVar "acc"))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "p") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "pairs"))) (DoLet false false (PVar "sep") (EIf (EBinOp "==" (EVar "i") (ELit (LInt 0))) (EVar "acc") (EBinOp "::" (ELit (LString ",")) (EVar "acc")))) (DoLet false false (PVar "keyed") (EBinOp "::" (ELit (LString ":")) (EBinOp "::" (EApp (EVar "escapeString") (EApp (EVar "fst") (EVar "p"))) (EVar "sep")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "objectPiecesInto") (EVar "pairs")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EApp (EVar "stringifyInto") (EApp (EVar "snd") (EVar "p"))) (EVar "keyed"))) (EBinOp "-" (EVar "k") (ELit (LInt 1)))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "objectPiecesStep" (TyFun (TyApp (TyCon "Array") (TyTuple (TyCon "String") (TyCon "Json"))) (TyFun (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyApp (TyCon "WideStep") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "objectPiecesStep" ((PVar "pairs") (PTuple (PVar "i") (PVar "acc"))) (EApp (EApp (EApp (EApp (EVar "objectPiecesInto") (EVar "pairs")) (EVar "i")) (EVar "acc")) (EApp (EVar "itemChunk") (ELit LUnit))))
(DTypeSig true "stringify" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "stringify" ((PVar "j")) (EApp (EVar "stringConcat") (EApp (EVar "reverseWide") (EApp (EApp (EVar "stringifyInto") (EVar "j")) (EListLit)))))
(DTypeSig false "maxNesting" (TyCon "Int"))
(DFunDef false "maxNesting" () (ELit (LInt 2048)))
(DTypeSig false "nestingMessage" (TyCon "String"))
(DFunDef false "nestingMessage" () (EApp (EVar "stringConcat") (EListLit (ELit (LString "nesting deeper than ")) (EApp (EVar "intToString") (EVar "maxNesting")) (ELit (LString " levels")))))
(DTypeSig false "isWs" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isWs" ((PVar "c")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 32))) (EBinOp "==" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 9)))) (EBinOp "==" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 10)))) (EBinOp "==" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 13)))))
(DTypeSig false "skipWsUpTo" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "skipWsUpTo" ((PVar "arr") (PVar "i") (PVar "lim") (PVar "k")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EVar "k") (ELit (LInt 0))) (EBinOp "<" (EVar "i") (EVar "lim"))) (EApp (EVar "isWs") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")))) (EApp (EApp (EApp (EApp (EVar "skipWsUpTo") (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "lim")) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "i") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "skipWsLimit" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "skipWsLimit" ((PVar "arr") (PVar "i") (PVar "lim")) (EBlock (DoLet false false (PVar "j") (EApp (EApp (EApp (EApp (EVar "skipWsUpTo") (EVar "arr")) (EVar "i")) (EVar "lim")) (EVar "charChunk"))) (DoExpr (EIf (EBinOp "==" (EBinOp "-" (EVar "j") (EVar "i")) (EVar "charChunk")) (EApp (EApp (EVar "wideFinish") (EApp (EApp (EVar "skipWsStep") (EVar "arr")) (EVar "lim"))) (EApp (EVar "WideMore") (EVar "j"))) (EVar "j")))))
(DTypeSig false "skipWsStep" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "WideStep") (TyCon "Int")) (TyCon "Int"))))))
(DFunDef false "skipWsStep" ((PVar "arr") (PVar "lim") (PVar "i")) (EBlock (DoLet false false (PVar "j") (EApp (EApp (EApp (EApp (EVar "skipWsUpTo") (EVar "arr")) (EVar "i")) (EVar "lim")) (EVar "charChunk"))) (DoExpr (EIf (EBinOp "==" (EBinOp "-" (EVar "j") (EVar "i")) (EVar "charChunk")) (EApp (EVar "WideMore") (EVar "j")) (EApp (EVar "WideDone") (EVar "j"))))))
(DTypeSig false "skipWs" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "skipWs" ((PVar "arr") (PVar "i")) (EApp (EApp (EApp (EVar "skipWsLimit") (EVar "arr")) (EVar "i")) (EApp (EVar "arrayLength") (EVar "arr"))))
(DTypeSig false "parseStr" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "Int"))))))
(DFunDef false "parseStr" ((PVar "arr") (PVar "i")) (EApp (EApp (EVar "wideFinish") (EApp (EVar "parseStrStep") (EVar "arr"))) (EApp (EApp (EApp (EApp (EVar "parseStrGo") (EVar "arr")) (EVar "i")) (EListLit)) (EVar "charChunk"))))
(DTypeSig false "parseStrStep" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Char"))) (TyApp (TyApp (TyCon "WideStep") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Char")))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "Int")))))))
(DFunDef false "parseStrStep" ((PVar "arr") (PTuple (PVar "i") (PVar "acc"))) (EApp (EApp (EApp (EApp (EVar "parseStrGo") (EVar "arr")) (EVar "i")) (EVar "acc")) (EVar "charChunk")))
(DTypeSig false "parseStrGo" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "WideStep") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Char")))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "Int")))))))))
(DFunDef false "parseStrGo" ((PVar "arr") (PVar "i") (PVar "acc") (PVar "k")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EVar "WideDone") (EApp (EVar "Err") (ELit (LString "unterminated string")))) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 0))) (EApp (EVar "WideMore") (ETuple (EVar "i") (EVar "acc"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EVar "parseStrChar") (EVar "arr")) (EVar "i")) (EVar "acc")) (EVar "k")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "parseStrChar" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Char") (TyApp (TyApp (TyCon "WideStep") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Char")))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "Int"))))))))))
(DFunDef false "parseStrChar" ((PVar "arr") (PVar "i") (PVar "acc") (PVar "k") (PVar "c")) (EIf (EBinOp "==" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 34))) (EApp (EVar "WideDone") (EApp (EVar "Ok") (ETuple (EApp (EVar "fromChars") (EApp (EVar "reverseWide") (EVar "acc"))) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (EIf (EBinOp "==" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 92))) (EMatch (EApp (EApp (EVar "parseEsc") (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (arm (PCon "Ok" (PTuple (PVar "e") (PVar "j"))) () (EApp (EApp (EApp (EApp (EVar "parseStrGo") (EVar "arr")) (EVar "j")) (EBinOp "::" (EVar "e") (EVar "acc"))) (EBinOp "-" (EVar "k") (ELit (LInt 1))))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "WideDone") (EApp (EVar "Err") (EVar "why"))))) (EIf (EBinOp "<" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 32))) (EApp (EVar "WideDone") (EApp (EVar "Err") (ELit (LString "unescaped control character in string")))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "parseStrGo") (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "::" (EVar "c") (EVar "acc"))) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "parseEsc" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Char") (TyCon "Int"))))))
(DFunDef false "parseEsc" ((PVar "arr") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EVar "Err") (ELit (LString "unterminated escape"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "parseEscChar") (EVar "arr")) (EVar "i")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "parseEscChar" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Char") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Char") (TyCon "Int")))))))
(DFunDef false "parseEscChar" ((PVar "arr") (PVar "i") (PVar "c")) (EIf (EBinOp "==" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 34))) (EApp (EVar "Ok") (ETuple (EVar "c") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EBinOp "==" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 92))) (EApp (EVar "Ok") (ETuple (EVar "c") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EBinOp "==" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 47))) (EApp (EVar "Ok") (ETuple (EVar "c") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "n"))) (EApp (EVar "Ok") (ETuple (EApp (EVar "charOfCode") (ELit (LInt 10))) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "t"))) (EApp (EVar "Ok") (ETuple (EApp (EVar "charOfCode") (ELit (LInt 9))) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "r"))) (EApp (EVar "Ok") (ETuple (EApp (EVar "charOfCode") (ELit (LInt 13))) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "b"))) (EApp (EVar "Ok") (ETuple (EApp (EVar "charOfCode") (ELit (LInt 8))) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "f"))) (EApp (EVar "Ok") (ETuple (EApp (EVar "charOfCode") (ELit (LInt 12))) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "u"))) (EApp (EApp (EVar "parseUnicode") (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EApp (EVar "Err") (ELit (LString "invalid escape sequence"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))))))))
(DTypeSig false "hexVal" (TyFun (TyCon "Char") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "hexVal" ((PVar "c")) (EIf (EBinOp "&&" (EBinOp ">=" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 48))) (EBinOp "<=" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 57)))) (EApp (EVar "Some") (EBinOp "-" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 48)))) (EIf (EBinOp "&&" (EBinOp ">=" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 97))) (EBinOp "<=" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 102)))) (EApp (EVar "Some") (EBinOp "-" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 87)))) (EIf (EBinOp "&&" (EBinOp ">=" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 65))) (EBinOp "<=" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 70)))) (EApp (EVar "Some") (EBinOp "-" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 55)))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))))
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
(DTypeSig false "parseUnicode" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Char") (TyCon "Int"))))))
(DFunDef false "parseUnicode" ((PVar "arr") (PVar "i")) (EIf (EBinOp ">" (EBinOp "+" (EVar "i") (ELit (LInt 4))) (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EVar "Err") (ELit (LString "invalid \\u escape"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "parseUnicodeAt") (EVar "arr")) (EVar "i")) (EApp (EApp (EVar "hex4") (EVar "arr")) (EVar "i"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "parseUnicodeAt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Char") (TyCon "Int")))))))
(DFunDef false "parseUnicodeAt" ((PVar "_arr") (PVar "_i") (PCon "None")) (EApp (EVar "Err") (ELit (LString "invalid \\u escape"))))
(DFunDef false "parseUnicodeAt" ((PVar "arr") (PVar "i") (PCon "Some" (PVar "k"))) (EIf (EApp (EVar "isHighSurrogate") (EVar "k")) (EApp (EApp (EApp (EVar "parseLowSurrogate") (EVar "arr")) (EVar "i")) (EVar "k")) (EIf (EVar "otherwise") (EApp (EApp (EVar "parseUnicodeScalar") (EBinOp "+" (EVar "i") (ELit (LInt 4)))) (EVar "k")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "parseLowSurrogate" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Char") (TyCon "Int")))))))
(DFunDef false "parseLowSurrogate" ((PVar "arr") (PVar "i") (PVar "hi")) (EIf (EBinOp ">" (EBinOp "+" (EVar "i") (ELit (LInt 10))) (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EVar "Err") (ELit (LString "invalid \\u escape"))) (EIf (EBinOp "/=" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 4)))) (EVar "arr")) (ELit (LChar "\\"))) (EApp (EVar "Err") (ELit (LString "invalid \\u escape"))) (EIf (EBinOp "/=" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 5)))) (EVar "arr")) (ELit (LChar "u"))) (EApp (EVar "Err") (ELit (LString "invalid \\u escape"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "parseLowSurrogateAt") (EVar "i")) (EVar "hi")) (EApp (EApp (EVar "hex4") (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 6))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "parseLowSurrogateAt" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Char") (TyCon "Int")))))))
(DFunDef false "parseLowSurrogateAt" ((PVar "i") (PVar "hi") (PCon "Some" (PVar "lo"))) (EIf (EApp (EVar "isLowSurrogate") (EVar "lo")) (EApp (EApp (EVar "parseUnicodeScalar") (EBinOp "+" (EVar "i") (ELit (LInt 10)))) (EApp (EApp (EVar "combineSurrogates") (EVar "hi")) (EVar "lo"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "parseLowSurrogateAt" ((PVar "_i") (PVar "_hi") PWild) (EApp (EVar "Err") (ELit (LString "invalid \\u escape"))))
(DTypeSig false "parseUnicodeScalar" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Char") (TyCon "Int"))))))
(DFunDef false "parseUnicodeScalar" ((PVar "j") (PVar "k")) (EMatch (EApp (EVar "charFromCode") (EVar "k")) (arm (PCon "Some" (PVar "c")) () (EApp (EVar "Ok") (ETuple (EVar "c") (EVar "j")))) (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "invalid \\u escape"))))))
(DTypeSig false "skipSign" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "skipSign" ((PVar "arr") (PVar "i")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "-")))) (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EIf (EVar "otherwise") (EVar "i") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "skipDigitsUpTo" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "skipDigitsUpTo" ((PVar "arr") (PVar "i") (PVar "k")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EVar "k") (ELit (LInt 0))) (EBinOp "<" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr")))) (EApp (EVar "isDigit") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")))) (EApp (EApp (EApp (EVar "skipDigitsUpTo") (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "i") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "skipDigitsStep" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "WideStep") (TyCon "Int")) (TyCon "Int")))))
(DFunDef false "skipDigitsStep" ((PVar "arr") (PVar "i")) (EBlock (DoLet false false (PVar "j") (EApp (EApp (EApp (EVar "skipDigitsUpTo") (EVar "arr")) (EVar "i")) (EVar "charChunk"))) (DoExpr (EIf (EBinOp "==" (EBinOp "-" (EVar "j") (EVar "i")) (EVar "charChunk")) (EApp (EVar "WideMore") (EVar "j")) (EApp (EVar "WideDone") (EVar "j"))))))
(DTypeSig false "skipDigits" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "skipDigits" ((PVar "arr") (PVar "i")) (EBlock (DoLet false false (PVar "j") (EApp (EApp (EApp (EVar "skipDigitsUpTo") (EVar "arr")) (EVar "i")) (EVar "charChunk"))) (DoExpr (EIf (EBinOp "==" (EBinOp "-" (EVar "j") (EVar "i")) (EVar "charChunk")) (EApp (EApp (EVar "wideFinish") (EApp (EVar "skipDigitsStep") (EVar "arr"))) (EApp (EVar "WideMore") (EVar "j"))) (EVar "j")))))
(DTypeSig false "skipFrac" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyTuple (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "skipFrac" ((PVar "arr") (PVar "i")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar ".")))) (ETuple (EApp (EApp (EVar "skipDigits") (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "True")) (EIf (EVar "otherwise") (ETuple (EVar "i") (EVar "False")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "skipExpSign" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "skipExpSign" ((PVar "arr") (PVar "i")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (EBinOp "||" (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "-"))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "+"))))) (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EIf (EVar "otherwise") (EVar "i") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "skipExp" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyTuple (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "skipExp" ((PVar "arr") (PVar "i")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EVar "isExpChar") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")))) (ETuple (EApp (EApp (EVar "skipDigits") (EVar "arr")) (EApp (EApp (EVar "skipExpSign") (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EVar "True")) (EIf (EVar "otherwise") (ETuple (EVar "i") (EVar "False")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "isExpChar" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isExpChar" ((PVar "c")) (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar "e"))) (EBinOp "==" (EVar "c") (ELit (LChar "E")))))
(DTypeSig false "subString" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "subString" ((PVar "arr") (PVar "start") (PVar "end")) (EApp (EVar "stringFromChars") (EApp (EApp (EApp (EVar "sliceChars") (EVar "arr")) (EVar "start")) (EVar "end"))))
(DTypeSig false "parseNumber" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Json") (TyCon "Int"))))))
(DFunDef false "parseNumber" ((PVar "arr") (PVar "start")) (EBlock (DoLet false false (PVar "afterSign") (EApp (EApp (EVar "skipSign") (EVar "arr")) (EVar "start"))) (DoLet false false (PVar "afterInt") (EApp (EApp (EVar "skipDigits") (EVar "arr")) (EVar "afterSign"))) (DoLet false false (PVar "fracR") (EApp (EApp (EVar "skipFrac") (EVar "arr")) (EVar "afterInt"))) (DoLet false false (PVar "expR") (EApp (EApp (EVar "skipExp") (EVar "arr")) (EApp (EVar "fst") (EVar "fracR")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "finishNumber") (EVar "arr")) (EVar "start")) (EVar "afterSign")) (EVar "afterInt")) (EApp (EVar "fst") (EVar "fracR"))) (EApp (EVar "fst") (EVar "expR"))) (EBinOp "||" (EApp (EVar "snd") (EVar "fracR")) (EApp (EVar "snd") (EVar "expR")))))))
(DTypeSig false "finishNumber" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Json") (TyCon "Int")))))))))))
(DFunDef false "finishNumber" ((PVar "arr") (PVar "start") (PVar "afterSign") (PVar "afterInt") (PVar "afterFrac") (PVar "end") (PVar "isFloat")) (EIf (EBinOp "==" (EVar "afterInt") (EVar "afterSign")) (EApp (EVar "Err") (ELit (LString "invalid number: no digits"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "afterFrac") (EBinOp "+" (EVar "afterInt") (ELit (LInt 1)))) (EApp (EApp (EVar "hasDot") (EVar "arr")) (EVar "afterInt"))) (EApp (EVar "Err") (ELit (LString "invalid number: no digits after decimal point"))) (EIf (EBinOp "&&" (EBinOp ">" (EBinOp "-" (EVar "afterInt") (EVar "afterSign")) (ELit (LInt 1))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "afterSign")) (EVar "arr")) (ELit (LChar "0")))) (EApp (EVar "Err") (ELit (LString "invalid number: leading zero"))) (EIf (EVar "isFloat") (EApp (EApp (EVar "finishFloat") (EApp (EApp (EApp (EVar "subString") (EVar "arr")) (EVar "start")) (EVar "end"))) (EVar "end")) (EIf (EVar "otherwise") (EApp (EApp (EVar "finishInt") (EApp (EApp (EApp (EVar "subString") (EVar "arr")) (EVar "start")) (EVar "end"))) (EVar "end")) (EApp (EVar "$fallthrough") (ELit LUnit))))))))
(DTypeSig false "hasDot" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "hasDot" ((PVar "arr") (PVar "i")) (EBinOp "&&" (EBinOp "<" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar ".")))))
(DTypeSig false "finishInt" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Json") (TyCon "Int"))))))
(DFunDef false "finishInt" ((PVar "tok") (PVar "end")) (EMatch (EApp (EVar "toInt") (EVar "tok")) (arm (PCon "Some" (PVar "n")) () (EApp (EVar "Ok") (ETuple (EApp (EVar "JInt") (EVar "n")) (EVar "end")))) (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "invalid number"))))))
(DTypeSig false "finishFloat" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Json") (TyCon "Int"))))))
(DFunDef false "finishFloat" ((PVar "tok") (PVar "end")) (EMatch (EApp (EVar "stringToFloat") (EVar "tok")) (arm (PCon "Some" (PVar "f")) () (EApp (EVar "Ok") (ETuple (EApp (EVar "JFloat") (EVar "f")) (EVar "end")))) (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "invalid number"))))))
(DTypeSig false "matchLit" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))))
(DFunDef false "matchLit" ((PVar "arr") (PVar "j") (PVar "litArr") (PVar "k0") (PVar "m")) (ELetGroup ((lgb "go" (clause ((PVar "k")) (EIf (EBinOp ">=" (EVar "k") (EVar "m")) (EVar "True") (EIf (EBinOp ">=" (EBinOp "+" (EVar "j") (EVar "k")) (EApp (EVar "arrayLength") (EVar "arr"))) (EVar "False") (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "j") (EVar "k"))) (EVar "arr")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "k")) (EVar "litArr"))) (EApp (EVar "go") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "False") (EApp (EVar "$fallthrough") (ELit LUnit))))))))) (EApp (EVar "go") (EVar "k0"))))
(DTypeSig false "parseLit" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Json") (TyCon "Int"))))))))
(DFunDef false "parseLit" ((PVar "arr") (PVar "j") (PVar "lit") (PVar "val")) (EBlock (DoLet false false (PVar "litArr") (EApp (EVar "stringToChars") (EVar "lit"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parseLitGo") (EVar "arr")) (EVar "j")) (EVar "litArr")) (EApp (EVar "arrayLength") (EVar "litArr"))) (EVar "lit")) (EVar "val")))))
(DTypeSig false "parseLitGo" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Json") (TyCon "Int"))))))))))
(DFunDef false "parseLitGo" ((PVar "arr") (PVar "j") (PVar "litArr") (PVar "m") (PVar "lit") (PVar "val")) (EIf (EApp (EApp (EApp (EApp (EApp (EVar "matchLit") (EVar "arr")) (EVar "j")) (EVar "litArr")) (ELit (LInt 0))) (EVar "m")) (EApp (EVar "Ok") (ETuple (EVar "val") (EBinOp "+" (EVar "j") (EVar "m")))) (EIf (EVar "otherwise") (EApp (EVar "Err") (EApp (EVar "stringConcat") (EListLit (ELit (LString "invalid literal, expected '")) (EVar "lit") (ELit (LString "'"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "parseArray" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Json") (TyCon "Int")))))))
(DFunDef false "parseArray" ((PVar "arr") (PVar "d") (PVar "i")) (EApp (EApp (EApp (EVar "parseArrayAt") (EVar "arr")) (EVar "d")) (EApp (EApp (EVar "skipWs") (EVar "arr")) (EVar "i"))))
(DTypeSig false "parseArrayAt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Json") (TyCon "Int")))))))
(DFunDef false "parseArrayAt" ((PVar "arr") (PVar "d") (PVar "j")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "j") (EApp (EVar "arrayLength") (EVar "arr"))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "j")) (EVar "arr")) (ELit (LChar "]")))) (EApp (EVar "Ok") (ETuple (EApp (EVar "JArray") (EApp (EVar "arrayFromList") (EListLit))) (EBinOp "+" (EVar "j") (ELit (LInt 1))))) (EIf (EVar "otherwise") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "wideFinish") (EApp (EApp (EVar "parseElemsStep") (EVar "arr")) (EVar "d"))) (EApp (EApp (EApp (EApp (EApp (EVar "parseElems") (EVar "arr")) (EVar "d")) (EVar "j")) (EListLit)) (EApp (EVar "itemChunk") (ELit LUnit))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "xs") (PVar "k")) () (EApp (EVar "Ok") (ETuple (EApp (EVar "JArray") (EApp (EVar "arrayFromList") (EApp (EVar "reverseWide") (EVar "xs")))) (EVar "k"))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "parseElems" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Json")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "WideStep") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Json")))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "Json")) (TyCon "Int"))))))))))
(DFunDef false "parseElems" ((PVar "arr") (PVar "d") (PVar "i") (PVar "acc") (PVar "k")) (EMatch (EApp (EApp (EApp (EVar "parseValue") (EVar "arr")) (EVar "d")) (EVar "i")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "WideDone") (EApp (EVar "Err") (EVar "why")))) (arm (PCon "Ok" (PTuple (PVar "v") (PVar "j"))) () (EApp (EApp (EApp (EApp (EApp (EVar "parseElemsCont") (EVar "arr")) (EVar "d")) (EApp (EApp (EVar "skipWs") (EVar "arr")) (EVar "j"))) (EBinOp "::" (EVar "v") (EVar "acc"))) (EVar "k")))))
(DTypeSig false "parseElemsStep" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Json"))) (TyApp (TyApp (TyCon "WideStep") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Json")))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "Json")) (TyCon "Int"))))))))
(DFunDef false "parseElemsStep" ((PVar "arr") (PVar "d") (PTuple (PVar "i") (PVar "acc"))) (EApp (EApp (EApp (EApp (EApp (EVar "parseElems") (EVar "arr")) (EVar "d")) (EVar "i")) (EVar "acc")) (EApp (EVar "itemChunk") (ELit LUnit))))
(DTypeSig false "parseElemsCont" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Json")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "WideStep") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Json")))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "Json")) (TyCon "Int"))))))))))
(DFunDef false "parseElemsCont" ((PVar "arr") (PVar "d") (PVar "k") (PVar "acc") (PVar "budget")) (EIf (EBinOp ">=" (EVar "k") (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EVar "WideDone") (EApp (EVar "Err") (ELit (LString "unterminated array")))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "k")) (EVar "arr")) (ELit (LChar ","))) (EIf (EBinOp "==" (EVar "budget") (ELit (LInt 0))) (EApp (EVar "WideMore") (ETuple (EBinOp "+" (EVar "k") (ELit (LInt 1))) (EVar "acc"))) (EApp (EApp (EApp (EApp (EApp (EVar "parseElems") (EVar "arr")) (EVar "d")) (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EVar "acc")) (EBinOp "-" (EVar "budget") (ELit (LInt 1))))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "k")) (EVar "arr")) (ELit (LChar "]"))) (EApp (EVar "WideDone") (EApp (EVar "Ok") (ETuple (EVar "acc") (EBinOp "+" (EVar "k") (ELit (LInt 1)))))) (EIf (EVar "otherwise") (EApp (EVar "WideDone") (EApp (EVar "Err") (ELit (LString "expected ',' or ']' in array")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "parseObject" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Json") (TyCon "Int")))))))
(DFunDef false "parseObject" ((PVar "arr") (PVar "d") (PVar "i")) (EApp (EApp (EApp (EVar "parseObjectAt") (EVar "arr")) (EVar "d")) (EApp (EApp (EVar "skipWs") (EVar "arr")) (EVar "i"))))
(DTypeSig false "parseObjectAt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Json") (TyCon "Int")))))))
(DFunDef false "parseObjectAt" ((PVar "arr") (PVar "d") (PVar "j")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "j") (EApp (EVar "arrayLength") (EVar "arr"))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "j")) (EVar "arr")) (ELit (LChar "}")))) (EApp (EVar "Ok") (ETuple (EApp (EVar "JObject") (EApp (EVar "arrayFromList") (EListLit))) (EBinOp "+" (EVar "j") (ELit (LInt 1))))) (EIf (EVar "otherwise") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "wideFinish") (EApp (EApp (EVar "parseMembersStep") (EVar "arr")) (EVar "d"))) (EApp (EApp (EApp (EApp (EApp (EVar "parseMembers") (EVar "arr")) (EVar "d")) (EVar "j")) (EListLit)) (EApp (EVar "itemChunk") (ELit LUnit))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "ms") (PVar "k")) () (EApp (EVar "Ok") (ETuple (EApp (EVar "JObject") (EApp (EVar "arrayFromList") (EApp (EVar "reverseWide") (EVar "ms")))) (EVar "k"))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "parseMembers" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "WideStep") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyCon "Int"))))))))))
(DFunDef false "parseMembers" ((PVar "arr") (PVar "d") (PVar "i") (PVar "acc") (PVar "k")) (EApp (EApp (EApp (EApp (EApp (EVar "parseMemberStart") (EVar "arr")) (EVar "d")) (EApp (EApp (EVar "skipWs") (EVar "arr")) (EVar "i"))) (EVar "acc")) (EVar "k")))
(DTypeSig false "parseMembersStep" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json")))) (TyApp (TyApp (TyCon "WideStep") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyCon "Int"))))))))
(DFunDef false "parseMembersStep" ((PVar "arr") (PVar "d") (PTuple (PVar "i") (PVar "acc"))) (EApp (EApp (EApp (EApp (EApp (EVar "parseMembers") (EVar "arr")) (EVar "d")) (EVar "i")) (EVar "acc")) (EApp (EVar "itemChunk") (ELit LUnit))))
(DTypeSig false "parseMemberStart" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "WideStep") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyCon "Int"))))))))))
(DFunDef false "parseMemberStart" ((PVar "arr") (PVar "d") (PVar "j") (PVar "acc") (PVar "budget")) (EIf (EBinOp ">=" (EVar "j") (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EVar "WideDone") (EApp (EVar "Err") (ELit (LString "unterminated object")))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "j")) (EVar "arr")) (ELit (LChar "\""))) (EMatch (EApp (EApp (EVar "parseStr") (EVar "arr")) (EBinOp "+" (EVar "j") (ELit (LInt 1)))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "WideDone") (EApp (EVar "Err") (EVar "why")))) (arm (PCon "Ok" (PTuple (PVar "key") (PVar "k"))) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parseAfterKey") (EVar "arr")) (EVar "d")) (EApp (EApp (EVar "skipWs") (EVar "arr")) (EVar "k"))) (EVar "key")) (EVar "acc")) (EVar "budget")))) (EIf (EVar "otherwise") (EApp (EVar "WideDone") (EApp (EVar "Err") (ELit (LString "expected string key in object")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "parseAfterKey" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "WideStep") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyCon "Int")))))))))))
(DFunDef false "parseAfterKey" ((PVar "arr") (PVar "d") (PVar "k") (PVar "key") (PVar "acc") (PVar "budget")) (EIf (EBinOp ">=" (EVar "k") (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EVar "WideDone") (EApp (EVar "Err") (ELit (LString "unterminated object")))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "k")) (EVar "arr")) (ELit (LChar ":"))) (EMatch (EApp (EApp (EApp (EVar "parseValue") (EVar "arr")) (EVar "d")) (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "WideDone") (EApp (EVar "Err") (EVar "why")))) (arm (PCon "Ok" (PTuple (PVar "v") (PVar "m"))) () (EApp (EApp (EApp (EApp (EApp (EVar "parseMemberCont") (EVar "arr")) (EVar "d")) (EApp (EApp (EVar "skipWs") (EVar "arr")) (EVar "m"))) (EBinOp "::" (ETuple (EVar "key") (EVar "v")) (EVar "acc"))) (EVar "budget")))) (EIf (EVar "otherwise") (EApp (EVar "WideDone") (EApp (EVar "Err") (ELit (LString "expected ':' after object key")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "parseMemberCont" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "WideStep") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyCon "Int"))))))))))
(DFunDef false "parseMemberCont" ((PVar "arr") (PVar "d") (PVar "m") (PVar "acc") (PVar "budget")) (EIf (EBinOp ">=" (EVar "m") (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EVar "WideDone") (EApp (EVar "Err") (ELit (LString "unterminated object")))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "m")) (EVar "arr")) (ELit (LChar ","))) (EIf (EBinOp "==" (EVar "budget") (ELit (LInt 0))) (EApp (EVar "WideMore") (ETuple (EBinOp "+" (EVar "m") (ELit (LInt 1))) (EVar "acc"))) (EApp (EApp (EApp (EApp (EApp (EVar "parseMembers") (EVar "arr")) (EVar "d")) (EBinOp "+" (EVar "m") (ELit (LInt 1)))) (EVar "acc")) (EBinOp "-" (EVar "budget") (ELit (LInt 1))))) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "m")) (EVar "arr")) (ELit (LChar "}"))) (EApp (EVar "WideDone") (EApp (EVar "Ok") (ETuple (EVar "acc") (EBinOp "+" (EVar "m") (ELit (LInt 1)))))) (EIf (EVar "otherwise") (EApp (EVar "WideDone") (EApp (EVar "Err") (ELit (LString "expected ',' or '}' in object")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "parseValue" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Json") (TyCon "Int")))))))
(DFunDef false "parseValue" ((PVar "arr") (PVar "d") (PVar "i")) (EApp (EApp (EApp (EVar "parseValueAt") (EVar "arr")) (EVar "d")) (EApp (EApp (EVar "skipWs") (EVar "arr")) (EVar "i"))))
(DTypeSig false "parseValueAt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Json") (TyCon "Int")))))))
(DFunDef false "parseValueAt" ((PVar "arr") (PVar "d") (PVar "j")) (EIf (EBinOp ">=" (EVar "j") (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EVar "Err") (ELit (LString "unexpected end of input"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "dispatchValue") (EVar "arr")) (EVar "d")) (EVar "j")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "j")) (EVar "arr"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "dispatchValue" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Char") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Json") (TyCon "Int"))))))))
(DFunDef false "dispatchValue" ((PVar "arr") (PVar "d") (PVar "j") (PVar "c")) (EIf (EBinOp "&&" (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar "{"))) (EBinOp "==" (EVar "c") (ELit (LChar "[")))) (EBinOp ">=" (EVar "d") (EVar "maxNesting"))) (EApp (EVar "Err") (EVar "nestingMessage")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "{"))) (EApp (EApp (EApp (EVar "parseObject") (EVar "arr")) (EBinOp "+" (EVar "d") (ELit (LInt 1)))) (EBinOp "+" (EVar "j") (ELit (LInt 1)))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "["))) (EApp (EApp (EApp (EVar "parseArray") (EVar "arr")) (EBinOp "+" (EVar "d") (ELit (LInt 1)))) (EBinOp "+" (EVar "j") (ELit (LInt 1)))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\""))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "parseStr") (EVar "arr")) (EBinOp "+" (EVar "j") (ELit (LInt 1))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "s") (PVar "k")) () (EApp (EVar "Ok") (ETuple (EApp (EVar "JString") (EVar "s")) (EVar "k"))))))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "t"))) (EApp (EApp (EApp (EApp (EVar "parseLit") (EVar "arr")) (EVar "j")) (ELit (LString "true"))) (EApp (EVar "JBool") (EVar "True"))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "f"))) (EApp (EApp (EApp (EApp (EVar "parseLit") (EVar "arr")) (EVar "j")) (ELit (LString "false"))) (EApp (EVar "JBool") (EVar "False"))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "n"))) (EApp (EApp (EApp (EApp (EVar "parseLit") (EVar "arr")) (EVar "j")) (ELit (LString "null"))) (EVar "JNull")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "-"))) (EApp (EApp (EVar "parseNumber") (EVar "arr")) (EVar "j")) (EIf (EApp (EVar "isDigit") (EVar "c")) (EApp (EApp (EVar "parseNumber") (EVar "arr")) (EVar "j")) (EIf (EVar "otherwise") (EApp (EVar "Err") (EApp (EVar "stringConcat") (EListLit (ELit (LString "unexpected character '")) (EApp (EVar "charToStr") (EVar "c")) (ELit (LString "'"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))))))))
(DTypeSig true "parse" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json"))))
(DFunDef false "parse" ((PVar "s")) (EApp (EVar "parseTop") (EApp (EVar "stringToChars") (EVar "s"))))
(DTypeSig false "parseTop" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json"))))
(DFunDef false "parseTop" ((PVar "arr")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "parseValue") (EVar "arr")) (ELit (LInt 0))) (ELit (LInt 0)))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "v") (PVar "j")) () (EApp (EApp (EApp (EVar "ensureEnd") (EVar "arr")) (EApp (EApp (EVar "skipWs") (EVar "arr")) (EVar "j"))) (EVar "v")))))))
(DTypeSig false "ensureEnd" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Json") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json"))))))
(DFunDef false "ensureEnd" ((PVar "arr") (PVar "j") (PVar "v")) (EIf (EBinOp ">=" (EVar "j") (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EVar "Ok") (EVar "v")) (EIf (EVar "otherwise") (EApp (EVar "Err") (ELit (LString "trailing characters after JSON value"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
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
(DTypeSig false "prettyInto" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Json") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "prettyInto" ((PVar "n") (PVar "level") (PCon "JArray" (PVar "arr")) (PVar "acc")) (EIf (EBinOp "==" (EApp (EVar "arrayLength") (EVar "arr")) (ELit (LInt 0))) (EBinOp "::" (ELit (LString "[]")) (EVar "acc")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "pieces") (EApp (EApp (EApp (EApp (EVar "prettyElems") (EVar "n")) (EBinOp "+" (EVar "level") (ELit (LInt 1)))) (EVar "arr")) (EBinOp "::" (ELit (LString "[")) (EVar "acc")))) (DoExpr (EBinOp "::" (ELit (LString "]")) (EBinOp "::" (EApp (EApp (EVar "newlineAt") (EVar "n")) (EVar "level")) (EVar "pieces"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "prettyInto" ((PVar "n") (PVar "level") (PCon "JObject" (PVar "pairs")) (PVar "acc")) (EIf (EBinOp "==" (EApp (EVar "arrayLength") (EVar "pairs")) (ELit (LInt 0))) (EBinOp "::" (ELit (LString "{}")) (EVar "acc")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "pieces") (EApp (EApp (EApp (EApp (EVar "prettyMembers") (EVar "n")) (EBinOp "+" (EVar "level") (ELit (LInt 1)))) (EVar "pairs")) (EBinOp "::" (ELit (LString "{")) (EVar "acc")))) (DoExpr (EBinOp "::" (ELit (LString "}")) (EBinOp "::" (EApp (EApp (EVar "newlineAt") (EVar "n")) (EVar "level")) (EVar "pieces"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "prettyInto" (PWild PWild (PVar "j") (PVar "acc")) (EApp (EApp (EVar "stringifyInto") (EVar "j")) (EVar "acc")))
(DTypeSig false "prettyElems" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyCon "Json")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "prettyElems" ((PVar "n") (PVar "level") (PVar "arr") (PVar "acc0")) (ELetGroup ((lgb "step" (clause ((PTuple (PVar "i") (PVar "acc"))) (EApp (EApp (EApp (EVar "go") (EVar "i")) (EVar "acc")) (EApp (EVar "itemChunk") (ELit LUnit))))) (lgb "go" (clause ((PVar "i") (PVar "acc") (PVar "k")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EVar "WideDone") (EVar "acc")) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 0))) (EApp (EVar "WideMore") (ETuple (EVar "i") (EVar "acc"))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "sep") (EIf (EBinOp "==" (EVar "i") (ELit (LInt 0))) (EVar "acc") (EBinOp "::" (ELit (LString ",")) (EVar "acc")))) (DoExpr (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EApp (EApp (EApp (EVar "prettyInto") (EVar "n")) (EVar "level")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (EBinOp "::" (EApp (EApp (EVar "newlineAt") (EVar "n")) (EVar "level")) (EVar "sep")))) (EBinOp "-" (EVar "k") (ELit (LInt 1)))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EApp (EVar "wideFinish") (EVar "step")) (EApp (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "acc0")) (EApp (EVar "itemChunk") (ELit LUnit))))))
(DTypeSig false "prettyMembers" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyTuple (TyCon "String") (TyCon "Json"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "prettyMembers" ((PVar "n") (PVar "level") (PVar "pairs") (PVar "acc0")) (ELetGroup ((lgb "step" (clause ((PTuple (PVar "i") (PVar "acc"))) (EApp (EApp (EApp (EVar "go") (EVar "i")) (EVar "acc")) (EApp (EVar "itemChunk") (ELit LUnit))))) (lgb "go" (clause ((PVar "i") (PVar "acc") (PVar "k")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "pairs"))) (EApp (EVar "WideDone") (EVar "acc")) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 0))) (EApp (EVar "WideMore") (ETuple (EVar "i") (EVar "acc"))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "p") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "pairs"))) (DoLet false false (PVar "sep") (EIf (EBinOp "==" (EVar "i") (ELit (LInt 0))) (EVar "acc") (EBinOp "::" (ELit (LString ",")) (EVar "acc")))) (DoLet false false (PVar "keyed") (EBinOp "::" (ELit (LString ": ")) (EBinOp "::" (EApp (EVar "escapeString") (EApp (EVar "fst") (EVar "p"))) (EBinOp "::" (EApp (EApp (EVar "newlineAt") (EVar "n")) (EVar "level")) (EVar "sep"))))) (DoExpr (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EApp (EApp (EApp (EVar "prettyInto") (EVar "n")) (EVar "level")) (EApp (EVar "snd") (EVar "p"))) (EVar "keyed"))) (EBinOp "-" (EVar "k") (ELit (LInt 1)))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EApp (EVar "wideFinish") (EVar "step")) (EApp (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "acc0")) (EApp (EVar "itemChunk") (ELit LUnit))))))
(DTypeSig true "pretty" (TyFun (TyCon "Int") (TyFun (TyCon "Json") (TyCon "String"))))
(DFunDef false "pretty" ((PVar "n") (PVar "j")) (EApp (EVar "stringConcat") (EApp (EVar "reverseWide") (EApp (EApp (EApp (EApp (EVar "prettyInto") (EApp (EApp (EMethodRef "max") (ELit (LInt 0))) (EVar "n"))) (ELit (LInt 0))) (EVar "j")) (EListLit)))))
(DTypeSig false "lineEndUpTo" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "lineEndUpTo" ((PVar "arr") (PVar "i") (PVar "k")) (EIf (EBinOp "||" (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (ELit (LChar "\n")))) (EVar "i") (EIf (EBinOp "==" (EVar "k") (ELit (LInt 0))) (EVar "i") (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "lineEndUpTo") (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "lineEndStep" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "WideStep") (TyCon "Int")) (TyCon "Int")))))
(DFunDef false "lineEndStep" ((PVar "arr") (PVar "i")) (EBlock (DoLet false false (PVar "j") (EApp (EApp (EApp (EVar "lineEndUpTo") (EVar "arr")) (EVar "i")) (EVar "charChunk"))) (DoExpr (EIf (EBinOp "==" (EBinOp "-" (EVar "j") (EVar "i")) (EVar "charChunk")) (EApp (EVar "WideMore") (EVar "j")) (EApp (EVar "WideDone") (EVar "j"))))))
(DTypeSig false "lineEnd" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "lineEnd" ((PVar "arr") (PVar "i")) (EBlock (DoLet false false (PVar "j") (EApp (EApp (EApp (EVar "lineEndUpTo") (EVar "arr")) (EVar "i")) (EVar "charChunk"))) (DoExpr (EIf (EBinOp "==" (EBinOp "-" (EVar "j") (EVar "i")) (EVar "charChunk")) (EApp (EApp (EVar "wideFinish") (EApp (EVar "lineEndStep") (EVar "arr"))) (EApp (EVar "WideMore") (EVar "j"))) (EVar "j")))))
(DTypeSig false "blankBetween" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "blankBetween" ((PVar "arr") (PVar "i") (PVar "e")) (EBinOp ">=" (EApp (EApp (EApp (EVar "skipWsLimit") (EVar "arr")) (EVar "i")) (EVar "e")) (EVar "e")))
(DTypeSig false "parseLinesGo" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json"))) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "WideStep") (TyTuple (TyCon "Int") (TyCon "Int") (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json"))))) (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json"))))))))))
(DFunDef false "parseLinesGo" ((PVar "arr") (PVar "start") (PVar "lineNo") (PVar "acc") (PVar "k")) (EIf (EBinOp ">" (EVar "start") (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EVar "WideDone") (EVar "acc")) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 0))) (EApp (EVar "WideMore") (ETuple (EVar "start") (EVar "lineNo") (EVar "acc"))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "e") (EApp (EApp (EVar "lineEnd") (EVar "arr")) (EVar "start"))) (DoLet false false (PVar "next") (EApp (EApp (EApp (EVar "parseLinesGo") (EVar "arr")) (EBinOp "+" (EVar "e") (ELit (LInt 1)))) (EBinOp "+" (EVar "lineNo") (ELit (LInt 1))))) (DoExpr (EIf (EApp (EApp (EApp (EVar "blankBetween") (EVar "arr")) (EVar "start")) (EVar "e")) (EApp (EApp (EVar "next") (EVar "acc")) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EApp (EApp (EVar "next") (EBinOp "::" (EApp (EApp (EVar "lineResult") (EVar "lineNo")) (EApp (EVar "parseTop") (EApp (EApp (EApp (EVar "sliceChars") (EVar "arr")) (EVar "start")) (EVar "e")))) (EVar "acc"))) (EBinOp "-" (EVar "k") (ELit (LInt 1))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "parseLinesStep" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json")))) (TyApp (TyApp (TyCon "WideStep") (TyTuple (TyCon "Int") (TyCon "Int") (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json"))))) (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json")))))))
(DFunDef false "parseLinesStep" ((PVar "arr") (PTuple (PVar "start") (PVar "lineNo") (PVar "acc"))) (EApp (EApp (EApp (EApp (EApp (EVar "parseLinesGo") (EVar "arr")) (EVar "start")) (EVar "lineNo")) (EVar "acc")) (EApp (EVar "itemChunk") (ELit LUnit))))
(DTypeSig false "sliceChars" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Array") (TyCon "Char"))))))
(DFunDef false "sliceChars" ((PVar "arr") (PVar "start") (PVar "end")) (EApp (EApp (EVar "arrayMakeWith") (EBinOp "-" (EVar "end") (EVar "start"))) (ELam ((PVar "k")) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "start") (EVar "k"))) (EVar "arr")))))
(DTypeSig false "lineResult" (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json")) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json")))))
(DFunDef false "lineResult" (PWild (PCon "Ok" (PVar "j"))) (EApp (EVar "Ok") (EVar "j")))
(DFunDef false "lineResult" ((PVar "lineNo") (PCon "Err" (PVar "e"))) (EApp (EVar "Err") (EApp (EVar "stringConcat") (EListLit (ELit (LString "line ")) (EApp (EVar "intToString") (EVar "lineNo")) (ELit (LString ": ")) (EVar "e")))))
(DTypeSig true "parseLines" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Json")))))
(DFunDef false "parseLines" ((PVar "s")) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "stringToChars") (EVar "s"))) (DoExpr (EApp (EVar "reverseWide") (EApp (EApp (EVar "wideFinish") (EApp (EVar "parseLinesStep") (EVar "arr"))) (EApp (EApp (EApp (EApp (EApp (EVar "parseLinesGo") (EVar "arr")) (ELit (LInt 0))) (ELit (LInt 1))) (EListLit)) (EApp (EVar "itemChunk") (ELit LUnit))))))))
(DTypeSig true "stringifyLines" (TyFun (TyApp (TyCon "List") (TyCon "Json")) (TyCon "String")))
(DFunDef false "stringifyLines" ((PVar "js")) (EApp (EVar "stringConcat") (EApp (EVar "reverseWide") (EApp (EApp (EVar "wideFinish") (EVar "stringifyLinesStep")) (EApp (EApp (EApp (EVar "stringifyLinesGo") (EVar "js")) (EListLit)) (EApp (EVar "itemChunk") (ELit LUnit)))))))
(DTypeSig false "stringifyLinesStep" (TyFun (TyTuple (TyApp (TyCon "List") (TyCon "Json")) (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyApp (TyCon "WideStep") (TyTuple (TyApp (TyCon "List") (TyCon "Json")) (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "stringifyLinesStep" ((PTuple (PVar "js") (PVar "acc"))) (EApp (EApp (EApp (EVar "stringifyLinesGo") (EVar "js")) (EVar "acc")) (EApp (EVar "itemChunk") (ELit LUnit))))
(DTypeSig false "stringifyLinesGo" (TyFun (TyApp (TyCon "List") (TyCon "Json")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "WideStep") (TyTuple (TyApp (TyCon "List") (TyCon "Json")) (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "stringifyLinesGo" ((PVar "js") (PVar "acc") (PVar "k")) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 0))) (EApp (EVar "WideMore") (ETuple (EVar "js") (EVar "acc"))) (EIf (EVar "otherwise") (EMatch (EVar "js") (arm (PList) () (EApp (EVar "WideDone") (EVar "acc"))) (arm (PCons (PVar "j") (PVar "rest")) () (EApp (EApp (EApp (EVar "stringifyLinesGo") (EVar "rest")) (EBinOp "::" (ELit (LString "\n")) (EBinOp "::" (EApp (EVar "stringify") (EVar "j")) (EVar "acc")))) (EBinOp "-" (EVar "k") (ELit (LInt 1)))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "arrEqJson" (TyFun (TyApp (TyCon "Array") (TyCon "Json")) (TyFun (TyApp (TyCon "Array") (TyCon "Json")) (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "arrEqJson" ((PVar "a") (PVar "b") (PVar "i0")) (ELetGroup ((lgb "step" (clause ((PVar "i")) (EApp (EApp (EVar "go") (EVar "i")) (EApp (EVar "itemChunk") (ELit LUnit))))) (lgb "go" (clause ((PVar "i") (PVar "k")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "a"))) (EApp (EVar "WideDone") (EVar "True")) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 0))) (EApp (EVar "WideMore") (EVar "i")) (EIf (EApp (EApp (EMethodRef "eq") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "a"))) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "b"))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EApp (EVar "WideDone") (EVar "False")) (EApp (EVar "$fallthrough") (ELit LUnit))))))))) (EApp (EApp (EVar "wideFinish") (EVar "step")) (EApp (EApp (EVar "go") (EVar "i0")) (EApp (EVar "itemChunk") (ELit LUnit))))))
(DTypeSig false "objEqJson" (TyFun (TyApp (TyCon "Array") (TyTuple (TyCon "String") (TyCon "Json"))) (TyFun (TyApp (TyCon "Array") (TyTuple (TyCon "String") (TyCon "Json"))) (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "objEqJson" ((PVar "a") (PVar "b") (PVar "i0")) (ELetGroup ((lgb "step" (clause ((PVar "i")) (EApp (EApp (EVar "go") (EVar "i")) (EApp (EVar "itemChunk") (ELit LUnit))))) (lgb "go" (clause ((PVar "i") (PVar "k")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "a"))) (EApp (EVar "WideDone") (EVar "True")) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 0))) (EApp (EVar "WideMore") (EVar "i")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "pa") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "a"))) (DoLet false false (PVar "pb") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "b"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "==" (EApp (EVar "fst") (EVar "pa")) (EApp (EVar "fst") (EVar "pb"))) (EApp (EApp (EMethodRef "eq") (EApp (EVar "snd") (EVar "pa"))) (EApp (EVar "snd") (EVar "pb")))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EApp (EVar "WideDone") (EVar "False"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EApp (EVar "wideFinish") (EVar "step")) (EApp (EApp (EVar "go") (EVar "i0")) (EApp (EVar "itemChunk") (ELit LUnit))))))
(DImpl true "Eq" ((TyCon "Json")) () ((im "eq" ((PCon "JNull") (PCon "JNull")) (EVar "True")) (im "eq" ((PCon "JBool" (PVar "a")) (PCon "JBool" (PVar "b"))) (EBinOp "==" (EVar "a") (EVar "b"))) (im "eq" ((PCon "JInt" (PVar "a")) (PCon "JInt" (PVar "b"))) (EBinOp "==" (EVar "a") (EVar "b"))) (im "eq" ((PCon "JFloat" (PVar "a")) (PCon "JFloat" (PVar "b"))) (EBinOp "==" (EVar "a") (EVar "b"))) (im "eq" ((PCon "JString" (PVar "a")) (PCon "JString" (PVar "b"))) (EBinOp "==" (EVar "a") (EVar "b"))) (im "eq" ((PCon "JArray" (PVar "a")) (PCon "JArray" (PVar "b"))) (EBinOp "&&" (EBinOp "==" (EApp (EVar "arrayLength") (EVar "a")) (EApp (EVar "arrayLength") (EVar "b"))) (EApp (EApp (EApp (EVar "arrEqJson") (EVar "a")) (EVar "b")) (ELit (LInt 0))))) (im "eq" ((PCon "JObject" (PVar "a")) (PCon "JObject" (PVar "b"))) (EBinOp "&&" (EBinOp "==" (EApp (EVar "arrayLength") (EVar "a")) (EApp (EVar "arrayLength") (EVar "b"))) (EApp (EApp (EApp (EVar "objEqJson") (EVar "a")) (EVar "b")) (ELit (LInt 0))))) (im "eq" (PWild PWild) (EVar "False"))))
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
