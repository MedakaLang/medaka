# META
source_lines=1406
stages=DESUGAR,MARK
# SOURCE
{- | Operations on `String` and `Char`.

   A string is an immutable sequence of Unicode codepoints, and a `Char` is
   one codepoint. Positions and lengths count codepoints, not bytes and not
   grapheme clusters. Character classification and case mapping are ASCII
   only: a non-ASCII character is never a letter, digit, or space to these
   functions, and passes through `toUpper` and `toLower` unchanged.

   `length s` counts codepoints; `byteLength` counts UTF-8 bytes.
   Use `s == ""` to test whether a string is empty.
   `intToString` renders an integer. -}

-- Performance posture: under the hood this module favors what the machine
-- likes, a contiguous `Array Char` with O(1) indexing and the direct string
-- externs (`stringSlice`/`stringConcat`/`stringCompare`/`stringLength`), over
-- a `List Char` of cons cells.  Three tiers, fastest first:
--   1. operate on the String directly (no char materialization): `take`/`drop`/
--      `sliceClamped`, `concat`/`join`/`repeat`, `trim*` (probe the ends one
--      character at a time, then one slice), and the host byte-level externs
--      (`stringStartsWith`/`stringEndsWith`, `stringIndexOf`/`stringLastIndexOf`/
--      `stringCountOccurrences`, `stringReverse`, `stringToInt`,
--      `stringByteLength`, `stringJoin`), with `contains`/`replace*` derived
--      from them;
--   2. decode once to `Array Char`, scan by index, rebuild via `stringFromChars`
--      or carve out `stringSlice`s: `words`, `split`/`lines`, `capitalize`;
--   3. `List Char` is avoided internally.
--
-- The collection functions (`split`/`words`/`lines`/`concat`/`join`/`unlines`/
-- `unwords`) are `List`-typed; `toChars` is the one `Array` function.  No
-- List/Array duals: `arrayFromList` and `array.toList` convert in one call.

import core.{Ordering(..), Option}

-- `Debug String`/`Debug Char` and the other primitive instances live in the
-- prelude (`core.mdk`), so they resolve without importing `string`.

-- # Characters

{- | Whether `c` is an ASCII decimal digit, `'0'` to `'9'`.

   > isDigit '7'
   True
   > isDigit 'x'
   False -}
export
isDigit : Char -> Bool
isDigit c = charCode c >= 48 && charCode c <= 57

-- | Whether `c` is an ASCII letter.
export
isAlpha : Char -> Bool
isAlpha c = charIsAlpha c

-- | Whether `c` is an ASCII letter or digit.
export
isAlphaNum : Char -> Bool
isAlphaNum c = charIsAlpha c || isDigit c

{- | Whether `c` is whitespace, as Python counts it.

   The set has 29 members: the ASCII spaces (tab through carriage return and
   the space itself), the ASCII separators 28 through 31, the next-line
   control U+0085, the no-break space, the Unicode space separators and the
   line and paragraph separators.

   > isSpace '\u{00A0}'
   True -}
export
isSpace : Char -> Bool
isSpace c =
  let k = charCode c
  if k < 128 then
    k >= 9 && k <= 13 || k >= 28 && k <= 32
  else
    k == 133
      || k == 160
      || k == 5760
      || k >= 8192 && k <= 8202
      || k == 8232
      || k == 8233
      || k == 8239
      || k == 8287
      || k == 12288

-- | Whether `c` is an ASCII uppercase letter.
export
isUpper : Char -> Bool
isUpper c = charIsUpper c

-- | Whether `c` is an ASCII lowercase letter.
export
isLower : Char -> Bool
isLower c = charIsLower c

-- | Whether `c` is ASCII punctuation.
export
isPunct : Char -> Bool
isPunct c = charIsPunct c

{- | The value of a hexadecimal digit: `'0'` to `'9'` give `0` to `9`, and
   `'a'` to `'f'` or `'A'` to `'F'` give `10` to `15`. `None` for any other
   character.

   > fromDigit '7'
   Some 7
   > fromDigit 'f'
   Some 15 -}
export
fromDigit : Char -> Option Int
fromDigit c = digitValueIn 16 (charCode c)

-- > fromDigit 'z'
-- None

{- | The lowercase hexadecimal digit for a value from `0` to `15`, or `None`
   outside that range. The inverse of `fromDigit`.

   > toDigit 7
   Some '7'
   > toDigit 12
   Some 'c' -}
export
toDigit : Int -> Option Char
toDigit n
  | n >= 0 && n <= 9 = charFromCode (n + 48)
  | n >= 10 && n <= 15 = charFromCode (n + 87)
  | otherwise = None

-- > toDigit 42
-- None

-- # Conversion

-- | A string holding one character.
export
fromChar : Char -> String
fromChar c = charToStr c

{- | The codepoints of a string, as an array.

   `array.toList` turns the result into a `List Char` when one is needed.

   > arrayLength (toChars "héllo→")
   6 -}
export
toChars : String -> Array Char
toChars s = stringToChars s

{- | A string built from a list of characters.

   For an `Array Char`, such as the result of `toChars`, use
   `stringFromChars`.

   > fromChars ['h', 'i']
   "hi" -}
export
fromChars : List Char -> String
fromChars cs = stringFromChars (arrayFromList cs)

{- | The UTF-8 encoding of a string, one byte (`0` to `255`) per element.

   A codepoint outside ASCII contributes several bytes; `toChars` gives the
   codepoints instead.

   > arrayLength (toUtf8 "héllo")
   6 -}
export
toUtf8 : String -> Array Int
toUtf8 s = stringToUtf8Bytes s

{- | The string encoded by an array of UTF-8 bytes.

   Only the low eight bits of each element are used. Each ill-formed sequence
   (a stray continuation byte, a truncated sequence, an overlong form, a
   surrogate, anything above U+10FFFF) becomes one U+FFFD replacement
   character per maximal subpart, as `bytes.decodeUtf8Lossy` does, so
   `fromUtf8 (toUtf8 s)` is `s` for every string, but `toUtf8 (fromUtf8 bytes)`
   is `bytes` only when `bytes` is valid UTF-8. Keep bytes that are not text in
   a `bytes.Bytes`.

   > fromUtf8 (toUtf8 "héllo→")
   "héllo→" -}
export
fromUtf8 : Array Int -> String
fromUtf8 bytes = stringFromUtf8Bytes bytes

{- | The number of Unicode codepoints in `s`.

   > length "héllo"
   5
   > length ""
   0 -}
export
length : String -> Int
length s = stringLength s

{- | The number of bytes in the string's UTF-8 encoding, an alias of
   `utf8ByteLength`.

   > byteLength "héllo"
   6 -}
export
byteLength : String -> Int
byteLength s = utf8ByteLength s

{- | The number of bytes in the string's UTF-8 encoding.

   At least the codepoint count, and larger when the string has non-ASCII
   characters.

   > utf8ByteLength "héllo"
   6 -}
export
utf8ByteLength : String -> Int
utf8ByteLength s = stringByteLength s

{- | The integer written in decimal in `s`, with an optional leading `-` or
   `+`.

   `None` when `s` is empty, contains any other character, or names a value
   outside the `Int` range.

   > toInt "42"
   Some 42
   > toInt "12x"
   None -}
export
toInt : String -> Option Int
toInt s = stringToInt s

-- > toInt "-7"
-- Some (-7)
-- > toInt "4611686018427387903"
-- Some 4611686018427387903
-- > toInt "4611686018427387904"
-- None
-- > toInt "-4611686018427387904"
-- Some (-4611686018427387904)
-- > toInt "-4611686018427387905"
-- None
-- > toInt "99999999999999999999"
-- None

{- | `n` written in `radix`, the radix first.

   The digits are 0 to 9 then the lowercase letters a to z, with a leading `-`
   for a negative `n` and no prefix. `None` when `radix` is outside 2 to 36. The
   most negative `Int` renders correctly.

   > fromIntRadix 16 255
   Some "ff"
   > fromIntRadix 2 (-5)
   Some "-101" -}
export
fromIntRadix : Int -> Int -> Option String
fromIntRadix radix n =
  if radix < 2 || radix > 36 then
    None
  else
    let body = radixDigitsFrom radix (if n > 0 then 0 - n else n) ""
    Some (if n < 0 then "-" ++ body else body)

-- > fromIntRadix 36 35
-- Some "z"
-- > fromIntRadix 10 0
-- Some "0"
-- > fromIntRadix 37 5
-- None

-- Renders the non-positive `m` by peeling the least significant digit with
-- truncating division. Working below zero is what lets the most negative `Int`
-- through, since negating it overflows.
radixDigitsFrom : Int -> Int -> String -> String
radixDigitsFrom radix m acc =
  let d = 0 - m % radix
  let acc2 = stringSlice d (d + 1) "0123456789abcdefghijklmnopqrstuvwxyz" ++ acc
  let q = m / radix
  if q == 0 then acc2 else radixDigitsFrom radix q acc2

{- | The integer written in `s` in `radix`, the radix first.

   Letters are read in either case, and one leading `-` is allowed. Leading
   zeros are fine. `None` for a radix outside 2 to 36, an empty string, a lone
   `-`, a `+`, a prefix such as `0x`, an underscore, whitespace, a digit
   outside the radix, or a value outside the `Int` range; the text of the
   smallest and the largest `Int` is accepted.

   > toIntRadix 16 "FF"
   Some 255
   > toIntRadix 2 "12"
   None -}
export
toIntRadix : Int -> String -> Option Int
toIntRadix radix s =
  let n = stringByteLength s
  if radix < 2 || radix > 36 || n == 0 then
    None
  else
    let negative = stringCodepointAtByte s 0 / 8 == 45
    let start = if negative then 1 else 0
    if start >= n then
      None
    else do
      acc <- radixAccumulate radix s start n
      if negative then
        Some acc
      else if acc == intMinBound then
        None
      else
        Some (0 - acc)

-- > toIntRadix 16 "ff"
-- Some 255
-- > toIntRadix 10 "-0"
-- Some 0
-- > toIntRadix 10 "007"
-- Some 7
-- > toIntRadix 10 "+1"
-- None
-- > toIntRadix 16 "0x1f"
-- None
-- > toIntRadix 16 "g"
-- None
-- > toIntRadix 10 "4611686018427387903"
-- Some 4611686018427387903
-- > toIntRadix 10 "4611686018427387904"
-- None
-- > toIntRadix 10 "-4611686018427387904"
-- Some (-4611686018427387904)
-- > toIntRadix 10 "-4611686018427387905"
-- None

-- Accumulates the digits as a negative number, so the text of the smallest
-- `Int` fits. `acc * radix - d >= intMinBound` holds exactly when
-- `acc >= (intMinBound + d) / radix`, and testing that first means no
-- intermediate overflows.
radixAccumulate : Int -> String -> Int -> Int -> Option Int
radixAccumulate radix s start n = go start 0
  where
    go i acc
      | i >= n = Some acc
      | otherwise = match digitValueIn radix (stringCodepointAtByte s i / 8)
        Some d =>
          if acc < (intMinBound + d) / radix then
            None
          else
            go (i + 1) (acc * radix - d)
        None => None

-- The value of the ASCII code as a digit in `base` (at most 36), or `None` when
-- the code is not a digit of that base.
digitValueIn : Int -> Int -> Option Int
digitValueIn base c
  | c >= 48 && c <= 57 && c - 48 < base = Some (c - 48)
  | c >= 97 && c <= 122 && c - 87 < base = Some (c - 87)
  | c >= 65 && c <= 90 && c - 55 < base = Some (c - 55)
  | otherwise = None

{- | The floating-point number written in `s`, or `None` when `s` is not
   one.

   > toFloat "3.5"
   Some 3.5
   > toFloat "nope"
   None -}
export
toFloat : String -> Option Float
toFloat s = stringToFloat s

{- | `x` written with `digits` places after the decimal point, the digit count
   first.

   The text is rounded from the exact binary value of `x`, not from its
   shortest decimal form, and an exact tie goes to the even digit, as in C
   and Python. A negative `digits` counts as `0` and one above `100` as `100`.
   `NaN` and the infinities print as `floatToString` prints them, and a
   negative value that rounds to zero keeps its `-`.

   > toFixed 2 12.3456
   "12.35"
   > toFixed 2 2.675
   "2.67"
   > toFixed 0 2.5
   "2"
   > toFixed (-3) 7.5
   "8" -}
export
toFixed : Int -> Float -> String
toFixed digits x = floatToFixed (max 0 (min 100 digits)) x

{- | `n` written in decimal, with a comma before each group of three digits.

   The groups count from the last digit, and a leading minus sign stays in
   front. An `n` of magnitude below `1000` is written unchanged. The grouping
   works on the written digits, so the most negative `Int` groups correctly.

   > groupThousands 1234567
   "1,234,567"
   > groupThousands (-1234)
   "-1,234" -}
export
groupThousands : Int -> String
groupThousands n = groupSigned (intToString n)

-- > groupThousands 0
-- "0"
-- > groupThousands 999
-- "999"
-- > groupThousands 1000
-- "1,000"
-- > groupThousands (-1000)
-- "-1,000"
-- > groupThousands intMaxBound
-- "4,611,686,018,427,387,903"
-- > groupThousands intMinBound
-- "-4,611,686,018,427,387,904"

-- Splits off a leading minus sign, which the grouping leaves in front.
groupSigned : String -> String
groupSigned s
  | startsWith "-" s = "-" ++ groupDigits (stringSlice 1 (stringLength s) s)
  | otherwise = groupDigits s

-- Inserts a comma before each group of three digits, counting from the right.
groupDigits : String -> String
groupDigits s =
  let n = stringLength s
  if n <= 3 then
    s
  else
    "\{groupDigits (stringSlice 0 (n - 3) s)},\{stringSlice (n - 3) n s}"

-- # Searching

{- | Whether `s` begins with `prefix`.

   > startsWith "he" "hello"
   True
   > startsWith "lo" "hello"
   False -}
export
startsWith : String -> String -> Bool
startsWith prefix s = stringStartsWith prefix s

{- | Whether `s` ends with `suffix`.

   > endsWith "lo" "hello"
   True -}
export
endsWith : String -> String -> Bool
endsWith suffix s = stringEndsWith suffix s

{- | `s` without its leading `prefix`, or `None` when `s` does not begin
   with it.

   Unlike `drop`, the result says whether the prefix was there.

   > stripPrefix "he" "hello"
   Some "llo"
   > stripPrefix "xy" "hello"
   None -}
export
stripPrefix : String -> String -> Option String
stripPrefix prefix s =
  if startsWith prefix s then
    Some (stringSlice (stringLength prefix) (stringLength s) s)
  else
    None

-- > stripPrefix "" "hi"
-- Some "hi"
-- > stripPrefix "hello" "hello"
-- Some ""

{- | `s` without its trailing `suffix`, or `None` when `s` does not end with
   it.

   > stripSuffix "lo" "hello"
   Some "hel"
   > stripSuffix "xy" "hello"
   None -}
export
stripSuffix : String -> String -> Option String
stripSuffix suffix s =
  if endsWith suffix s then
    Some (stringSlice 0 (stringLength s - stringLength suffix) s)
  else
    None

-- > stripSuffix "" "hi"
-- Some "hi"

{- | Whether `needle` occurs anywhere in `haystack`.

   The empty string occurs in every string.

   > contains "ell" "hello"
   True
   > contains "xyz" "hello"
   False -}
export
contains : String -> String -> Bool
contains needle haystack = isSome (indexOf needle haystack)

{- | The position of the first occurrence of `needle` in `haystack`, or
   `None`.

   > indexOf "lo" "hello"
   Some 3
   > indexOf "z" "hello"
   None -}
export
indexOf : String -> String -> Option Int
indexOf needle haystack = stringIndexOf needle haystack

{- | The position of the last occurrence of `needle` in `haystack`, or
   `None`.

   Occurrences may overlap. An empty needle is found at the end of the
   string.

   > lastIndexOf "l" "hello"
   Some 3
   > lastIndexOf "z" "hello"
   None -}
export
lastIndexOf : String -> String -> Option Int
lastIndexOf needle haystack = stringLastIndexOf needle haystack

{- | The number of non-overlapping occurrences of `needle` in `haystack`.

   `0` for an empty needle.

   > countOccurrences "l" "hello"
   2
   > countOccurrences "ll" "lllll"
   2 -}
export
countOccurrences : String -> String -> Int
countOccurrences needle haystack = stringCountOccurrences needle haystack

-- # Building

{- | `pre` followed by `s`.

   > prepend "un" "do"
   "undo" -}
export
prepend : String -> String -> String
prepend pre s = pre ++ s

{- | The strings joined end to end.

   > concat ["a", "bc", "d"]
   "abcd" -}
export
concat : List String -> String
concat parts = stringConcat parts

{- | The strings joined with `sep` between each adjacent pair.

   > join ", " ["a", "b", "c"]
   "a, b, c" -}
export
join : String -> List String -> String
join sep parts = stringJoin sep parts

{- | `s` repeated `n` times.

   Empty when `n <= 0`. Safe for large `n`: the call depth grows with
   `log n`, not `n`.

   > repeat 3 "ab"
   "ababab" -}
export
repeat : Int -> String -> String
repeat n s = repeatDbl n s

-- > repeat 0 "ab"
-- ""
-- > repeat (0 - 1) "ab"
-- ""
-- > stringLength (repeat 30000 "x")
-- 30000

-- `k <= 0` bottoms out at `""`; otherwise halve `k`, double the halved
-- result, and append one more `s` when `k` is odd.  `k / 2` shrinks the
-- argument geometrically, so the call chain is `O(log k)` deep; a linear
-- version hit the evaluator's call-depth cap around n ≈ 25000.
repeatDbl : Int -> String -> String
repeatDbl k s =
  if k <= 0 then
    ""
  else
    let h = repeatDbl (k / 2) s
    if isEven k then h ++ h else h ++ h ++ s

-- # Transformation

{- | The string with its characters in reverse order.

   > reverse "abc"
   "cba" -}
export
reverse : String -> String
reverse s = stringReverse s

{- | The string without its leading whitespace.

   > trimLeft "  hi  "
   "hi  " -}
export
trimLeft : String -> String
trimLeft s =
  let n = stringLength s
  stringSlice (firstNonSpaceStr isSpace s 0 n) n s

{- | The string without its trailing whitespace.

   > trimRight "  hi  "
   "  hi" -}
export
trimRight : String -> String
trimRight s =
  stringSlice 0 (lastNonSpaceStr isSpace s (stringLength s - 1) 0 + 1) s

{- | The string without leading or trailing whitespace.

   > trim "  hi  "
   "hi"

   > trim "\u{00A0}hi\u{3000}"
   "hi" -}
export
trim : String -> String
trim s =
  let n = stringLength s
  let lo = firstNonSpaceStr isSpace s 0 n
  stringSlice lo (lastNonSpaceStr isSpace s (n - 1) lo + 1) s

{- | The string without leading or trailing ASCII whitespace: code points
   9 to 13 and 32, and no others.

   Use it for a machine format whose grammar defines ASCII whitespace, not
   text: TOML keys and table headers, HTTP header values, SQL number text.
   A no-break space and the separators 28 to 31 are data there, so `trim`,
   which strips them, is wrong for those formats.

   > trimAscii "\t x \r\n"
   "x"

   > map charCode (toList (toChars (trimAscii "\u{00A0}x")))
   [160, 120] -}
export
trimAscii : String -> String
trimAscii s =
  let n = stringLength s
  let lo = firstNonSpaceStr charIsSpace s 0 n
  stringSlice lo (lastNonSpaceStr charIsSpace s (n - 1) lo + 1) s

-- Only the characters at the ends are inspected, so trimming costs the
-- length of the surrounding whitespace, not of the string.
charAtStr : String -> Int -> Char
charAtStr s i = arrayGetUnsafe 0 (toChars (stringSlice i (i + 1) s))

-- The first index in [i, n) whose character is not `blank`, or n.
firstNonSpaceStr : (Char -> Bool) -> String -> Int -> Int -> Int
firstNonSpaceStr blank s i0 n = go i0
  where
    go i
      | i >= n = n
      -- Bound: one string probed one position at a time over its whitespace run; linear on the native runtime (the one-entry cursor cache resumes the codepoint walk) and quadratic on WasmGC for a long run beside non-ASCII text.
      -- lint-disable-next-line rule-reslice-in-loop
      | blank (charAtStr s i) = go (i + 1)
      | otherwise = i

-- The last index in [lo, i] whose character is not `blank`, or lo - 1 when
-- there is none. Callers pass lo = 0 for a whole string, or a lo that is
-- already a non-blank index (or the string length), so the scan never passes
-- a non-blank at lo.
lastNonSpaceStr : (Char -> Bool) -> String -> Int -> Int -> Int
-- Bound: hot compiler path: the where-go form allocates one closure per call until the lambda-lift pass (#4878); convert then.
-- lint-disable-next-line rule-threaded-invariant
lastNonSpaceStr blank s i lo
  | i < lo = lo - 1
  -- Bound: one string probed backward from the end over its whitespace run; same bound as firstNonSpaceStr, native-linear and WasmGC-quadratic.
  -- lint-disable-next-line rule-reslice-in-loop
  | blank (charAtStr s i) = lastNonSpaceStr blank s (i - 1) lo
  | otherwise = i

firstNonSpace : Array Char -> Int -> Int -> Int
-- Bound: hot compiler path: the where-go form allocates one closure per call until the lambda-lift pass (#4878); convert then.
-- lint-disable-next-line rule-threaded-invariant
firstNonSpace a i n
  | i >= n = n
  | isSpace (arrayGetUnsafe i a) = firstNonSpace a (i + 1) n
  | otherwise = i

firstSpace : Array Char -> Int -> Int -> Int
-- Bound: hot compiler path: the where-go form allocates one closure per call until the lambda-lift pass (#4878); convert then.
-- lint-disable-next-line rule-threaded-invariant
firstSpace a i n
  | i >= n = n
  | isSpace (arrayGetUnsafe i a) = i
  | otherwise = firstSpace a (i + 1) n

{- | The string with every ASCII letter in uppercase.

   Other characters are unchanged, so `ß` stays `ß`. Use `toUpperAscii` where
   ASCII is what you mean.

   > toUpper "Straße"
   "STRAßE" -}
export
toUpper : String -> String
toUpper s = stringToUpper s

{- | The string with every ASCII letter `a` to `z` in uppercase.

   Every other code point is unchanged, so `ß` stays `ß`.

   > toUpperAscii "straße"
   "STRAßE" -}
export
toUpperAscii : String -> String
toUpperAscii s = stringToUpper s

{- | The string with every ASCII letter in lowercase.

   Other characters are unchanged. Use `toLowerAscii` where ASCII is what you
   mean.

   > toLower "HÉLLO"
   "hÉllo" -}
export
toLower : String -> String
toLower s = stringToLower s

{- | The string with every ASCII letter `A` to `Z` in lowercase.

   Every other code point is unchanged, so `É` stays `É`.

   > toLowerAscii "HÉllo"
   "hÉllo" -}
export
toLowerAscii : String -> String
toLowerAscii s = stringToLower s

{- | Whether two strings are the same except for the case of ASCII letters.

   A non-ASCII character matches only itself, so `"É"` and `"é"` differ.
   Neither string is copied.

   > equalsIgnoreCaseAscii "Content-Length" "content-length"
   True
   > equalsIgnoreCaseAscii "É" "é"
   False -}
export
equalsIgnoreCaseAscii : String -> String -> Bool
equalsIgnoreCaseAscii a b =
  let n = stringByteLength a
  n == stringByteLength b && foldedEqualFrom a b n

-- > equalsIgnoreCaseAscii "a" "ab"
-- False
-- > equalsIgnoreCaseAscii "" ""
-- True
-- > equalsIgnoreCaseAscii "@" "`"
-- False
-- > equalsIgnoreCaseAscii "[" "{"
-- False

-- Walks both strings a codepoint at a time from byte 0 to `n`. Codepoints that
-- fold equal have the same width, so one offset serves both strings.
foldedEqualFrom : String -> String -> Int -> Bool
foldedEqualFrom a b n = go 0
  where
    go i
      | i >= n = True
      | otherwise =
        let pa = stringCodepointAtByte a i
        let ca = pa / 8
        if asciiLowerCode ca
          == asciiLowerCode (stringCodepointAtByte b i / 8) then
          go (i + pa - ca * 8)
        else
          False

{- | Returns the code of the lower-case ASCII letter for an upper-case one
   (`A` to `Z`, codes 65 to 90). Every other code, non-ASCII codes included,
   is returned unchanged.

   > asciiLowerCode 65
   97
   > asciiLowerCode 201
   201 -}
export
asciiLowerCode : Int -> Int
asciiLowerCode c = c + (if c >= 65 && c <= 90 then 32 else 0)

{- | The string with its first character in uppercase.

   > capitalize "hello"
   "Hello" -}
export
capitalize : String -> String
capitalize s =
  if s == "" then
    ""
  else
    charToStr (charToUpper (arrayGetUnsafe 0 (toChars (stringSlice 0 1 s))))
      ++ stringSlice 1 (stringLength s) s

{- | The string with the first occurrence of `old` replaced by `new`.

   Unchanged when `old` is absent or empty.

   > replace "l" "L" "hello"
   "heLlo" -}
export
replace : String -> String -> String -> String
replace old new s = if old == "" then s else replaceFirst old new s

replaceFirst : String -> String -> String -> String
replaceFirst old new s = match indexOf old s
  None => s
  Some i => spliceAt i (stringLength old) new s

spliceAt : Int -> Int -> String -> String -> String
spliceAt i oldLen new s = stringConcat [
  stringSlice 0 i s,
  new,
  stringSlice (i + oldLen) (stringLength s) s,
]

{- | The string with `old` replaced by `new`, provided `old` occurs exactly
   once.

   `Err` when `old` occurs no times, more than once, or is empty. The
   message quotes the first line of `old`, cut at 60 characters, and puts an
   ellipsis after the quote when the quote is shorter than `old`. The number
   of occurrences found follows. Occurrences are counted as
   `countOccurrences` counts them.

   > replaceOnce "l" "L" "help"
   Ok "heLp"
   > replaceOnce "z" "Z" "hello"
   Err "expected 1 occurrence of `z`, found 0"
   > replaceOnce "l" "L" "hello"
   Err "expected 1 occurrence of `l`, found 2"
   > replaceOnce "" "x" "hello"
   Err "expected 1 occurrence of ``, found 0" -}
export
replaceOnce : String -> String -> String -> Result String String
replaceOnce old new s = match countOccurrences old s
  1 => Ok (replaceFirst old new s)
  n => Err "expected 1 occurrence of `\{quotedNeedle old}`, found \{n}"

-- The needle as the `replaceOnce` message quotes it: its first line, cut at 60
-- characters. The quote is a prefix of the needle, so it is shorter exactly
-- when it is cut, and only then does it take an ellipsis.
quotedNeedle : String -> String
quotedNeedle old =
  let shown = take 60 (firstLine old)
  if shown == old then shown else "\{shown}…"

-- Matches on `lines` instead of calling `list.head`: `string` imports only
-- `core`, so a `list` import here would load `list` into every program that
-- imports `string`.
firstLine : String -> String
firstLine s = match lines s
  [] => ""
  l :: _ => l

{- | Splits `s` at the first `start` and the first `end` after it, giving
   the text before `start`, the text between the two, and the text after
   `end`. Neither anchor appears in the result.

   `Err` names the anchor that is missing: `start` anywhere in `s`, or
   `end` after `start`.

   > cutBetween "[" "]" "a[b]c"
   Ok ("a", "b", "c")
   > cutBetween "[" "]" "a[]c"
   Ok ("a", "", "c")
   > cutBetween "[" "]" "abc"
   Err "start anchor `[` not found"
   > cutBetween "[" "]" "a]b[c"
   Err "end anchor `]` not found after start" -}
export
cutBetween : String ->
  String ->
  String ->
  Result String (String, String, String)
cutBetween start end s = match indexOf start s
  None => Err "start anchor `\{start}` not found"
  Some i =>
    let afterStart = drop (i + stringLength start) s
    match indexOf end afterStart
      None => Err "end anchor `\{end}` not found after start"
      Some j => Ok (
        take i s,
        take j afterStart,
        drop (j + stringLength end) afterStart,
      )

{- | The string with every non-overlapping occurrence of `old` replaced by
   `new`.

   Unchanged when `old` is empty.

   > replaceAll "l" "L" "hello"
   "heLLo" -}
export
replaceAll : String -> String -> String -> String
replaceAll old new s = if old == "" then s else replaceAllGo old new s

-- Collects the pieces between hits and the replacement, then joins them.
replaceAllGo : String -> String -> String -> String
replaceAllGo old new s = match indexOf old s
  None => s
  Some _ =>
    let a = toChars s
    let n = arrayLength a
    let oA = toChars old
    let ol = arrayLength oA
    stringConcat (replaceAllGoFrom a n oA ol new 0 0 [])

-- `acc` holds the pieces so far, latest first.
replaceAllGoFrom : Array Char ->
  Int ->
  Array Char ->
  Int ->
  String ->
  Int ->
  Int ->
  List String ->
  List String
replaceAllGoFrom a n oA ol new start0 from0 acc0 = go start0 from0 acc0
  where
    go start from acc = match sepFrom a n oA ol from
      None => reverseStrings (subChars a start n :: acc)
      Some i => go (i + ol) (i + ol) (new :: subChars a start i :: acc)

-- Local copy: this module imports only `core`, so `list.reverse` is out of reach.
reverseStrings : List String -> List String
reverseStrings xs = reverseStringsGo xs []

reverseStringsGo : List String -> List String -> List String
reverseStringsGo [] acc = acc
reverseStringsGo (x :: rest) acc = reverseStringsGo rest (x :: acc)

-- # Slicing and splitting

{- | The characters at positions `[lo, hi)`.

   Positions are clamped to the string, so an out-of-range slice is shorter
   rather than a panic. `s.[lo..hi]` is the panicking form.

   > sliceClamped 1 4 "hello"
   "ell" -}
export
sliceClamped : Int -> Int -> String -> String
sliceClamped lo hi s = stringSlice lo hi s

-- > sliceClamped 0 100 "abc"
-- "abc"

-- > take 100 "abc"
-- "abc"

{- | The first `n` characters, or the whole string when it is shorter.

   > take 3 "hello"
   "hel" -}
export
take : Int -> String -> String
take n s = stringSlice 0 n s

{- | Everything after the first `n` characters.

   > drop 3 "hello"
   "lo" -}
export
drop : Int -> String -> String
drop n s = stringSlice n (stringLength s) s

{- | The first `n` characters, and the rest.

   > splitAt 2 "hello"
   ("he", "llo") -}
export
splitAt : Int -> String -> (String, String)
splitAt n s = (take n s, drop n s)

{- | The pieces of `s` between occurrences of `sep`, with the separators
   removed.

   An empty separator yields the whole string as the only piece.

   > split "," "a,b,c"
   ["a", "b", "c"]
   > split "," "abc"
   ["abc"] -}
export
split : String -> String -> List String
split sep s =
  if sep == "" then
    [s]
  else match indexOf sep s
    None => [s]
    Some first =>
      let a = toChars s
      let sepA = toChars sep
      let width = arrayLength sepA
      subChars a 0 first
        :: splitFrom a (arrayLength a) sepA width (first + width)

-- Decodes both operands once and carves each piece out of the array, so the
-- whole split costs O(length of s) copying rather than one whole-suffix copy
-- per separator: `stringSlice lo hi` walks the UTF-8 bytes from 0 to reach
-- `lo`, so slicing a shrinking suffix is quadratic in the number of pieces.
splitFrom : Array Char -> Int -> Array Char -> Int -> Int -> List String
-- Bound: hot compiler path: the where-go form allocates one closure per call until the lambda-lift pass (#4878); convert then.
-- lint-disable-next-line rule-threaded-invariant
splitFrom a n sepA sepLen start = match sepFrom a n sepA sepLen start
  None => [subChars a start n]
  Some i => subChars a start i :: splitFrom a n sepA sepLen (i + sepLen)

-- The first index at or after `i` where `sepA` occurs, or None.
sepFrom : Array Char -> Int -> Array Char -> Int -> Int -> Option Int
-- Bound: hot compiler path: the where-go form allocates one closure per call until the lambda-lift pass (#4878); convert then.
-- lint-disable-next-line rule-threaded-invariant
sepFrom a n sepA sepLen i
  | i + sepLen > n = None
  | sepAt a sepA sepLen i 0 = Some i
  | otherwise = sepFrom a n sepA sepLen (i + 1)

sepAt : Array Char -> Array Char -> Int -> Int -> Int -> Bool
-- Bound: hot compiler path: the where-go form allocates one closure per call until the lambda-lift pass (#4878); convert then.
-- lint-disable-next-line rule-threaded-invariant
sepAt a sepA sepLen i k
  | k >= sepLen = True
  | arrayGetUnsafe (i + k) a == arrayGetUnsafe k sepA =
    sepAt a sepA sepLen i (k + 1)
  | otherwise = False

subChars : Array Char -> Int -> Int -> String
subChars a lo hi =
  stringFromChars (arrayMakeWith (hi - lo) (i => arrayGetUnsafe (lo + i) a))

{- | The lines of `s`, split on `\n`.

   A `\r` before the `\n` is removed, so Windows line endings work too.
   Unlike `io.readLines`, this keeps the final empty line when `s` ends in
   a newline.

   > lines "a\nb\nc"
   ["a", "b", "c"]
   > lines "a\n"
   ["a", ""]
   > lines ""
   [""] -}
export
lines : String -> List String
lines s = match stringIndexOf "\n" s
  None => [stripCR s]
  Some _ => linesFrom s (stringByteLength s) 0

-- The lines from byte `start`.  The scan for each line end returns before the
-- next line starts, so the call depth under `medaka run` is the line count,
-- not the byte count.
linesFrom : String -> Int -> Int -> List String
-- Bound: list built in tail position modulo cons: a where-local go loses the constant-stack loop until the lambda-lift pass (#4878); convert then.
-- lint-disable-next-line rule-threaded-invariant
linesFrom s n start =
  let e = newlineFrom s n start
  if e >= n then
    [stripCR (stringSliceBytes start n s)]
  else
    stripCR (stringSliceBytes start e s) :: linesFrom s n (e + 1)

-- The byte offset of the first `\n` at or after byte `i`, or `n` when there
-- is none.  A `\n` byte in UTF-8 is always a whole character, so the scan steps
-- one codepoint at a time.
newlineFrom : String -> Int -> Int -> Int
newlineFrom s n i0 = go i0
  where
    go i
      | i >= n = n
      | otherwise =
        let packed = stringCodepointAtByte s i
        let c = packed / 8
        if c == 10 then i else go (i + packed - c * 8)

{- | The line without one trailing `\r`.

   Unchanged when there is none.

   > stripCR "ab\r"
   "ab"
   > stripCR "ab"
   "ab" -}
export
stripCR : String -> String
stripCR line =
  if endsWith "\r" line then
    stringSlice 0 (stringLength line - 1) line
  else
    line

{- | The words of `s`: the runs of characters between whitespace.

   Leading, trailing, and repeated whitespace produce no empty words.

   > words "  hello   world "
   ["hello", "world"]

   > words "a\u{00A0}b c"
   ["a", "b", "c"] -}
export
words : String -> List String
words s =
  let a = toChars s
  let n = arrayLength a
  wordsFrom a n (firstNonSpace a 0 n)

wordsFrom : Array Char -> Int -> Int -> List String
wordsFrom a n start =
  if start >= n then [] else wordsEmit a n start (firstSpace a start n)

wordsEmit : Array Char -> Int -> Int -> Int -> List String
wordsEmit a n start e =
  subChars a start e :: wordsFrom a n (firstNonSpace a e n)

{- | The lines joined with `\n`, with a newline after each one.

   > unlines ["a", "b"]
   "a\nb\n" -}
export
unlines : List String -> String
unlines parts = stringConcat (withNewlines parts)

-- Interleaves the separator between the pieces, so one concat joins them.
withNewlines : List String -> List String
withNewlines [] = []
withNewlines (p :: ps) = p :: nl :: withNewlines ps

-- A single newline.
nl : String
nl = "\n"

{- | The words joined with single spaces.

   > unwords ["a", "b", "c"]
   "a b c" -}
export
unwords : List String -> String
unwords parts = join " " parts

{- | The text with the indentation its lines share removed.

   Drops one leading `\n` first, so a raw block whose text starts on the line
   after its opening quotes reads naturally. Then, as Python's
   `dedent`: a line of spaces and tabs only becomes empty, and the
   longest run of leading spaces and tabs that every other line starts with is
   removed. A tab is not a space, so a margin that mixes the two removes
   nothing. Lines end at `\n` alone, so a `\r` before it is ordinary content.

   That leading newline is what lets a raw block be indented under its
   opening quotes:

       dedent r"""
           foo = 1
           bar = 2
           """

   > dedent "\n    foo = 1\n    bar = 2\n"
   "foo = 1\nbar = 2\n" -}
export
dedent : String -> String
dedent s =
  let ls = map blankIfSpaceOnly (split "\n" (dropOneNewline s))
  let k = length (commonMargin ls)
  join "\n" (map (drop k) ls)

{- | `s` with `prefix` in front of each line that is not blank.

   A line ends after `\n`, `\r\n`, `\r`, a vertical tab, a form feed, the
   separators U+001C to U+001E, U+0085, U+2028 or U+2029, as Python cuts
   lines, and `\r\n` is one ending. A line is blank when it is empty or
   holds only whitespace, as Python counts whitespace, so a line of just
   `\r` or a no-break space is blank too. A blank line is left exactly as
   it is, so no trailing spaces are added to it. Line endings are kept, and
   a last line without one stays without one.

   > indent "> " "a\n\n  \nb"
   "> a\n\n  \n> b"
   > indent "> " "a\r\n\r\nb\r\n"
   "> a\r\n\r\n> b\r\n"
   > indent "> " "a\rb"
   "> a\r> b" -}
export
indent : String -> String -> String
indent prefix s =
  let a = toChars s
  stringConcat (indentFrom prefix a (arrayLength a) 0)

indentFrom : String -> Array Char -> Int -> Int -> List String
-- Bound: list built in tail position modulo cons: a where-local go loses the constant-stack loop until the lambda-lift pass (#4878); convert then.
-- lint-disable-next-line rule-threaded-invariant
indentFrom prefix a n start
  | start >= n = []
  | otherwise =
    let e = afterLineEnd a n start
    let piece = subChars a start e
    let out = if allSpace a start e then piece else prefix ++ piece
    out :: indentFrom prefix a n e

-- Whether every character of `[i, e)` is whitespace, so the line is blank.
allSpace : Array Char -> Int -> Int -> Bool
-- Bound: hot compiler path: the where-go form allocates one closure per call until the lambda-lift pass (#4878); convert then.
-- lint-disable-next-line rule-threaded-invariant
allSpace a i e
  | i >= e = True
  | otherwise = isSpace (arrayGetUnsafe i a) && allSpace a (i + 1) e

-- The index just past the line ending of the line that starts at `i`, or `n`
-- when the last line has none.
afterLineEnd : Array Char -> Int -> Int -> Int
-- Bound: hot compiler path: the where-go form allocates one closure per call until the lambda-lift pass (#4878); convert then.
-- lint-disable-next-line rule-threaded-invariant
afterLineEnd a n i
  | i >= n = n
  | arrayGetUnsafe i a == '\r' =
    if i + 1 < n && arrayGetUnsafe (i + 1) a == '\n' then i + 2 else i + 1
  | isLineBreak (arrayGetUnsafe i a) = i + 1
  | otherwise = afterLineEnd a n (i + 1)

-- A character that ends a line other than `\r`: Python's splitlines set.
isLineBreak : Char -> Bool
isLineBreak c =
  let k = charCode c
  k == 10
    || k == 11
    || k == 12
    || k >= 28 && k <= 30
    || k == 133
    || k == 8232
    || k == 8233

-- Drops one leading newline, so a raw block may open on its own line.
dropOneNewline : String -> String
dropOneNewline s = if startsWith "\n" s then drop 1 s else s

-- Whether a line is empty or holds spaces and tabs only.
isBlankLine : String -> Bool
isBlankLine l = indentRunLength l (length l) 0 == length l

-- A blank line becomes empty; any other line is returned unchanged.
blankIfSpaceOnly : String -> String
blankIfSpaceOnly l = if isBlankLine l then "" else l

-- The leading run of spaces and tabs of `l`.
leadingIndent : String -> String
leadingIndent l = take (indentRunLength l (length l) 0) l

-- The index of the first character at or after `i` that is neither a space
-- nor a tab, or `n` when there is none.
indentRunLength : String -> Int -> Int -> Int
indentRunLength l n i0 = go i0
  where
    go i
      -- Bound: one string probed forward over its indentation run; same bound as firstNonSpaceStr, native-linear and WasmGC-quadratic.
      -- lint-disable-next-line rule-reslice-in-loop
      | i < n && isIndentChar (charAtStr l i) = go (i + 1)
      | otherwise = i

isIndentChar : Char -> Bool
isIndentChar c = c == ' ' || c == '\t'

-- The longest leading indentation that every non-blank line starts with, or ""
-- when no line is non-blank. Callers pass lines already blanked, so a blank
-- line is exactly "".
commonMargin : List String -> String
commonMargin [] = ""
commonMargin (l :: ls)
  | l == "" = commonMargin ls
  | otherwise = sharedMargin (leadingIndent l) ls

sharedMargin : String -> List String -> String
sharedMargin m [] = m
sharedMargin m (l :: ls)
  | l == "" = sharedMargin m ls
  | otherwise = sharedMargin (commonPrefix m (leadingIndent l)) ls

-- The longest common leading part of `a` and `b`.
commonPrefix : String -> String -> String
commonPrefix a b = take (sharedLength (toChars a) (toChars b) 0) a

-- The number of leading characters `a` and `b` share, counting from `i`.
sharedLength : Array Char -> Array Char -> Int -> Int
sharedLength a b i0 = go i0
  where
    go i
      | i < arrayLength a
        && i < arrayLength b
        && arrayGetUnsafe i a == arrayGetUnsafe i b = go (i + 1)
      | otherwise = i

-- # Padding

{- | The string padded on the left with `c` to length `n`.

   Unchanged when it is already at least `n` long.

   > padLeft 5 '.' "ab"
   "...ab" -}
export
padLeft : Int -> Char -> String -> String
padLeft n c s =
  if stringLength s >= n then
    s
  else
    repeat (n - stringLength s) (charToStr c) ++ s

{- | The string padded on the right with `c` to length `n`.

   Unchanged when it is already at least `n` long.

   > padRight 5 '.' "ab"
   "ab..." -}
export
padRight : Int -> Char -> String -> String
padRight n c s =
  if stringLength s >= n then
    s
  else
    s ++ repeat (n - stringLength s) (charToStr c)

{- | The string centered in a field of width `n`, padded with `c`.

   When the padding is odd, the extra character goes on the right.
   Unchanged when the string is already at least `n` long.

   > center 5 '.' "ab"
   ".ab.." -}
export
center : Int -> Char -> String -> String
center n c s =
  if stringLength s >= n then
    s
  else
    let k = n - stringLength s
    repeat (k / 2) (charToStr c) ++ s ++ repeat (k - k / 2) (charToStr c)

-- # Cursors

{- | A position in a string, on a codepoint boundary.

   Walk a string with `nextChar` and cut pieces out with `sliceBetween`.
   The position is a UTF-8 byte offset, so a step costs the width of one
   character however long the string is. A cursor can only come from
   `startCursor` and `nextChar`, never from a number. -}
export data StrCursor = StrCursor String Int

-- | A cursor at the start of the string.
export
startCursor : String -> StrCursor
startCursor s = StrCursor s 0

{- | The character at the cursor and the cursor after it, or `None` at the
   end of the string.

   > isNone (nextChar (startCursor ""))
   True -}
export
nextChar : StrCursor -> Option (Char, StrCursor)
nextChar (StrCursor s off) =
  if off >= stringByteLength s then
    None
  else
    let (c, w) = codepointAt s off
    Some (c, StrCursor s (off + w))

-- The codepoint at byte offset `off` and its width in bytes; `off` must lie
-- inside the string. The extern packs both as `codepoint * 8 + width`.
codepointAt : String -> Int -> (Char, Int)
codepointAt s off =
  let packed = stringCodepointAtByte s off
  let cp = packed / 8
  match charFromCode cp
    Some c => (c, packed - cp * 8)
    None => panic "string.nextChar: the string holds a non-scalar codepoint"

{- | The text between two cursors, from the first up to the second.

   Both cursors must come from the same string. Cursors from different
   strings that happen to bound a valid range of this one give that slice;
   otherwise this panics, and the result is never an invalid string.

   > sliceBetween (startCursor "héllo") (startCursor "héllo")
   "" -}
export
sliceBetween : StrCursor -> StrCursor -> String
sliceBetween (StrCursor s a) (StrCursor _ b) = stringSliceBytes a b s
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("core") ((mem "Ordering" true) (mem "Option" false))))
(DTypeSig true "isDigit" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isDigit" ((PVar "c")) (EBinOp "&&" (EBinOp ">=" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 48))) (EBinOp "<=" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 57)))))
(DTypeSig true "isAlpha" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isAlpha" ((PVar "c")) (EApp (EVar "charIsAlpha") (EVar "c")))
(DTypeSig true "isAlphaNum" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isAlphaNum" ((PVar "c")) (EBinOp "||" (EApp (EVar "charIsAlpha") (EVar "c")) (EApp (EVar "isDigit") (EVar "c"))))
(DTypeSig true "isSpace" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isSpace" ((PVar "c")) (EBlock (DoLet false false (PVar "k") (EApp (EVar "charCode") (EVar "c"))) (DoExpr (EIf (EBinOp "<" (EVar "k") (ELit (LInt 128))) (EBinOp "||" (EBinOp "&&" (EBinOp ">=" (EVar "k") (ELit (LInt 9))) (EBinOp "<=" (EVar "k") (ELit (LInt 13)))) (EBinOp "&&" (EBinOp ">=" (EVar "k") (ELit (LInt 28))) (EBinOp "<=" (EVar "k") (ELit (LInt 32))))) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "k") (ELit (LInt 133))) (EBinOp "==" (EVar "k") (ELit (LInt 160)))) (EBinOp "==" (EVar "k") (ELit (LInt 5760)))) (EBinOp "&&" (EBinOp ">=" (EVar "k") (ELit (LInt 8192))) (EBinOp "<=" (EVar "k") (ELit (LInt 8202))))) (EBinOp "==" (EVar "k") (ELit (LInt 8232)))) (EBinOp "==" (EVar "k") (ELit (LInt 8233)))) (EBinOp "==" (EVar "k") (ELit (LInt 8239)))) (EBinOp "==" (EVar "k") (ELit (LInt 8287)))) (EBinOp "==" (EVar "k") (ELit (LInt 12288))))))))
(DTypeSig true "isUpper" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isUpper" ((PVar "c")) (EApp (EVar "charIsUpper") (EVar "c")))
(DTypeSig true "isLower" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isLower" ((PVar "c")) (EApp (EVar "charIsLower") (EVar "c")))
(DTypeSig true "isPunct" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isPunct" ((PVar "c")) (EApp (EVar "charIsPunct") (EVar "c")))
(DTypeSig true "fromDigit" (TyFun (TyCon "Char") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "fromDigit" ((PVar "c")) (EApp (EApp (EVar "digitValueIn") (ELit (LInt 16))) (EApp (EVar "charCode") (EVar "c"))))
(DTypeSig true "toDigit" (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Char"))))
(DFunDef false "toDigit" ((PVar "n")) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 0))) (EBinOp "<=" (EVar "n") (ELit (LInt 9)))) (EApp (EVar "charFromCode") (EBinOp "+" (EVar "n") (ELit (LInt 48)))) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 10))) (EBinOp "<=" (EVar "n") (ELit (LInt 15)))) (EApp (EVar "charFromCode") (EBinOp "+" (EVar "n") (ELit (LInt 87)))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "fromChar" (TyFun (TyCon "Char") (TyCon "String")))
(DFunDef false "fromChar" ((PVar "c")) (EApp (EVar "charToStr") (EVar "c")))
(DTypeSig true "toChars" (TyFun (TyCon "String") (TyApp (TyCon "Array") (TyCon "Char"))))
(DFunDef false "toChars" ((PVar "s")) (EApp (EVar "stringToChars") (EVar "s")))
(DTypeSig true "fromChars" (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyCon "String")))
(DFunDef false "fromChars" ((PVar "cs")) (EApp (EVar "stringFromChars") (EApp (EVar "arrayFromList") (EVar "cs"))))
(DTypeSig true "toUtf8" (TyFun (TyCon "String") (TyApp (TyCon "Array") (TyCon "Int"))))
(DFunDef false "toUtf8" ((PVar "s")) (EApp (EVar "stringToUtf8Bytes") (EVar "s")))
(DTypeSig true "fromUtf8" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyCon "String")))
(DFunDef false "fromUtf8" ((PVar "bytes")) (EApp (EVar "stringFromUtf8Bytes") (EVar "bytes")))
(DTypeSig true "length" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "length" ((PVar "s")) (EApp (EVar "stringLength") (EVar "s")))
(DTypeSig true "byteLength" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "byteLength" ((PVar "s")) (EApp (EVar "utf8ByteLength") (EVar "s")))
(DTypeSig true "utf8ByteLength" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "utf8ByteLength" ((PVar "s")) (EApp (EVar "stringByteLength") (EVar "s")))
(DTypeSig true "toInt" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "toInt" ((PVar "s")) (EApp (EVar "stringToInt") (EVar "s")))
(DTypeSig true "fromIntRadix" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "fromIntRadix" ((PVar "radix") (PVar "n")) (EIf (EBinOp "||" (EBinOp "<" (EVar "radix") (ELit (LInt 2))) (EBinOp ">" (EVar "radix") (ELit (LInt 36)))) (EVar "None") (EBlock (DoLet false false (PVar "body") (EApp (EApp (EApp (EVar "radixDigitsFrom") (EVar "radix")) (EIf (EBinOp ">" (EVar "n") (ELit (LInt 0))) (EBinOp "-" (ELit (LInt 0)) (EVar "n")) (EVar "n"))) (ELit (LString "")))) (DoExpr (EApp (EVar "Some") (EIf (EBinOp "<" (EVar "n") (ELit (LInt 0))) (EBinOp "++" (ELit (LString "-")) (EVar "body")) (EVar "body")))))))
(DTypeSig false "radixDigitsFrom" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "radixDigitsFrom" ((PVar "radix") (PVar "m") (PVar "acc")) (EBlock (DoLet false false (PVar "d") (EBinOp "-" (ELit (LInt 0)) (EBinOp "%" (EVar "m") (EVar "radix")))) (DoLet false false (PVar "acc2") (EBinOp "++" (EApp (EApp (EApp (EVar "stringSlice") (EVar "d")) (EBinOp "+" (EVar "d") (ELit (LInt 1)))) (ELit (LString "0123456789abcdefghijklmnopqrstuvwxyz"))) (EVar "acc"))) (DoLet false false (PVar "q") (EBinOp "/" (EVar "m") (EVar "radix"))) (DoExpr (EIf (EBinOp "==" (EVar "q") (ELit (LInt 0))) (EVar "acc2") (EApp (EApp (EApp (EVar "radixDigitsFrom") (EVar "radix")) (EVar "q")) (EVar "acc2"))))))
(DTypeSig true "toIntRadix" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "toIntRadix" ((PVar "radix") (PVar "s")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "stringByteLength") (EVar "s"))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EBinOp "<" (EVar "radix") (ELit (LInt 2))) (EBinOp ">" (EVar "radix") (ELit (LInt 36)))) (EBinOp "==" (EVar "n") (ELit (LInt 0)))) (EVar "None") (EBlock (DoLet false false (PVar "negative") (EBinOp "==" (EBinOp "/" (EApp (EApp (EVar "stringCodepointAtByte") (EVar "s")) (ELit (LInt 0))) (ELit (LInt 8))) (ELit (LInt 45)))) (DoLet false false (PVar "start") (EIf (EVar "negative") (ELit (LInt 1)) (ELit (LInt 0)))) (DoExpr (EIf (EBinOp ">=" (EVar "start") (EVar "n")) (EVar "None") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "radixAccumulate") (EVar "radix")) (EVar "s")) (EVar "start")) (EVar "n"))) (ELam ((PVar "acc")) (EIf (EVar "negative") (EApp (EVar "Some") (EVar "acc")) (EIf (EBinOp "==" (EVar "acc") (EVar "intMinBound")) (EVar "None") (EApp (EVar "Some") (EBinOp "-" (ELit (LInt 0)) (EVar "acc"))))))))))))))
(DTypeSig false "radixAccumulate" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int")))))))
(DFunDef false "radixAccumulate" ((PVar "radix") (PVar "s") (PVar "start") (PVar "n")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EApp (EVar "Some") (EVar "acc")) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "digitValueIn") (EVar "radix")) (EBinOp "/" (EApp (EApp (EVar "stringCodepointAtByte") (EVar "s")) (EVar "i")) (ELit (LInt 8)))) (arm (PCon "Some" (PVar "d")) () (EIf (EBinOp "<" (EVar "acc") (EBinOp "/" (EBinOp "+" (EVar "intMinBound") (EVar "d")) (EVar "radix"))) (EVar "None") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EBinOp "*" (EVar "acc") (EVar "radix")) (EVar "d"))))) (arm (PCon "None") () (EVar "None"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "start")) (ELit (LInt 0)))))
(DTypeSig false "digitValueIn" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "digitValueIn" ((PVar "base") (PVar "c")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LInt 48))) (EBinOp "<=" (EVar "c") (ELit (LInt 57)))) (EBinOp "<" (EBinOp "-" (EVar "c") (ELit (LInt 48))) (EVar "base"))) (EApp (EVar "Some") (EBinOp "-" (EVar "c") (ELit (LInt 48)))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LInt 97))) (EBinOp "<=" (EVar "c") (ELit (LInt 122)))) (EBinOp "<" (EBinOp "-" (EVar "c") (ELit (LInt 87))) (EVar "base"))) (EApp (EVar "Some") (EBinOp "-" (EVar "c") (ELit (LInt 87)))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LInt 65))) (EBinOp "<=" (EVar "c") (ELit (LInt 90)))) (EBinOp "<" (EBinOp "-" (EVar "c") (ELit (LInt 55))) (EVar "base"))) (EApp (EVar "Some") (EBinOp "-" (EVar "c") (ELit (LInt 55)))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig true "toFloat" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Float"))))
(DFunDef false "toFloat" ((PVar "s")) (EApp (EVar "stringToFloat") (EVar "s")))
(DTypeSig true "toFixed" (TyFun (TyCon "Int") (TyFun (TyCon "Float") (TyCon "String"))))
(DFunDef false "toFixed" ((PVar "digits") (PVar "x")) (EApp (EApp (EVar "floatToFixed") (EApp (EApp (EVar "max") (ELit (LInt 0))) (EApp (EApp (EVar "min") (ELit (LInt 100))) (EVar "digits")))) (EVar "x")))
(DTypeSig true "groupThousands" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "groupThousands" ((PVar "n")) (EApp (EVar "groupSigned") (EApp (EVar "intToString") (EVar "n"))))
(DTypeSig false "groupSigned" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "groupSigned" ((PVar "s")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "-"))) (EVar "s")) (EBinOp "++" (ELit (LString "-")) (EApp (EVar "groupDigits") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (EApp (EVar "stringLength") (EVar "s"))) (EVar "s")))) (EIf (EVar "otherwise") (EApp (EVar "groupDigits") (EVar "s")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "groupDigits" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "groupDigits" ((PVar "s")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "stringLength") (EVar "s"))) (DoExpr (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 3))) (EVar "s") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "groupDigits") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EVar "n") (ELit (LInt 3)))) (EVar "s"))))) (ELit (LString ","))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EVar "n") (ELit (LInt 3)))) (EVar "n")) (EVar "s")))) (ELit (LString "")))))))
(DTypeSig true "startsWith" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "startsWith" ((PVar "prefix") (PVar "s")) (EApp (EApp (EVar "stringStartsWith") (EVar "prefix")) (EVar "s")))
(DTypeSig true "endsWith" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "endsWith" ((PVar "suffix") (PVar "s")) (EApp (EApp (EVar "stringEndsWith") (EVar "suffix")) (EVar "s")))
(DTypeSig true "stripPrefix" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "stripPrefix" ((PVar "prefix") (PVar "s")) (EIf (EApp (EApp (EVar "startsWith") (EVar "prefix")) (EVar "s")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "stringSlice") (EApp (EVar "stringLength") (EVar "prefix"))) (EApp (EVar "stringLength") (EVar "s"))) (EVar "s"))) (EVar "None")))
(DTypeSig true "stripSuffix" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "stripSuffix" ((PVar "suffix") (PVar "s")) (EIf (EApp (EApp (EVar "endsWith") (EVar "suffix")) (EVar "s")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EApp (EVar "stringLength") (EVar "s")) (EApp (EVar "stringLength") (EVar "suffix")))) (EVar "s"))) (EVar "None")))
(DTypeSig true "contains" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "contains" ((PVar "needle") (PVar "haystack")) (EApp (EVar "isSome") (EApp (EApp (EVar "indexOf") (EVar "needle")) (EVar "haystack"))))
(DTypeSig true "indexOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "indexOf" ((PVar "needle") (PVar "haystack")) (EApp (EApp (EVar "stringIndexOf") (EVar "needle")) (EVar "haystack")))
(DTypeSig true "lastIndexOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "lastIndexOf" ((PVar "needle") (PVar "haystack")) (EApp (EApp (EVar "stringLastIndexOf") (EVar "needle")) (EVar "haystack")))
(DTypeSig true "countOccurrences" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "countOccurrences" ((PVar "needle") (PVar "haystack")) (EApp (EApp (EVar "stringCountOccurrences") (EVar "needle")) (EVar "haystack")))
(DTypeSig true "prepend" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "prepend" ((PVar "pre") (PVar "s")) (EBinOp "++" (EVar "pre") (EVar "s")))
(DTypeSig true "concat" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "concat" ((PVar "parts")) (EApp (EVar "stringConcat") (EVar "parts")))
(DTypeSig true "join" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "join" ((PVar "sep") (PVar "parts")) (EApp (EApp (EVar "stringJoin") (EVar "sep")) (EVar "parts")))
(DTypeSig true "repeat" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "repeat" ((PVar "n") (PVar "s")) (EApp (EApp (EVar "repeatDbl") (EVar "n")) (EVar "s")))
(DTypeSig false "repeatDbl" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "repeatDbl" ((PVar "k") (PVar "s")) (EIf (EBinOp "<=" (EVar "k") (ELit (LInt 0))) (ELit (LString "")) (EBlock (DoLet false false (PVar "h") (EApp (EApp (EVar "repeatDbl") (EBinOp "/" (EVar "k") (ELit (LInt 2)))) (EVar "s"))) (DoExpr (EIf (EApp (EVar "isEven") (EVar "k")) (EBinOp "++" (EVar "h") (EVar "h")) (EBinOp "++" (EBinOp "++" (EVar "h") (EVar "h")) (EVar "s")))))))
(DTypeSig true "reverse" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "reverse" ((PVar "s")) (EApp (EVar "stringReverse") (EVar "s")))
(DTypeSig true "trimLeft" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "trimLeft" ((PVar "s")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "stringLength") (EVar "s"))) (DoExpr (EApp (EApp (EApp (EVar "stringSlice") (EApp (EApp (EApp (EApp (EVar "firstNonSpaceStr") (EVar "isSpace")) (EVar "s")) (ELit (LInt 0))) (EVar "n"))) (EVar "n")) (EVar "s")))))
(DTypeSig true "trimRight" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "trimRight" ((PVar "s")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "+" (EApp (EApp (EApp (EApp (EVar "lastNonSpaceStr") (EVar "isSpace")) (EVar "s")) (EBinOp "-" (EApp (EVar "stringLength") (EVar "s")) (ELit (LInt 1)))) (ELit (LInt 0))) (ELit (LInt 1)))) (EVar "s")))
(DTypeSig true "trim" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "trim" ((PVar "s")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "stringLength") (EVar "s"))) (DoLet false false (PVar "lo") (EApp (EApp (EApp (EApp (EVar "firstNonSpaceStr") (EVar "isSpace")) (EVar "s")) (ELit (LInt 0))) (EVar "n"))) (DoExpr (EApp (EApp (EApp (EVar "stringSlice") (EVar "lo")) (EBinOp "+" (EApp (EApp (EApp (EApp (EVar "lastNonSpaceStr") (EVar "isSpace")) (EVar "s")) (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "lo")) (ELit (LInt 1)))) (EVar "s")))))
(DTypeSig true "trimAscii" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "trimAscii" ((PVar "s")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "stringLength") (EVar "s"))) (DoLet false false (PVar "lo") (EApp (EApp (EApp (EApp (EVar "firstNonSpaceStr") (EVar "charIsSpace")) (EVar "s")) (ELit (LInt 0))) (EVar "n"))) (DoExpr (EApp (EApp (EApp (EVar "stringSlice") (EVar "lo")) (EBinOp "+" (EApp (EApp (EApp (EApp (EVar "lastNonSpaceStr") (EVar "charIsSpace")) (EVar "s")) (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "lo")) (ELit (LInt 1)))) (EVar "s")))))
(DTypeSig false "charAtStr" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Char"))))
(DFunDef false "charAtStr" ((PVar "s") (PVar "i")) (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EApp (EVar "toChars") (EApp (EApp (EApp (EVar "stringSlice") (EVar "i")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "s")))))
(DTypeSig false "firstNonSpaceStr" (TyFun (TyFun (TyCon "Char") (TyCon "Bool")) (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "firstNonSpaceStr" ((PVar "blank") (PVar "s") (PVar "i0") (PVar "n")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "n") (EIf (EApp (EVar "blank") (EApp (EApp (EVar "charAtStr") (EVar "s")) (EVar "i"))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "i") (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "lastNonSpaceStr" (TyFun (TyFun (TyCon "Char") (TyCon "Bool")) (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "lastNonSpaceStr" ((PVar "blank") (PVar "s") (PVar "i") (PVar "lo")) (EIf (EBinOp "<" (EVar "i") (EVar "lo")) (EBinOp "-" (EVar "lo") (ELit (LInt 1))) (EIf (EApp (EVar "blank") (EApp (EApp (EVar "charAtStr") (EVar "s")) (EVar "i"))) (EApp (EApp (EApp (EApp (EVar "lastNonSpaceStr") (EVar "blank")) (EVar "s")) (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "lo")) (EIf (EVar "otherwise") (EVar "i") (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "firstNonSpace" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "firstNonSpace" ((PVar "a") (PVar "i") (PVar "n")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "n") (EIf (EApp (EVar "isSpace") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "a"))) (EApp (EApp (EApp (EVar "firstNonSpace") (EVar "a")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "n")) (EIf (EVar "otherwise") (EVar "i") (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "firstSpace" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "firstSpace" ((PVar "a") (PVar "i") (PVar "n")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "n") (EIf (EApp (EVar "isSpace") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "a"))) (EVar "i") (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "firstSpace") (EVar "a")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "n")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "toUpper" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "toUpper" ((PVar "s")) (EApp (EVar "stringToUpper") (EVar "s")))
(DTypeSig true "toUpperAscii" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "toUpperAscii" ((PVar "s")) (EApp (EVar "stringToUpper") (EVar "s")))
(DTypeSig true "toLower" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "toLower" ((PVar "s")) (EApp (EVar "stringToLower") (EVar "s")))
(DTypeSig true "toLowerAscii" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "toLowerAscii" ((PVar "s")) (EApp (EVar "stringToLower") (EVar "s")))
(DTypeSig true "equalsIgnoreCaseAscii" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "equalsIgnoreCaseAscii" ((PVar "a") (PVar "b")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "stringByteLength") (EVar "a"))) (DoExpr (EBinOp "&&" (EBinOp "==" (EVar "n") (EApp (EVar "stringByteLength") (EVar "b"))) (EApp (EApp (EApp (EVar "foldedEqualFrom") (EVar "a")) (EVar "b")) (EVar "n"))))))
(DTypeSig false "foldedEqualFrom" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "foldedEqualFrom" ((PVar "a") (PVar "b") (PVar "n")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "True") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "pa") (EApp (EApp (EVar "stringCodepointAtByte") (EVar "a")) (EVar "i"))) (DoLet false false (PVar "ca") (EBinOp "/" (EVar "pa") (ELit (LInt 8)))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "asciiLowerCode") (EVar "ca")) (EApp (EVar "asciiLowerCode") (EBinOp "/" (EApp (EApp (EVar "stringCodepointAtByte") (EVar "b")) (EVar "i")) (ELit (LInt 8))))) (EApp (EVar "go") (EBinOp "-" (EBinOp "+" (EVar "i") (EVar "pa")) (EBinOp "*" (EVar "ca") (ELit (LInt 8))))) (EVar "False")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig true "asciiLowerCode" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "asciiLowerCode" ((PVar "c")) (EBinOp "+" (EVar "c") (EIf (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LInt 65))) (EBinOp "<=" (EVar "c") (ELit (LInt 90)))) (ELit (LInt 32)) (ELit (LInt 0)))))
(DTypeSig true "capitalize" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "capitalize" ((PVar "s")) (EIf (EBinOp "==" (EVar "s") (ELit (LString ""))) (ELit (LString "")) (EBinOp "++" (EApp (EVar "charToStr") (EApp (EVar "charToUpper") (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EApp (EVar "toChars") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "s")))))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (EApp (EVar "stringLength") (EVar "s"))) (EVar "s")))))
(DTypeSig true "replace" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "replace" ((PVar "old") (PVar "new") (PVar "s")) (EIf (EBinOp "==" (EVar "old") (ELit (LString ""))) (EVar "s") (EApp (EApp (EApp (EVar "replaceFirst") (EVar "old")) (EVar "new")) (EVar "s"))))
(DTypeSig false "replaceFirst" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "replaceFirst" ((PVar "old") (PVar "new") (PVar "s")) (EMatch (EApp (EApp (EVar "indexOf") (EVar "old")) (EVar "s")) (arm (PCon "None") () (EVar "s")) (arm (PCon "Some" (PVar "i")) () (EApp (EApp (EApp (EApp (EVar "spliceAt") (EVar "i")) (EApp (EVar "stringLength") (EVar "old"))) (EVar "new")) (EVar "s")))))
(DTypeSig false "spliceAt" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))))
(DFunDef false "spliceAt" ((PVar "i") (PVar "oldLen") (PVar "new") (PVar "s")) (EApp (EVar "stringConcat") (EListLit (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "i")) (EVar "s")) (EVar "new") (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EVar "i") (EVar "oldLen"))) (EApp (EVar "stringLength") (EVar "s"))) (EVar "s")))))
(DTypeSig true "replaceOnce" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "replaceOnce" ((PVar "old") (PVar "new") (PVar "s")) (EMatch (EApp (EApp (EVar "countOccurrences") (EVar "old")) (EVar "s")) (arm (PLit (LInt 1)) () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "replaceFirst") (EVar "old")) (EVar "new")) (EVar "s")))) (arm (PVar "n") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "expected 1 occurrence of `")) (EApp (EVar "$core.display") (EApp (EVar "quotedNeedle") (EVar "old")))) (ELit (LString "`, found "))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "")))))))
(DTypeSig false "quotedNeedle" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "quotedNeedle" ((PVar "old")) (EBlock (DoLet false false (PVar "shown") (EApp (EApp (EVar "take") (ELit (LInt 60))) (EApp (EVar "firstLine") (EVar "old")))) (DoExpr (EIf (EBinOp "==" (EVar "shown") (EVar "old")) (EVar "shown") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "shown"))) (ELit (LString "…")))))))
(DTypeSig false "firstLine" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "firstLine" ((PVar "s")) (EMatch (EApp (EVar "lines") (EVar "s")) (arm (PList) () (ELit (LString ""))) (arm (PCons (PVar "l") PWild) () (EVar "l"))))
(DTypeSig true "cutBetween" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "String") (TyCon "String")))))))
(DFunDef false "cutBetween" ((PVar "start") (PVar "end") (PVar "s")) (EMatch (EApp (EApp (EVar "indexOf") (EVar "start")) (EVar "s")) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "start anchor `")) (EApp (EVar "$core.display") (EVar "start"))) (ELit (LString "` not found"))))) (arm (PCon "Some" (PVar "i")) () (EBlock (DoLet false false (PVar "afterStart") (EApp (EApp (EVar "drop") (EBinOp "+" (EVar "i") (EApp (EVar "stringLength") (EVar "start")))) (EVar "s"))) (DoExpr (EMatch (EApp (EApp (EVar "indexOf") (EVar "end")) (EVar "afterStart")) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "end anchor `")) (EApp (EVar "$core.display") (EVar "end"))) (ELit (LString "` not found after start"))))) (arm (PCon "Some" (PVar "j")) () (EApp (EVar "Ok") (ETuple (EApp (EApp (EVar "take") (EVar "i")) (EVar "s")) (EApp (EApp (EVar "take") (EVar "j")) (EVar "afterStart")) (EApp (EApp (EVar "drop") (EBinOp "+" (EVar "j") (EApp (EVar "stringLength") (EVar "end")))) (EVar "afterStart")))))))))))
(DTypeSig true "replaceAll" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "replaceAll" ((PVar "old") (PVar "new") (PVar "s")) (EIf (EBinOp "==" (EVar "old") (ELit (LString ""))) (EVar "s") (EApp (EApp (EApp (EVar "replaceAllGo") (EVar "old")) (EVar "new")) (EVar "s"))))
(DTypeSig false "replaceAllGo" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "replaceAllGo" ((PVar "old") (PVar "new") (PVar "s")) (EMatch (EApp (EApp (EVar "indexOf") (EVar "old")) (EVar "s")) (arm (PCon "None") () (EVar "s")) (arm (PCon "Some" PWild) () (EBlock (DoLet false false (PVar "a") (EApp (EVar "toChars") (EVar "s"))) (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "a"))) (DoLet false false (PVar "oA") (EApp (EVar "toChars") (EVar "old"))) (DoLet false false (PVar "ol") (EApp (EVar "arrayLength") (EVar "oA"))) (DoExpr (EApp (EVar "stringConcat") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "replaceAllGoFrom") (EVar "a")) (EVar "n")) (EVar "oA")) (EVar "ol")) (EVar "new")) (ELit (LInt 0))) (ELit (LInt 0))) (EListLit))))))))
(DTypeSig false "replaceAllGoFrom" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))))))
(DFunDef false "replaceAllGoFrom" ((PVar "a") (PVar "n") (PVar "oA") (PVar "ol") (PVar "new") (PVar "start0") (PVar "from0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "start") (PVar "from") (PVar "acc")) (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "sepFrom") (EVar "a")) (EVar "n")) (EVar "oA")) (EVar "ol")) (EVar "from")) (arm (PCon "None") () (EApp (EVar "reverseStrings") (EBinOp "::" (EApp (EApp (EApp (EVar "subChars") (EVar "a")) (EVar "start")) (EVar "n")) (EVar "acc")))) (arm (PCon "Some" (PVar "i")) () (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (EVar "ol"))) (EBinOp "+" (EVar "i") (EVar "ol"))) (EBinOp "::" (EVar "new") (EBinOp "::" (EApp (EApp (EApp (EVar "subChars") (EVar "a")) (EVar "start")) (EVar "i")) (EVar "acc"))))))))) (EApp (EApp (EApp (EVar "go") (EVar "start0")) (EVar "from0")) (EVar "acc0"))))
(DTypeSig false "reverseStrings" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "reverseStrings" ((PVar "xs")) (EApp (EApp (EVar "reverseStringsGo") (EVar "xs")) (EListLit)))
(DTypeSig false "reverseStringsGo" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "reverseStringsGo" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "reverseStringsGo" ((PCons (PVar "x") (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "reverseStringsGo") (EVar "rest")) (EBinOp "::" (EVar "x") (EVar "acc"))))
(DTypeSig true "sliceClamped" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "sliceClamped" ((PVar "lo") (PVar "hi") (PVar "s")) (EApp (EApp (EApp (EVar "stringSlice") (EVar "lo")) (EVar "hi")) (EVar "s")))
(DTypeSig true "take" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "take" ((PVar "n") (PVar "s")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "n")) (EVar "s")))
(DTypeSig true "drop" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "drop" ((PVar "n") (PVar "s")) (EApp (EApp (EApp (EVar "stringSlice") (EVar "n")) (EApp (EVar "stringLength") (EVar "s"))) (EVar "s")))
(DTypeSig true "splitAt" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "splitAt" ((PVar "n") (PVar "s")) (ETuple (EApp (EApp (EVar "take") (EVar "n")) (EVar "s")) (EApp (EApp (EVar "drop") (EVar "n")) (EVar "s"))))
(DTypeSig true "split" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "split" ((PVar "sep") (PVar "s")) (EIf (EBinOp "==" (EVar "sep") (ELit (LString ""))) (EListLit (EVar "s")) (EMatch (EApp (EApp (EVar "indexOf") (EVar "sep")) (EVar "s")) (arm (PCon "None") () (EListLit (EVar "s"))) (arm (PCon "Some" (PVar "first")) () (EBlock (DoLet false false (PVar "a") (EApp (EVar "toChars") (EVar "s"))) (DoLet false false (PVar "sepA") (EApp (EVar "toChars") (EVar "sep"))) (DoLet false false (PVar "width") (EApp (EVar "arrayLength") (EVar "sepA"))) (DoExpr (EBinOp "::" (EApp (EApp (EApp (EVar "subChars") (EVar "a")) (ELit (LInt 0))) (EVar "first")) (EApp (EApp (EApp (EApp (EApp (EVar "splitFrom") (EVar "a")) (EApp (EVar "arrayLength") (EVar "a"))) (EVar "sepA")) (EVar "width")) (EBinOp "+" (EVar "first") (EVar "width"))))))))))
(DTypeSig false "splitFrom" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "splitFrom" ((PVar "a") (PVar "n") (PVar "sepA") (PVar "sepLen") (PVar "start")) (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "sepFrom") (EVar "a")) (EVar "n")) (EVar "sepA")) (EVar "sepLen")) (EVar "start")) (arm (PCon "None") () (EListLit (EApp (EApp (EApp (EVar "subChars") (EVar "a")) (EVar "start")) (EVar "n")))) (arm (PCon "Some" (PVar "i")) () (EBinOp "::" (EApp (EApp (EApp (EVar "subChars") (EVar "a")) (EVar "start")) (EVar "i")) (EApp (EApp (EApp (EApp (EApp (EVar "splitFrom") (EVar "a")) (EVar "n")) (EVar "sepA")) (EVar "sepLen")) (EBinOp "+" (EVar "i") (EVar "sepLen")))))))
(DTypeSig false "sepFrom" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int"))))))))
(DFunDef false "sepFrom" ((PVar "a") (PVar "n") (PVar "sepA") (PVar "sepLen") (PVar "i")) (EIf (EBinOp ">" (EBinOp "+" (EVar "i") (EVar "sepLen")) (EVar "n")) (EVar "None") (EIf (EApp (EApp (EApp (EApp (EApp (EVar "sepAt") (EVar "a")) (EVar "sepA")) (EVar "sepLen")) (EVar "i")) (ELit (LInt 0))) (EApp (EVar "Some") (EVar "i")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EVar "sepFrom") (EVar "a")) (EVar "n")) (EVar "sepA")) (EVar "sepLen")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "sepAt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))))
(DFunDef false "sepAt" ((PVar "a") (PVar "sepA") (PVar "sepLen") (PVar "i") (PVar "k")) (EIf (EBinOp ">=" (EVar "k") (EVar "sepLen")) (EVar "True") (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (EVar "k"))) (EVar "a")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "k")) (EVar "sepA"))) (EApp (EApp (EApp (EApp (EApp (EVar "sepAt") (EVar "a")) (EVar "sepA")) (EVar "sepLen")) (EVar "i")) (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "False") (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "subChars" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "subChars" ((PVar "a") (PVar "lo") (PVar "hi")) (EApp (EVar "stringFromChars") (EApp (EApp (EVar "arrayMakeWith") (EBinOp "-" (EVar "hi") (EVar "lo"))) (ELam ((PVar "i")) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "lo") (EVar "i"))) (EVar "a"))))))
(DTypeSig true "lines" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "lines" ((PVar "s")) (EMatch (EApp (EApp (EVar "stringIndexOf") (ELit (LString "\n"))) (EVar "s")) (arm (PCon "None") () (EListLit (EApp (EVar "stripCR") (EVar "s")))) (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EVar "linesFrom") (EVar "s")) (EApp (EVar "stringByteLength") (EVar "s"))) (ELit (LInt 0))))))
(DTypeSig false "linesFrom" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "linesFrom" ((PVar "s") (PVar "n") (PVar "start")) (EBlock (DoLet false false (PVar "e") (EApp (EApp (EApp (EVar "newlineFrom") (EVar "s")) (EVar "n")) (EVar "start"))) (DoExpr (EIf (EBinOp ">=" (EVar "e") (EVar "n")) (EListLit (EApp (EVar "stripCR") (EApp (EApp (EApp (EVar "stringSliceBytes") (EVar "start")) (EVar "n")) (EVar "s")))) (EBinOp "::" (EApp (EVar "stripCR") (EApp (EApp (EApp (EVar "stringSliceBytes") (EVar "start")) (EVar "e")) (EVar "s"))) (EApp (EApp (EApp (EVar "linesFrom") (EVar "s")) (EVar "n")) (EBinOp "+" (EVar "e") (ELit (LInt 1)))))))))
(DTypeSig false "newlineFrom" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "newlineFrom" ((PVar "s") (PVar "n") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "n") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "packed") (EApp (EApp (EVar "stringCodepointAtByte") (EVar "s")) (EVar "i"))) (DoLet false false (PVar "c") (EBinOp "/" (EVar "packed") (ELit (LInt 8)))) (DoExpr (EIf (EBinOp "==" (EVar "c") (ELit (LInt 10))) (EVar "i") (EApp (EVar "go") (EBinOp "-" (EBinOp "+" (EVar "i") (EVar "packed")) (EBinOp "*" (EVar "c") (ELit (LInt 8)))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig true "stripCR" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "stripCR" ((PVar "line")) (EIf (EApp (EApp (EVar "endsWith") (ELit (LString "\r"))) (EVar "line")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EApp (EVar "stringLength") (EVar "line")) (ELit (LInt 1)))) (EVar "line")) (EVar "line")))
(DTypeSig true "words" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "words" ((PVar "s")) (EBlock (DoLet false false (PVar "a") (EApp (EVar "toChars") (EVar "s"))) (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "a"))) (DoExpr (EApp (EApp (EApp (EVar "wordsFrom") (EVar "a")) (EVar "n")) (EApp (EApp (EApp (EVar "firstNonSpace") (EVar "a")) (ELit (LInt 0))) (EVar "n"))))))
(DTypeSig false "wordsFrom" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "wordsFrom" ((PVar "a") (PVar "n") (PVar "start")) (EIf (EBinOp ">=" (EVar "start") (EVar "n")) (EListLit) (EApp (EApp (EApp (EApp (EVar "wordsEmit") (EVar "a")) (EVar "n")) (EVar "start")) (EApp (EApp (EApp (EVar "firstSpace") (EVar "a")) (EVar "start")) (EVar "n")))))
(DTypeSig false "wordsEmit" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "wordsEmit" ((PVar "a") (PVar "n") (PVar "start") (PVar "e")) (EBinOp "::" (EApp (EApp (EApp (EVar "subChars") (EVar "a")) (EVar "start")) (EVar "e")) (EApp (EApp (EApp (EVar "wordsFrom") (EVar "a")) (EVar "n")) (EApp (EApp (EApp (EVar "firstNonSpace") (EVar "a")) (EVar "e")) (EVar "n")))))
(DTypeSig true "unlines" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "unlines" ((PVar "parts")) (EApp (EVar "stringConcat") (EApp (EVar "withNewlines") (EVar "parts"))))
(DTypeSig false "withNewlines" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "withNewlines" ((PList)) (EListLit))
(DFunDef false "withNewlines" ((PCons (PVar "p") (PVar "ps"))) (EBinOp "::" (EVar "p") (EBinOp "::" (EVar "nl") (EApp (EVar "withNewlines") (EVar "ps")))))
(DTypeSig false "nl" (TyCon "String"))
(DFunDef false "nl" () (ELit (LString "\n")))
(DTypeSig true "unwords" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "unwords" ((PVar "parts")) (EApp (EApp (EVar "join") (ELit (LString " "))) (EVar "parts")))
(DTypeSig true "dedent" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "dedent" ((PVar "s")) (EBlock (DoLet false false (PVar "ls") (EApp (EApp (EVar "map") (EVar "blankIfSpaceOnly")) (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EApp (EVar "dropOneNewline") (EVar "s"))))) (DoLet false false (PVar "k") (EApp (EVar "length") (EApp (EVar "commonMargin") (EVar "ls")))) (DoExpr (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EApp (EApp (EVar "map") (EApp (EVar "drop") (EVar "k"))) (EVar "ls"))))))
(DTypeSig true "indent" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "indent" ((PVar "prefix") (PVar "s")) (EBlock (DoLet false false (PVar "a") (EApp (EVar "toChars") (EVar "s"))) (DoExpr (EApp (EVar "stringConcat") (EApp (EApp (EApp (EApp (EVar "indentFrom") (EVar "prefix")) (EVar "a")) (EApp (EVar "arrayLength") (EVar "a"))) (ELit (LInt 0)))))))
(DTypeSig false "indentFrom" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "indentFrom" ((PVar "prefix") (PVar "a") (PVar "n") (PVar "start")) (EIf (EBinOp ">=" (EVar "start") (EVar "n")) (EListLit) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "e") (EApp (EApp (EApp (EVar "afterLineEnd") (EVar "a")) (EVar "n")) (EVar "start"))) (DoLet false false (PVar "piece") (EApp (EApp (EApp (EVar "subChars") (EVar "a")) (EVar "start")) (EVar "e"))) (DoLet false false (PVar "out") (EIf (EApp (EApp (EApp (EVar "allSpace") (EVar "a")) (EVar "start")) (EVar "e")) (EVar "piece") (EBinOp "++" (EVar "prefix") (EVar "piece")))) (DoExpr (EBinOp "::" (EVar "out") (EApp (EApp (EApp (EApp (EVar "indentFrom") (EVar "prefix")) (EVar "a")) (EVar "n")) (EVar "e"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "allSpace" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "allSpace" ((PVar "a") (PVar "i") (PVar "e")) (EIf (EBinOp ">=" (EVar "i") (EVar "e")) (EVar "True") (EIf (EVar "otherwise") (EBinOp "&&" (EApp (EVar "isSpace") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "a"))) (EApp (EApp (EApp (EVar "allSpace") (EVar "a")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "e"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "afterLineEnd" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "afterLineEnd" ((PVar "a") (PVar "n") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "n") (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "a")) (ELit (LChar "\r"))) (EIf (EBinOp "&&" (EBinOp "<" (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EVar "n")) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "a")) (ELit (LChar "\n")))) (EBinOp "+" (EVar "i") (ELit (LInt 2))) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EApp (EVar "isLineBreak") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "a"))) (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "afterLineEnd") (EVar "a")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "isLineBreak" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isLineBreak" ((PVar "c")) (EBlock (DoLet false false (PVar "k") (EApp (EVar "charCode") (EVar "c"))) (DoExpr (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "k") (ELit (LInt 10))) (EBinOp "==" (EVar "k") (ELit (LInt 11)))) (EBinOp "==" (EVar "k") (ELit (LInt 12)))) (EBinOp "&&" (EBinOp ">=" (EVar "k") (ELit (LInt 28))) (EBinOp "<=" (EVar "k") (ELit (LInt 30))))) (EBinOp "==" (EVar "k") (ELit (LInt 133)))) (EBinOp "==" (EVar "k") (ELit (LInt 8232)))) (EBinOp "==" (EVar "k") (ELit (LInt 8233)))))))
(DTypeSig false "dropOneNewline" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "dropOneNewline" ((PVar "s")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "\n"))) (EVar "s")) (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EVar "s")) (EVar "s")))
(DTypeSig false "isBlankLine" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isBlankLine" ((PVar "l")) (EBinOp "==" (EApp (EApp (EApp (EVar "indentRunLength") (EVar "l")) (EApp (EVar "length") (EVar "l"))) (ELit (LInt 0))) (EApp (EVar "length") (EVar "l"))))
(DTypeSig false "blankIfSpaceOnly" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "blankIfSpaceOnly" ((PVar "l")) (EIf (EApp (EVar "isBlankLine") (EVar "l")) (ELit (LString "")) (EVar "l")))
(DTypeSig false "leadingIndent" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "leadingIndent" ((PVar "l")) (EApp (EApp (EVar "take") (EApp (EApp (EApp (EVar "indentRunLength") (EVar "l")) (EApp (EVar "length") (EVar "l"))) (ELit (LInt 0)))) (EVar "l")))
(DTypeSig false "indentRunLength" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "indentRunLength" ((PVar "l") (PVar "n") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "i") (EVar "n")) (EApp (EVar "isIndentChar") (EApp (EApp (EVar "charAtStr") (EVar "l")) (EVar "i")))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "i") (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "isIndentChar" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isIndentChar" ((PVar "c")) (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar " "))) (EBinOp "==" (EVar "c") (ELit (LChar "\t")))))
(DTypeSig false "commonMargin" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "commonMargin" ((PList)) (ELit (LString "")))
(DFunDef false "commonMargin" ((PCons (PVar "l") (PVar "ls"))) (EIf (EBinOp "==" (EVar "l") (ELit (LString ""))) (EApp (EVar "commonMargin") (EVar "ls")) (EIf (EVar "otherwise") (EApp (EApp (EVar "sharedMargin") (EApp (EVar "leadingIndent") (EVar "l"))) (EVar "ls")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "sharedMargin" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "sharedMargin" ((PVar "m") (PList)) (EVar "m"))
(DFunDef false "sharedMargin" ((PVar "m") (PCons (PVar "l") (PVar "ls"))) (EIf (EBinOp "==" (EVar "l") (ELit (LString ""))) (EApp (EApp (EVar "sharedMargin") (EVar "m")) (EVar "ls")) (EIf (EVar "otherwise") (EApp (EApp (EVar "sharedMargin") (EApp (EApp (EVar "commonPrefix") (EVar "m")) (EApp (EVar "leadingIndent") (EVar "l")))) (EVar "ls")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "commonPrefix" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "commonPrefix" ((PVar "a") (PVar "b")) (EApp (EApp (EVar "take") (EApp (EApp (EApp (EVar "sharedLength") (EApp (EVar "toChars") (EVar "a"))) (EApp (EVar "toChars") (EVar "b"))) (ELit (LInt 0)))) (EVar "a")))
(DTypeSig false "sharedLength" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "sharedLength" ((PVar "a") (PVar "b") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "<" (EVar "i") (EApp (EVar "arrayLength") (EVar "a"))) (EBinOp "<" (EVar "i") (EApp (EVar "arrayLength") (EVar "b")))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "a")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "b")))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "i") (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig true "padLeft" (TyFun (TyCon "Int") (TyFun (TyCon "Char") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "padLeft" ((PVar "n") (PVar "c") (PVar "s")) (EIf (EBinOp ">=" (EApp (EVar "stringLength") (EVar "s")) (EVar "n")) (EVar "s") (EBinOp "++" (EApp (EApp (EVar "repeat") (EBinOp "-" (EVar "n") (EApp (EVar "stringLength") (EVar "s")))) (EApp (EVar "charToStr") (EVar "c"))) (EVar "s"))))
(DTypeSig true "padRight" (TyFun (TyCon "Int") (TyFun (TyCon "Char") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "padRight" ((PVar "n") (PVar "c") (PVar "s")) (EIf (EBinOp ">=" (EApp (EVar "stringLength") (EVar "s")) (EVar "n")) (EVar "s") (EBinOp "++" (EVar "s") (EApp (EApp (EVar "repeat") (EBinOp "-" (EVar "n") (EApp (EVar "stringLength") (EVar "s")))) (EApp (EVar "charToStr") (EVar "c"))))))
(DTypeSig true "center" (TyFun (TyCon "Int") (TyFun (TyCon "Char") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "center" ((PVar "n") (PVar "c") (PVar "s")) (EIf (EBinOp ">=" (EApp (EVar "stringLength") (EVar "s")) (EVar "n")) (EVar "s") (EBlock (DoLet false false (PVar "k") (EBinOp "-" (EVar "n") (EApp (EVar "stringLength") (EVar "s")))) (DoExpr (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "repeat") (EBinOp "/" (EVar "k") (ELit (LInt 2)))) (EApp (EVar "charToStr") (EVar "c"))) (EVar "s")) (EApp (EApp (EVar "repeat") (EBinOp "-" (EVar "k") (EBinOp "/" (EVar "k") (ELit (LInt 2))))) (EApp (EVar "charToStr") (EVar "c"))))))))
(DData Abstract "StrCursor" () ((variant "StrCursor" (ConPos (TyCon "String") (TyCon "Int")))) ())
(DTypeSig true "startCursor" (TyFun (TyCon "String") (TyCon "StrCursor")))
(DFunDef false "startCursor" ((PVar "s")) (EApp (EApp (EVar "StrCursor") (EVar "s")) (ELit (LInt 0))))
(DTypeSig true "nextChar" (TyFun (TyCon "StrCursor") (TyApp (TyCon "Option") (TyTuple (TyCon "Char") (TyCon "StrCursor")))))
(DFunDef false "nextChar" ((PCon "StrCursor" (PVar "s") (PVar "off"))) (EIf (EBinOp ">=" (EVar "off") (EApp (EVar "stringByteLength") (EVar "s"))) (EVar "None") (EBlock (DoLet false false (PTuple (PVar "c") (PVar "w")) (EApp (EApp (EVar "codepointAt") (EVar "s")) (EVar "off"))) (DoExpr (EApp (EVar "Some") (ETuple (EVar "c") (EApp (EApp (EVar "StrCursor") (EVar "s")) (EBinOp "+" (EVar "off") (EVar "w")))))))))
(DTypeSig false "codepointAt" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyTuple (TyCon "Char") (TyCon "Int")))))
(DFunDef false "codepointAt" ((PVar "s") (PVar "off")) (EBlock (DoLet false false (PVar "packed") (EApp (EApp (EVar "stringCodepointAtByte") (EVar "s")) (EVar "off"))) (DoLet false false (PVar "cp") (EBinOp "/" (EVar "packed") (ELit (LInt 8)))) (DoExpr (EMatch (EApp (EVar "charFromCode") (EVar "cp")) (arm (PCon "Some" (PVar "c")) () (ETuple (EVar "c") (EBinOp "-" (EVar "packed") (EBinOp "*" (EVar "cp") (ELit (LInt 8)))))) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "string.nextChar: the string holds a non-scalar codepoint"))))))))
(DTypeSig true "sliceBetween" (TyFun (TyCon "StrCursor") (TyFun (TyCon "StrCursor") (TyCon "String"))))
(DFunDef false "sliceBetween" ((PCon "StrCursor" (PVar "s") (PVar "a")) (PCon "StrCursor" PWild (PVar "b"))) (EApp (EApp (EApp (EVar "stringSliceBytes") (EVar "a")) (EVar "b")) (EVar "s")))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("core") ((mem "Ordering" true) (mem "Option" false))))
(DTypeSig true "isDigit" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isDigit" ((PVar "c")) (EBinOp "&&" (EBinOp ">=" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 48))) (EBinOp "<=" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 57)))))
(DTypeSig true "isAlpha" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isAlpha" ((PVar "c")) (EApp (EVar "charIsAlpha") (EVar "c")))
(DTypeSig true "isAlphaNum" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isAlphaNum" ((PVar "c")) (EBinOp "||" (EApp (EVar "charIsAlpha") (EVar "c")) (EApp (EVar "isDigit") (EVar "c"))))
(DTypeSig true "isSpace" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isSpace" ((PVar "c")) (EBlock (DoLet false false (PVar "k") (EApp (EVar "charCode") (EVar "c"))) (DoExpr (EIf (EBinOp "<" (EVar "k") (ELit (LInt 128))) (EBinOp "||" (EBinOp "&&" (EBinOp ">=" (EVar "k") (ELit (LInt 9))) (EBinOp "<=" (EVar "k") (ELit (LInt 13)))) (EBinOp "&&" (EBinOp ">=" (EVar "k") (ELit (LInt 28))) (EBinOp "<=" (EVar "k") (ELit (LInt 32))))) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "k") (ELit (LInt 133))) (EBinOp "==" (EVar "k") (ELit (LInt 160)))) (EBinOp "==" (EVar "k") (ELit (LInt 5760)))) (EBinOp "&&" (EBinOp ">=" (EVar "k") (ELit (LInt 8192))) (EBinOp "<=" (EVar "k") (ELit (LInt 8202))))) (EBinOp "==" (EVar "k") (ELit (LInt 8232)))) (EBinOp "==" (EVar "k") (ELit (LInt 8233)))) (EBinOp "==" (EVar "k") (ELit (LInt 8239)))) (EBinOp "==" (EVar "k") (ELit (LInt 8287)))) (EBinOp "==" (EVar "k") (ELit (LInt 12288))))))))
(DTypeSig true "isUpper" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isUpper" ((PVar "c")) (EApp (EVar "charIsUpper") (EVar "c")))
(DTypeSig true "isLower" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isLower" ((PVar "c")) (EApp (EVar "charIsLower") (EVar "c")))
(DTypeSig true "isPunct" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isPunct" ((PVar "c")) (EApp (EVar "charIsPunct") (EVar "c")))
(DTypeSig true "fromDigit" (TyFun (TyCon "Char") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "fromDigit" ((PVar "c")) (EApp (EApp (EVar "digitValueIn") (ELit (LInt 16))) (EApp (EVar "charCode") (EVar "c"))))
(DTypeSig true "toDigit" (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Char"))))
(DFunDef false "toDigit" ((PVar "n")) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 0))) (EBinOp "<=" (EVar "n") (ELit (LInt 9)))) (EApp (EVar "charFromCode") (EBinOp "+" (EVar "n") (ELit (LInt 48)))) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 10))) (EBinOp "<=" (EVar "n") (ELit (LInt 15)))) (EApp (EVar "charFromCode") (EBinOp "+" (EVar "n") (ELit (LInt 87)))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "fromChar" (TyFun (TyCon "Char") (TyCon "String")))
(DFunDef false "fromChar" ((PVar "c")) (EApp (EVar "charToStr") (EVar "c")))
(DTypeSig true "toChars" (TyFun (TyCon "String") (TyApp (TyCon "Array") (TyCon "Char"))))
(DFunDef false "toChars" ((PVar "s")) (EApp (EVar "stringToChars") (EVar "s")))
(DTypeSig true "fromChars" (TyFun (TyApp (TyCon "List") (TyCon "Char")) (TyCon "String")))
(DFunDef false "fromChars" ((PVar "cs")) (EApp (EVar "stringFromChars") (EApp (EVar "arrayFromList") (EVar "cs"))))
(DTypeSig true "toUtf8" (TyFun (TyCon "String") (TyApp (TyCon "Array") (TyCon "Int"))))
(DFunDef false "toUtf8" ((PVar "s")) (EApp (EVar "stringToUtf8Bytes") (EVar "s")))
(DTypeSig true "fromUtf8" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyCon "String")))
(DFunDef false "fromUtf8" ((PVar "bytes")) (EApp (EVar "stringFromUtf8Bytes") (EVar "bytes")))
(DTypeSig true "length#shadow" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "length#shadow" ((PVar "s")) (EApp (EVar "stringLength") (EVar "s")))
(DTypeSig true "byteLength" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "byteLength" ((PVar "s")) (EApp (EVar "utf8ByteLength") (EVar "s")))
(DTypeSig true "utf8ByteLength" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "utf8ByteLength" ((PVar "s")) (EApp (EVar "stringByteLength") (EVar "s")))
(DTypeSig true "toInt" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "toInt" ((PVar "s")) (EApp (EVar "stringToInt") (EVar "s")))
(DTypeSig true "fromIntRadix" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "fromIntRadix" ((PVar "radix") (PVar "n")) (EIf (EBinOp "||" (EBinOp "<" (EVar "radix") (ELit (LInt 2))) (EBinOp ">" (EVar "radix") (ELit (LInt 36)))) (EVar "None") (EBlock (DoLet false false (PVar "body") (EApp (EApp (EApp (EVar "radixDigitsFrom") (EVar "radix")) (EIf (EBinOp ">" (EVar "n") (ELit (LInt 0))) (EBinOp "-" (ELit (LInt 0)) (EVar "n")) (EVar "n"))) (ELit (LString "")))) (DoExpr (EApp (EVar "Some") (EIf (EBinOp "<" (EVar "n") (ELit (LInt 0))) (EBinOp "++" (ELit (LString "-")) (EVar "body")) (EVar "body")))))))
(DTypeSig false "radixDigitsFrom" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "radixDigitsFrom" ((PVar "radix") (PVar "m") (PVar "acc")) (EBlock (DoLet false false (PVar "d") (EBinOp "-" (ELit (LInt 0)) (EBinOp "%" (EVar "m") (EVar "radix")))) (DoLet false false (PVar "acc2") (EBinOp "++" (EApp (EApp (EApp (EVar "stringSlice") (EVar "d")) (EBinOp "+" (EVar "d") (ELit (LInt 1)))) (ELit (LString "0123456789abcdefghijklmnopqrstuvwxyz"))) (EVar "acc"))) (DoLet false false (PVar "q") (EBinOp "/" (EVar "m") (EVar "radix"))) (DoExpr (EIf (EBinOp "==" (EVar "q") (ELit (LInt 0))) (EVar "acc2") (EApp (EApp (EApp (EVar "radixDigitsFrom") (EVar "radix")) (EVar "q")) (EVar "acc2"))))))
(DTypeSig true "toIntRadix" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "toIntRadix" ((PVar "radix") (PVar "s")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "stringByteLength") (EVar "s"))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EBinOp "<" (EVar "radix") (ELit (LInt 2))) (EBinOp ">" (EVar "radix") (ELit (LInt 36)))) (EBinOp "==" (EVar "n") (ELit (LInt 0)))) (EVar "None") (EBlock (DoLet false false (PVar "negative") (EBinOp "==" (EBinOp "/" (EApp (EApp (EVar "stringCodepointAtByte") (EVar "s")) (ELit (LInt 0))) (ELit (LInt 8))) (ELit (LInt 45)))) (DoLet false false (PVar "start") (EIf (EVar "negative") (ELit (LInt 1)) (ELit (LInt 0)))) (DoExpr (EIf (EBinOp ">=" (EVar "start") (EVar "n")) (EVar "None") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "radixAccumulate") (EVar "radix")) (EVar "s")) (EVar "start")) (EVar "n"))) (ELam ((PVar "acc")) (EIf (EVar "negative") (EApp (EVar "Some") (EVar "acc")) (EIf (EBinOp "==" (EVar "acc") (EVar "intMinBound")) (EVar "None") (EApp (EVar "Some") (EBinOp "-" (ELit (LInt 0)) (EVar "acc"))))))))))))))
(DTypeSig false "radixAccumulate" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int")))))))
(DFunDef false "radixAccumulate" ((PVar "radix") (PVar "s") (PVar "start") (PVar "n")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EApp (EVar "Some") (EVar "acc")) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "digitValueIn") (EVar "radix")) (EBinOp "/" (EApp (EApp (EVar "stringCodepointAtByte") (EVar "s")) (EVar "i")) (ELit (LInt 8)))) (arm (PCon "Some" (PVar "d")) () (EIf (EBinOp "<" (EVar "acc") (EBinOp "/" (EBinOp "+" (EVar "intMinBound") (EVar "d")) (EVar "radix"))) (EVar "None") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EBinOp "*" (EVar "acc") (EVar "radix")) (EVar "d"))))) (arm (PCon "None") () (EVar "None"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "start")) (ELit (LInt 0)))))
(DTypeSig false "digitValueIn" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "digitValueIn" ((PVar "base") (PVar "c")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LInt 48))) (EBinOp "<=" (EVar "c") (ELit (LInt 57)))) (EBinOp "<" (EBinOp "-" (EVar "c") (ELit (LInt 48))) (EVar "base"))) (EApp (EVar "Some") (EBinOp "-" (EVar "c") (ELit (LInt 48)))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LInt 97))) (EBinOp "<=" (EVar "c") (ELit (LInt 122)))) (EBinOp "<" (EBinOp "-" (EVar "c") (ELit (LInt 87))) (EVar "base"))) (EApp (EVar "Some") (EBinOp "-" (EVar "c") (ELit (LInt 87)))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LInt 65))) (EBinOp "<=" (EVar "c") (ELit (LInt 90)))) (EBinOp "<" (EBinOp "-" (EVar "c") (ELit (LInt 55))) (EVar "base"))) (EApp (EVar "Some") (EBinOp "-" (EVar "c") (ELit (LInt 55)))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig true "toFloat" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Float"))))
(DFunDef false "toFloat" ((PVar "s")) (EApp (EVar "stringToFloat") (EVar "s")))
(DTypeSig true "toFixed" (TyFun (TyCon "Int") (TyFun (TyCon "Float") (TyCon "String"))))
(DFunDef false "toFixed" ((PVar "digits") (PVar "x")) (EApp (EApp (EVar "floatToFixed") (EApp (EApp (EMethodRef "max") (ELit (LInt 0))) (EApp (EApp (EMethodRef "min") (ELit (LInt 100))) (EVar "digits")))) (EVar "x")))
(DTypeSig true "groupThousands" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "groupThousands" ((PVar "n")) (EApp (EVar "groupSigned") (EApp (EVar "intToString") (EVar "n"))))
(DTypeSig false "groupSigned" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "groupSigned" ((PVar "s")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "-"))) (EVar "s")) (EBinOp "++" (ELit (LString "-")) (EApp (EVar "groupDigits") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (EApp (EVar "stringLength") (EVar "s"))) (EVar "s")))) (EIf (EVar "otherwise") (EApp (EVar "groupDigits") (EVar "s")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "groupDigits" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "groupDigits" ((PVar "s")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "stringLength") (EVar "s"))) (DoExpr (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 3))) (EVar "s") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "groupDigits") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EVar "n") (ELit (LInt 3)))) (EVar "s"))))) (ELit (LString ","))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EVar "n") (ELit (LInt 3)))) (EVar "n")) (EVar "s")))) (ELit (LString "")))))))
(DTypeSig true "startsWith" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "startsWith" ((PVar "prefix") (PVar "s")) (EApp (EApp (EVar "stringStartsWith") (EVar "prefix")) (EVar "s")))
(DTypeSig true "endsWith" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "endsWith" ((PVar "suffix") (PVar "s")) (EApp (EApp (EVar "stringEndsWith") (EVar "suffix")) (EVar "s")))
(DTypeSig true "stripPrefix" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "stripPrefix" ((PVar "prefix") (PVar "s")) (EIf (EApp (EApp (EVar "startsWith") (EVar "prefix")) (EVar "s")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "stringSlice") (EApp (EVar "stringLength") (EVar "prefix"))) (EApp (EVar "stringLength") (EVar "s"))) (EVar "s"))) (EVar "None")))
(DTypeSig true "stripSuffix" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "stripSuffix" ((PVar "suffix") (PVar "s")) (EIf (EApp (EApp (EVar "endsWith") (EVar "suffix")) (EVar "s")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EApp (EVar "stringLength") (EVar "s")) (EApp (EVar "stringLength") (EVar "suffix")))) (EVar "s"))) (EVar "None")))
(DTypeSig true "contains" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "contains" ((PVar "needle") (PVar "haystack")) (EApp (EVar "isSome") (EApp (EApp (EVar "indexOf") (EVar "needle")) (EVar "haystack"))))
(DTypeSig true "indexOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "indexOf" ((PVar "needle") (PVar "haystack")) (EApp (EApp (EVar "stringIndexOf") (EVar "needle")) (EVar "haystack")))
(DTypeSig true "lastIndexOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "lastIndexOf" ((PVar "needle") (PVar "haystack")) (EApp (EApp (EVar "stringLastIndexOf") (EVar "needle")) (EVar "haystack")))
(DTypeSig true "countOccurrences" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "countOccurrences" ((PVar "needle") (PVar "haystack")) (EApp (EApp (EVar "stringCountOccurrences") (EVar "needle")) (EVar "haystack")))
(DTypeSig true "prepend" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "prepend" ((PVar "pre") (PVar "s")) (EBinOp "++" (EVar "pre") (EVar "s")))
(DTypeSig true "concat" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "concat" ((PVar "parts")) (EApp (EVar "stringConcat") (EVar "parts")))
(DTypeSig true "join" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "join" ((PVar "sep") (PVar "parts")) (EApp (EApp (EVar "stringJoin") (EVar "sep")) (EVar "parts")))
(DTypeSig true "repeat" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "repeat" ((PVar "n") (PVar "s")) (EApp (EApp (EVar "repeatDbl") (EVar "n")) (EVar "s")))
(DTypeSig false "repeatDbl" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "repeatDbl" ((PVar "k") (PVar "s")) (EIf (EBinOp "<=" (EVar "k") (ELit (LInt 0))) (ELit (LString "")) (EBlock (DoLet false false (PVar "h") (EApp (EApp (EVar "repeatDbl") (EBinOp "/" (EVar "k") (ELit (LInt 2)))) (EVar "s"))) (DoExpr (EIf (EApp (EVar "isEven") (EVar "k")) (EBinOp "++" (EVar "h") (EVar "h")) (EBinOp "++" (EBinOp "++" (EVar "h") (EVar "h")) (EVar "s")))))))
(DTypeSig true "reverse" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "reverse" ((PVar "s")) (EApp (EVar "stringReverse") (EVar "s")))
(DTypeSig true "trimLeft" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "trimLeft" ((PVar "s")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "stringLength") (EVar "s"))) (DoExpr (EApp (EApp (EApp (EVar "stringSlice") (EApp (EApp (EApp (EApp (EVar "firstNonSpaceStr") (EVar "isSpace")) (EVar "s")) (ELit (LInt 0))) (EVar "n"))) (EVar "n")) (EVar "s")))))
(DTypeSig true "trimRight" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "trimRight" ((PVar "s")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "+" (EApp (EApp (EApp (EApp (EVar "lastNonSpaceStr") (EVar "isSpace")) (EVar "s")) (EBinOp "-" (EApp (EVar "stringLength") (EVar "s")) (ELit (LInt 1)))) (ELit (LInt 0))) (ELit (LInt 1)))) (EVar "s")))
(DTypeSig true "trim" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "trim" ((PVar "s")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "stringLength") (EVar "s"))) (DoLet false false (PVar "lo") (EApp (EApp (EApp (EApp (EVar "firstNonSpaceStr") (EVar "isSpace")) (EVar "s")) (ELit (LInt 0))) (EVar "n"))) (DoExpr (EApp (EApp (EApp (EVar "stringSlice") (EVar "lo")) (EBinOp "+" (EApp (EApp (EApp (EApp (EVar "lastNonSpaceStr") (EVar "isSpace")) (EVar "s")) (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "lo")) (ELit (LInt 1)))) (EVar "s")))))
(DTypeSig true "trimAscii" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "trimAscii" ((PVar "s")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "stringLength") (EVar "s"))) (DoLet false false (PVar "lo") (EApp (EApp (EApp (EApp (EVar "firstNonSpaceStr") (EVar "charIsSpace")) (EVar "s")) (ELit (LInt 0))) (EVar "n"))) (DoExpr (EApp (EApp (EApp (EVar "stringSlice") (EVar "lo")) (EBinOp "+" (EApp (EApp (EApp (EApp (EVar "lastNonSpaceStr") (EVar "charIsSpace")) (EVar "s")) (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "lo")) (ELit (LInt 1)))) (EVar "s")))))
(DTypeSig false "charAtStr" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Char"))))
(DFunDef false "charAtStr" ((PVar "s") (PVar "i")) (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EApp (EVar "toChars") (EApp (EApp (EApp (EVar "stringSlice") (EVar "i")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "s")))))
(DTypeSig false "firstNonSpaceStr" (TyFun (TyFun (TyCon "Char") (TyCon "Bool")) (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "firstNonSpaceStr" ((PVar "blank") (PVar "s") (PVar "i0") (PVar "n")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "n") (EIf (EApp (EVar "blank") (EApp (EApp (EVar "charAtStr") (EVar "s")) (EVar "i"))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "i") (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "lastNonSpaceStr" (TyFun (TyFun (TyCon "Char") (TyCon "Bool")) (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "lastNonSpaceStr" ((PVar "blank") (PVar "s") (PVar "i") (PVar "lo")) (EIf (EBinOp "<" (EVar "i") (EVar "lo")) (EBinOp "-" (EVar "lo") (ELit (LInt 1))) (EIf (EApp (EVar "blank") (EApp (EApp (EVar "charAtStr") (EVar "s")) (EVar "i"))) (EApp (EApp (EApp (EApp (EVar "lastNonSpaceStr") (EVar "blank")) (EVar "s")) (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "lo")) (EIf (EVar "otherwise") (EVar "i") (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "firstNonSpace" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "firstNonSpace" ((PVar "a") (PVar "i") (PVar "n")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "n") (EIf (EApp (EVar "isSpace") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "a"))) (EApp (EApp (EApp (EVar "firstNonSpace") (EVar "a")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "n")) (EIf (EVar "otherwise") (EVar "i") (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "firstSpace" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "firstSpace" ((PVar "a") (PVar "i") (PVar "n")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "n") (EIf (EApp (EVar "isSpace") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "a"))) (EVar "i") (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "firstSpace") (EVar "a")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "n")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "toUpper" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "toUpper" ((PVar "s")) (EApp (EVar "stringToUpper") (EVar "s")))
(DTypeSig true "toUpperAscii" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "toUpperAscii" ((PVar "s")) (EApp (EVar "stringToUpper") (EVar "s")))
(DTypeSig true "toLower" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "toLower" ((PVar "s")) (EApp (EVar "stringToLower") (EVar "s")))
(DTypeSig true "toLowerAscii" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "toLowerAscii" ((PVar "s")) (EApp (EVar "stringToLower") (EVar "s")))
(DTypeSig true "equalsIgnoreCaseAscii" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "equalsIgnoreCaseAscii" ((PVar "a") (PVar "b")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "stringByteLength") (EVar "a"))) (DoExpr (EBinOp "&&" (EBinOp "==" (EVar "n") (EApp (EVar "stringByteLength") (EVar "b"))) (EApp (EApp (EApp (EVar "foldedEqualFrom") (EVar "a")) (EVar "b")) (EVar "n"))))))
(DTypeSig false "foldedEqualFrom" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "foldedEqualFrom" ((PVar "a") (PVar "b") (PVar "n")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "True") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "pa") (EApp (EApp (EVar "stringCodepointAtByte") (EVar "a")) (EVar "i"))) (DoLet false false (PVar "ca") (EBinOp "/" (EVar "pa") (ELit (LInt 8)))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "asciiLowerCode") (EVar "ca")) (EApp (EVar "asciiLowerCode") (EBinOp "/" (EApp (EApp (EVar "stringCodepointAtByte") (EVar "b")) (EVar "i")) (ELit (LInt 8))))) (EApp (EVar "go") (EBinOp "-" (EBinOp "+" (EVar "i") (EVar "pa")) (EBinOp "*" (EVar "ca") (ELit (LInt 8))))) (EVar "False")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig true "asciiLowerCode" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "asciiLowerCode" ((PVar "c")) (EBinOp "+" (EVar "c") (EIf (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LInt 65))) (EBinOp "<=" (EVar "c") (ELit (LInt 90)))) (ELit (LInt 32)) (ELit (LInt 0)))))
(DTypeSig true "capitalize" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "capitalize" ((PVar "s")) (EIf (EBinOp "==" (EVar "s") (ELit (LString ""))) (ELit (LString "")) (EBinOp "++" (EApp (EVar "charToStr") (EApp (EVar "charToUpper") (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EApp (EVar "toChars") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "s")))))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (EApp (EVar "stringLength") (EVar "s"))) (EVar "s")))))
(DTypeSig true "replace" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "replace" ((PVar "old") (PVar "new") (PVar "s")) (EIf (EBinOp "==" (EVar "old") (ELit (LString ""))) (EVar "s") (EApp (EApp (EApp (EVar "replaceFirst") (EVar "old")) (EVar "new")) (EVar "s"))))
(DTypeSig false "replaceFirst" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "replaceFirst" ((PVar "old") (PVar "new") (PVar "s")) (EMatch (EApp (EApp (EVar "indexOf") (EVar "old")) (EVar "s")) (arm (PCon "None") () (EVar "s")) (arm (PCon "Some" (PVar "i")) () (EApp (EApp (EApp (EApp (EVar "spliceAt") (EVar "i")) (EApp (EVar "stringLength") (EVar "old"))) (EVar "new")) (EVar "s")))))
(DTypeSig false "spliceAt" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))))
(DFunDef false "spliceAt" ((PVar "i") (PVar "oldLen") (PVar "new") (PVar "s")) (EApp (EVar "stringConcat") (EListLit (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "i")) (EVar "s")) (EVar "new") (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EVar "i") (EVar "oldLen"))) (EApp (EVar "stringLength") (EVar "s"))) (EVar "s")))))
(DTypeSig true "replaceOnce" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "replaceOnce" ((PVar "old") (PVar "new") (PVar "s")) (EMatch (EApp (EApp (EVar "countOccurrences") (EVar "old")) (EVar "s")) (arm (PLit (LInt 1)) () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "replaceFirst") (EVar "old")) (EVar "new")) (EVar "s")))) (arm (PVar "n") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "expected 1 occurrence of `")) (EApp (EVar "$core.display") (EApp (EVar "quotedNeedle") (EVar "old")))) (ELit (LString "`, found "))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString "")))))))
(DTypeSig false "quotedNeedle" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "quotedNeedle" ((PVar "old")) (EBlock (DoLet false false (PVar "shown") (EApp (EApp (EVar "take") (ELit (LInt 60))) (EApp (EVar "firstLine") (EVar "old")))) (DoExpr (EIf (EBinOp "==" (EVar "shown") (EVar "old")) (EVar "shown") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "shown"))) (ELit (LString "…")))))))
(DTypeSig false "firstLine" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "firstLine" ((PVar "s")) (EMatch (EApp (EVar "lines") (EVar "s")) (arm (PList) () (ELit (LString ""))) (arm (PCons (PVar "l") PWild) () (EVar "l"))))
(DTypeSig true "cutBetween" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "String") (TyCon "String")))))))
(DFunDef false "cutBetween" ((PVar "start") (PVar "end") (PVar "s")) (EMatch (EApp (EApp (EVar "indexOf") (EVar "start")) (EVar "s")) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "start anchor `")) (EApp (EVar "$core.display") (EVar "start"))) (ELit (LString "` not found"))))) (arm (PCon "Some" (PVar "i")) () (EBlock (DoLet false false (PVar "afterStart") (EApp (EApp (EVar "drop") (EBinOp "+" (EVar "i") (EApp (EVar "stringLength") (EVar "start")))) (EVar "s"))) (DoExpr (EMatch (EApp (EApp (EVar "indexOf") (EVar "end")) (EVar "afterStart")) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "end anchor `")) (EApp (EVar "$core.display") (EVar "end"))) (ELit (LString "` not found after start"))))) (arm (PCon "Some" (PVar "j")) () (EApp (EVar "Ok") (ETuple (EApp (EApp (EVar "take") (EVar "i")) (EVar "s")) (EApp (EApp (EVar "take") (EVar "j")) (EVar "afterStart")) (EApp (EApp (EVar "drop") (EBinOp "+" (EVar "j") (EApp (EVar "stringLength") (EVar "end")))) (EVar "afterStart")))))))))))
(DTypeSig true "replaceAll" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "replaceAll" ((PVar "old") (PVar "new") (PVar "s")) (EIf (EBinOp "==" (EVar "old") (ELit (LString ""))) (EVar "s") (EApp (EApp (EApp (EVar "replaceAllGo") (EVar "old")) (EVar "new")) (EVar "s"))))
(DTypeSig false "replaceAllGo" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "replaceAllGo" ((PVar "old") (PVar "new") (PVar "s")) (EMatch (EApp (EApp (EVar "indexOf") (EVar "old")) (EVar "s")) (arm (PCon "None") () (EVar "s")) (arm (PCon "Some" PWild) () (EBlock (DoLet false false (PVar "a") (EApp (EVar "toChars") (EVar "s"))) (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "a"))) (DoLet false false (PVar "oA") (EApp (EVar "toChars") (EVar "old"))) (DoLet false false (PVar "ol") (EApp (EVar "arrayLength") (EVar "oA"))) (DoExpr (EApp (EVar "stringConcat") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "replaceAllGoFrom") (EVar "a")) (EVar "n")) (EVar "oA")) (EVar "ol")) (EVar "new")) (ELit (LInt 0))) (ELit (LInt 0))) (EListLit))))))))
(DTypeSig false "replaceAllGoFrom" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))))))
(DFunDef false "replaceAllGoFrom" ((PVar "a") (PVar "n") (PVar "oA") (PVar "ol") (PVar "new") (PVar "start0") (PVar "from0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "start") (PVar "from") (PVar "acc")) (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "sepFrom") (EVar "a")) (EVar "n")) (EVar "oA")) (EVar "ol")) (EVar "from")) (arm (PCon "None") () (EApp (EVar "reverseStrings") (EBinOp "::" (EApp (EApp (EApp (EVar "subChars") (EVar "a")) (EVar "start")) (EVar "n")) (EVar "acc")))) (arm (PCon "Some" (PVar "i")) () (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (EVar "ol"))) (EBinOp "+" (EVar "i") (EVar "ol"))) (EBinOp "::" (EVar "new") (EBinOp "::" (EApp (EApp (EApp (EVar "subChars") (EVar "a")) (EVar "start")) (EVar "i")) (EVar "acc"))))))))) (EApp (EApp (EApp (EVar "go") (EVar "start0")) (EVar "from0")) (EVar "acc0"))))
(DTypeSig false "reverseStrings" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "reverseStrings" ((PVar "xs")) (EApp (EApp (EVar "reverseStringsGo") (EVar "xs")) (EListLit)))
(DTypeSig false "reverseStringsGo" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "reverseStringsGo" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "reverseStringsGo" ((PCons (PVar "x") (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "reverseStringsGo") (EVar "rest")) (EBinOp "::" (EVar "x") (EVar "acc"))))
(DTypeSig true "sliceClamped" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "sliceClamped" ((PVar "lo") (PVar "hi") (PVar "s")) (EApp (EApp (EApp (EVar "stringSlice") (EVar "lo")) (EVar "hi")) (EVar "s")))
(DTypeSig true "take" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "take" ((PVar "n") (PVar "s")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "n")) (EVar "s")))
(DTypeSig true "drop" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "drop" ((PVar "n") (PVar "s")) (EApp (EApp (EApp (EVar "stringSlice") (EVar "n")) (EApp (EVar "stringLength") (EVar "s"))) (EVar "s")))
(DTypeSig true "splitAt" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "splitAt" ((PVar "n") (PVar "s")) (ETuple (EApp (EApp (EVar "take") (EVar "n")) (EVar "s")) (EApp (EApp (EVar "drop") (EVar "n")) (EVar "s"))))
(DTypeSig true "split" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "split" ((PVar "sep") (PVar "s")) (EIf (EBinOp "==" (EVar "sep") (ELit (LString ""))) (EListLit (EVar "s")) (EMatch (EApp (EApp (EVar "indexOf") (EVar "sep")) (EVar "s")) (arm (PCon "None") () (EListLit (EVar "s"))) (arm (PCon "Some" (PVar "first")) () (EBlock (DoLet false false (PVar "a") (EApp (EVar "toChars") (EVar "s"))) (DoLet false false (PVar "sepA") (EApp (EVar "toChars") (EVar "sep"))) (DoLet false false (PVar "width") (EApp (EVar "arrayLength") (EVar "sepA"))) (DoExpr (EBinOp "::" (EApp (EApp (EApp (EVar "subChars") (EVar "a")) (ELit (LInt 0))) (EVar "first")) (EApp (EApp (EApp (EApp (EApp (EVar "splitFrom") (EVar "a")) (EApp (EVar "arrayLength") (EVar "a"))) (EVar "sepA")) (EVar "width")) (EBinOp "+" (EVar "first") (EVar "width"))))))))))
(DTypeSig false "splitFrom" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "splitFrom" ((PVar "a") (PVar "n") (PVar "sepA") (PVar "sepLen") (PVar "start")) (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "sepFrom") (EVar "a")) (EVar "n")) (EVar "sepA")) (EVar "sepLen")) (EVar "start")) (arm (PCon "None") () (EListLit (EApp (EApp (EApp (EVar "subChars") (EVar "a")) (EVar "start")) (EVar "n")))) (arm (PCon "Some" (PVar "i")) () (EBinOp "::" (EApp (EApp (EApp (EVar "subChars") (EVar "a")) (EVar "start")) (EVar "i")) (EApp (EApp (EApp (EApp (EApp (EVar "splitFrom") (EVar "a")) (EVar "n")) (EVar "sepA")) (EVar "sepLen")) (EBinOp "+" (EVar "i") (EVar "sepLen")))))))
(DTypeSig false "sepFrom" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int"))))))))
(DFunDef false "sepFrom" ((PVar "a") (PVar "n") (PVar "sepA") (PVar "sepLen") (PVar "i")) (EIf (EBinOp ">" (EBinOp "+" (EVar "i") (EVar "sepLen")) (EVar "n")) (EVar "None") (EIf (EApp (EApp (EApp (EApp (EApp (EVar "sepAt") (EVar "a")) (EVar "sepA")) (EVar "sepLen")) (EVar "i")) (ELit (LInt 0))) (EApp (EVar "Some") (EVar "i")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EVar "sepFrom") (EVar "a")) (EVar "n")) (EVar "sepA")) (EVar "sepLen")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "sepAt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))))
(DFunDef false "sepAt" ((PVar "a") (PVar "sepA") (PVar "sepLen") (PVar "i") (PVar "k")) (EIf (EBinOp ">=" (EVar "k") (EVar "sepLen")) (EVar "True") (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (EVar "k"))) (EVar "a")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "k")) (EVar "sepA"))) (EApp (EApp (EApp (EApp (EApp (EVar "sepAt") (EVar "a")) (EVar "sepA")) (EVar "sepLen")) (EVar "i")) (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "False") (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "subChars" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "subChars" ((PVar "a") (PVar "lo") (PVar "hi")) (EApp (EVar "stringFromChars") (EApp (EApp (EVar "arrayMakeWith") (EBinOp "-" (EVar "hi") (EVar "lo"))) (ELam ((PVar "i")) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "lo") (EVar "i"))) (EVar "a"))))))
(DTypeSig true "lines" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "lines" ((PVar "s")) (EMatch (EApp (EApp (EVar "stringIndexOf") (ELit (LString "\n"))) (EVar "s")) (arm (PCon "None") () (EListLit (EApp (EVar "stripCR") (EVar "s")))) (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EVar "linesFrom") (EVar "s")) (EApp (EVar "stringByteLength") (EVar "s"))) (ELit (LInt 0))))))
(DTypeSig false "linesFrom" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "linesFrom" ((PVar "s") (PVar "n") (PVar "start")) (EBlock (DoLet false false (PVar "e") (EApp (EApp (EApp (EVar "newlineFrom") (EVar "s")) (EVar "n")) (EVar "start"))) (DoExpr (EIf (EBinOp ">=" (EVar "e") (EVar "n")) (EListLit (EApp (EVar "stripCR") (EApp (EApp (EApp (EVar "stringSliceBytes") (EVar "start")) (EVar "n")) (EVar "s")))) (EBinOp "::" (EApp (EVar "stripCR") (EApp (EApp (EApp (EVar "stringSliceBytes") (EVar "start")) (EVar "e")) (EVar "s"))) (EApp (EApp (EApp (EVar "linesFrom") (EVar "s")) (EVar "n")) (EBinOp "+" (EVar "e") (ELit (LInt 1)))))))))
(DTypeSig false "newlineFrom" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "newlineFrom" ((PVar "s") (PVar "n") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "n") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "packed") (EApp (EApp (EVar "stringCodepointAtByte") (EVar "s")) (EVar "i"))) (DoLet false false (PVar "c") (EBinOp "/" (EVar "packed") (ELit (LInt 8)))) (DoExpr (EIf (EBinOp "==" (EVar "c") (ELit (LInt 10))) (EVar "i") (EApp (EVar "go") (EBinOp "-" (EBinOp "+" (EVar "i") (EVar "packed")) (EBinOp "*" (EVar "c") (ELit (LInt 8)))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig true "stripCR" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "stripCR" ((PVar "line")) (EIf (EApp (EApp (EVar "endsWith") (ELit (LString "\r"))) (EVar "line")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EApp (EVar "stringLength") (EVar "line")) (ELit (LInt 1)))) (EVar "line")) (EVar "line")))
(DTypeSig true "words" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "words" ((PVar "s")) (EBlock (DoLet false false (PVar "a") (EApp (EVar "toChars") (EVar "s"))) (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "a"))) (DoExpr (EApp (EApp (EApp (EVar "wordsFrom") (EVar "a")) (EVar "n")) (EApp (EApp (EApp (EVar "firstNonSpace") (EVar "a")) (ELit (LInt 0))) (EVar "n"))))))
(DTypeSig false "wordsFrom" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "wordsFrom" ((PVar "a") (PVar "n") (PVar "start")) (EIf (EBinOp ">=" (EVar "start") (EVar "n")) (EListLit) (EApp (EApp (EApp (EApp (EVar "wordsEmit") (EVar "a")) (EVar "n")) (EVar "start")) (EApp (EApp (EApp (EVar "firstSpace") (EVar "a")) (EVar "start")) (EVar "n")))))
(DTypeSig false "wordsEmit" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "wordsEmit" ((PVar "a") (PVar "n") (PVar "start") (PVar "e")) (EBinOp "::" (EApp (EApp (EApp (EVar "subChars") (EVar "a")) (EVar "start")) (EVar "e")) (EApp (EApp (EApp (EVar "wordsFrom") (EVar "a")) (EVar "n")) (EApp (EApp (EApp (EVar "firstNonSpace") (EVar "a")) (EVar "e")) (EVar "n")))))
(DTypeSig true "unlines" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "unlines" ((PVar "parts")) (EApp (EVar "stringConcat") (EApp (EVar "withNewlines") (EVar "parts"))))
(DTypeSig false "withNewlines" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "withNewlines" ((PList)) (EListLit))
(DFunDef false "withNewlines" ((PCons (PVar "p") (PVar "ps"))) (EBinOp "::" (EVar "p") (EBinOp "::" (EVar "nl") (EApp (EVar "withNewlines") (EVar "ps")))))
(DTypeSig false "nl" (TyCon "String"))
(DFunDef false "nl" () (ELit (LString "\n")))
(DTypeSig true "unwords" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "unwords" ((PVar "parts")) (EApp (EApp (EVar "join") (ELit (LString " "))) (EVar "parts")))
(DTypeSig true "dedent" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "dedent" ((PVar "s")) (EBlock (DoLet false false (PVar "ls") (EApp (EApp (EMethodRef "map") (EVar "blankIfSpaceOnly")) (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EApp (EVar "dropOneNewline") (EVar "s"))))) (DoLet false false (PVar "k") (EApp (EVar "length#shadow") (EApp (EVar "commonMargin") (EVar "ls")))) (DoExpr (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "drop") (EVar "k"))) (EVar "ls"))))))
(DTypeSig true "indent" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "indent" ((PVar "prefix") (PVar "s")) (EBlock (DoLet false false (PVar "a") (EApp (EVar "toChars") (EVar "s"))) (DoExpr (EApp (EVar "stringConcat") (EApp (EApp (EApp (EApp (EVar "indentFrom") (EVar "prefix")) (EVar "a")) (EApp (EVar "arrayLength") (EVar "a"))) (ELit (LInt 0)))))))
(DTypeSig false "indentFrom" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "indentFrom" ((PVar "prefix") (PVar "a") (PVar "n") (PVar "start")) (EIf (EBinOp ">=" (EVar "start") (EVar "n")) (EListLit) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "e") (EApp (EApp (EApp (EVar "afterLineEnd") (EVar "a")) (EVar "n")) (EVar "start"))) (DoLet false false (PVar "piece") (EApp (EApp (EApp (EVar "subChars") (EVar "a")) (EVar "start")) (EVar "e"))) (DoLet false false (PVar "out") (EIf (EApp (EApp (EApp (EVar "allSpace") (EVar "a")) (EVar "start")) (EVar "e")) (EVar "piece") (EBinOp "++" (EVar "prefix") (EVar "piece")))) (DoExpr (EBinOp "::" (EVar "out") (EApp (EApp (EApp (EApp (EVar "indentFrom") (EVar "prefix")) (EVar "a")) (EVar "n")) (EVar "e"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "allSpace" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "allSpace" ((PVar "a") (PVar "i") (PVar "e")) (EIf (EBinOp ">=" (EVar "i") (EVar "e")) (EVar "True") (EIf (EVar "otherwise") (EBinOp "&&" (EApp (EVar "isSpace") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "a"))) (EApp (EApp (EApp (EVar "allSpace") (EVar "a")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "e"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "afterLineEnd" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "afterLineEnd" ((PVar "a") (PVar "n") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "n") (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "a")) (ELit (LChar "\r"))) (EIf (EBinOp "&&" (EBinOp "<" (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EVar "n")) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "a")) (ELit (LChar "\n")))) (EBinOp "+" (EVar "i") (ELit (LInt 2))) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EApp (EVar "isLineBreak") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "a"))) (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "afterLineEnd") (EVar "a")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "isLineBreak" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isLineBreak" ((PVar "c")) (EBlock (DoLet false false (PVar "k") (EApp (EVar "charCode") (EVar "c"))) (DoExpr (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "k") (ELit (LInt 10))) (EBinOp "==" (EVar "k") (ELit (LInt 11)))) (EBinOp "==" (EVar "k") (ELit (LInt 12)))) (EBinOp "&&" (EBinOp ">=" (EVar "k") (ELit (LInt 28))) (EBinOp "<=" (EVar "k") (ELit (LInt 30))))) (EBinOp "==" (EVar "k") (ELit (LInt 133)))) (EBinOp "==" (EVar "k") (ELit (LInt 8232)))) (EBinOp "==" (EVar "k") (ELit (LInt 8233)))))))
(DTypeSig false "dropOneNewline" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "dropOneNewline" ((PVar "s")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "\n"))) (EVar "s")) (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EVar "s")) (EVar "s")))
(DTypeSig false "isBlankLine" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isBlankLine" ((PVar "l")) (EBinOp "==" (EApp (EApp (EApp (EVar "indentRunLength") (EVar "l")) (EApp (EVar "length#shadow") (EVar "l"))) (ELit (LInt 0))) (EApp (EVar "length#shadow") (EVar "l"))))
(DTypeSig false "blankIfSpaceOnly" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "blankIfSpaceOnly" ((PVar "l")) (EIf (EApp (EVar "isBlankLine") (EVar "l")) (ELit (LString "")) (EVar "l")))
(DTypeSig false "leadingIndent" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "leadingIndent" ((PVar "l")) (EApp (EApp (EVar "take") (EApp (EApp (EApp (EVar "indentRunLength") (EVar "l")) (EApp (EVar "length#shadow") (EVar "l"))) (ELit (LInt 0)))) (EVar "l")))
(DTypeSig false "indentRunLength" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "indentRunLength" ((PVar "l") (PVar "n") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "i") (EVar "n")) (EApp (EVar "isIndentChar") (EApp (EApp (EVar "charAtStr") (EVar "l")) (EVar "i")))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "i") (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "isIndentChar" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isIndentChar" ((PVar "c")) (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar " "))) (EBinOp "==" (EVar "c") (ELit (LChar "\t")))))
(DTypeSig false "commonMargin" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "commonMargin" ((PList)) (ELit (LString "")))
(DFunDef false "commonMargin" ((PCons (PVar "l") (PVar "ls"))) (EIf (EBinOp "==" (EVar "l") (ELit (LString ""))) (EApp (EVar "commonMargin") (EVar "ls")) (EIf (EVar "otherwise") (EApp (EApp (EVar "sharedMargin") (EApp (EVar "leadingIndent") (EVar "l"))) (EVar "ls")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "sharedMargin" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "sharedMargin" ((PVar "m") (PList)) (EVar "m"))
(DFunDef false "sharedMargin" ((PVar "m") (PCons (PVar "l") (PVar "ls"))) (EIf (EBinOp "==" (EVar "l") (ELit (LString ""))) (EApp (EApp (EVar "sharedMargin") (EVar "m")) (EVar "ls")) (EIf (EVar "otherwise") (EApp (EApp (EVar "sharedMargin") (EApp (EApp (EVar "commonPrefix") (EVar "m")) (EApp (EVar "leadingIndent") (EVar "l")))) (EVar "ls")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "commonPrefix" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "commonPrefix" ((PVar "a") (PVar "b")) (EApp (EApp (EVar "take") (EApp (EApp (EApp (EVar "sharedLength") (EApp (EVar "toChars") (EVar "a"))) (EApp (EVar "toChars") (EVar "b"))) (ELit (LInt 0)))) (EVar "a")))
(DTypeSig false "sharedLength" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "sharedLength" ((PVar "a") (PVar "b") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "<" (EVar "i") (EApp (EVar "arrayLength") (EVar "a"))) (EBinOp "<" (EVar "i") (EApp (EVar "arrayLength") (EVar "b")))) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "a")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "b")))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "i") (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig true "padLeft" (TyFun (TyCon "Int") (TyFun (TyCon "Char") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "padLeft" ((PVar "n") (PVar "c") (PVar "s")) (EIf (EBinOp ">=" (EApp (EVar "stringLength") (EVar "s")) (EVar "n")) (EVar "s") (EBinOp "++" (EApp (EApp (EVar "repeat") (EBinOp "-" (EVar "n") (EApp (EVar "stringLength") (EVar "s")))) (EApp (EVar "charToStr") (EVar "c"))) (EVar "s"))))
(DTypeSig true "padRight" (TyFun (TyCon "Int") (TyFun (TyCon "Char") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "padRight" ((PVar "n") (PVar "c") (PVar "s")) (EIf (EBinOp ">=" (EApp (EVar "stringLength") (EVar "s")) (EVar "n")) (EVar "s") (EBinOp "++" (EVar "s") (EApp (EApp (EVar "repeat") (EBinOp "-" (EVar "n") (EApp (EVar "stringLength") (EVar "s")))) (EApp (EVar "charToStr") (EVar "c"))))))
(DTypeSig true "center" (TyFun (TyCon "Int") (TyFun (TyCon "Char") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "center" ((PVar "n") (PVar "c") (PVar "s")) (EIf (EBinOp ">=" (EApp (EVar "stringLength") (EVar "s")) (EVar "n")) (EVar "s") (EBlock (DoLet false false (PVar "k") (EBinOp "-" (EVar "n") (EApp (EVar "stringLength") (EVar "s")))) (DoExpr (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "repeat") (EBinOp "/" (EVar "k") (ELit (LInt 2)))) (EApp (EVar "charToStr") (EVar "c"))) (EVar "s")) (EApp (EApp (EVar "repeat") (EBinOp "-" (EVar "k") (EBinOp "/" (EVar "k") (ELit (LInt 2))))) (EApp (EVar "charToStr") (EVar "c"))))))))
(DData Abstract "StrCursor" () ((variant "StrCursor" (ConPos (TyCon "String") (TyCon "Int")))) ())
(DTypeSig true "startCursor" (TyFun (TyCon "String") (TyCon "StrCursor")))
(DFunDef false "startCursor" ((PVar "s")) (EApp (EApp (EVar "StrCursor") (EVar "s")) (ELit (LInt 0))))
(DTypeSig true "nextChar" (TyFun (TyCon "StrCursor") (TyApp (TyCon "Option") (TyTuple (TyCon "Char") (TyCon "StrCursor")))))
(DFunDef false "nextChar" ((PCon "StrCursor" (PVar "s") (PVar "off"))) (EIf (EBinOp ">=" (EVar "off") (EApp (EVar "stringByteLength") (EVar "s"))) (EVar "None") (EBlock (DoLet false false (PTuple (PVar "c") (PVar "w")) (EApp (EApp (EVar "codepointAt") (EVar "s")) (EVar "off"))) (DoExpr (EApp (EVar "Some") (ETuple (EVar "c") (EApp (EApp (EVar "StrCursor") (EVar "s")) (EBinOp "+" (EVar "off") (EVar "w")))))))))
(DTypeSig false "codepointAt" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyTuple (TyCon "Char") (TyCon "Int")))))
(DFunDef false "codepointAt" ((PVar "s") (PVar "off")) (EBlock (DoLet false false (PVar "packed") (EApp (EApp (EVar "stringCodepointAtByte") (EVar "s")) (EVar "off"))) (DoLet false false (PVar "cp") (EBinOp "/" (EVar "packed") (ELit (LInt 8)))) (DoExpr (EMatch (EApp (EVar "charFromCode") (EVar "cp")) (arm (PCon "Some" (PVar "c")) () (ETuple (EVar "c") (EBinOp "-" (EVar "packed") (EBinOp "*" (EVar "cp") (ELit (LInt 8)))))) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "string.nextChar: the string holds a non-scalar codepoint"))))))))
(DTypeSig true "sliceBetween" (TyFun (TyCon "StrCursor") (TyFun (TyCon "StrCursor") (TyCon "String"))))
(DFunDef false "sliceBetween" ((PCon "StrCursor" (PVar "s") (PVar "a")) (PCon "StrCursor" PWild (PVar "b"))) (EApp (EApp (EApp (EVar "stringSliceBytes") (EVar "a")) (EVar "b")) (EVar "s")))
