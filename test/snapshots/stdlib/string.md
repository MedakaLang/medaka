# META
source_lines=2098
stages=DESUGAR,MARK
# SOURCE
{- | Operations on text: splitting, joining, searching, replacing and trimming.

   A string is an immutable sequence of Unicode codepoints, and a `Char` is
   one codepoint. Positions and lengths count codepoints, not bytes and not
   grapheme clusters. Case mapping (`toUpper`, `toLower`, `capitalize`)
   follows Unicode and does not depend on locale; `toUpperAscii` and
   `toLowerAscii` change ASCII letters only.

   `length s` counts codepoints; `byteLength` counts UTF-8 bytes.
   Use `s == ""` to test whether a string is empty.

   The tests on one character, such as `char.isDigit`, are in `char`. A
   number is read from text and written as text by its own module:
   `int.parse`, `int.toString`, `float.parse`, `float.toFixed`.

   The guide's [section on strings](../guide/06-working-with-data.md#strings)
   covers splitting, joining, trimming and interpolation. -}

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
-- List/Array duals: `arrayFromList` and the prelude's `toList` convert in one call.

import core.{Ordering(..), Option}
import char.{isAlphaNumAscii, isDigit, isSpace, isUpperAscii}
import seq.{Seq, unfold}

-- `Debug String`/`Debug Char` and the other primitive instances live in the
-- prelude (`core.mdk`), so they resolve without importing `string`.

-- # Conversion

-- | A string holding one character.
export
fromChar : Char -> String
fromChar c = charToStr c

{- | The codepoints of a string, as an array.

   The prelude's `toList` turns the result into a `List Char` when one is needed.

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

{- | The number of bytes in the string's UTF-8 encoding.

   At least the codepoint count, and larger when the string has non-ASCII
   characters.

   > byteLength "héllo"
   6 -}
export
byteLength : String -> Int
byteLength s = stringByteLength s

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

{- | The position of the first occurrence of `needle` in `haystack` at or
   after position `from`, or `None`.

   The position is counted from the start of `haystack`, as `indexOf`
   counts it, not from `from`, so a loop that resumes after each hit passes
   the hit's position plus one as `from`. A `from` below `0` counts as `0`.
   An empty needle is found at `from`, and nowhere when `from` is past the
   end of the string.

   > indexOfFrom 2 "l" "hello"
   Some 2
   > indexOfFrom 3 "l" "hello"
   Some 3
   > indexOfFrom 4 "l" "hello"
   None -}
export
indexOfFrom : Int -> String -> String -> Option Int
indexOfFrom from needle haystack =
  let n = stringLength haystack
  if from > n then
    None
  else
    let lo = if from < 0 then 0 else from
    if needle == "" then Some lo else findFrom needle n lo haystack

{- | The positions of every occurrence of `needle` in `haystack`, in
   increasing order.

   Occurrences are counted as `countOccurrences` counts them: each search
   resumes after the end of the previous match, so matches do not overlap.
   An empty needle has none.

   > indicesOf "l" "hello"
   [2, 3]
   > indicesOf "aa" "aaaaa"
   [0, 2]
   > indicesOf "z" "hello"
   [] -}
export
indicesOf : String -> String -> List Int
indicesOf needle haystack =
  if needle == "" then
    []
  else
    indicesFrom needle (stringLength needle) (stringLength haystack) 0 haystack

-- The characters a first `findWindowed` window spans beyond the needle's length.
findWindow : Int
findWindow = 64

-- The positions of the occurrences at or after `lo`, with the length of
-- the needle `m` and of the haystack `n`.
indicesFrom : String -> Int -> Int -> Int -> String -> List Int
indicesFrom needle m n lo0 haystack = go lo0
  where
    go lo = match findFrom needle n lo haystack
      None => []
      Some i => i :: go (i + m)

-- The first occurrence of a non-empty needle at or after `lo` in a haystack
-- of `n` characters. When every character is one byte a position is a byte
-- offset, so the search starts at `lo` and copies nothing.
findFrom : String -> Int -> Int -> String -> Option Int
findFrom needle n lo haystack =
  if stringByteLength haystack == n then
    let i = stringFindBytesFrom needle haystack lo
    if i < 0 then None else Some i
  else
    findWindowed needle n lo haystack (stringLength needle + findWindow)

-- `findFrom` for a haystack with a character wider than one byte, searching
-- the `w` characters from `lo` and doubling `w` on a miss until the window
-- reaches the end of the haystack. A needle that fits in the window and
-- starts first is found by the window's own search, so the first hit in a
-- window is the first hit in the string, and a hit at distance d is found
-- after copying O(d) characters rather than the whole suffix.
findWindowed : String -> Int -> Int -> String -> Int -> Option Int
findWindowed needle n lo haystack w0 = go w0
  where
    go w =
      let hi = min (lo + w) n
      -- Bound: the window doubles on a miss, so the slices sum to O(distance to the hit); the cursor cache resumes the codepoint walk at the previous slice.
      -- lint-disable-next-line rule-reslice-in-loop
      match stringIndexOf needle (stringSlice lo hi haystack)
        Some i => Some (lo + i)
        None => if hi >= n then None else go (w * 2)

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
   text: HTTP header values, SQL number text.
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
lastNonSpaceStr blank s i0 lo = go i0
  where
    go i
      | i < lo = lo - 1
      -- Bound: one string probed backward from the end over its whitespace run; same bound as firstNonSpaceStr, native-linear and WasmGC-quadratic.
      -- lint-disable-next-line rule-reslice-in-loop
      | blank (charAtStr s i) = go (i - 1)
      | otherwise = i

firstNonSpace : Array Char -> Int -> Int -> Int
firstNonSpace a i0 n = go i0
  where
    go i
      | i >= n = n
      | isSpace (arrayGetUnsafe i a) = go (i + 1)
      | otherwise = i

firstSpace : Array Char -> Int -> Int -> Int
firstSpace a i0 n = go i0
  where
    go i
      | i >= n = n
      | isSpace (arrayGetUnsafe i a) = i
      | otherwise = go (i + 1)

{- | The string with every letter in uppercase, by Unicode's full case mapping.

   The mapping does not depend on locale, and one letter can become several:
   `ß` becomes `SS`. Characters without an uppercase form are unchanged. Use
   `toUpperAscii` to change only the ASCII letters.

   > toUpper "straße"
   "STRASSE"
   > toUpper "héllo"
   "HÉLLO" -}
export
toUpper : String -> String
toUpper s = if isAsciiText s then stringToUpper s else mapAll Upper s

{- | The string with every lowercase ASCII letter in uppercase.

   Every other code point is unchanged, so `ß` stays `ß`.

   > toUpperAscii "straße"
   "STRAßE" -}
export
toUpperAscii : String -> String
toUpperAscii s = stringToUpper s

{- | The string with every letter in lowercase, by Unicode's full case mapping.

   The mapping does not depend on locale. `Σ` becomes the final form `ς` at
   the end of a word and `σ` elsewhere, so `toLower (a ++ b)` can differ from
   `toLower a ++ toLower b`. Characters without a lowercase form are
   unchanged. Use `toLowerAscii` to change only the ASCII letters.

   > toLower "ΟΔΥΣΣΕΥΣ"
   "οδυσσευς"
   > toLower "HÉLLO"
   "héllo" -}
export
toLower : String -> String
toLower s = if isAsciiText s then stringToLower s else mapAll Lower s

{- | The string with every uppercase ASCII letter in lowercase.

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

{- | The string with its first character in titlecase and the rest unchanged.

   Titlecase is Unicode's mapping for the start of a word: it differs from
   uppercase for digraphs such as `ǆ`, which becomes `ǅ` rather than `Ǆ`, and
   one character can become several, as `ß` does.

   > capitalize "élan"
   "Élan"
   > capitalize "ǆungla"
   "ǅungla" -}
export
capitalize : String -> String
capitalize s =
  if s == "" then
    ""
  else
    mapAll Title (stringSlice 0 1 s) ++ stringSlice 1 (stringLength s) s

{- | The string with the first occurrence of `old` replaced by `new`.

   Unchanged when `old` is absent or empty.

   > replaceFirst "l" "L" "hello"
   "heLlo" -}
export
replaceFirst : String -> String -> String -> String
replaceFirst old new s =
  if old == "" then
    s
  else match indexOf old s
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

   The message goes on to say where. For occurrences in a string of more
   than one line it gives the lines they begin on, the first five when
   there are more. For none, when the lines `old` begins with are lines of
   `s`, it gives the line they are at and the first line of `old` that
   differs from the line there, with 200 characters of each quoted.
   Otherwise it quotes the line of `s` nearest the first line of `old`: the
   first that holds it with the space around it taken off, or else the one
   that begins with most of it, when that is at least half of it.

   > replaceOnce "b\nx" "y" "a\nb\nc"
   Err "expected 1 occurrence of `b…`, found 0; its first line is at line 2, and its line 2 differs at column 1:\n  wanted: \"x\"\n  found:  \"c\""
   > replaceOnce " b" "y" "a\nb\nb"
   Err "expected 1 occurrence of ` b`, found 0; the nearest is line 2: \"b\""
   > replaceOnce "b" "y" "a\nb\nb"
   Err "expected 1 occurrence of `b`, found 2, on lines 2 and 3"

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
replaceOnce old new s = replaceExactly 1 old new s

{- | The string with every occurrence of `old` replaced by `new`, provided
   `old` occurs exactly `count` times.

   `Err` when it occurs any other number of times, with the message
   `replaceOnce` gives and `count` as the number expected. A `count` of `0`
   asks that `old` be absent and answers the string as it is.

   > replaceExactly 2 "l" "L" "hello"
   Ok "heLLo"
   > replaceExactly 2 "l" "L" "help"
   Err "expected 2 occurrences of `l`, found 1"
   > replaceExactly 0 "z" "Z" "hello"
   Ok "hello" -}
export
replaceExactly : Int -> String -> String -> String -> Result String String
replaceExactly count old new s =
  let found = countOccurrences old s
  if found == count then
    Ok (replaceAll old new s)
  else
    Err (occurrenceError count old s found)

{- | The string with every occurrence of the word `old` replaced by `new`,
   provided there are exactly `count`.

   An occurrence counts when no ASCII letter, digit or `_` runs on from it: a
   longer word that holds `old` is not counted and stays. An end of `old` that
   is none of these itself needs nothing beside it. `Err` when the count is
   another, which also says how many occurrences are inside longer words.

   > replaceWordExactly 2 "n" "m" "n + n in"
   Ok "m + m in"
   > replaceWordExactly 1 "cat" "dog" "concat cats"
   Err "expected 1 occurrence of the word `cat`, found 0, and 2 inside longer words"
   > replaceWordExactly 1 "--old" "--new" "a --old b"
   Ok "a --new b" -}
export
replaceWordExactly : Int -> String -> String -> String -> Result String String
replaceWordExactly count old new s = go (if old == "" then [s] else split old s) "" 0 0 []
  where
    -- The pieces are what is between the occurrences of `old`. `left` is the
    -- text before the next piece, read when the piece is empty. `acc` holds
    -- the output so far, latest first.
    go (piece :: rest@(next :: others)) left found held acc =
      let before = if piece == "" then left else piece
      let after = if next == "" && not (isEmpty others) then old else next
      if joinsWord before old || joinsWord old after then
        go rest old found (held + 1) (old :: piece :: acc)
      else
        go rest old (found + 1) held (new :: piece :: acc)
    go pieces _ found held acc =
      if found == count then
        Ok (stringConcat (reversedList acc ++ pieces))
      else
        Err (wordCountError count old found held)

wordCountError : Int -> String -> Int -> Int -> String
wordCountError wanted old found held =
  let noun = if wanted == 1 then "occurrence" else "occurrences"
  let inside = match held
    0 => ""
    1 => ", and 1 inside a longer word"
    _ => ", and \{held} inside longer words"
  "expected \{wanted} \{noun} of the word `\{quotedNeedle old}`, found \{found}\{inside}"

-- Whether the last character of `a` and the first of `b` are of one word.
joinsWord : String -> String -> Bool
joinsWord a b =
  let n = stringLength a
  a /= ""
    && b /= ""
    && isWordText (stringSlice (n - 1) n a)
    && isWordText (stringSlice 0 1 b)

isWordText : String -> Bool
isWordText c = c == "_" || any isAlphaNumAscii c

{- | The string with its lines `first` to `last` replaced by `new`, provided
   line `first` is `expected`. Lines count from 1.

   `new` is whole lines, each with its line break, and `""` deletes the
   lines. `Err` when line `first` is another text, which says what it is and
   which line is `expected` when one is, or when the string has no such lines.

   > replaceLines 2 3 "b" "x\n" "a\nb\nc\nd\n"
   Ok "a\nx\nd\n"
   > replaceLines 2 2 "b" "" "a\nb\nc\n"
   Ok "a\nc\n"
   > replaceLines 1 2 "b" "" "a\nb\nc\n"
   Err "expected line 1 to be \"b\", found \"a\"; line 2 is"
   > replaceLines 2 9 "b" "" "a\nb\nc\n"
   Err "no lines 2 to 9 in a text of 3 lines" -}
export
replaceLines : Int -> Int -> String -> String -> String -> Result String String
replaceLines first last expected new s =
  let rows = split "\n" s
  let total = listLength rows - (if s == "" || endsWith "\n" s then 1 else 0)
  if first < 1 || last < first || last > total then
    Err
      "no lines \{first} to \{last} in a text of \{total} \{if total == 1 then "line" else "lines"}"
  else
    let found = nthOr "" (first - 1) rows
    if found == expected then
      let (above, rest) = splitRows (first - 1) rows []
      let (_, below) = splitRows (last - first + 1) rest []
      Ok (stringConcat [unlines above, new, join "\n" below])
    else
      let elsewhere = match rowOf expected rows 1
        Some n => "; line \{n} is"
        None => ""
      Err
        "expected line \{first} to be \{debug expected}, found \{debug found}\{elsewhere}"

-- The first `n` of `rows`, and the rest. `acc` is the rows taken, latest first.
splitRows : Int -> List String -> List String -> (List String, List String)
splitRows n (row :: rest) acc
  | n > 0 = splitRows (n - 1) rest (row :: acc)
splitRows _ rows acc = (reversedList acc, rows)

-- The place of `row` in the rows, the first of which is `n`.
rowOf : String -> List String -> Int -> Option Int
rowOf _ [] _ = None
rowOf row (r :: rest) n = if r == row then Some n else rowOf row rest (n + 1)

{- | The string after every pair's replacement, made in order: each pair is
   an `old` text and the `new` text that takes its place.

   Each `old` must occur exactly once in the string as the pairs before it
   left it. `Err` at the first that does not, with the message `replaceOnce`
   gives after the pair's position in the list, counted from 1. A line number
   in the message counts lines of the string as the earlier pairs left it.

   > replaceEach [("a", "b"), ("c", "d")] "a c"
   Ok "b d"
   > replaceEach [("a", "c"), ("c", "d")] "a"
   Ok "d"
   > replaceEach [("a", "b"), ("z", "d")] "a c"
   Err "replacement 2: expected 1 occurrence of `z`, found 0"
   > replaceEach [] "a c"
   Ok "a c" -}
export
replaceEach : List (String, String) -> String -> Result String String
replaceEach pairs s = go 1 pairs s
  where
    go _ [] text = Ok text
    go i ((old, new) :: rest) text = match replaceOnce old new text
      Ok next => go (i + 1) rest next
      Err why => Err "replacement \{i}: \{why}"

{- | The string with `new` put straight after `anchor`, provided `anchor`
   occurs exactly once.

   `Err` as `replaceOnce` gives it, about `anchor`.

   > insertAfter "a\n" "b\n" "a\nc\n"
   Ok "a\nb\nc\n"
   > insertAfter "z" "b" "abc"
   Err "expected 1 occurrence of `z`, found 0" -}
export
insertAfter : String -> String -> String -> Result String String
insertAfter anchor new s = replaceOnce anchor (anchor ++ new) s

{- | The string with `new` put straight before `anchor`, provided `anchor`
   occurs exactly once.

   `Err` as `replaceOnce` gives it, about `anchor`.

   > insertBefore "c\n" "b\n" "a\nc\n"
   Ok "a\nb\nc\n"
   > insertBefore "a" "b" "aa"
   Err "expected 1 occurrence of `a`, found 2" -}
export
insertBefore : String -> String -> String -> Result String String
insertBefore anchor new s = replaceOnce anchor (new ++ anchor) s

-- What `replaceOnce` and its kin answer when `old` is in `s` a number of
-- times other than the one wanted: the counts, then where the occurrences
-- are, or where `old` nearly is when there is none.
occurrenceError : Int -> String -> String -> Int -> String
occurrenceError wanted old s found =
  let noun = if wanted == 1 then "occurrence" else "occurrences"
  "expected \{wanted} \{noun} of `\{quotedNeedle old}`, found \{found}\{whereabouts old s found}"

-- Nothing for a string of one line, where a line number says nothing.
whereabouts : String -> String -> Int -> String
whereabouts old s found
  | old == "" = ""
  | found == 0 = nearMiss old s
  | contains "\n" s = lineList (reversedList (occurrenceLines old s))
  | otherwise = ""

-- The lines occurrences of `old` begin on, each line once and the last
-- first. Six at most, and one search for each, so that the cost does not grow
-- with the number of occurrences.
occurrenceLines : String -> String -> List Int
occurrenceLines old s = go 0 []
  where
    go from seen = match indexOfFrom from old s
      Some i if listLength seen < 6 =>
        let past = i + stringLength old
        -- An `old` of one line may be on this line again, so the search goes
        -- on from the next line. One of several lines begins the next time on
        -- a later line than this one did.
        let next =
          if contains "\n" old then Some past else indexOfFrom past "\n" s
        match next
          Some j => go j (lineOf i s :: seen)
          None => lineOf i s :: seen
      _ => seen

lineList : List Int -> String
lineList [only] = ", on line \{only}"
lineList [a, b, c, d, e, _] = ", the first on lines \{commaAnd [a, b, c, d, e]}"
lineList lines = ", on lines \{commaAnd lines}"

commaAnd : List Int -> String
commaAnd [] = ""
commaAnd [a] = "\{a}"
commaAnd [a, b] = "\{a} and \{b}"
commaAnd (a :: rest) = "\{a}, \{commaAnd rest}"

-- `string` imports only `core`, and its own `length` and `reverse` are of
-- strings, so these three are not `list`'s.
reversedList : List a -> List a
reversedList xs = fold (acc x => x :: acc) [] xs

listLength : List a -> Int
listLength xs = fold (n _ => n + 1) 0 xs

nthOr : a -> Int -> List a -> a
nthOr fallback _ [] = fallback
nthOr _ 0 (x :: _) = x
nthOr fallback i (_ :: rest) = nthOr fallback (i - 1) rest

-- The number of the line that holds position `i`, counted from 1.
lineOf : Int -> String -> Int
lineOf i s = 1 + countOccurrences "\n" (take i s)

-- The line of `s` that holds position `i`, without its line feed.
lineAt : Int -> String -> String
lineAt i s =
  let start = match lastIndexOf "\n" (take i s)
    None => 0
    Some j => j + 1
  toLineFeed (drop start s)

-- The text before the first line feed. A carriage return in front of it
-- stays: a message that quotes the line then shows the line ending that an
-- old text written with line feeds alone does not match.
toLineFeed : String -> String
toLineFeed s = match indexOf "\n" s
  None => s
  Some i => take i s

-- The first position at which `text` begins a line of `s`.
lineStartOf : String -> String -> Option Int
lineStartOf text s =
  if startsWith text s then Some 0 else map (+ 1) (indexOf "\n\{text}" s)

-- Where a text that occurs nowhere nearly is. When the lines it begins with
-- are lines of `s`, the place and the first line that differs; otherwise the
-- line nearest its first line. Blank lines alone place nothing: they are in
-- most texts.
nearMiss : String -> String -> String
nearMiss old s =
  let lines = split "\n" old
  let ends = reversedList (leadEnds 0 lines [0])
  let lead k = take (nthOr 0 k ends) old
  let most =
    mostLeading (k => isSome (lineStartOf (lead k) s)) 0 (listLength ends - 1)
  if trim (lead most) == "" then
    nearestLine (trim (firstInked lines)) s
  else
    placed most (lead most) (nthOr "" most lines) s

-- Where each line feed of an old text ends, counted from the text's start,
-- the last first and after `acc`: element `k` from the far end is the length
-- of its first `k` lines with their line feeds.
leadEnds : Int -> List String -> List Int -> List Int
leadEnds at (line :: rest@(_ :: _)) acc =
  let end = at + stringLength line + 1
  leadEnds end rest (end :: acc)
leadEnds _ _ acc = acc

-- The largest `k` from `lo` to `hi` that `present` holds of, given that it
-- holds of `lo` and of every number below one it holds of. A search by
-- halves: an old text of thousands of lines is looked for a dozen times.
mostLeading : (Int -> Bool) -> Int -> Int -> Int
mostLeading present lo hi =
  if lo >= hi then
    lo
  else
    let mid = (lo + hi + 1) / 2
    if present mid then
      mostLeading present mid hi
    else
      mostLeading present lo (mid - 1)

-- What to say of an old text whose first `k` lines, `shared`, are lines of
-- `s`, and whose next line, `wanted`, is not the line after them there.
placed : Int -> String -> String -> String -> String
placed k shared wanted s =
  let first = if k == 1 then "line is" else "\{k} lines are"
  let tail = "\{shared}\{wanted}"
  if wanted /= "" && (s == tail || endsWith "\n\{tail}" s) then
    let at = lineOf (stringLength s - stringLength tail) s
    "; its first \{k + 1} lines are at line \{at}, where the string ends with no line feed"
  else match lineStartOf shared s
    None => ""
    Some i =>
      let found = toLineFeed (drop (i + stringLength shared) s)
      let column = sharedPrefix wanted found
      if wanted == found then
        "; its first \{first} at line \{lineOf i s}, where the string ends"
      else
        "; its first \{first} at line \{lineOf i s}, and its line \{k + 1} differs at column \{column + 1}:\n  wanted: \{quoteAround column wanted}\n  found:  \{quoteAround column found}"

-- A line as a message quotes it: 200 characters of it, from its start when
-- `column` is in the first 160 and otherwise from 40 before the column.
quoteAround : Int -> String -> String
quoteAround column line =
  if column < 160 then
    debug (take 200 line)
  else
    debug "…\{stringSlice (column - 40) (column + 160) line}"

firstInked : List String -> String
firstInked [] = ""
firstInked (l :: rest) = if trim l == "" then firstInked rest else l

-- The line of `s` most like `inked`, a line with no space around it: the first
-- that holds it, or else the one that begins with most of it, when that is
-- half of it or more.
nearestLine : String -> String -> String
nearestLine "" _ = ""
nearestLine inked s = match indexOf inked s
  Some i => nearestIs (lineOf i s) (lineAt i s)
  None => match likestStart (toChars inked) (split "\n" s) 1 (0, 0, "")
    (shared, at, line) if shared * 2 >= stringLength inked => nearestIs at line
    _ => ""

nearestIs : Int -> String -> String
nearestIs at line = "; the nearest is line \{at}: \{debug (take 200 line)}"

-- The longest start any of the lines shares with `inked`, the space before
-- the line aside; the number of the first line that has it, and the line.
likestStart : Array Char ->
  List String ->
  Int ->
  (Int, Int, String) ->
  (Int, Int, String)
likestStart _ [] _ best = best
likestStart inked (line :: rest) at (best@(most, _, _)) =
  let shared = sharedChars inked (toChars (trimLeft line))
  let better = if shared > most then (shared, at, line) else best
  likestStart inked rest (at + 1) better

-- How many characters two strings begin with in common.
sharedPrefix : String -> String -> Int
sharedPrefix a b = sharedChars (toChars a) (toChars b)

-- Compared as arrays: a character of a string is found by walking to it.
sharedChars : Array Char -> Array Char -> Int
sharedChars a b = go 0
  where
    n = min (arrayLength a) (arrayLength b)
    go i
      | i < n && arrayGetUnsafe i a == arrayGetUnsafe i b = go (i + 1)
      | otherwise = i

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
    let bodyStart = i + stringLength start
    match indexOfFrom bodyStart end s
      None => Err "end anchor `\{end}` not found after start"
      Some j => Ok (
        take i s,
        sliceClamped bodyStart j s,
        drop (j + stringLength end) s,
      )

{- | Splits `s` at the first `sep`, giving the text before it and the text
   after it, or `None` when `sep` does not occur. An empty `sep` splits at
   the start.

   > splitOnce "=" "key=a=b"
   Some ("key", "a=b")
   > splitOnce "=" "key"
   None -}
export
splitOnce : String -> String -> Option (String, String)
splitOnce sep s =
  map (i => (take i s, drop (i + stringLength sep) s)) (indexOf sep s)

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
replaceAllGo old new s =
  stringConcat
    (replaceAllGoFrom
      s
      (stringByteLength s)
      old
      (stringByteLength old)
      new
      0
      [])

-- `acc` holds the pieces so far, latest first. Offsets are byte offsets.
replaceAllGoFrom : String ->
  Int ->
  String ->
  Int ->
  String ->
  Int ->
  List String ->
  List String
replaceAllGoFrom s n old ol new start0 acc0 = go start0 acc0
  where
    go start acc =
      let i = stringFindBytesFrom old s start
      if i < 0 then
        if start == 0 then
          [s]
        else
          reverseStrings (stringSliceBytes start n s :: acc)
      else
        go (i + ol) (new :: stringSliceBytes start i s :: acc)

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
  else
    splitFrom s (stringByteLength s) sep (stringByteLength sep) 0

-- The pieces from byte `start`. Each piece is one byte slice of `s`, so the
-- whole split copies each byte once and decodes nothing into an array:
-- `stringSlice lo hi` walks the UTF-8 bytes from 0 to reach `lo`, so slicing
-- by character position is quadratic in the number of pieces.
splitFrom : String -> Int -> String -> Int -> Int -> List String
splitFrom s n sep sepLen start0 = go start0
  where
    go start =
      let i = stringFindBytesFrom sep s start
      if i < 0 then
        [if start == 0 then s else stringSliceBytes start n s]
      else
        stringSliceBytes start i s :: go (i + sepLen)

subChars : Array Char -> Int -> Int -> String
subChars a lo hi =
  if hi <= lo then
    ""
  else
    let out = arrayMake (hi - lo) ' '
    arrayBlit a lo out 0 (hi - lo)
    stringFromChars out

{- | The lines of `s`, split on `\n`.

   A `\r` before the `\n` is removed, so Windows line endings work too.
   Unlike `fs.readLines`, this keeps the final empty line when `s` ends in
   a newline, so it counts one line too many for the text of a file;
   `splitLines` drops it.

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

{- | The lines of `s`, as a file's lines are read.

   Lines are split on `\n`, with a `\r` before it removed. A final `\n`
   ends the last line rather than starting an empty one, and the empty
   string has no lines. `lines` keeps that final empty line.

   > splitLines "a\r\nb\n"
   ["a", "b"]
   > splitLines "a\n\n"
   ["a", ""]
   > splitLines ""
   [] -}
export
splitLines : String -> List String
splitLines s =
  let n = stringByteLength s
  if n == 0 then
    []
  else if stringEndsWith "\n" s then
    lines (stringSliceBytes 0 (n - 1) s)
  else
    lines s

-- The lines from byte `start`.  The scan for each line end returns before the
-- next line starts, so the call depth under `medaka run` is the line count,
-- not the byte count.
linesFrom : String -> Int -> Int -> List String
linesFrom s n start0 = go start0
  where
    go start =
      let e = newlineFrom s n start
      if e >= n then
        [stripCR (stringSliceBytes start n s)]
      else
        stripCR (stringSliceBytes start e s) :: go (e + 1)

-- The byte offset of the first `\n` at or after byte `i0`, or `n` when there
-- is none.
newlineFrom : String -> Int -> Int -> Int
newlineFrom s n i0 =
  let i = stringFindBytesFrom "\n" s i0
  if i < 0 then n else i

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

   Drops one leading `\n` first. Then, as Python's `dedent`: a line of spaces
   and tabs only becomes empty, and the longest run of leading spaces and tabs
   that every other line starts with is removed. A tab is not a space, so a
   margin that mixes the two removes nothing. Lines end at `\n` alone, so a
   `\r` before it is ordinary content.

   A raw block can start on the line after its opening quotes, indented:

   ```medaka
   import string.{dedent}

   settings : String
   settings =
     dedent
       r"""
       foo = 1
       bar = 2
       """
   ```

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
indentFrom prefix a n start0 = go start0
  where
    go start
      | start >= n = []
      | otherwise =
        let e = afterLineEnd a n start
        let piece = subChars a start e
        let out = if allSpace a start e then piece else prefix ++ piece
        out :: go e

-- Whether every character of `[i, e)` is whitespace, so the line is blank.
allSpace : Array Char -> Int -> Int -> Bool
allSpace a i0 e = go i0
  where
    go i
      | i >= e = True
      | otherwise = isSpace (arrayGetUnsafe i a) && go (i + 1)

-- The index just past the line ending of the line that starts at `i`, or `n`
-- when the last line has none.
afterLineEnd : Array Char -> Int -> Int -> Int
afterLineEnd a n i0 = go i0
  where
    go i
      | i >= n = n
      | arrayGetUnsafe i a == '\r' =
        if i + 1 < n && arrayGetUnsafe (i + 1) a == '\n' then i + 2 else i + 1
      | isLineBreak (arrayGetUnsafe i a) = i + 1
      | otherwise = go (i + 1)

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

   Unchanged when it is already at least `n` long. The length counts
   codepoints; `grapheme.padLeft` pads to terminal columns instead.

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

   Unchanged when it is already at least `n` long. The length counts
   codepoints; `grapheme.padRight` pads to terminal columns instead.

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

-- # Characters by predicate

-- Every function here walks the string by UTF-8 byte offset, decoding one
-- character per step with `stringCodepointAtByte`, so none builds an array or
-- a list of characters (`chars` builds the list it returns and nothing else).

{- | The longest prefix of `s` whose characters all satisfy `p`.

   > takeWhile isDigit "123abc"
   "123"
   > takeWhile isDigit "abc"
   "" -}
export
takeWhile : (Char -> <e> Bool) -> String -> <e> String
takeWhile p s = stringSliceBytes 0 (prefixEnd p s) s

{- | What is left of `s` after `takeWhile p s`.

   > dropWhile isDigit "123abc"
   "abc"
   > dropWhile isDigit "123"
   "" -}
export
dropWhile : (Char -> <e> Bool) -> String -> <e> String
dropWhile p s = stringSliceBytes (prefixEnd p s) (stringByteLength s) s

{- | `takeWhile p s` and `dropWhile p s` together, in one walk.

   > span isDigit "123abc"
   ("123", "abc") -}
export
span : (Char -> <e> Bool) -> String -> <e> (String, String)
span p s =
  let at = prefixEnd p s
  (stringSliceBytes 0 at s, stringSliceBytes at (stringByteLength s) s)

{- | The longest suffix of `s` whose characters all satisfy `p`.

   > takeWhileEnd isDigit "abc123"
   "123"
   > takeWhileEnd isDigit "abc"
   "" -}
export
takeWhileEnd : (Char -> <e> Bool) -> String -> <e> String
takeWhileEnd p s = stringSliceBytes (suffixStart p s) (stringByteLength s) s

{- | What is left of `s` after `takeWhileEnd p s`.

   > dropWhileEnd isSpace "hi  \n"
   "hi" -}
export
dropWhileEnd : (Char -> <e> Bool) -> String -> <e> String
dropWhileEnd p s = stringSliceBytes 0 (suffixStart p s) s

{- | Whether every character of `s` satisfies `p`.

   `True` for the empty string.

   > all isDigit "2024"
   True
   > all isDigit "20x4"
   False -}
export
all : (Char -> <e> Bool) -> String -> <e> Bool
all p s = prefixEnd p s >= stringByteLength s

{- | Whether some character of `s` satisfies `p`.

   `False` for the empty string.

   > any isDigit "ab1"
   True
   > any isDigit "abc"
   False -}
export
any : (Char -> <e> Bool) -> String -> <e> Bool
any p s = isSome (find p s)

{- | The first character of `s` that satisfies `p`, or `None`.

   > find isUpperAscii "abCd"
   Some 'C'
   > find isUpperAscii "abcd"
   None -}
export
find : (Char -> <e> Bool) -> String -> <e> Option Char
find p s = go 0
  where
    n = stringByteLength s
    go off
      | off >= n = None
      | otherwise =
        let packed = stringCodepointAtByte s off
        let c = scalarChar (packed / 8)
        if p c then Some c else go (off + packed % 8)

{- | The position of the first character of `s` that satisfies `p`, or
   `None`.

   Positions count characters, as `indexOf` does.

   > findIndex isDigit "ab1d2"
   Some 2
   > findIndex isDigit "abc"
   None -}
export
findIndex : (Char -> <e> Bool) -> String -> <e> Option Int
findIndex p s = go 0 0
  where
    n = stringByteLength s
    go off i
      | off >= n = None
      | otherwise =
        let packed = stringCodepointAtByte s off
        if p (scalarChar (packed / 8)) then
          Some i
        else
          go (off + packed % 8) (i + 1)

{- | The number of characters of `s` that satisfy `p`.

   > countWhere isDigit "a1b22"
   3 -}
export
countWhere : (Char -> <e> Bool) -> String -> <e> Int
countWhere p s = go 0 0
  where
    n = stringByteLength s
    go off k
      | off >= n = k
      | otherwise =
        let packed = stringCodepointAtByte s off
        go (off + packed % 8) (if p (scalarChar (packed / 8)) then k + 1 else k)

{- | The characters of `s` in order.

   > chars "héy"
   ['h', 'é', 'y']
   > chars ""
   [] -}
export
chars : String -> List Char
chars s = charsFrom s (stringByteLength s) 0

-- The characters from byte `off`.
charsFrom : String -> Int -> Int -> List Char
charsFrom s n off0 = go off0
  where
    go off
      | off >= n = []
      | otherwise =
        let packed = stringCodepointAtByte s off
        scalarChar (packed / 8) :: go (off + packed % 8)

-- The byte offset of the first character of `s` that fails `p`, or the byte
-- length of `s` when none does.
prefixEnd : (Char -> <e> Bool) -> String -> <e> Int
prefixEnd p s = go 0
  where
    n = stringByteLength s
    go off
      | off >= n = n
      | otherwise =
        let packed = stringCodepointAtByte s off
        if p (scalarChar (packed / 8)) then go (off + packed % 8) else off

-- The byte offset just after the last character of `s` that fails `p`, or 0
-- when none does. One forward pass: the module has no way to read the
-- character that ends at a byte offset.
suffixStart : (Char -> <e> Bool) -> String -> <e> Int
suffixStart p s = go 0 0
  where
    n = stringByteLength s
    go off start
      | off >= n = start
      | otherwise =
        let packed = stringCodepointAtByte s off
        let next = off + packed % 8
        go next (if p (scalarChar (packed / 8)) then start else next)

-- The character with codepoint `cp`. A string only holds Unicode scalar
-- values, so the `None` arm is unreachable.
scalarChar : Int -> Char
scalarChar cp =
  optionOrPanic
    "string: the string holds a non-scalar codepoint"
    (charFromCode cp)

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

{- | The code points of a string in order, produced on demand.

   > toList (toSeq "héllo")
   ['h', 'é', 'l', 'l', 'o'] -}
export
toSeq : String -> Seq Char
toSeq s = unfold nextChar (startCursor s)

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

-- Unicode case mapping over the generated tables at the end of this file.
-- Tables are `Array Char` whose elements are field values, read with `charCode`:
-- caseRows holds five fields per row (lo, hi, then upper, lower and title deltas
-- biased by caseBias; a caseAltMark upper field marks an alternating row: even
-- offsets lowercase to the next code point, odd offsets uppercase and titlecase
-- to the previous one), specialRows five fields (code point * 4 + kind, length,
-- three code points), propRows three (lo, hi, bit 1 Cased, bit 2 Case_Ignorable).
-- The kind in a specialRows key is 0 upper, 1 lower, 2 title (`kindIndex`).
--
-- The walk is chunked: one frame per code point overflows `medaka run` on a long
-- string, so each inner loop covers at most `caseChunk` code points. Final_Sigma
-- looks at the whole decoded array, so its context crosses chunk boundaries.
-- It reads Final_Sigma as CPython's str.lower and Rust's to_lowercase do: a
-- code point that is both Cased and Case_Ignorable (U+02B0, U+0345, ...) is
-- skipped as case-ignorable, not counted as the cased letter that Table 3-17's
-- regex would find in it read literally.
caseChunk : Int
caseChunk = 1024

data CaseKind = Upper | Lower | Title

kindIndex : CaseKind -> Int
kindIndex Upper = 0
kindIndex Lower = 1
kindIndex Title = 2

-- What a Final_Sigma scan found within one chunk: the first code point that is
-- not case-ignorable decides, or the chunk held only case-ignorables.
data Scan = ScanCased | ScanNotCased | ScanUndecided

-- The kind, the decoded characters and the output buffer of one `mapAll`.
data CaseWalk = CaseWalk {
  kind : CaseKind,
  chars : Array Char,
  out : Array Char,
}

asciiLimit : Int
asciiLimit = 128

sigmaCapital : Int
sigmaCapital = 931

sigmaSmall : Int
sigmaSmall = 963

sigmaFinal : Int
sigmaFinal = 962

caseStride : Int
caseStride = 5

specialStride : Int
specialStride = 5

propStride : Int
propStride = 3

-- Field `field` of row `row` in a table of `stride` fields per row.
rowField : Array Char -> Int -> Int -> Int -> Int
rowField table stride row field =
  charCode (arrayGetUnsafe (row * stride + field) table)

-- The row of caseRows whose lo and hi bound `cp`, or -1. Each table has its own
-- search with the stride as a constant, and a miss is -1 rather than an Option: one
-- search taking stride and field as arguments and answering an Option costs +10% to
-- +23% instructions on non-ASCII text (perf stat, 10,000 code points x 2,000 calls).
caseRowOf : Int -> Int
caseRowOf cp = go 0 (arrayLength caseRows / caseStride)
  where
    go lo hi =
      if lo >= hi then
        0 - 1
      else
        let mid = (lo + hi) / 2
        let base = mid * caseStride
        if cp < charCode (arrayGetUnsafe base caseRows) then
          go lo mid
        else if cp > charCode (arrayGetUnsafe (base + 1) caseRows) then
          go (mid + 1) hi
        else
          mid

simpleMap : CaseKind -> Int -> Int
simpleMap kind cp =
  let r = caseRowOf cp
  if r < 0 then
    cp
  else
    let du = rowField caseRows caseStride r 2
    if du == caseAltMark then
      let even = isEven (cp - rowField caseRows caseStride r 0)
      if isLowerKind kind then
        if even then cp + 1 else cp
      else if even then
        cp
      else
        cp - 1
    else
      cp + rowField caseRows caseStride r (2 + kindIndex kind) - caseBias

-- The row of specialRows for (cp, kind), or -1.
specialOf : CaseKind -> Int -> Int
specialOf kind cp =
  if cp < specialLo || cp > specialHi then
    0 - 1
  else
    specialRowOf (cp * 4 + kindIndex kind)

-- The row of specialRows whose key is `key`, or -1.
specialRowOf : Int -> Int
specialRowOf key = go 0 (arrayLength specialRows / specialStride)
  where
    go lo hi =
      if lo >= hi then
        0 - 1
      else
        let mid = (lo + hi) / 2
        let k = charCode (arrayGetUnsafe (mid * specialStride) specialRows)
        if key < k then go lo mid else if key > k then go (mid + 1) hi else mid

-- Bit 1 Cased, bit 2 Case_Ignorable; 0 when cp is in no row.
propOf : Int -> Int
propOf cp = go 0 (arrayLength propRows / propStride)
  where
    go lo hi =
      if lo >= hi then
        0
      else
        let mid = (lo + hi) / 2
        let base = mid * propStride
        if cp < charCode (arrayGetUnsafe base propRows) then
          go lo mid
        else if cp > charCode (arrayGetUnsafe (base + 1) propRows) then
          go (mid + 1) hi
        else
          charCode (arrayGetUnsafe (base + 2) propRows)

isCased : Int -> Bool
isCased cp = propOf cp % 2 == 1

isIgnorable : Int -> Bool
isIgnorable cp = propOf cp / 2 % 2 == 1

-- Every mapping target is a scalar value, so the None arm keeps the input.
putCode : Array Char -> Int -> Char -> Int -> Int
putCode out k orig code =
  -- Skipping charFromCode for an unchanged code point saves 6% to 11% instructions
  -- on lowercasing non-ASCII text (perf stat, 10,000 code points x 2,000 calls).
  if code == charCode orig then
    arraySetUnsafe k orig out
  else
    arraySetUnsafe k (optionOr orig (charFromCode code)) out
  k + 1

-- Writes the mapping of chars[i] at out[k]; returns the next k.
putMapped : CaseWalk -> Int -> Int -> Int
putMapped w i k =
  let c = arrayGetUnsafe i w.chars
  let cp = charCode c
  if cp < asciiLimit then
    putCode w.out k c (asciiMap w.kind cp)
  else if isLowerKind w.kind && cp == sigmaCapital then
    putCode w.out k c (if finalSigma w.chars i then sigmaFinal else sigmaSmall)
  else
    let sp = specialOf w.kind cp
    if sp >= 0 then
      putSpecial w.out k c (sp * specialStride)
    else
      putCode w.out k c (simpleMap w.kind cp)

isLowerKind : CaseKind -> Bool
isLowerKind Lower = True
isLowerKind _ = False

asciiMap : CaseKind -> Int -> Int
asciiMap kind cp =
  if isLowerKind kind then
    asciiLowerCode cp
  else if cp >= 97 && cp <= 122 then
    cp - 32
  else
    cp

putSpecial : Array Char -> Int -> Char -> Int -> Int
putSpecial out k orig base =
  let n = charCode (arrayGetUnsafe (base + 1) specialRows)
  let k1 = putCode out k orig (charCode (arrayGetUnsafe (base + 2) specialRows))
  if n < 2 then
    k1
  else
    let k2 =
      putCode out k1 orig (charCode (arrayGetUnsafe (base + 3) specialRows))
    if n < 3 then
      k2
    else
      putCode out k2 orig (charCode (arrayGetUnsafe (base + 4) specialRows))

-- Final_Sigma: a cased letter before (skipping case-ignorables), none after.
finalSigma : Array Char -> Int -> Bool
finalSigma chars i =
  casedFrom chars (0 - 1) (i - 1) && not (casedFrom chars 1 (i + 1))

-- Scans from j in direction `step` (-1 or 1), one chunk at a time.
casedFrom : Array Char -> Int -> Int -> Bool
casedFrom chars step first = go first
  where
    n = arrayLength chars
    go j =
      if j < 0 || j >= n then
        False
      else
        let stop = max (0 - 1) (min n (j + step * caseChunk))
        match scanCased chars step j stop
          ScanCased => True
          ScanNotCased => False
          ScanUndecided => go stop

scanCased : Array Char -> Int -> Int -> Int -> Scan
scanCased chars step first stop = go first
  where
    go j =
      if j == stop then
        ScanUndecided
      else
        let cp = charCode (arrayGetUnsafe j chars)
        if isIgnorable cp then
          go (j + step)
        else if isCased cp then
          ScanCased
        else
          ScanNotCased

mapAll : CaseKind -> String -> String
mapAll kind s =
  let chars = stringToChars s
  let n = arrayLength chars
  let out = arrayMake (n * 3) ' '
  let k = fillChunks CaseWalk { kind = kind, chars = chars, out = out } n
  let res = arrayMake k ' '
  arrayBlit out 0 res 0 k
  stringFromChars res

-- Maps chars one chunk at a time; returns the output length.
fillChunks : CaseWalk -> Int -> Int
fillChunks w n = go 0 0
  where
    go i k =
      if i >= n then
        k
      else
        let end = min (i + caseChunk) n
        go end (fillFrom w end i k)

fillFrom : CaseWalk -> Int -> Int -> Int -> Int
fillFrom w end i0 k0 = go i0 k0
  where
    go i k = if i >= end then k else go (i + 1) (putMapped w i k)

isAsciiText : String -> Bool
isAsciiText s = stringByteLength s == stringLength s

-- begin generated case data

-- Generated by test/case_fixtures/generate.py from the Unicode Character Database 17.0.0.
-- Do not edit between the markers; run the script again.

caseBias : Int
caseBias = 524288

caseAltMark : Int
caseAltMark = 1048575

specialLo : Int
specialLo = 223

specialHi : Int
specialHi = 64279

caseRows : Array Char
caseRows =
  stringToChars
    """\u{41}\u{5A}\u{80000}\u{80020}\u{80000}\u{61}\u{7A}\u{7FFE0}\u{80000}\u{7FFE0}\u{B5}\u{B5}\u{802E7}\u{80000}\u{802E7}\u{C0}\u{D6}\u{80000}\u{80020}\u{80000}\u{D8}\u{DE}\u{80000}\u{80020}\u{80000}\u{E0}\u{F6}\u{7FFE0}\u{80000}\u{7FFE0}\u{F8}\u{FE}\u{7FFE0}\u{80000}\u{7FFE0}\u{FF}\u{FF}\u{80079}\u{80000}\u{80079}\u{100}\u{12F}\u{FFFFF}\u{80000}\u{80000}\u{130}\u{130}\u{80000}\u{7FF39}\u{80000}\u{131}\u{131}\u{7FF18}\u{80000}\u{7FF18}\u{132}\u{137}\u{FFFFF}\u{80000}\u{80000}\u{139}\u{148}\u{FFFFF}\u{80000}\u{80000}\u{14A}\u{177}\u{FFFFF}\u{80000}\u{80000}\u{178}\u{178}\u{80000}\u{7FF87}\u{80000}\u{179}\u{17E}\u{FFFFF}\u{80000}\u{80000}\u{17F}\u{17F}\u{7FED4}\u{80000}\u{7FED4}\u{180}\u{180}\u{800C3}\u{80000}\u{800C3}\u{181}\u{181}\u{80000}\u{800D2}\u{80000}\u{182}\u{185}\u{FFFFF}\u{80000}\u{80000}\u{186}\u{186}\u{80000}\u{800CE}\u{80000}\u{187}\u{188}\u{FFFFF}\u{80000}\u{80000}\u{189}\u{18A}\u{80000}\u{800CD}\u{80000}\u{18B}\u{18C}\u{FFFFF}\u{80000}\u{80000}\u{18E}\u{18E}\u{80000}\u{8004F}\u{80000}\u{18F}\u{18F}\u{80000}\u{800CA}\u{80000}\u{190}\u{190}\u{80000}\u{800CB}\u{80000}\u{191}\u{192}\u{FFFFF}\u{80000}\u{80000}\u{193}\u{193}\u{80000}\u{800CD}\u{80000}\u{194}\u{194}\u{80000}\u{800CF}\u{80000}\u{195}\u{195}\u{80061}\u{80000}\u{80061}\u{196}\u{196}\u{80000}\u{800D3}\u{80000}\u{197}\u{197}\u{80000}\u{800D1}\u{80000}\u{198}\u{199}\u{FFFFF}\u{80000}\u{80000}\u{19A}\u{19A}\u{800A3}\u{80000}\u{800A3}\u{19B}\u{19B}\u{8A641}\u{80000}\u{8A641}\u{19C}\u{19C}\u{80000}\u{800D3}\u{80000}\u{19D}\u{19D}\u{80000}\u{800D5}\u{80000}\u{19E}\u{19E}\u{80082}\u{80000}\u{80082}\u{19F}\u{19F}\u{80000}\u{800D6}\u{80000}\u{1A0}\u{1A5}\u{FFFFF}\u{80000}\u{80000}\u{1A6}\u{1A6}\u{80000}\u{800DA}\u{80000}\u{1A7}\u{1A8}\u{FFFFF}\u{80000}\u{80000}\u{1A9}\u{1A9}\u{80000}\u{800DA}\u{80000}\u{1AC}\u{1AD}\u{FFFFF}\u{80000}\u{80000}\u{1AE}\u{1AE}\u{80000}\u{800DA}\u{80000}\u{1AF}\u{1B0}\u{FFFFF}\u{80000}\u{80000}\u{1B1}\u{1B2}\u{80000}\u{800D9}\u{80000}\u{1B3}\u{1B6}\u{FFFFF}\u{80000}\u{80000}\u{1B7}\u{1B7}\u{80000}\u{800DB}\u{80000}\u{1B8}\u{1B9}\u{FFFFF}\u{80000}\u{80000}\u{1BC}\u{1BD}\u{FFFFF}\u{80000}\u{80000}\u{1BF}\u{1BF}\u{80038}\u{80000}\u{80038}\u{1C4}\u{1C4}\u{80000}\u{80002}\u{80001}\u{1C5}\u{1C5}\u{7FFFF}\u{80001}\u{80000}\u{1C6}\u{1C6}\u{7FFFE}\u{80000}\u{7FFFF}\u{1C7}\u{1C7}\u{80000}\u{80002}\u{80001}\u{1C8}\u{1C8}\u{7FFFF}\u{80001}\u{80000}\u{1C9}\u{1C9}\u{7FFFE}\u{80000}\u{7FFFF}\u{1CA}\u{1CA}\u{80000}\u{80002}\u{80001}\u{1CB}\u{1CB}\u{7FFFF}\u{80001}\u{80000}\u{1CC}\u{1CC}\u{7FFFE}\u{80000}\u{7FFFF}\u{1CD}\u{1DC}\u{FFFFF}\u{80000}\u{80000}\u{1DD}\u{1DD}\u{7FFB1}\u{80000}\u{7FFB1}\u{1DE}\u{1EF}\u{FFFFF}\u{80000}\u{80000}\u{1F1}\u{1F1}\u{80000}\u{80002}\u{80001}\u{1F2}\u{1F2}\u{7FFFF}\u{80001}\u{80000}\u{1F3}\u{1F3}\u{7FFFE}\u{80000}\u{7FFFF}\u{1F4}\u{1F5}\u{FFFFF}\u{80000}\u{80000}\u{1F6}\u{1F6}\u{80000}\u{7FF9F}\u{80000}\u{1F7}\u{1F7}\u{80000}\u{7FFC8}\u{80000}\u{1F8}\u{21F}\u{FFFFF}\u{80000}\u{80000}\u{220}\u{220}\u{80000}\u{7FF7E}\u{80000}\u{222}\u{233}\u{FFFFF}\u{80000}\u{80000}\u{23A}\u{23A}\u{80000}\u{82A2B}\u{80000}\u{23B}\u{23C}\u{FFFFF}\u{80000}\u{80000}\u{23D}\u{23D}\u{80000}\u{7FF5D}\u{80000}\u{23E}\u{23E}\u{80000}\u{82A28}\u{80000}\u{23F}\u{240}\u{82A3F}\u{80000}\u{82A3F}\u{241}\u{242}\u{FFFFF}\u{80000}\u{80000}\u{243}\u{243}\u{80000}\u{7FF3D}\u{80000}\u{244}\u{244}\u{80000}\u{80045}\u{80000}\u{245}\u{245}\u{80000}\u{80047}\u{80000}\u{246}\u{24F}\u{FFFFF}\u{80000}\u{80000}\u{250}\u{250}\u{82A1F}\u{80000}\u{82A1F}\u{251}\u{251}\u{82A1C}\u{80000}\u{82A1C}\u{252}\u{252}\u{82A1E}\u{80000}\u{82A1E}\u{253}\u{253}\u{7FF2E}\u{80000}\u{7FF2E}\u{254}\u{254}\u{7FF32}\u{80000}\u{7FF32}\u{256}\u{257}\u{7FF33}\u{80000}\u{7FF33}\u{259}\u{259}\u{7FF36}\u{80000}\u{7FF36}\u{25B}\u{25B}\u{7FF35}\u{80000}\u{7FF35}\u{25C}\u{25C}\u{8A54F}\u{80000}\u{8A54F}\u{260}\u{260}\u{7FF33}\u{80000}\u{7FF33}\u{261}\u{261}\u{8A54B}\u{80000}\u{8A54B}\u{263}\u{263}\u{7FF31}\u{80000}\u{7FF31}\u{264}\u{264}\u{8A567}\u{80000}\u{8A567}\u{265}\u{265}\u{8A528}\u{80000}\u{8A528}\u{266}\u{266}\u{8A544}\u{80000}\u{8A544}\u{268}\u{268}\u{7FF2F}\u{80000}\u{7FF2F}\u{269}\u{269}\u{7FF2D}\u{80000}\u{7FF2D}\u{26A}\u{26A}\u{8A544}\u{80000}\u{8A544}\u{26B}\u{26B}\u{829F7}\u{80000}\u{829F7}\u{26C}\u{26C}\u{8A541}\u{80000}\u{8A541}\u{26F}\u{26F}\u{7FF2D}\u{80000}\u{7FF2D}\u{271}\u{271}\u{829FD}\u{80000}\u{829FD}\u{272}\u{272}\u{7FF2B}\u{80000}\u{7FF2B}\u{275}\u{275}\u{7FF2A}\u{80000}\u{7FF2A}\u{27D}\u{27D}\u{829E7}\u{80000}\u{829E7}\u{280}\u{280}\u{7FF26}\u{80000}\u{7FF26}\u{282}\u{282}\u{8A543}\u{80000}\u{8A543}\u{283}\u{283}\u{7FF26}\u{80000}\u{7FF26}\u{287}\u{287}\u{8A52A}\u{80000}\u{8A52A}\u{288}\u{288}\u{7FF26}\u{80000}\u{7FF26}\u{289}\u{289}\u{7FFBB}\u{80000}\u{7FFBB}\u{28A}\u{28B}\u{7FF27}\u{80000}\u{7FF27}\u{28C}\u{28C}\u{7FFB9}\u{80000}\u{7FFB9}\u{292}\u{292}\u{7FF25}\u{80000}\u{7FF25}\u{29D}\u{29D}\u{8A515}\u{80000}\u{8A515}\u{29E}\u{29E}\u{8A512}\u{80000}\u{8A512}\u{345}\u{345}\u{80054}\u{80000}\u{80054}\u{370}\u{373}\u{FFFFF}\u{80000}\u{80000}\u{376}\u{377}\u{FFFFF}\u{80000}\u{80000}\u{37B}\u{37D}\u{80082}\u{80000}\u{80082}\u{37F}\u{37F}\u{80000}\u{80074}\u{80000}\u{386}\u{386}\u{80000}\u{80026}\u{80000}\u{388}\u{38A}\u{80000}\u{80025}\u{80000}\u{38C}\u{38C}\u{80000}\u{80040}\u{80000}\u{38E}\u{38F}\u{80000}\u{8003F}\u{80000}\u{391}\u{3A1}\u{80000}\u{80020}\u{80000}\u{3A3}\u{3AB}\u{80000}\u{80020}\u{80000}\u{3AC}\u{3AC}\u{7FFDA}\u{80000}\u{7FFDA}\u{3AD}\u{3AF}\u{7FFDB}\u{80000}\u{7FFDB}\u{3B1}\u{3C1}\u{7FFE0}\u{80000}\u{7FFE0}\u{3C2}\u{3C2}\u{7FFE1}\u{80000}\u{7FFE1}\u{3C3}\u{3CB}\u{7FFE0}\u{80000}\u{7FFE0}\u{3CC}\u{3CC}\u{7FFC0}\u{80000}\u{7FFC0}\u{3CD}\u{3CE}\u{7FFC1}\u{80000}\u{7FFC1}\u{3CF}\u{3CF}\u{80000}\u{80008}\u{80000}\u{3D0}\u{3D0}\u{7FFC2}\u{80000}\u{7FFC2}\u{3D1}\u{3D1}\u{7FFC7}\u{80000}\u{7FFC7}\u{3D5}\u{3D5}\u{7FFD1}\u{80000}\u{7FFD1}\u{3D6}\u{3D6}\u{7FFCA}\u{80000}\u{7FFCA}\u{3D7}\u{3D7}\u{7FFF8}\u{80000}\u{7FFF8}\u{3D8}\u{3EF}\u{FFFFF}\u{80000}\u{80000}\u{3F0}\u{3F0}\u{7FFAA}\u{80000}\u{7FFAA}\u{3F1}\u{3F1}\u{7FFB0}\u{80000}\u{7FFB0}\u{3F2}\u{3F2}\u{80007}\u{80000}\u{80007}\u{3F3}\u{3F3}\u{7FF8C}\u{80000}\u{7FF8C}\u{3F4}\u{3F4}\u{80000}\u{7FFC4}\u{80000}\u{3F5}\u{3F5}\u{7FFA0}\u{80000}\u{7FFA0}\u{3F7}\u{3F8}\u{FFFFF}\u{80000}\u{80000}\u{3F9}\u{3F9}\u{80000}\u{7FFF9}\u{80000}\u{3FA}\u{3FB}\u{FFFFF}\u{80000}\u{80000}\u{3FD}\u{3FF}\u{80000}\u{7FF7E}\u{80000}\u{400}\u{40F}\u{80000}\u{80050}\u{80000}\u{410}\u{42F}\u{80000}\u{80020}\u{80000}\u{430}\u{44F}\u{7FFE0}\u{80000}\u{7FFE0}\u{450}\u{45F}\u{7FFB0}\u{80000}\u{7FFB0}\u{460}\u{481}\u{FFFFF}\u{80000}\u{80000}\u{48A}\u{4BF}\u{FFFFF}\u{80000}\u{80000}\u{4C0}\u{4C0}\u{80000}\u{8000F}\u{80000}\u{4C1}\u{4CE}\u{FFFFF}\u{80000}\u{80000}\u{4CF}\u{4CF}\u{7FFF1}\u{80000}\u{7FFF1}\u{4D0}\u{52F}\u{FFFFF}\u{80000}\u{80000}\u{531}\u{556}\u{80000}\u{80030}\u{80000}\u{561}\u{586}\u{7FFD0}\u{80000}\u{7FFD0}\u{10A0}\u{10C5}\u{80000}\u{81C60}\u{80000}\u{10C7}\u{10C7}\u{80000}\u{81C60}\u{80000}\u{10CD}\u{10CD}\u{80000}\u{81C60}\u{80000}\u{10D0}\u{10FA}\u{80BC0}\u{80000}\u{80000}\u{10FD}\u{10FF}\u{80BC0}\u{80000}\u{80000}\u{13A0}\u{13EF}\u{80000}\u{897D0}\u{80000}\u{13F0}\u{13F5}\u{80000}\u{80008}\u{80000}\u{13F8}\u{13FD}\u{7FFF8}\u{80000}\u{7FFF8}\u{1C80}\u{1C80}\u{7E792}\u{80000}\u{7E792}\u{1C81}\u{1C81}\u{7E793}\u{80000}\u{7E793}\u{1C82}\u{1C82}\u{7E79C}\u{80000}\u{7E79C}\u{1C83}\u{1C84}\u{7E79E}\u{80000}\u{7E79E}\u{1C85}\u{1C85}\u{7E79D}\u{80000}\u{7E79D}\u{1C86}\u{1C86}\u{7E7A4}\u{80000}\u{7E7A4}\u{1C87}\u{1C87}\u{7E7DB}\u{80000}\u{7E7DB}\u{1C88}\u{1C88}\u{889C2}\u{80000}\u{889C2}\u{1C89}\u{1C8A}\u{FFFFF}\u{80000}\u{80000}\u{1C90}\u{1CBA}\u{80000}\u{7F440}\u{80000}\u{1CBD}\u{1CBF}\u{80000}\u{7F440}\u{80000}\u{1D79}\u{1D79}\u{88A04}\u{80000}\u{88A04}\u{1D7D}\u{1D7D}\u{80EE6}\u{80000}\u{80EE6}\u{1D8E}\u{1D8E}\u{88A38}\u{80000}\u{88A38}\u{1E00}\u{1E95}\u{FFFFF}\u{80000}\u{80000}\u{1E9B}\u{1E9B}\u{7FFC5}\u{80000}\u{7FFC5}\u{1E9E}\u{1E9E}\u{80000}\u{7E241}\u{80000}\u{1EA0}\u{1EFF}\u{FFFFF}\u{80000}\u{80000}\u{1F00}\u{1F07}\u{80008}\u{80000}\u{80008}\u{1F08}\u{1F0F}\u{80000}\u{7FFF8}\u{80000}\u{1F10}\u{1F15}\u{80008}\u{80000}\u{80008}\u{1F18}\u{1F1D}\u{80000}\u{7FFF8}\u{80000}\u{1F20}\u{1F27}\u{80008}\u{80000}\u{80008}\u{1F28}\u{1F2F}\u{80000}\u{7FFF8}\u{80000}\u{1F30}\u{1F37}\u{80008}\u{80000}\u{80008}\u{1F38}\u{1F3F}\u{80000}\u{7FFF8}\u{80000}\u{1F40}\u{1F45}\u{80008}\u{80000}\u{80008}\u{1F48}\u{1F4D}\u{80000}\u{7FFF8}\u{80000}\u{1F51}\u{1F51}\u{80008}\u{80000}\u{80008}\u{1F53}\u{1F53}\u{80008}\u{80000}\u{80008}\u{1F55}\u{1F55}\u{80008}\u{80000}\u{80008}\u{1F57}\u{1F57}\u{80008}\u{80000}\u{80008}\u{1F59}\u{1F59}\u{80000}\u{7FFF8}\u{80000}\u{1F5B}\u{1F5B}\u{80000}\u{7FFF8}\u{80000}\u{1F5D}\u{1F5D}\u{80000}\u{7FFF8}\u{80000}\u{1F5F}\u{1F5F}\u{80000}\u{7FFF8}\u{80000}\u{1F60}\u{1F67}\u{80008}\u{80000}\u{80008}\u{1F68}\u{1F6F}\u{80000}\u{7FFF8}\u{80000}\u{1F70}\u{1F71}\u{8004A}\u{80000}\u{8004A}\u{1F72}\u{1F75}\u{80056}\u{80000}\u{80056}\u{1F76}\u{1F77}\u{80064}\u{80000}\u{80064}\u{1F78}\u{1F79}\u{80080}\u{80000}\u{80080}\u{1F7A}\u{1F7B}\u{80070}\u{80000}\u{80070}\u{1F7C}\u{1F7D}\u{8007E}\u{80000}\u{8007E}\u{1F80}\u{1F87}\u{80008}\u{80000}\u{80008}\u{1F88}\u{1F8F}\u{80000}\u{7FFF8}\u{80000}\u{1F90}\u{1F97}\u{80008}\u{80000}\u{80008}\u{1F98}\u{1F9F}\u{80000}\u{7FFF8}\u{80000}\u{1FA0}\u{1FA7}\u{80008}\u{80000}\u{80008}\u{1FA8}\u{1FAF}\u{80000}\u{7FFF8}\u{80000}\u{1FB0}\u{1FB1}\u{80008}\u{80000}\u{80008}\u{1FB3}\u{1FB3}\u{80009}\u{80000}\u{80009}\u{1FB8}\u{1FB9}\u{80000}\u{7FFF8}\u{80000}\u{1FBA}\u{1FBB}\u{80000}\u{7FFB6}\u{80000}\u{1FBC}\u{1FBC}\u{80000}\u{7FFF7}\u{80000}\u{1FBE}\u{1FBE}\u{7E3DB}\u{80000}\u{7E3DB}\u{1FC3}\u{1FC3}\u{80009}\u{80000}\u{80009}\u{1FC8}\u{1FCB}\u{80000}\u{7FFAA}\u{80000}\u{1FCC}\u{1FCC}\u{80000}\u{7FFF7}\u{80000}\u{1FD0}\u{1FD1}\u{80008}\u{80000}\u{80008}\u{1FD8}\u{1FD9}\u{80000}\u{7FFF8}\u{80000}\u{1FDA}\u{1FDB}\u{80000}\u{7FF9C}\u{80000}\u{1FE0}\u{1FE1}\u{80008}\u{80000}\u{80008}\u{1FE5}\u{1FE5}\u{80007}\u{80000}\u{80007}\u{1FE8}\u{1FE9}\u{80000}\u{7FFF8}\u{80000}\u{1FEA}\u{1FEB}\u{80000}\u{7FF90}\u{80000}\u{1FEC}\u{1FEC}\u{80000}\u{7FFF9}\u{80000}\u{1FF3}\u{1FF3}\u{80009}\u{80000}\u{80009}\u{1FF8}\u{1FF9}\u{80000}\u{7FF80}\u{80000}\u{1FFA}\u{1FFB}\u{80000}\u{7FF82}\u{80000}\u{1FFC}\u{1FFC}\u{80000}\u{7FFF7}\u{80000}\u{2126}\u{2126}\u{80000}\u{7E2A3}\u{80000}\u{212A}\u{212A}\u{80000}\u{7DF41}\u{80000}\u{212B}\u{212B}\u{80000}\u{7DFBA}\u{80000}\u{2132}\u{2132}\u{80000}\u{8001C}\u{80000}\u{214E}\u{214E}\u{7FFE4}\u{80000}\u{7FFE4}\u{2160}\u{216F}\u{80000}\u{80010}\u{80000}\u{2170}\u{217F}\u{7FFF0}\u{80000}\u{7FFF0}\u{2183}\u{2184}\u{FFFFF}\u{80000}\u{80000}\u{24B6}\u{24CF}\u{80000}\u{8001A}\u{80000}\u{24D0}\u{24E9}\u{7FFE6}\u{80000}\u{7FFE6}\u{2C00}\u{2C2F}\u{80000}\u{80030}\u{80000}\u{2C30}\u{2C5F}\u{7FFD0}\u{80000}\u{7FFD0}\u{2C60}\u{2C61}\u{FFFFF}\u{80000}\u{80000}\u{2C62}\u{2C62}\u{80000}\u{7D609}\u{80000}\u{2C63}\u{2C63}\u{80000}\u{7F11A}\u{80000}\u{2C64}\u{2C64}\u{80000}\u{7D619}\u{80000}\u{2C65}\u{2C65}\u{7D5D5}\u{80000}\u{7D5D5}\u{2C66}\u{2C66}\u{7D5D8}\u{80000}\u{7D5D8}\u{2C67}\u{2C6C}\u{FFFFF}\u{80000}\u{80000}\u{2C6D}\u{2C6D}\u{80000}\u{7D5E4}\u{80000}\u{2C6E}\u{2C6E}\u{80000}\u{7D603}\u{80000}\u{2C6F}\u{2C6F}\u{80000}\u{7D5E1}\u{80000}\u{2C70}\u{2C70}\u{80000}\u{7D5E2}\u{80000}\u{2C72}\u{2C73}\u{FFFFF}\u{80000}\u{80000}\u{2C75}\u{2C76}\u{FFFFF}\u{80000}\u{80000}\u{2C7E}\u{2C7F}\u{80000}\u{7D5C1}\u{80000}\u{2C80}\u{2CE3}\u{FFFFF}\u{80000}\u{80000}\u{2CEB}\u{2CEE}\u{FFFFF}\u{80000}\u{80000}\u{2CF2}\u{2CF3}\u{FFFFF}\u{80000}\u{80000}\u{2D00}\u{2D25}\u{7E3A0}\u{80000}\u{7E3A0}\u{2D27}\u{2D27}\u{7E3A0}\u{80000}\u{7E3A0}\u{2D2D}\u{2D2D}\u{7E3A0}\u{80000}\u{7E3A0}\u{A640}\u{A66D}\u{FFFFF}\u{80000}\u{80000}\u{A680}\u{A69B}\u{FFFFF}\u{80000}\u{80000}\u{A722}\u{A72F}\u{FFFFF}\u{80000}\u{80000}\u{A732}\u{A76F}\u{FFFFF}\u{80000}\u{80000}\u{A779}\u{A77C}\u{FFFFF}\u{80000}\u{80000}\u{A77D}\u{A77D}\u{80000}\u{775FC}\u{80000}\u{A77E}\u{A787}\u{FFFFF}\u{80000}\u{80000}\u{A78B}\u{A78C}\u{FFFFF}\u{80000}\u{80000}\u{A78D}\u{A78D}\u{80000}\u{75AD8}\u{80000}\u{A790}\u{A793}\u{FFFFF}\u{80000}\u{80000}\u{A794}\u{A794}\u{80030}\u{80000}\u{80030}\u{A796}\u{A7A9}\u{FFFFF}\u{80000}\u{80000}\u{A7AA}\u{A7AA}\u{80000}\u{75ABC}\u{80000}\u{A7AB}\u{A7AB}\u{80000}\u{75AB1}\u{80000}\u{A7AC}\u{A7AC}\u{80000}\u{75AB5}\u{80000}\u{A7AD}\u{A7AD}\u{80000}\u{75ABF}\u{80000}\u{A7AE}\u{A7AE}\u{80000}\u{75ABC}\u{80000}\u{A7B0}\u{A7B0}\u{80000}\u{75AEE}\u{80000}\u{A7B1}\u{A7B1}\u{80000}\u{75AD6}\u{80000}\u{A7B2}\u{A7B2}\u{80000}\u{75AEB}\u{80000}\u{A7B3}\u{A7B3}\u{80000}\u{803A0}\u{80000}\u{A7B4}\u{A7C3}\u{FFFFF}\u{80000}\u{80000}\u{A7C4}\u{A7C4}\u{80000}\u{7FFD0}\u{80000}\u{A7C5}\u{A7C5}\u{80000}\u{75ABD}\u{80000}\u{A7C6}\u{A7C6}\u{80000}\u{775C8}\u{80000}\u{A7C7}\u{A7CA}\u{FFFFF}\u{80000}\u{80000}\u{A7CB}\u{A7CB}\u{80000}\u{75A99}\u{80000}\u{A7CC}\u{A7DB}\u{FFFFF}\u{80000}\u{80000}\u{A7DC}\u{A7DC}\u{80000}\u{759BF}\u{80000}\u{A7F5}\u{A7F6}\u{FFFFF}\u{80000}\u{80000}\u{AB53}\u{AB53}\u{7FC60}\u{80000}\u{7FC60}\u{AB70}\u{ABBF}\u{76830}\u{80000}\u{76830}\u{FF21}\u{FF3A}\u{80000}\u{80020}\u{80000}\u{FF41}\u{FF5A}\u{7FFE0}\u{80000}\u{7FFE0}\u{10400}\u{10427}\u{80000}\u{80028}\u{80000}\u{10428}\u{1044F}\u{7FFD8}\u{80000}\u{7FFD8}\u{104B0}\u{104D3}\u{80000}\u{80028}\u{80000}\u{104D8}\u{104FB}\u{7FFD8}\u{80000}\u{7FFD8}\u{10570}\u{1057A}\u{80000}\u{80027}\u{80000}\u{1057C}\u{1058A}\u{80000}\u{80027}\u{80000}\u{1058C}\u{10592}\u{80000}\u{80027}\u{80000}\u{10594}\u{10595}\u{80000}\u{80027}\u{80000}\u{10597}\u{105A1}\u{7FFD9}\u{80000}\u{7FFD9}\u{105A3}\u{105B1}\u{7FFD9}\u{80000}\u{7FFD9}\u{105B3}\u{105B9}\u{7FFD9}\u{80000}\u{7FFD9}\u{105BB}\u{105BC}\u{7FFD9}\u{80000}\u{7FFD9}\u{10C80}\u{10CB2}\u{80000}\u{80040}\u{80000}\u{10CC0}\u{10CF2}\u{7FFC0}\u{80000}\u{7FFC0}\u{10D50}\u{10D65}\u{80000}\u{80020}\u{80000}\u{10D70}\u{10D85}\u{7FFE0}\u{80000}\u{7FFE0}\u{118A0}\u{118BF}\u{80000}\u{80020}\u{80000}\u{118C0}\u{118DF}\u{7FFE0}\u{80000}\u{7FFE0}\u{16E40}\u{16E5F}\u{80000}\u{80020}\u{80000}\u{16E60}\u{16E7F}\u{7FFE0}\u{80000}\u{7FFE0}\u{16EA0}\u{16EB8}\u{80000}\u{8001B}\u{80000}\u{16EBB}\u{16ED3}\u{7FFE5}\u{80000}\u{7FFE5}\u{1E900}\u{1E921}\u{80000}\u{80022}\u{80000}\u{1E922}\u{1E943}\u{7FFDE}\u{80000}\u{7FFDE}"""

specialRows : Array Char
specialRows =
  stringToChars
    """\u{37C}\u{2}\u{53}\u{53}\u{FFFFF}\u{37E}\u{2}\u{53}\u{73}\u{FFFFF}\u{4C1}\u{2}\u{69}\u{307}\u{FFFFF}\u{524}\u{2}\u{2BC}\u{4E}\u{FFFFF}\u{526}\u{2}\u{2BC}\u{4E}\u{FFFFF}\u{7C0}\u{2}\u{4A}\u{30C}\u{FFFFF}\u{7C2}\u{2}\u{4A}\u{30C}\u{FFFFF}\u{E40}\u{3}\u{399}\u{308}\u{301}\u{E42}\u{3}\u{399}\u{308}\u{301}\u{EC0}\u{3}\u{3A5}\u{308}\u{301}\u{EC2}\u{3}\u{3A5}\u{308}\u{301}\u{161C}\u{2}\u{535}\u{552}\u{FFFFF}\u{161E}\u{2}\u{535}\u{582}\u{FFFFF}\u{7A58}\u{2}\u{48}\u{331}\u{FFFFF}\u{7A5A}\u{2}\u{48}\u{331}\u{FFFFF}\u{7A5C}\u{2}\u{54}\u{308}\u{FFFFF}\u{7A5E}\u{2}\u{54}\u{308}\u{FFFFF}\u{7A60}\u{2}\u{57}\u{30A}\u{FFFFF}\u{7A62}\u{2}\u{57}\u{30A}\u{FFFFF}\u{7A64}\u{2}\u{59}\u{30A}\u{FFFFF}\u{7A66}\u{2}\u{59}\u{30A}\u{FFFFF}\u{7A68}\u{2}\u{41}\u{2BE}\u{FFFFF}\u{7A6A}\u{2}\u{41}\u{2BE}\u{FFFFF}\u{7D40}\u{2}\u{3A5}\u{313}\u{FFFFF}\u{7D42}\u{2}\u{3A5}\u{313}\u{FFFFF}\u{7D48}\u{3}\u{3A5}\u{313}\u{300}\u{7D4A}\u{3}\u{3A5}\u{313}\u{300}\u{7D50}\u{3}\u{3A5}\u{313}\u{301}\u{7D52}\u{3}\u{3A5}\u{313}\u{301}\u{7D58}\u{3}\u{3A5}\u{313}\u{342}\u{7D5A}\u{3}\u{3A5}\u{313}\u{342}\u{7E00}\u{2}\u{1F08}\u{399}\u{FFFFF}\u{7E04}\u{2}\u{1F09}\u{399}\u{FFFFF}\u{7E08}\u{2}\u{1F0A}\u{399}\u{FFFFF}\u{7E0C}\u{2}\u{1F0B}\u{399}\u{FFFFF}\u{7E10}\u{2}\u{1F0C}\u{399}\u{FFFFF}\u{7E14}\u{2}\u{1F0D}\u{399}\u{FFFFF}\u{7E18}\u{2}\u{1F0E}\u{399}\u{FFFFF}\u{7E1C}\u{2}\u{1F0F}\u{399}\u{FFFFF}\u{7E20}\u{2}\u{1F08}\u{399}\u{FFFFF}\u{7E24}\u{2}\u{1F09}\u{399}\u{FFFFF}\u{7E28}\u{2}\u{1F0A}\u{399}\u{FFFFF}\u{7E2C}\u{2}\u{1F0B}\u{399}\u{FFFFF}\u{7E30}\u{2}\u{1F0C}\u{399}\u{FFFFF}\u{7E34}\u{2}\u{1F0D}\u{399}\u{FFFFF}\u{7E38}\u{2}\u{1F0E}\u{399}\u{FFFFF}\u{7E3C}\u{2}\u{1F0F}\u{399}\u{FFFFF}\u{7E40}\u{2}\u{1F28}\u{399}\u{FFFFF}\u{7E44}\u{2}\u{1F29}\u{399}\u{FFFFF}\u{7E48}\u{2}\u{1F2A}\u{399}\u{FFFFF}\u{7E4C}\u{2}\u{1F2B}\u{399}\u{FFFFF}\u{7E50}\u{2}\u{1F2C}\u{399}\u{FFFFF}\u{7E54}\u{2}\u{1F2D}\u{399}\u{FFFFF}\u{7E58}\u{2}\u{1F2E}\u{399}\u{FFFFF}\u{7E5C}\u{2}\u{1F2F}\u{399}\u{FFFFF}\u{7E60}\u{2}\u{1F28}\u{399}\u{FFFFF}\u{7E64}\u{2}\u{1F29}\u{399}\u{FFFFF}\u{7E68}\u{2}\u{1F2A}\u{399}\u{FFFFF}\u{7E6C}\u{2}\u{1F2B}\u{399}\u{FFFFF}\u{7E70}\u{2}\u{1F2C}\u{399}\u{FFFFF}\u{7E74}\u{2}\u{1F2D}\u{399}\u{FFFFF}\u{7E78}\u{2}\u{1F2E}\u{399}\u{FFFFF}\u{7E7C}\u{2}\u{1F2F}\u{399}\u{FFFFF}\u{7E80}\u{2}\u{1F68}\u{399}\u{FFFFF}\u{7E84}\u{2}\u{1F69}\u{399}\u{FFFFF}\u{7E88}\u{2}\u{1F6A}\u{399}\u{FFFFF}\u{7E8C}\u{2}\u{1F6B}\u{399}\u{FFFFF}\u{7E90}\u{2}\u{1F6C}\u{399}\u{FFFFF}\u{7E94}\u{2}\u{1F6D}\u{399}\u{FFFFF}\u{7E98}\u{2}\u{1F6E}\u{399}\u{FFFFF}\u{7E9C}\u{2}\u{1F6F}\u{399}\u{FFFFF}\u{7EA0}\u{2}\u{1F68}\u{399}\u{FFFFF}\u{7EA4}\u{2}\u{1F69}\u{399}\u{FFFFF}\u{7EA8}\u{2}\u{1F6A}\u{399}\u{FFFFF}\u{7EAC}\u{2}\u{1F6B}\u{399}\u{FFFFF}\u{7EB0}\u{2}\u{1F6C}\u{399}\u{FFFFF}\u{7EB4}\u{2}\u{1F6D}\u{399}\u{FFFFF}\u{7EB8}\u{2}\u{1F6E}\u{399}\u{FFFFF}\u{7EBC}\u{2}\u{1F6F}\u{399}\u{FFFFF}\u{7EC8}\u{2}\u{1FBA}\u{399}\u{FFFFF}\u{7ECA}\u{2}\u{1FBA}\u{345}\u{FFFFF}\u{7ECC}\u{2}\u{391}\u{399}\u{FFFFF}\u{7ED0}\u{2}\u{386}\u{399}\u{FFFFF}\u{7ED2}\u{2}\u{386}\u{345}\u{FFFFF}\u{7ED8}\u{2}\u{391}\u{342}\u{FFFFF}\u{7EDA}\u{2}\u{391}\u{342}\u{FFFFF}\u{7EDC}\u{3}\u{391}\u{342}\u{399}\u{7EDE}\u{3}\u{391}\u{342}\u{345}\u{7EF0}\u{2}\u{391}\u{399}\u{FFFFF}\u{7F08}\u{2}\u{1FCA}\u{399}\u{FFFFF}\u{7F0A}\u{2}\u{1FCA}\u{345}\u{FFFFF}\u{7F0C}\u{2}\u{397}\u{399}\u{FFFFF}\u{7F10}\u{2}\u{389}\u{399}\u{FFFFF}\u{7F12}\u{2}\u{389}\u{345}\u{FFFFF}\u{7F18}\u{2}\u{397}\u{342}\u{FFFFF}\u{7F1A}\u{2}\u{397}\u{342}\u{FFFFF}\u{7F1C}\u{3}\u{397}\u{342}\u{399}\u{7F1E}\u{3}\u{397}\u{342}\u{345}\u{7F30}\u{2}\u{397}\u{399}\u{FFFFF}\u{7F48}\u{3}\u{399}\u{308}\u{300}\u{7F4A}\u{3}\u{399}\u{308}\u{300}\u{7F4C}\u{3}\u{399}\u{308}\u{301}\u{7F4E}\u{3}\u{399}\u{308}\u{301}\u{7F58}\u{2}\u{399}\u{342}\u{FFFFF}\u{7F5A}\u{2}\u{399}\u{342}\u{FFFFF}\u{7F5C}\u{3}\u{399}\u{308}\u{342}\u{7F5E}\u{3}\u{399}\u{308}\u{342}\u{7F88}\u{3}\u{3A5}\u{308}\u{300}\u{7F8A}\u{3}\u{3A5}\u{308}\u{300}\u{7F8C}\u{3}\u{3A5}\u{308}\u{301}\u{7F8E}\u{3}\u{3A5}\u{308}\u{301}\u{7F90}\u{2}\u{3A1}\u{313}\u{FFFFF}\u{7F92}\u{2}\u{3A1}\u{313}\u{FFFFF}\u{7F98}\u{2}\u{3A5}\u{342}\u{FFFFF}\u{7F9A}\u{2}\u{3A5}\u{342}\u{FFFFF}\u{7F9C}\u{3}\u{3A5}\u{308}\u{342}\u{7F9E}\u{3}\u{3A5}\u{308}\u{342}\u{7FC8}\u{2}\u{1FFA}\u{399}\u{FFFFF}\u{7FCA}\u{2}\u{1FFA}\u{345}\u{FFFFF}\u{7FCC}\u{2}\u{3A9}\u{399}\u{FFFFF}\u{7FD0}\u{2}\u{38F}\u{399}\u{FFFFF}\u{7FD2}\u{2}\u{38F}\u{345}\u{FFFFF}\u{7FD8}\u{2}\u{3A9}\u{342}\u{FFFFF}\u{7FDA}\u{2}\u{3A9}\u{342}\u{FFFFF}\u{7FDC}\u{3}\u{3A9}\u{342}\u{399}\u{7FDE}\u{3}\u{3A9}\u{342}\u{345}\u{7FF0}\u{2}\u{3A9}\u{399}\u{FFFFF}\u{3EC00}\u{2}\u{46}\u{46}\u{FFFFF}\u{3EC02}\u{2}\u{46}\u{66}\u{FFFFF}\u{3EC04}\u{2}\u{46}\u{49}\u{FFFFF}\u{3EC06}\u{2}\u{46}\u{69}\u{FFFFF}\u{3EC08}\u{2}\u{46}\u{4C}\u{FFFFF}\u{3EC0A}\u{2}\u{46}\u{6C}\u{FFFFF}\u{3EC0C}\u{3}\u{46}\u{46}\u{49}\u{3EC0E}\u{3}\u{46}\u{66}\u{69}\u{3EC10}\u{3}\u{46}\u{46}\u{4C}\u{3EC12}\u{3}\u{46}\u{66}\u{6C}\u{3EC14}\u{2}\u{53}\u{54}\u{FFFFF}\u{3EC16}\u{2}\u{53}\u{74}\u{FFFFF}\u{3EC18}\u{2}\u{53}\u{54}\u{FFFFF}\u{3EC1A}\u{2}\u{53}\u{74}\u{FFFFF}\u{3EC4C}\u{2}\u{544}\u{546}\u{FFFFF}\u{3EC4E}\u{2}\u{544}\u{576}\u{FFFFF}\u{3EC50}\u{2}\u{544}\u{535}\u{FFFFF}\u{3EC52}\u{2}\u{544}\u{565}\u{FFFFF}\u{3EC54}\u{2}\u{544}\u{53B}\u{FFFFF}\u{3EC56}\u{2}\u{544}\u{56B}\u{FFFFF}\u{3EC58}\u{2}\u{54E}\u{546}\u{FFFFF}\u{3EC5A}\u{2}\u{54E}\u{576}\u{FFFFF}\u{3EC5C}\u{2}\u{544}\u{53D}\u{FFFFF}\u{3EC5E}\u{2}\u{544}\u{56D}\u{FFFFF}"""

propRows : Array Char
propRows =
  stringToChars
    """\u{27}\u{27}\u{2}\u{2E}\u{2E}\u{2}\u{3A}\u{3A}\u{2}\u{41}\u{5A}\u{1}\u{5E}\u{5E}\u{2}\u{60}\u{60}\u{2}\u{61}\u{7A}\u{1}\u{A8}\u{A8}\u{2}\u{AA}\u{AA}\u{1}\u{AD}\u{AD}\u{2}\u{AF}\u{AF}\u{2}\u{B4}\u{B4}\u{2}\u{B5}\u{B5}\u{1}\u{B7}\u{B8}\u{2}\u{BA}\u{BA}\u{1}\u{C0}\u{D6}\u{1}\u{D8}\u{F6}\u{1}\u{F8}\u{1BA}\u{1}\u{1BC}\u{1BF}\u{1}\u{1C4}\u{293}\u{1}\u{296}\u{2AF}\u{1}\u{2B0}\u{2B8}\u{3}\u{2B9}\u{2BF}\u{2}\u{2C0}\u{2C1}\u{3}\u{2C2}\u{2DF}\u{2}\u{2E0}\u{2E4}\u{3}\u{2E5}\u{344}\u{2}\u{345}\u{345}\u{3}\u{346}\u{36F}\u{2}\u{370}\u{373}\u{1}\u{374}\u{375}\u{2}\u{376}\u{377}\u{1}\u{37A}\u{37A}\u{3}\u{37B}\u{37D}\u{1}\u{37F}\u{37F}\u{1}\u{384}\u{385}\u{2}\u{386}\u{386}\u{1}\u{387}\u{387}\u{2}\u{388}\u{38A}\u{1}\u{38C}\u{38C}\u{1}\u{38E}\u{3A1}\u{1}\u{3A3}\u{3F5}\u{1}\u{3F7}\u{481}\u{1}\u{483}\u{489}\u{2}\u{48A}\u{52F}\u{1}\u{531}\u{556}\u{1}\u{559}\u{559}\u{2}\u{55F}\u{55F}\u{2}\u{560}\u{588}\u{1}\u{591}\u{5BD}\u{2}\u{5BF}\u{5BF}\u{2}\u{5C1}\u{5C2}\u{2}\u{5C4}\u{5C5}\u{2}\u{5C7}\u{5C7}\u{2}\u{5F4}\u{5F4}\u{2}\u{600}\u{605}\u{2}\u{610}\u{61A}\u{2}\u{61C}\u{61C}\u{2}\u{640}\u{640}\u{2}\u{64B}\u{65F}\u{2}\u{670}\u{670}\u{2}\u{6D6}\u{6DD}\u{2}\u{6DF}\u{6E8}\u{2}\u{6EA}\u{6ED}\u{2}\u{70F}\u{70F}\u{2}\u{711}\u{711}\u{2}\u{730}\u{74A}\u{2}\u{7A6}\u{7B0}\u{2}\u{7EB}\u{7F5}\u{2}\u{7FA}\u{7FA}\u{2}\u{7FD}\u{7FD}\u{2}\u{816}\u{82D}\u{2}\u{859}\u{85B}\u{2}\u{888}\u{888}\u{2}\u{890}\u{891}\u{2}\u{897}\u{89F}\u{2}\u{8C9}\u{902}\u{2}\u{93A}\u{93A}\u{2}\u{93C}\u{93C}\u{2}\u{941}\u{948}\u{2}\u{94D}\u{94D}\u{2}\u{951}\u{957}\u{2}\u{962}\u{963}\u{2}\u{971}\u{971}\u{2}\u{981}\u{981}\u{2}\u{9BC}\u{9BC}\u{2}\u{9C1}\u{9C4}\u{2}\u{9CD}\u{9CD}\u{2}\u{9E2}\u{9E3}\u{2}\u{9FE}\u{9FE}\u{2}\u{A01}\u{A02}\u{2}\u{A3C}\u{A3C}\u{2}\u{A41}\u{A42}\u{2}\u{A47}\u{A48}\u{2}\u{A4B}\u{A4D}\u{2}\u{A51}\u{A51}\u{2}\u{A70}\u{A71}\u{2}\u{A75}\u{A75}\u{2}\u{A81}\u{A82}\u{2}\u{ABC}\u{ABC}\u{2}\u{AC1}\u{AC5}\u{2}\u{AC7}\u{AC8}\u{2}\u{ACD}\u{ACD}\u{2}\u{AE2}\u{AE3}\u{2}\u{AFA}\u{AFF}\u{2}\u{B01}\u{B01}\u{2}\u{B3C}\u{B3C}\u{2}\u{B3F}\u{B3F}\u{2}\u{B41}\u{B44}\u{2}\u{B4D}\u{B4D}\u{2}\u{B55}\u{B56}\u{2}\u{B62}\u{B63}\u{2}\u{B82}\u{B82}\u{2}\u{BC0}\u{BC0}\u{2}\u{BCD}\u{BCD}\u{2}\u{C00}\u{C00}\u{2}\u{C04}\u{C04}\u{2}\u{C3C}\u{C3C}\u{2}\u{C3E}\u{C40}\u{2}\u{C46}\u{C48}\u{2}\u{C4A}\u{C4D}\u{2}\u{C55}\u{C56}\u{2}\u{C62}\u{C63}\u{2}\u{C81}\u{C81}\u{2}\u{CBC}\u{CBC}\u{2}\u{CBF}\u{CBF}\u{2}\u{CC6}\u{CC6}\u{2}\u{CCC}\u{CCD}\u{2}\u{CE2}\u{CE3}\u{2}\u{D00}\u{D01}\u{2}\u{D3B}\u{D3C}\u{2}\u{D41}\u{D44}\u{2}\u{D4D}\u{D4D}\u{2}\u{D62}\u{D63}\u{2}\u{D81}\u{D81}\u{2}\u{DCA}\u{DCA}\u{2}\u{DD2}\u{DD4}\u{2}\u{DD6}\u{DD6}\u{2}\u{E31}\u{E31}\u{2}\u{E34}\u{E3A}\u{2}\u{E46}\u{E4E}\u{2}\u{EB1}\u{EB1}\u{2}\u{EB4}\u{EBC}\u{2}\u{EC6}\u{EC6}\u{2}\u{EC8}\u{ECE}\u{2}\u{F18}\u{F19}\u{2}\u{F35}\u{F35}\u{2}\u{F37}\u{F37}\u{2}\u{F39}\u{F39}\u{2}\u{F71}\u{F7E}\u{2}\u{F80}\u{F84}\u{2}\u{F86}\u{F87}\u{2}\u{F8D}\u{F97}\u{2}\u{F99}\u{FBC}\u{2}\u{FC6}\u{FC6}\u{2}\u{102D}\u{1030}\u{2}\u{1032}\u{1037}\u{2}\u{1039}\u{103A}\u{2}\u{103D}\u{103E}\u{2}\u{1058}\u{1059}\u{2}\u{105E}\u{1060}\u{2}\u{1071}\u{1074}\u{2}\u{1082}\u{1082}\u{2}\u{1085}\u{1086}\u{2}\u{108D}\u{108D}\u{2}\u{109D}\u{109D}\u{2}\u{10A0}\u{10C5}\u{1}\u{10C7}\u{10C7}\u{1}\u{10CD}\u{10CD}\u{1}\u{10D0}\u{10FA}\u{1}\u{10FC}\u{10FC}\u{3}\u{10FD}\u{10FF}\u{1}\u{135D}\u{135F}\u{2}\u{13A0}\u{13F5}\u{1}\u{13F8}\u{13FD}\u{1}\u{1712}\u{1714}\u{2}\u{1732}\u{1733}\u{2}\u{1752}\u{1753}\u{2}\u{1772}\u{1773}\u{2}\u{17B4}\u{17B5}\u{2}\u{17B7}\u{17BD}\u{2}\u{17C6}\u{17C6}\u{2}\u{17C9}\u{17D3}\u{2}\u{17D7}\u{17D7}\u{2}\u{17DD}\u{17DD}\u{2}\u{180B}\u{180F}\u{2}\u{1843}\u{1843}\u{2}\u{1885}\u{1886}\u{2}\u{18A9}\u{18A9}\u{2}\u{1920}\u{1922}\u{2}\u{1927}\u{1928}\u{2}\u{1932}\u{1932}\u{2}\u{1939}\u{193B}\u{2}\u{1A17}\u{1A18}\u{2}\u{1A1B}\u{1A1B}\u{2}\u{1A56}\u{1A56}\u{2}\u{1A58}\u{1A5E}\u{2}\u{1A60}\u{1A60}\u{2}\u{1A62}\u{1A62}\u{2}\u{1A65}\u{1A6C}\u{2}\u{1A73}\u{1A7C}\u{2}\u{1A7F}\u{1A7F}\u{2}\u{1AA7}\u{1AA7}\u{2}\u{1AB0}\u{1ADD}\u{2}\u{1AE0}\u{1AEB}\u{2}\u{1B00}\u{1B03}\u{2}\u{1B34}\u{1B34}\u{2}\u{1B36}\u{1B3A}\u{2}\u{1B3C}\u{1B3C}\u{2}\u{1B42}\u{1B42}\u{2}\u{1B6B}\u{1B73}\u{2}\u{1B80}\u{1B81}\u{2}\u{1BA2}\u{1BA5}\u{2}\u{1BA8}\u{1BA9}\u{2}\u{1BAB}\u{1BAD}\u{2}\u{1BE6}\u{1BE6}\u{2}\u{1BE8}\u{1BE9}\u{2}\u{1BED}\u{1BED}\u{2}\u{1BEF}\u{1BF1}\u{2}\u{1C2C}\u{1C33}\u{2}\u{1C36}\u{1C37}\u{2}\u{1C78}\u{1C7D}\u{2}\u{1C80}\u{1C8A}\u{1}\u{1C90}\u{1CBA}\u{1}\u{1CBD}\u{1CBF}\u{1}\u{1CD0}\u{1CD2}\u{2}\u{1CD4}\u{1CE0}\u{2}\u{1CE2}\u{1CE8}\u{2}\u{1CED}\u{1CED}\u{2}\u{1CF4}\u{1CF4}\u{2}\u{1CF8}\u{1CF9}\u{2}\u{1D00}\u{1D2B}\u{1}\u{1D2C}\u{1D6A}\u{3}\u{1D6B}\u{1D77}\u{1}\u{1D78}\u{1D78}\u{3}\u{1D79}\u{1D9A}\u{1}\u{1D9B}\u{1DBF}\u{3}\u{1DC0}\u{1DFF}\u{2}\u{1E00}\u{1F15}\u{1}\u{1F18}\u{1F1D}\u{1}\u{1F20}\u{1F45}\u{1}\u{1F48}\u{1F4D}\u{1}\u{1F50}\u{1F57}\u{1}\u{1F59}\u{1F59}\u{1}\u{1F5B}\u{1F5B}\u{1}\u{1F5D}\u{1F5D}\u{1}\u{1F5F}\u{1F7D}\u{1}\u{1F80}\u{1FB4}\u{1}\u{1FB6}\u{1FBC}\u{1}\u{1FBD}\u{1FBD}\u{2}\u{1FBE}\u{1FBE}\u{1}\u{1FBF}\u{1FC1}\u{2}\u{1FC2}\u{1FC4}\u{1}\u{1FC6}\u{1FCC}\u{1}\u{1FCD}\u{1FCF}\u{2}\u{1FD0}\u{1FD3}\u{1}\u{1FD6}\u{1FDB}\u{1}\u{1FDD}\u{1FDF}\u{2}\u{1FE0}\u{1FEC}\u{1}\u{1FED}\u{1FEF}\u{2}\u{1FF2}\u{1FF4}\u{1}\u{1FF6}\u{1FFC}\u{1}\u{1FFD}\u{1FFE}\u{2}\u{200B}\u{200F}\u{2}\u{2018}\u{2019}\u{2}\u{2024}\u{2024}\u{2}\u{2027}\u{2027}\u{2}\u{202A}\u{202E}\u{2}\u{2060}\u{2064}\u{2}\u{2066}\u{206F}\u{2}\u{2071}\u{2071}\u{3}\u{207F}\u{207F}\u{3}\u{2090}\u{209C}\u{3}\u{20D0}\u{20F0}\u{2}\u{2102}\u{2102}\u{1}\u{2107}\u{2107}\u{1}\u{210A}\u{2113}\u{1}\u{2115}\u{2115}\u{1}\u{2119}\u{211D}\u{1}\u{2124}\u{2124}\u{1}\u{2126}\u{2126}\u{1}\u{2128}\u{2128}\u{1}\u{212A}\u{212D}\u{1}\u{212F}\u{2134}\u{1}\u{2139}\u{2139}\u{1}\u{213C}\u{213F}\u{1}\u{2145}\u{2149}\u{1}\u{214E}\u{214E}\u{1}\u{2160}\u{217F}\u{1}\u{2183}\u{2184}\u{1}\u{24B6}\u{24E9}\u{1}\u{2C00}\u{2C7B}\u{1}\u{2C7C}\u{2C7D}\u{3}\u{2C7E}\u{2CE4}\u{1}\u{2CEB}\u{2CEE}\u{1}\u{2CEF}\u{2CF1}\u{2}\u{2CF2}\u{2CF3}\u{1}\u{2D00}\u{2D25}\u{1}\u{2D27}\u{2D27}\u{1}\u{2D2D}\u{2D2D}\u{1}\u{2D6F}\u{2D6F}\u{2}\u{2D7F}\u{2D7F}\u{2}\u{2DE0}\u{2DFF}\u{2}\u{2E2F}\u{2E2F}\u{2}\u{3005}\u{3005}\u{2}\u{302A}\u{302D}\u{2}\u{3031}\u{3035}\u{2}\u{303B}\u{303B}\u{2}\u{3099}\u{309E}\u{2}\u{30FC}\u{30FE}\u{2}\u{A015}\u{A015}\u{2}\u{A4F8}\u{A4FD}\u{2}\u{A60C}\u{A60C}\u{2}\u{A640}\u{A66D}\u{1}\u{A66F}\u{A672}\u{2}\u{A674}\u{A67D}\u{2}\u{A67F}\u{A67F}\u{2}\u{A680}\u{A69B}\u{1}\u{A69C}\u{A69D}\u{3}\u{A69E}\u{A69F}\u{2}\u{A6F0}\u{A6F1}\u{2}\u{A700}\u{A721}\u{2}\u{A722}\u{A76F}\u{1}\u{A770}\u{A770}\u{3}\u{A771}\u{A787}\u{1}\u{A788}\u{A78A}\u{2}\u{A78B}\u{A78E}\u{1}\u{A790}\u{A7DC}\u{1}\u{A7F1}\u{A7F4}\u{3}\u{A7F5}\u{A7F6}\u{1}\u{A7F8}\u{A7F9}\u{3}\u{A7FA}\u{A7FA}\u{1}\u{A802}\u{A802}\u{2}\u{A806}\u{A806}\u{2}\u{A80B}\u{A80B}\u{2}\u{A825}\u{A826}\u{2}\u{A82C}\u{A82C}\u{2}\u{A8C4}\u{A8C5}\u{2}\u{A8E0}\u{A8F1}\u{2}\u{A8FF}\u{A8FF}\u{2}\u{A926}\u{A92D}\u{2}\u{A947}\u{A951}\u{2}\u{A980}\u{A982}\u{2}\u{A9B3}\u{A9B3}\u{2}\u{A9B6}\u{A9B9}\u{2}\u{A9BC}\u{A9BD}\u{2}\u{A9CF}\u{A9CF}\u{2}\u{A9E5}\u{A9E6}\u{2}\u{AA29}\u{AA2E}\u{2}\u{AA31}\u{AA32}\u{2}\u{AA35}\u{AA36}\u{2}\u{AA43}\u{AA43}\u{2}\u{AA4C}\u{AA4C}\u{2}\u{AA70}\u{AA70}\u{2}\u{AA7C}\u{AA7C}\u{2}\u{AAB0}\u{AAB0}\u{2}\u{AAB2}\u{AAB4}\u{2}\u{AAB7}\u{AAB8}\u{2}\u{AABE}\u{AABF}\u{2}\u{AAC1}\u{AAC1}\u{2}\u{AADD}\u{AADD}\u{2}\u{AAEC}\u{AAED}\u{2}\u{AAF3}\u{AAF4}\u{2}\u{AAF6}\u{AAF6}\u{2}\u{AB30}\u{AB5A}\u{1}\u{AB5B}\u{AB5B}\u{2}\u{AB5C}\u{AB5F}\u{3}\u{AB60}\u{AB68}\u{1}\u{AB69}\u{AB69}\u{3}\u{AB6A}\u{AB6B}\u{2}\u{AB70}\u{ABBF}\u{1}\u{ABE5}\u{ABE5}\u{2}\u{ABE8}\u{ABE8}\u{2}\u{ABED}\u{ABED}\u{2}\u{FB00}\u{FB06}\u{1}\u{FB13}\u{FB17}\u{1}\u{FB1E}\u{FB1E}\u{2}\u{FBB2}\u{FBC2}\u{2}\u{FE00}\u{FE0F}\u{2}\u{FE13}\u{FE13}\u{2}\u{FE20}\u{FE2F}\u{2}\u{FE52}\u{FE52}\u{2}\u{FE55}\u{FE55}\u{2}\u{FEFF}\u{FEFF}\u{2}\u{FF07}\u{FF07}\u{2}\u{FF0E}\u{FF0E}\u{2}\u{FF1A}\u{FF1A}\u{2}\u{FF21}\u{FF3A}\u{1}\u{FF3E}\u{FF3E}\u{2}\u{FF40}\u{FF40}\u{2}\u{FF41}\u{FF5A}\u{1}\u{FF70}\u{FF70}\u{2}\u{FF9E}\u{FF9F}\u{2}\u{FFE3}\u{FFE3}\u{2}\u{FFF9}\u{FFFB}\u{2}\u{101FD}\u{101FD}\u{2}\u{102E0}\u{102E0}\u{2}\u{10376}\u{1037A}\u{2}\u{10400}\u{1044F}\u{1}\u{104B0}\u{104D3}\u{1}\u{104D8}\u{104FB}\u{1}\u{10570}\u{1057A}\u{1}\u{1057C}\u{1058A}\u{1}\u{1058C}\u{10592}\u{1}\u{10594}\u{10595}\u{1}\u{10597}\u{105A1}\u{1}\u{105A3}\u{105B1}\u{1}\u{105B3}\u{105B9}\u{1}\u{105BB}\u{105BC}\u{1}\u{10780}\u{10780}\u{3}\u{10781}\u{10782}\u{2}\u{10783}\u{10785}\u{3}\u{10787}\u{107B0}\u{3}\u{107B2}\u{107BA}\u{3}\u{10A01}\u{10A03}\u{2}\u{10A05}\u{10A06}\u{2}\u{10A0C}\u{10A0F}\u{2}\u{10A38}\u{10A3A}\u{2}\u{10A3F}\u{10A3F}\u{2}\u{10AE5}\u{10AE6}\u{2}\u{10C80}\u{10CB2}\u{1}\u{10CC0}\u{10CF2}\u{1}\u{10D24}\u{10D27}\u{2}\u{10D4E}\u{10D4E}\u{2}\u{10D50}\u{10D65}\u{1}\u{10D69}\u{10D6D}\u{2}\u{10D6F}\u{10D6F}\u{2}\u{10D70}\u{10D85}\u{1}\u{10EAB}\u{10EAC}\u{2}\u{10EC5}\u{10EC5}\u{2}\u{10EFA}\u{10EFF}\u{2}\u{10F46}\u{10F50}\u{2}\u{10F82}\u{10F85}\u{2}\u{11001}\u{11001}\u{2}\u{11038}\u{11046}\u{2}\u{11070}\u{11070}\u{2}\u{11073}\u{11074}\u{2}\u{1107F}\u{11081}\u{2}\u{110B3}\u{110B6}\u{2}\u{110B9}\u{110BA}\u{2}\u{110BD}\u{110BD}\u{2}\u{110C2}\u{110C2}\u{2}\u{110CD}\u{110CD}\u{2}\u{11100}\u{11102}\u{2}\u{11127}\u{1112B}\u{2}\u{1112D}\u{11134}\u{2}\u{11173}\u{11173}\u{2}\u{11180}\u{11181}\u{2}\u{111B6}\u{111BE}\u{2}\u{111C9}\u{111CC}\u{2}\u{111CF}\u{111CF}\u{2}\u{1122F}\u{11231}\u{2}\u{11234}\u{11234}\u{2}\u{11236}\u{11237}\u{2}\u{1123E}\u{1123E}\u{2}\u{11241}\u{11241}\u{2}\u{112DF}\u{112DF}\u{2}\u{112E3}\u{112EA}\u{2}\u{11300}\u{11301}\u{2}\u{1133B}\u{1133C}\u{2}\u{11340}\u{11340}\u{2}\u{11366}\u{1136C}\u{2}\u{11370}\u{11374}\u{2}\u{113BB}\u{113C0}\u{2}\u{113CE}\u{113CE}\u{2}\u{113D0}\u{113D0}\u{2}\u{113D2}\u{113D2}\u{2}\u{113E1}\u{113E2}\u{2}\u{11438}\u{1143F}\u{2}\u{11442}\u{11444}\u{2}\u{11446}\u{11446}\u{2}\u{1145E}\u{1145E}\u{2}\u{114B3}\u{114B8}\u{2}\u{114BA}\u{114BA}\u{2}\u{114BF}\u{114C0}\u{2}\u{114C2}\u{114C3}\u{2}\u{115B2}\u{115B5}\u{2}\u{115BC}\u{115BD}\u{2}\u{115BF}\u{115C0}\u{2}\u{115DC}\u{115DD}\u{2}\u{11633}\u{1163A}\u{2}\u{1163D}\u{1163D}\u{2}\u{1163F}\u{11640}\u{2}\u{116AB}\u{116AB}\u{2}\u{116AD}\u{116AD}\u{2}\u{116B0}\u{116B5}\u{2}\u{116B7}\u{116B7}\u{2}\u{1171D}\u{1171D}\u{2}\u{1171F}\u{1171F}\u{2}\u{11722}\u{11725}\u{2}\u{11727}\u{1172B}\u{2}\u{1182F}\u{11837}\u{2}\u{11839}\u{1183A}\u{2}\u{118A0}\u{118DF}\u{1}\u{1193B}\u{1193C}\u{2}\u{1193E}\u{1193E}\u{2}\u{11943}\u{11943}\u{2}\u{119D4}\u{119D7}\u{2}\u{119DA}\u{119DB}\u{2}\u{119E0}\u{119E0}\u{2}\u{11A01}\u{11A0A}\u{2}\u{11A33}\u{11A38}\u{2}\u{11A3B}\u{11A3E}\u{2}\u{11A47}\u{11A47}\u{2}\u{11A51}\u{11A56}\u{2}\u{11A59}\u{11A5B}\u{2}\u{11A8A}\u{11A96}\u{2}\u{11A98}\u{11A99}\u{2}\u{11B60}\u{11B60}\u{2}\u{11B62}\u{11B64}\u{2}\u{11B66}\u{11B66}\u{2}\u{11C30}\u{11C36}\u{2}\u{11C38}\u{11C3D}\u{2}\u{11C3F}\u{11C3F}\u{2}\u{11C92}\u{11CA7}\u{2}\u{11CAA}\u{11CB0}\u{2}\u{11CB2}\u{11CB3}\u{2}\u{11CB5}\u{11CB6}\u{2}\u{11D31}\u{11D36}\u{2}\u{11D3A}\u{11D3A}\u{2}\u{11D3C}\u{11D3D}\u{2}\u{11D3F}\u{11D45}\u{2}\u{11D47}\u{11D47}\u{2}\u{11D90}\u{11D91}\u{2}\u{11D95}\u{11D95}\u{2}\u{11D97}\u{11D97}\u{2}\u{11DD9}\u{11DD9}\u{2}\u{11EF3}\u{11EF4}\u{2}\u{11F00}\u{11F01}\u{2}\u{11F36}\u{11F3A}\u{2}\u{11F40}\u{11F40}\u{2}\u{11F42}\u{11F42}\u{2}\u{11F5A}\u{11F5A}\u{2}\u{13430}\u{13440}\u{2}\u{13447}\u{13455}\u{2}\u{1611E}\u{16129}\u{2}\u{1612D}\u{1612F}\u{2}\u{16AF0}\u{16AF4}\u{2}\u{16B30}\u{16B36}\u{2}\u{16B40}\u{16B43}\u{2}\u{16D40}\u{16D42}\u{2}\u{16D6B}\u{16D6C}\u{2}\u{16E40}\u{16E7F}\u{1}\u{16EA0}\u{16EB8}\u{1}\u{16EBB}\u{16ED3}\u{1}\u{16F4F}\u{16F4F}\u{2}\u{16F8F}\u{16F9F}\u{2}\u{16FE0}\u{16FE1}\u{2}\u{16FE3}\u{16FE4}\u{2}\u{16FF2}\u{16FF3}\u{2}\u{1AFF0}\u{1AFF3}\u{2}\u{1AFF5}\u{1AFFB}\u{2}\u{1AFFD}\u{1AFFE}\u{2}\u{1BC9D}\u{1BC9E}\u{2}\u{1BCA0}\u{1BCA3}\u{2}\u{1CF00}\u{1CF2D}\u{2}\u{1CF30}\u{1CF46}\u{2}\u{1D167}\u{1D169}\u{2}\u{1D173}\u{1D182}\u{2}\u{1D185}\u{1D18B}\u{2}\u{1D1AA}\u{1D1AD}\u{2}\u{1D242}\u{1D244}\u{2}\u{1D400}\u{1D454}\u{1}\u{1D456}\u{1D49C}\u{1}\u{1D49E}\u{1D49F}\u{1}\u{1D4A2}\u{1D4A2}\u{1}\u{1D4A5}\u{1D4A6}\u{1}\u{1D4A9}\u{1D4AC}\u{1}\u{1D4AE}\u{1D4B9}\u{1}\u{1D4BB}\u{1D4BB}\u{1}\u{1D4BD}\u{1D4C3}\u{1}\u{1D4C5}\u{1D505}\u{1}\u{1D507}\u{1D50A}\u{1}\u{1D50D}\u{1D514}\u{1}\u{1D516}\u{1D51C}\u{1}\u{1D51E}\u{1D539}\u{1}\u{1D53B}\u{1D53E}\u{1}\u{1D540}\u{1D544}\u{1}\u{1D546}\u{1D546}\u{1}\u{1D54A}\u{1D550}\u{1}\u{1D552}\u{1D6A5}\u{1}\u{1D6A8}\u{1D6C0}\u{1}\u{1D6C2}\u{1D6DA}\u{1}\u{1D6DC}\u{1D6FA}\u{1}\u{1D6FC}\u{1D714}\u{1}\u{1D716}\u{1D734}\u{1}\u{1D736}\u{1D74E}\u{1}\u{1D750}\u{1D76E}\u{1}\u{1D770}\u{1D788}\u{1}\u{1D78A}\u{1D7A8}\u{1}\u{1D7AA}\u{1D7C2}\u{1}\u{1D7C4}\u{1D7CB}\u{1}\u{1DA00}\u{1DA36}\u{2}\u{1DA3B}\u{1DA6C}\u{2}\u{1DA75}\u{1DA75}\u{2}\u{1DA84}\u{1DA84}\u{2}\u{1DA9B}\u{1DA9F}\u{2}\u{1DAA1}\u{1DAAF}\u{2}\u{1DF00}\u{1DF09}\u{1}\u{1DF0B}\u{1DF1E}\u{1}\u{1DF25}\u{1DF2A}\u{1}\u{1E000}\u{1E006}\u{2}\u{1E008}\u{1E018}\u{2}\u{1E01B}\u{1E021}\u{2}\u{1E023}\u{1E024}\u{2}\u{1E026}\u{1E02A}\u{2}\u{1E030}\u{1E06D}\u{3}\u{1E08F}\u{1E08F}\u{2}\u{1E130}\u{1E13D}\u{2}\u{1E2AE}\u{1E2AE}\u{2}\u{1E2EC}\u{1E2EF}\u{2}\u{1E4EB}\u{1E4EF}\u{2}\u{1E5EE}\u{1E5EF}\u{2}\u{1E6E3}\u{1E6E3}\u{2}\u{1E6E6}\u{1E6E6}\u{2}\u{1E6EE}\u{1E6EF}\u{2}\u{1E6F5}\u{1E6F5}\u{2}\u{1E6FF}\u{1E6FF}\u{2}\u{1E8D0}\u{1E8D6}\u{2}\u{1E900}\u{1E943}\u{1}\u{1E944}\u{1E94B}\u{2}\u{1F130}\u{1F149}\u{1}\u{1F150}\u{1F169}\u{1}\u{1F170}\u{1F189}\u{1}\u{1F3FB}\u{1F3FF}\u{2}\u{E0001}\u{E0001}\u{2}\u{E0020}\u{E007F}\u{2}\u{E0100}\u{E01EF}\u{2}"""

-- end generated case data
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("core") ((mem "Ordering" true) (mem "Option" false))))
(DUse false (UseGroup ("char") ((mem "isAlphaNumAscii" false) (mem "isDigit" false) (mem "isSpace" false) (mem "isUpperAscii" false))))
(DUse false (UseGroup ("seq") ((mem "Seq" false) (mem "unfold" false))))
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
(DFunDef false "byteLength" ((PVar "s")) (EApp (EVar "stringByteLength") (EVar "s")))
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
(DTypeSig true "indexOfFrom" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "indexOfFrom" ((PVar "from") (PVar "needle") (PVar "haystack")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "stringLength") (EVar "haystack"))) (DoExpr (EIf (EBinOp ">" (EVar "from") (EVar "n")) (EVar "None") (EBlock (DoLet false false (PVar "lo") (EIf (EBinOp "<" (EVar "from") (ELit (LInt 0))) (ELit (LInt 0)) (EVar "from"))) (DoExpr (EIf (EBinOp "==" (EVar "needle") (ELit (LString ""))) (EApp (EVar "Some") (EVar "lo")) (EApp (EApp (EApp (EApp (EVar "findFrom") (EVar "needle")) (EVar "n")) (EVar "lo")) (EVar "haystack")))))))))
(DTypeSig true "indicesOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "indicesOf" ((PVar "needle") (PVar "haystack")) (EIf (EBinOp "==" (EVar "needle") (ELit (LString ""))) (EListLit) (EApp (EApp (EApp (EApp (EApp (EVar "indicesFrom") (EVar "needle")) (EApp (EVar "stringLength") (EVar "needle"))) (EApp (EVar "stringLength") (EVar "haystack"))) (ELit (LInt 0))) (EVar "haystack"))))
(DTypeSig false "findWindow" (TyCon "Int"))
(DFunDef false "findWindow" () (ELit (LInt 64)))
(DTypeSig false "indicesFrom" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Int"))))))))
(DFunDef false "indicesFrom" ((PVar "needle") (PVar "m") (PVar "n") (PVar "lo0") (PVar "haystack")) (ELetGroup ((lgb "go" (clause ((PVar "lo")) (EMatch (EApp (EApp (EApp (EApp (EVar "findFrom") (EVar "needle")) (EVar "n")) (EVar "lo")) (EVar "haystack")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "i")) () (EBinOp "::" (EVar "i") (EApp (EVar "go") (EBinOp "+" (EVar "i") (EVar "m"))))))))) (EApp (EVar "go") (EVar "lo0"))))
(DTypeSig false "findFrom" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int")))))))
(DFunDef false "findFrom" ((PVar "needle") (PVar "n") (PVar "lo") (PVar "haystack")) (EIf (EBinOp "==" (EApp (EVar "stringByteLength") (EVar "haystack")) (EVar "n")) (EBlock (DoLet false false (PVar "i") (EApp (EApp (EApp (EVar "stringFindBytesFrom") (EVar "needle")) (EVar "haystack")) (EVar "lo"))) (DoExpr (EIf (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EVar "None") (EApp (EVar "Some") (EVar "i"))))) (EApp (EApp (EApp (EApp (EApp (EVar "findWindowed") (EVar "needle")) (EVar "n")) (EVar "lo")) (EVar "haystack")) (EBinOp "+" (EApp (EVar "stringLength") (EVar "needle")) (EVar "findWindow")))))
(DTypeSig false "findWindowed" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int"))))))))
(DFunDef false "findWindowed" ((PVar "needle") (PVar "n") (PVar "lo") (PVar "haystack") (PVar "w0")) (ELetGroup ((lgb "go" (clause ((PVar "w")) (EBlock (DoLet false false (PVar "hi") (EApp (EApp (EVar "min") (EBinOp "+" (EVar "lo") (EVar "w"))) (EVar "n"))) (DoExpr (EMatch (EApp (EApp (EVar "stringIndexOf") (EVar "needle")) (EApp (EApp (EApp (EVar "stringSlice") (EVar "lo")) (EVar "hi")) (EVar "haystack"))) (arm (PCon "Some" (PVar "i")) () (EApp (EVar "Some") (EBinOp "+" (EVar "lo") (EVar "i")))) (arm (PCon "None") () (EIf (EBinOp ">=" (EVar "hi") (EVar "n")) (EVar "None") (EApp (EVar "go") (EBinOp "*" (EVar "w") (ELit (LInt 2)))))))))))) (EApp (EVar "go") (EVar "w0"))))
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
(DFunDef false "lastNonSpaceStr" ((PVar "blank") (PVar "s") (PVar "i0") (PVar "lo")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp "<" (EVar "i") (EVar "lo")) (EBinOp "-" (EVar "lo") (ELit (LInt 1))) (EIf (EApp (EVar "blank") (EApp (EApp (EVar "charAtStr") (EVar "s")) (EVar "i"))) (EApp (EVar "go") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "i") (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "firstNonSpace" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "firstNonSpace" ((PVar "a") (PVar "i0") (PVar "n")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "n") (EIf (EApp (EVar "isSpace") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "a"))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "i") (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "firstSpace" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "firstSpace" ((PVar "a") (PVar "i0") (PVar "n")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "n") (EIf (EApp (EVar "isSpace") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "a"))) (EVar "i") (EIf (EVar "otherwise") (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig true "toUpper" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "toUpper" ((PVar "s")) (EIf (EApp (EVar "isAsciiText") (EVar "s")) (EApp (EVar "stringToUpper") (EVar "s")) (EApp (EApp (EVar "mapAll") (EVar "Upper")) (EVar "s"))))
(DTypeSig true "toUpperAscii" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "toUpperAscii" ((PVar "s")) (EApp (EVar "stringToUpper") (EVar "s")))
(DTypeSig true "toLower" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "toLower" ((PVar "s")) (EIf (EApp (EVar "isAsciiText") (EVar "s")) (EApp (EVar "stringToLower") (EVar "s")) (EApp (EApp (EVar "mapAll") (EVar "Lower")) (EVar "s"))))
(DTypeSig true "toLowerAscii" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "toLowerAscii" ((PVar "s")) (EApp (EVar "stringToLower") (EVar "s")))
(DTypeSig true "equalsIgnoreCaseAscii" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "equalsIgnoreCaseAscii" ((PVar "a") (PVar "b")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "stringByteLength") (EVar "a"))) (DoExpr (EBinOp "&&" (EBinOp "==" (EVar "n") (EApp (EVar "stringByteLength") (EVar "b"))) (EApp (EApp (EApp (EVar "foldedEqualFrom") (EVar "a")) (EVar "b")) (EVar "n"))))))
(DTypeSig false "foldedEqualFrom" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "foldedEqualFrom" ((PVar "a") (PVar "b") (PVar "n")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "True") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "pa") (EApp (EApp (EVar "stringCodepointAtByte") (EVar "a")) (EVar "i"))) (DoLet false false (PVar "ca") (EBinOp "/" (EVar "pa") (ELit (LInt 8)))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "asciiLowerCode") (EVar "ca")) (EApp (EVar "asciiLowerCode") (EBinOp "/" (EApp (EApp (EVar "stringCodepointAtByte") (EVar "b")) (EVar "i")) (ELit (LInt 8))))) (EApp (EVar "go") (EBinOp "-" (EBinOp "+" (EVar "i") (EVar "pa")) (EBinOp "*" (EVar "ca") (ELit (LInt 8))))) (EVar "False")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig true "asciiLowerCode" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "asciiLowerCode" ((PVar "c")) (EBinOp "+" (EVar "c") (EIf (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LInt 65))) (EBinOp "<=" (EVar "c") (ELit (LInt 90)))) (ELit (LInt 32)) (ELit (LInt 0)))))
(DTypeSig true "capitalize" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "capitalize" ((PVar "s")) (EIf (EBinOp "==" (EVar "s") (ELit (LString ""))) (ELit (LString "")) (EBinOp "++" (EApp (EApp (EVar "mapAll") (EVar "Title")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "s"))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (EApp (EVar "stringLength") (EVar "s"))) (EVar "s")))))
(DTypeSig true "replaceFirst" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "replaceFirst" ((PVar "old") (PVar "new") (PVar "s")) (EIf (EBinOp "==" (EVar "old") (ELit (LString ""))) (EVar "s") (EMatch (EApp (EApp (EVar "indexOf") (EVar "old")) (EVar "s")) (arm (PCon "None") () (EVar "s")) (arm (PCon "Some" (PVar "i")) () (EApp (EApp (EApp (EApp (EVar "spliceAt") (EVar "i")) (EApp (EVar "stringLength") (EVar "old"))) (EVar "new")) (EVar "s"))))))
(DTypeSig false "spliceAt" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))))
(DFunDef false "spliceAt" ((PVar "i") (PVar "oldLen") (PVar "new") (PVar "s")) (EApp (EVar "stringConcat") (EListLit (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "i")) (EVar "s")) (EVar "new") (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EVar "i") (EVar "oldLen"))) (EApp (EVar "stringLength") (EVar "s"))) (EVar "s")))))
(DTypeSig true "replaceOnce" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "replaceOnce" ((PVar "old") (PVar "new") (PVar "s")) (EApp (EApp (EApp (EApp (EVar "replaceExactly") (ELit (LInt 1))) (EVar "old")) (EVar "new")) (EVar "s")))
(DTypeSig true "replaceExactly" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))
(DFunDef false "replaceExactly" ((PVar "count") (PVar "old") (PVar "new") (PVar "s")) (EBlock (DoLet false false (PVar "found") (EApp (EApp (EVar "countOccurrences") (EVar "old")) (EVar "s"))) (DoExpr (EIf (EBinOp "==" (EVar "found") (EVar "count")) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "replaceAll") (EVar "old")) (EVar "new")) (EVar "s"))) (EApp (EVar "Err") (EApp (EApp (EApp (EApp (EVar "occurrenceError") (EVar "count")) (EVar "old")) (EVar "s")) (EVar "found")))))))
(DTypeSig true "replaceWordExactly" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))
(DFunDef false "replaceWordExactly" ((PVar "count") (PVar "old") (PVar "new") (PVar "s")) (ELetGroup ((lgb "go" (clause ((PCons (PVar "piece") (PAs "rest" (PCons (PVar "next") (PVar "others")))) (PVar "left") (PVar "found") (PVar "held") (PVar "acc")) (EBlock (DoLet false false (PVar "before") (EIf (EBinOp "==" (EVar "piece") (ELit (LString ""))) (EVar "left") (EVar "piece"))) (DoLet false false (PVar "after") (EIf (EBinOp "&&" (EBinOp "==" (EVar "next") (ELit (LString ""))) (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "others")))) (EVar "old") (EVar "next"))) (DoExpr (EIf (EBinOp "||" (EApp (EApp (EVar "joinsWord") (EVar "before")) (EVar "old")) (EApp (EApp (EVar "joinsWord") (EVar "old")) (EVar "after"))) (EApp (EApp (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "old")) (EVar "found")) (EBinOp "+" (EVar "held") (ELit (LInt 1)))) (EBinOp "::" (EVar "old") (EBinOp "::" (EVar "piece") (EVar "acc")))) (EApp (EApp (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "old")) (EBinOp "+" (EVar "found") (ELit (LInt 1)))) (EVar "held")) (EBinOp "::" (EVar "new") (EBinOp "::" (EVar "piece") (EVar "acc")))))))) (clause ((PVar "pieces") PWild (PVar "found") (PVar "held") (PVar "acc")) (EIf (EBinOp "==" (EVar "found") (EVar "count")) (EApp (EVar "Ok") (EApp (EVar "stringConcat") (EBinOp "++" (EApp (EVar "reversedList") (EVar "acc")) (EVar "pieces")))) (EApp (EVar "Err") (EApp (EApp (EApp (EApp (EVar "wordCountError") (EVar "count")) (EVar "old")) (EVar "found")) (EVar "held"))))))) (EApp (EApp (EApp (EApp (EApp (EVar "go") (EIf (EBinOp "==" (EVar "old") (ELit (LString ""))) (EListLit (EVar "s")) (EApp (EApp (EVar "split") (EVar "old")) (EVar "s")))) (ELit (LString ""))) (ELit (LInt 0))) (ELit (LInt 0))) (EListLit))))
(DTypeSig false "wordCountError" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String"))))))
(DFunDef false "wordCountError" ((PVar "wanted") (PVar "old") (PVar "found") (PVar "held")) (EBlock (DoLet false false (PVar "noun") (EIf (EBinOp "==" (EVar "wanted") (ELit (LInt 1))) (ELit (LString "occurrence")) (ELit (LString "occurrences")))) (DoLet false false (PVar "inside") (EMatch (EVar "held") (arm (PLit (LInt 0)) () (ELit (LString ""))) (arm (PLit (LInt 1)) () (ELit (LString ", and 1 inside a longer word"))) (arm PWild () (EBinOp "++" (EBinOp "++" (ELit (LString ", and ")) (EApp (EVar "$core.display") (EVar "held"))) (ELit (LString " inside longer words")))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "expected ")) (EApp (EVar "$core.display") (EVar "wanted"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "noun"))) (ELit (LString " of the word `"))) (EApp (EVar "$core.display") (EApp (EVar "quotedNeedle") (EVar "old")))) (ELit (LString "`, found "))) (EApp (EVar "$core.display") (EVar "found"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "inside"))) (ELit (LString ""))))))
(DTypeSig false "joinsWord" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "joinsWord" ((PVar "a") (PVar "b")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "stringLength") (EVar "a"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EVar "a") (ELit (LString ""))) (EBinOp "/=" (EVar "b") (ELit (LString "")))) (EApp (EVar "isWordText") (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "n")) (EVar "a")))) (EApp (EVar "isWordText") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "b")))))))
(DTypeSig false "isWordText" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isWordText" ((PVar "c")) (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LString "_"))) (EApp (EApp (EVar "any") (EVar "isAlphaNumAscii")) (EVar "c"))))
(DTypeSig true "replaceLines" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))))
(DFunDef false "replaceLines" ((PVar "first") (PVar "last") (PVar "expected") (PVar "new") (PVar "s")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EVar "s"))) (DoLet false false (PVar "total") (EBinOp "-" (EApp (EVar "listLength") (EVar "rows")) (EIf (EBinOp "||" (EBinOp "==" (EVar "s") (ELit (LString ""))) (EApp (EApp (EVar "endsWith") (ELit (LString "\n"))) (EVar "s"))) (ELit (LInt 1)) (ELit (LInt 0))))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EBinOp "<" (EVar "first") (ELit (LInt 1))) (EBinOp "<" (EVar "last") (EVar "first"))) (EBinOp ">" (EVar "last") (EVar "total"))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "no lines ")) (EApp (EVar "$core.display") (EVar "first"))) (ELit (LString " to "))) (EApp (EVar "$core.display") (EVar "last"))) (ELit (LString " in a text of "))) (EApp (EVar "$core.display") (EVar "total"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EIf (EBinOp "==" (EVar "total") (ELit (LInt 1))) (ELit (LString "line")) (ELit (LString "lines"))))) (ELit (LString "")))) (EBlock (DoLet false false (PVar "found") (EApp (EApp (EApp (EVar "nthOr") (ELit (LString ""))) (EBinOp "-" (EVar "first") (ELit (LInt 1)))) (EVar "rows"))) (DoExpr (EIf (EBinOp "==" (EVar "found") (EVar "expected")) (EBlock (DoLet false false (PTuple (PVar "above") (PVar "rest")) (EApp (EApp (EApp (EVar "splitRows") (EBinOp "-" (EVar "first") (ELit (LInt 1)))) (EVar "rows")) (EListLit))) (DoLet false false (PTuple PWild (PVar "below")) (EApp (EApp (EApp (EVar "splitRows") (EBinOp "+" (EBinOp "-" (EVar "last") (EVar "first")) (ELit (LInt 1)))) (EVar "rest")) (EListLit))) (DoExpr (EApp (EVar "Ok") (EApp (EVar "stringConcat") (EListLit (EApp (EVar "unlines") (EVar "above")) (EVar "new") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EVar "below"))))))) (EBlock (DoLet false false (PVar "elsewhere") (EMatch (EApp (EApp (EApp (EVar "rowOf") (EVar "expected")) (EVar "rows")) (ELit (LInt 1))) (arm (PCon "Some" (PVar "n")) () (EBinOp "++" (EBinOp "++" (ELit (LString "; line ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " is")))) (arm (PCon "None") () (ELit (LString ""))))) (DoExpr (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "expected line ")) (EApp (EVar "$core.display") (EVar "first"))) (ELit (LString " to be "))) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "expected")))) (ELit (LString ", found "))) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "found")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "elsewhere"))) (ELit (LString "")))))))))))))
(DTypeSig false "splitRows" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "splitRows" ((PVar "n") (PCons (PVar "row") (PVar "rest")) (PVar "acc")) (EIf (EBinOp ">" (EVar "n") (ELit (LInt 0))) (EApp (EApp (EApp (EVar "splitRows") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "rest")) (EBinOp "::" (EVar "row") (EVar "acc"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "splitRows" (PWild (PVar "rows") (PVar "acc")) (ETuple (EApp (EVar "reversedList") (EVar "acc")) (EVar "rows")))
(DTypeSig false "rowOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "rowOf" (PWild (PList) PWild) (EVar "None"))
(DFunDef false "rowOf" ((PVar "row") (PCons (PVar "r") (PVar "rest")) (PVar "n")) (EIf (EBinOp "==" (EVar "r") (EVar "row")) (EApp (EVar "Some") (EVar "n")) (EApp (EApp (EApp (EVar "rowOf") (EVar "row")) (EVar "rest")) (EBinOp "+" (EVar "n") (ELit (LInt 1))))))
(DTypeSig true "replaceEach" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "replaceEach" ((PVar "pairs") (PVar "s")) (ELetGroup ((lgb "go" (clause (PWild (PList) (PVar "text")) (EApp (EVar "Ok") (EVar "text"))) (clause ((PVar "i") (PCons (PTuple (PVar "old") (PVar "new")) (PVar "rest")) (PVar "text")) (EMatch (EApp (EApp (EApp (EVar "replaceOnce") (EVar "old")) (EVar "new")) (EVar "text")) (arm (PCon "Ok" (PVar "next")) () (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")) (EVar "next"))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "replacement ")) (EApp (EVar "$core.display") (EVar "i"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))))))) (EApp (EApp (EApp (EVar "go") (ELit (LInt 1))) (EVar "pairs")) (EVar "s"))))
(DTypeSig true "insertAfter" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "insertAfter" ((PVar "anchor") (PVar "new") (PVar "s")) (EApp (EApp (EApp (EVar "replaceOnce") (EVar "anchor")) (EBinOp "++" (EVar "anchor") (EVar "new"))) (EVar "s")))
(DTypeSig true "insertBefore" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "insertBefore" ((PVar "anchor") (PVar "new") (PVar "s")) (EApp (EApp (EApp (EVar "replaceOnce") (EVar "anchor")) (EBinOp "++" (EVar "new") (EVar "anchor"))) (EVar "s")))
(DTypeSig false "occurrenceError" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String"))))))
(DFunDef false "occurrenceError" ((PVar "wanted") (PVar "old") (PVar "s") (PVar "found")) (EBlock (DoLet false false (PVar "noun") (EIf (EBinOp "==" (EVar "wanted") (ELit (LInt 1))) (ELit (LString "occurrence")) (ELit (LString "occurrences")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "expected ")) (EApp (EVar "$core.display") (EVar "wanted"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "noun"))) (ELit (LString " of `"))) (EApp (EVar "$core.display") (EApp (EVar "quotedNeedle") (EVar "old")))) (ELit (LString "`, found "))) (EApp (EVar "$core.display") (EVar "found"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "whereabouts") (EVar "old")) (EVar "s")) (EVar "found")))) (ELit (LString ""))))))
(DTypeSig false "whereabouts" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "whereabouts" ((PVar "old") (PVar "s") (PVar "found")) (EIf (EBinOp "==" (EVar "old") (ELit (LString ""))) (ELit (LString "")) (EIf (EBinOp "==" (EVar "found") (ELit (LInt 0))) (EApp (EApp (EVar "nearMiss") (EVar "old")) (EVar "s")) (EIf (EApp (EApp (EVar "contains") (ELit (LString "\n"))) (EVar "s")) (EApp (EVar "lineList") (EApp (EVar "reversedList") (EApp (EApp (EVar "occurrenceLines") (EVar "old")) (EVar "s")))) (EIf (EVar "otherwise") (ELit (LString "")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "occurrenceLines" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "occurrenceLines" ((PVar "old") (PVar "s")) (ELetGroup ((lgb "go" (clause ((PVar "from") (PVar "seen")) (EMatch (EApp (EApp (EApp (EVar "indexOfFrom") (EVar "from")) (EVar "old")) (EVar "s")) (arm (PCon "Some" (PVar "i")) ((GBool (EBinOp "<" (EApp (EVar "listLength") (EVar "seen")) (ELit (LInt 6))))) (EBlock (DoLet false false (PVar "past") (EBinOp "+" (EVar "i") (EApp (EVar "stringLength") (EVar "old")))) (DoLet false false (PVar "next") (EIf (EApp (EApp (EVar "contains") (ELit (LString "\n"))) (EVar "old")) (EApp (EVar "Some") (EVar "past")) (EApp (EApp (EApp (EVar "indexOfFrom") (EVar "past")) (ELit (LString "\n"))) (EVar "s")))) (DoExpr (EMatch (EVar "next") (arm (PCon "Some" (PVar "j")) () (EApp (EApp (EVar "go") (EVar "j")) (EBinOp "::" (EApp (EApp (EVar "lineOf") (EVar "i")) (EVar "s")) (EVar "seen")))) (arm (PCon "None") () (EBinOp "::" (EApp (EApp (EVar "lineOf") (EVar "i")) (EVar "s")) (EVar "seen"))))))) (arm PWild () (EVar "seen")))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EListLit))))
(DTypeSig false "lineList" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "String")))
(DFunDef false "lineList" ((PList (PVar "only"))) (EBinOp "++" (EBinOp "++" (ELit (LString ", on line ")) (EApp (EVar "$core.display") (EVar "only"))) (ELit (LString ""))))
(DFunDef false "lineList" ((PList (PVar "a") (PVar "b") (PVar "c") (PVar "d") (PVar "e") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString ", the first on lines ")) (EApp (EVar "$core.display") (EApp (EVar "commaAnd") (EListLit (EVar "a") (EVar "b") (EVar "c") (EVar "d") (EVar "e"))))) (ELit (LString ""))))
(DFunDef false "lineList" ((PVar "lines")) (EBinOp "++" (EBinOp "++" (ELit (LString ", on lines ")) (EApp (EVar "$core.display") (EApp (EVar "commaAnd") (EVar "lines")))) (ELit (LString ""))))
(DTypeSig false "commaAnd" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "String")))
(DFunDef false "commaAnd" ((PList)) (ELit (LString "")))
(DFunDef false "commaAnd" ((PList (PVar "a"))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString ""))))
(DFunDef false "commaAnd" ((PList (PVar "a") (PVar "b"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString " and "))) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString ""))))
(DFunDef false "commaAnd" ((PCons (PVar "a") (PVar "rest"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EApp (EVar "commaAnd") (EVar "rest")))) (ELit (LString ""))))
(DTypeSig false "reversedList" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "reversedList" ((PVar "xs")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "x")) (EBinOp "::" (EVar "x") (EVar "acc")))) (EListLit)) (EVar "xs")))
(DTypeSig false "listLength" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Int")))
(DFunDef false "listLength" ((PVar "xs")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "n") PWild) (EBinOp "+" (EVar "n") (ELit (LInt 1))))) (ELit (LInt 0))) (EVar "xs")))
(DTypeSig false "nthOr" (TyFun (TyVar "a") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyVar "a")))))
(DFunDef false "nthOr" ((PVar "fallback") PWild (PList)) (EVar "fallback"))
(DFunDef false "nthOr" (PWild (PLit (LInt 0)) (PCons (PVar "x") PWild)) (EVar "x"))
(DFunDef false "nthOr" ((PVar "fallback") (PVar "i") (PCons PWild (PVar "rest"))) (EApp (EApp (EApp (EVar "nthOr") (EVar "fallback")) (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "rest")))
(DTypeSig false "lineOf" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "lineOf" ((PVar "i") (PVar "s")) (EBinOp "+" (ELit (LInt 1)) (EApp (EApp (EVar "countOccurrences") (ELit (LString "\n"))) (EApp (EApp (EVar "take") (EVar "i")) (EVar "s")))))
(DTypeSig false "lineAt" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "lineAt" ((PVar "i") (PVar "s")) (EBlock (DoLet false false (PVar "start") (EMatch (EApp (EApp (EVar "lastIndexOf") (ELit (LString "\n"))) (EApp (EApp (EVar "take") (EVar "i")) (EVar "s"))) (arm (PCon "None") () (ELit (LInt 0))) (arm (PCon "Some" (PVar "j")) () (EBinOp "+" (EVar "j") (ELit (LInt 1)))))) (DoExpr (EApp (EVar "toLineFeed") (EApp (EApp (EVar "drop") (EVar "start")) (EVar "s"))))))
(DTypeSig false "toLineFeed" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "toLineFeed" ((PVar "s")) (EMatch (EApp (EApp (EVar "indexOf") (ELit (LString "\n"))) (EVar "s")) (arm (PCon "None") () (EVar "s")) (arm (PCon "Some" (PVar "i")) () (EApp (EApp (EVar "take") (EVar "i")) (EVar "s")))))
(DTypeSig false "lineStartOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "lineStartOf" ((PVar "text") (PVar "s")) (EIf (EApp (EApp (EVar "startsWith") (EVar "text")) (EVar "s")) (EApp (EVar "Some") (ELit (LInt 0))) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (ELit (LInt 1))))) (EApp (EApp (EVar "indexOf") (EBinOp "++" (EBinOp "++" (ELit (LString "\n")) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString "")))) (EVar "s")))))
(DTypeSig false "nearMiss" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "nearMiss" ((PVar "old") (PVar "s")) (EBlock (DoLet false false (PVar "lines") (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EVar "old"))) (DoLet false false (PVar "ends") (EApp (EVar "reversedList") (EApp (EApp (EApp (EVar "leadEnds") (ELit (LInt 0))) (EVar "lines")) (EListLit (ELit (LInt 0)))))) (DoLet false true (PVar "lead") (ELam ((PVar "k")) (EApp (EApp (EVar "take") (EApp (EApp (EApp (EVar "nthOr") (ELit (LInt 0))) (EVar "k")) (EVar "ends"))) (EVar "old")))) (DoLet false false (PVar "most") (EApp (EApp (EApp (EVar "mostLeading") (ELam ((PVar "k")) (EApp (EVar "isSome") (EApp (EApp (EVar "lineStartOf") (EApp (EVar "lead") (EVar "k"))) (EVar "s"))))) (ELit (LInt 0))) (EBinOp "-" (EApp (EVar "listLength") (EVar "ends")) (ELit (LInt 1))))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "trim") (EApp (EVar "lead") (EVar "most"))) (ELit (LString ""))) (EApp (EApp (EVar "nearestLine") (EApp (EVar "trim") (EApp (EVar "firstInked") (EVar "lines")))) (EVar "s")) (EApp (EApp (EApp (EApp (EVar "placed") (EVar "most")) (EApp (EVar "lead") (EVar "most"))) (EApp (EApp (EApp (EVar "nthOr") (ELit (LString ""))) (EVar "most")) (EVar "lines"))) (EVar "s"))))))
(DTypeSig false "leadEnds" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "leadEnds" ((PVar "at") (PCons (PVar "line") (PAs "rest" (PCons PWild PWild))) (PVar "acc")) (EBlock (DoLet false false (PVar "end") (EBinOp "+" (EBinOp "+" (EVar "at") (EApp (EVar "stringLength") (EVar "line"))) (ELit (LInt 1)))) (DoExpr (EApp (EApp (EApp (EVar "leadEnds") (EVar "end")) (EVar "rest")) (EBinOp "::" (EVar "end") (EVar "acc"))))))
(DFunDef false "leadEnds" (PWild PWild (PVar "acc")) (EVar "acc"))
(DTypeSig false "mostLeading" (TyFun (TyFun (TyCon "Int") (TyCon "Bool")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "mostLeading" ((PVar "present") (PVar "lo") (PVar "hi")) (EIf (EBinOp ">=" (EVar "lo") (EVar "hi")) (EVar "lo") (EBlock (DoLet false false (PVar "mid") (EBinOp "/" (EBinOp "+" (EBinOp "+" (EVar "lo") (EVar "hi")) (ELit (LInt 1))) (ELit (LInt 2)))) (DoExpr (EIf (EApp (EVar "present") (EVar "mid")) (EApp (EApp (EApp (EVar "mostLeading") (EVar "present")) (EVar "mid")) (EVar "hi")) (EApp (EApp (EApp (EVar "mostLeading") (EVar "present")) (EVar "lo")) (EBinOp "-" (EVar "mid") (ELit (LInt 1)))))))))
(DTypeSig false "placed" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))))
(DFunDef false "placed" ((PVar "k") (PVar "shared") (PVar "wanted") (PVar "s")) (EBlock (DoLet false false (PVar "first") (EIf (EBinOp "==" (EVar "k") (ELit (LInt 1))) (ELit (LString "line is")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString " lines are"))))) (DoLet false false (PVar "tail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "shared"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "wanted"))) (ELit (LString "")))) (DoExpr (EIf (EBinOp "&&" (EBinOp "/=" (EVar "wanted") (ELit (LString ""))) (EBinOp "||" (EBinOp "==" (EVar "s") (EVar "tail")) (EApp (EApp (EVar "endsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "\n")) (EApp (EVar "$core.display") (EVar "tail"))) (ELit (LString "")))) (EVar "s")))) (EBlock (DoLet false false (PVar "at") (EApp (EApp (EVar "lineOf") (EBinOp "-" (EApp (EVar "stringLength") (EVar "s")) (EApp (EVar "stringLength") (EVar "tail")))) (EVar "s"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "; its first ")) (EApp (EVar "$core.display") (EBinOp "+" (EVar "k") (ELit (LInt 1))))) (ELit (LString " lines are at line "))) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString ", where the string ends with no line feed"))))) (EMatch (EApp (EApp (EVar "lineStartOf") (EVar "shared")) (EVar "s")) (arm (PCon "None") () (ELit (LString ""))) (arm (PCon "Some" (PVar "i")) () (EBlock (DoLet false false (PVar "found") (EApp (EVar "toLineFeed") (EApp (EApp (EVar "drop") (EBinOp "+" (EVar "i") (EApp (EVar "stringLength") (EVar "shared")))) (EVar "s")))) (DoLet false false (PVar "column") (EApp (EApp (EVar "sharedPrefix") (EVar "wanted")) (EVar "found"))) (DoExpr (EIf (EBinOp "==" (EVar "wanted") (EVar "found")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "; its first ")) (EApp (EVar "$core.display") (EVar "first"))) (ELit (LString " at line "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "lineOf") (EVar "i")) (EVar "s")))) (ELit (LString ", where the string ends"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "; its first ")) (EApp (EVar "$core.display") (EVar "first"))) (ELit (LString " at line "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "lineOf") (EVar "i")) (EVar "s")))) (ELit (LString ", and its line "))) (EApp (EVar "$core.display") (EBinOp "+" (EVar "k") (ELit (LInt 1))))) (ELit (LString " differs at column "))) (EApp (EVar "$core.display") (EBinOp "+" (EVar "column") (ELit (LInt 1))))) (ELit (LString ":\n  wanted: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "quoteAround") (EVar "column")) (EVar "wanted")))) (ELit (LString "\n  found:  "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "quoteAround") (EVar "column")) (EVar "found")))) (ELit (LString ""))))))))))))
(DTypeSig false "quoteAround" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "quoteAround" ((PVar "column") (PVar "line")) (EIf (EBinOp "<" (EVar "column") (ELit (LInt 160))) (EApp (EVar "debug") (EApp (EApp (EVar "take") (ELit (LInt 200))) (EVar "line"))) (EApp (EVar "debug") (EBinOp "++" (EBinOp "++" (ELit (LString "…")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EVar "column") (ELit (LInt 40)))) (EBinOp "+" (EVar "column") (ELit (LInt 160)))) (EVar "line")))) (ELit (LString ""))))))
(DTypeSig false "firstInked" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "firstInked" ((PList)) (ELit (LString "")))
(DFunDef false "firstInked" ((PCons (PVar "l") (PVar "rest"))) (EIf (EBinOp "==" (EApp (EVar "trim") (EVar "l")) (ELit (LString ""))) (EApp (EVar "firstInked") (EVar "rest")) (EVar "l")))
(DTypeSig false "nearestLine" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "nearestLine" ((PLit (LString "")) PWild) (ELit (LString "")))
(DFunDef false "nearestLine" ((PVar "inked") (PVar "s")) (EMatch (EApp (EApp (EVar "indexOf") (EVar "inked")) (EVar "s")) (arm (PCon "Some" (PVar "i")) () (EApp (EApp (EVar "nearestIs") (EApp (EApp (EVar "lineOf") (EVar "i")) (EVar "s"))) (EApp (EApp (EVar "lineAt") (EVar "i")) (EVar "s")))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EApp (EVar "likestStart") (EApp (EVar "toChars") (EVar "inked"))) (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EVar "s"))) (ELit (LInt 1))) (ETuple (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LString "")))) (arm (PTuple (PVar "shared") (PVar "at") (PVar "line")) ((GBool (EBinOp ">=" (EBinOp "*" (EVar "shared") (ELit (LInt 2))) (EApp (EVar "stringLength") (EVar "inked"))))) (EApp (EApp (EVar "nearestIs") (EVar "at")) (EVar "line"))) (arm PWild () (ELit (LString "")))))))
(DTypeSig false "nearestIs" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "nearestIs" ((PVar "at") (PVar "line")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "; the nearest is line ")) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "debug") (EApp (EApp (EVar "take") (ELit (LInt 200))) (EVar "line"))))) (ELit (LString ""))))
(DTypeSig false "likestStart" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String")))))))
(DFunDef false "likestStart" (PWild (PList) PWild (PVar "best")) (EVar "best"))
(DFunDef false "likestStart" ((PVar "inked") (PCons (PVar "line") (PVar "rest")) (PVar "at") (PAs "best" (PTuple (PVar "most") PWild PWild))) (EBlock (DoLet false false (PVar "shared") (EApp (EApp (EVar "sharedChars") (EVar "inked")) (EApp (EVar "toChars") (EApp (EVar "trimLeft") (EVar "line"))))) (DoLet false false (PVar "better") (EIf (EBinOp ">" (EVar "shared") (EVar "most")) (ETuple (EVar "shared") (EVar "at") (EVar "line")) (EVar "best"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "likestStart") (EVar "inked")) (EVar "rest")) (EBinOp "+" (EVar "at") (ELit (LInt 1)))) (EVar "better")))))
(DTypeSig false "sharedPrefix" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "sharedPrefix" ((PVar "a") (PVar "b")) (EApp (EApp (EVar "sharedChars") (EApp (EVar "toChars") (EVar "a"))) (EApp (EVar "toChars") (EVar "b"))))
(DTypeSig false "sharedChars" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyCon "Int"))))
(DFunDef false "sharedChars" ((PVar "a") (PVar "b")) (ELetGroup ((lgb "n" (clause () (EApp (EApp (EVar "min") (EApp (EVar "arrayLength") (EVar "a"))) (EApp (EVar "arrayLength") (EVar "b"))))) (lgb "go" (clause ((PVar "i")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "i") (EVar "n")) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "a")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "b")))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "i") (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig false "quotedNeedle" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "quotedNeedle" ((PVar "old")) (EBlock (DoLet false false (PVar "shown") (EApp (EApp (EVar "take") (ELit (LInt 60))) (EApp (EVar "firstLine") (EVar "old")))) (DoExpr (EIf (EBinOp "==" (EVar "shown") (EVar "old")) (EVar "shown") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "shown"))) (ELit (LString "…")))))))
(DTypeSig false "firstLine" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "firstLine" ((PVar "s")) (EMatch (EApp (EVar "lines") (EVar "s")) (arm (PList) () (ELit (LString ""))) (arm (PCons (PVar "l") PWild) () (EVar "l"))))
(DTypeSig true "cutBetween" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "String") (TyCon "String")))))))
(DFunDef false "cutBetween" ((PVar "start") (PVar "end") (PVar "s")) (EMatch (EApp (EApp (EVar "indexOf") (EVar "start")) (EVar "s")) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "start anchor `")) (EApp (EVar "$core.display") (EVar "start"))) (ELit (LString "` not found"))))) (arm (PCon "Some" (PVar "i")) () (EBlock (DoLet false false (PVar "bodyStart") (EBinOp "+" (EVar "i") (EApp (EVar "stringLength") (EVar "start")))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "indexOfFrom") (EVar "bodyStart")) (EVar "end")) (EVar "s")) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "end anchor `")) (EApp (EVar "$core.display") (EVar "end"))) (ELit (LString "` not found after start"))))) (arm (PCon "Some" (PVar "j")) () (EApp (EVar "Ok") (ETuple (EApp (EApp (EVar "take") (EVar "i")) (EVar "s")) (EApp (EApp (EApp (EVar "sliceClamped") (EVar "bodyStart")) (EVar "j")) (EVar "s")) (EApp (EApp (EVar "drop") (EBinOp "+" (EVar "j") (EApp (EVar "stringLength") (EVar "end")))) (EVar "s")))))))))))
(DTypeSig true "splitOnce" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "splitOnce" ((PVar "sep") (PVar "s")) (EApp (EApp (EVar "map") (ELam ((PVar "i")) (ETuple (EApp (EApp (EVar "take") (EVar "i")) (EVar "s")) (EApp (EApp (EVar "drop") (EBinOp "+" (EVar "i") (EApp (EVar "stringLength") (EVar "sep")))) (EVar "s"))))) (EApp (EApp (EVar "indexOf") (EVar "sep")) (EVar "s"))))
(DTypeSig true "replaceAll" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "replaceAll" ((PVar "old") (PVar "new") (PVar "s")) (EIf (EBinOp "==" (EVar "old") (ELit (LString ""))) (EVar "s") (EApp (EApp (EApp (EVar "replaceAllGo") (EVar "old")) (EVar "new")) (EVar "s"))))
(DTypeSig false "replaceAllGo" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "replaceAllGo" ((PVar "old") (PVar "new") (PVar "s")) (EApp (EVar "stringConcat") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "replaceAllGoFrom") (EVar "s")) (EApp (EVar "stringByteLength") (EVar "s"))) (EVar "old")) (EApp (EVar "stringByteLength") (EVar "old"))) (EVar "new")) (ELit (LInt 0))) (EListLit))))
(DTypeSig false "replaceAllGoFrom" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))))))
(DFunDef false "replaceAllGoFrom" ((PVar "s") (PVar "n") (PVar "old") (PVar "ol") (PVar "new") (PVar "start0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "start") (PVar "acc")) (EBlock (DoLet false false (PVar "i") (EApp (EApp (EApp (EVar "stringFindBytesFrom") (EVar "old")) (EVar "s")) (EVar "start"))) (DoExpr (EIf (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EIf (EBinOp "==" (EVar "start") (ELit (LInt 0))) (EListLit (EVar "s")) (EApp (EVar "reverseStrings") (EBinOp "::" (EApp (EApp (EApp (EVar "stringSliceBytes") (EVar "start")) (EVar "n")) (EVar "s")) (EVar "acc")))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (EVar "ol"))) (EBinOp "::" (EVar "new") (EBinOp "::" (EApp (EApp (EApp (EVar "stringSliceBytes") (EVar "start")) (EVar "i")) (EVar "s")) (EVar "acc")))))))))) (EApp (EApp (EVar "go") (EVar "start0")) (EVar "acc0"))))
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
(DFunDef false "split" ((PVar "sep") (PVar "s")) (EIf (EBinOp "==" (EVar "sep") (ELit (LString ""))) (EListLit (EVar "s")) (EApp (EApp (EApp (EApp (EApp (EVar "splitFrom") (EVar "s")) (EApp (EVar "stringByteLength") (EVar "s"))) (EVar "sep")) (EApp (EVar "stringByteLength") (EVar "sep"))) (ELit (LInt 0)))))
(DTypeSig false "splitFrom" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "splitFrom" ((PVar "s") (PVar "n") (PVar "sep") (PVar "sepLen") (PVar "start0")) (ELetGroup ((lgb "go" (clause ((PVar "start")) (EBlock (DoLet false false (PVar "i") (EApp (EApp (EApp (EVar "stringFindBytesFrom") (EVar "sep")) (EVar "s")) (EVar "start"))) (DoExpr (EIf (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EListLit (EIf (EBinOp "==" (EVar "start") (ELit (LInt 0))) (EVar "s") (EApp (EApp (EApp (EVar "stringSliceBytes") (EVar "start")) (EVar "n")) (EVar "s")))) (EBinOp "::" (EApp (EApp (EApp (EVar "stringSliceBytes") (EVar "start")) (EVar "i")) (EVar "s")) (EApp (EVar "go") (EBinOp "+" (EVar "i") (EVar "sepLen")))))))))) (EApp (EVar "go") (EVar "start0"))))
(DTypeSig false "subChars" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "subChars" ((PVar "a") (PVar "lo") (PVar "hi")) (EIf (EBinOp "<=" (EVar "hi") (EVar "lo")) (ELit (LString "")) (EBlock (DoLet false false (PVar "out") (EApp (EApp (EVar "arrayMake") (EBinOp "-" (EVar "hi") (EVar "lo"))) (ELit (LChar " ")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "arrayBlit") (EVar "a")) (EVar "lo")) (EVar "out")) (ELit (LInt 0))) (EBinOp "-" (EVar "hi") (EVar "lo")))) (DoExpr (EApp (EVar "stringFromChars") (EVar "out"))))))
(DTypeSig true "lines" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "lines" ((PVar "s")) (EMatch (EApp (EApp (EVar "stringIndexOf") (ELit (LString "\n"))) (EVar "s")) (arm (PCon "None") () (EListLit (EApp (EVar "stripCR") (EVar "s")))) (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EVar "linesFrom") (EVar "s")) (EApp (EVar "stringByteLength") (EVar "s"))) (ELit (LInt 0))))))
(DTypeSig true "splitLines" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "splitLines" ((PVar "s")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "stringByteLength") (EVar "s"))) (DoExpr (EIf (EBinOp "==" (EVar "n") (ELit (LInt 0))) (EListLit) (EIf (EApp (EApp (EVar "stringEndsWith") (ELit (LString "\n"))) (EVar "s")) (EApp (EVar "lines") (EApp (EApp (EApp (EVar "stringSliceBytes") (ELit (LInt 0))) (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "s"))) (EApp (EVar "lines") (EVar "s")))))))
(DTypeSig false "linesFrom" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "linesFrom" ((PVar "s") (PVar "n") (PVar "start0")) (ELetGroup ((lgb "go" (clause ((PVar "start")) (EBlock (DoLet false false (PVar "e") (EApp (EApp (EApp (EVar "newlineFrom") (EVar "s")) (EVar "n")) (EVar "start"))) (DoExpr (EIf (EBinOp ">=" (EVar "e") (EVar "n")) (EListLit (EApp (EVar "stripCR") (EApp (EApp (EApp (EVar "stringSliceBytes") (EVar "start")) (EVar "n")) (EVar "s")))) (EBinOp "::" (EApp (EVar "stripCR") (EApp (EApp (EApp (EVar "stringSliceBytes") (EVar "start")) (EVar "e")) (EVar "s"))) (EApp (EVar "go") (EBinOp "+" (EVar "e") (ELit (LInt 1))))))))))) (EApp (EVar "go") (EVar "start0"))))
(DTypeSig false "newlineFrom" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "newlineFrom" ((PVar "s") (PVar "n") (PVar "i0")) (EBlock (DoLet false false (PVar "i") (EApp (EApp (EApp (EVar "stringFindBytesFrom") (ELit (LString "\n"))) (EVar "s")) (EVar "i0"))) (DoExpr (EIf (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EVar "n") (EVar "i")))))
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
(DFunDef false "indentFrom" ((PVar "prefix") (PVar "a") (PVar "n") (PVar "start0")) (ELetGroup ((lgb "go" (clause ((PVar "start")) (EIf (EBinOp ">=" (EVar "start") (EVar "n")) (EListLit) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "e") (EApp (EApp (EApp (EVar "afterLineEnd") (EVar "a")) (EVar "n")) (EVar "start"))) (DoLet false false (PVar "piece") (EApp (EApp (EApp (EVar "subChars") (EVar "a")) (EVar "start")) (EVar "e"))) (DoLet false false (PVar "out") (EIf (EApp (EApp (EApp (EVar "allSpace") (EVar "a")) (EVar "start")) (EVar "e")) (EVar "piece") (EBinOp "++" (EVar "prefix") (EVar "piece")))) (DoExpr (EBinOp "::" (EVar "out") (EApp (EVar "go") (EVar "e"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "start0"))))
(DTypeSig false "allSpace" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "allSpace" ((PVar "a") (PVar "i0") (PVar "e")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "e")) (EVar "True") (EIf (EVar "otherwise") (EBinOp "&&" (EApp (EVar "isSpace") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "a"))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "afterLineEnd" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "afterLineEnd" ((PVar "a") (PVar "n") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "n") (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "a")) (ELit (LChar "\r"))) (EIf (EBinOp "&&" (EBinOp "<" (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EVar "n")) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "a")) (ELit (LChar "\n")))) (EBinOp "+" (EVar "i") (ELit (LInt 2))) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EApp (EVar "isLineBreak") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "a"))) (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EIf (EVar "otherwise") (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit))))))))) (EApp (EVar "go") (EVar "i0"))))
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
(DTypeSig true "takeWhile" (TyFun (TyFun (TyCon "Char") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyCon "String") (TyEffect () (Some "e") (TyCon "String")))))
(DFunDef false "takeWhile" ((PVar "p") (PVar "s")) (EApp (EApp (EApp (EVar "stringSliceBytes") (ELit (LInt 0))) (EApp (EApp (EVar "prefixEnd") (EVar "p")) (EVar "s"))) (EVar "s")))
(DTypeSig true "dropWhile" (TyFun (TyFun (TyCon "Char") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyCon "String") (TyEffect () (Some "e") (TyCon "String")))))
(DFunDef false "dropWhile" ((PVar "p") (PVar "s")) (EApp (EApp (EApp (EVar "stringSliceBytes") (EApp (EApp (EVar "prefixEnd") (EVar "p")) (EVar "s"))) (EApp (EVar "stringByteLength") (EVar "s"))) (EVar "s")))
(DTypeSig true "span" (TyFun (TyFun (TyCon "Char") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyCon "String") (TyEffect () (Some "e") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "span" ((PVar "p") (PVar "s")) (EBlock (DoLet false false (PVar "at") (EApp (EApp (EVar "prefixEnd") (EVar "p")) (EVar "s"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "stringSliceBytes") (ELit (LInt 0))) (EVar "at")) (EVar "s")) (EApp (EApp (EApp (EVar "stringSliceBytes") (EVar "at")) (EApp (EVar "stringByteLength") (EVar "s"))) (EVar "s"))))))
(DTypeSig true "takeWhileEnd" (TyFun (TyFun (TyCon "Char") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyCon "String") (TyEffect () (Some "e") (TyCon "String")))))
(DFunDef false "takeWhileEnd" ((PVar "p") (PVar "s")) (EApp (EApp (EApp (EVar "stringSliceBytes") (EApp (EApp (EVar "suffixStart") (EVar "p")) (EVar "s"))) (EApp (EVar "stringByteLength") (EVar "s"))) (EVar "s")))
(DTypeSig true "dropWhileEnd" (TyFun (TyFun (TyCon "Char") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyCon "String") (TyEffect () (Some "e") (TyCon "String")))))
(DFunDef false "dropWhileEnd" ((PVar "p") (PVar "s")) (EApp (EApp (EApp (EVar "stringSliceBytes") (ELit (LInt 0))) (EApp (EApp (EVar "suffixStart") (EVar "p")) (EVar "s"))) (EVar "s")))
(DTypeSig true "all" (TyFun (TyFun (TyCon "Char") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyCon "String") (TyEffect () (Some "e") (TyCon "Bool")))))
(DFunDef false "all" ((PVar "p") (PVar "s")) (EBinOp ">=" (EApp (EApp (EVar "prefixEnd") (EVar "p")) (EVar "s")) (EApp (EVar "stringByteLength") (EVar "s"))))
(DTypeSig true "any" (TyFun (TyFun (TyCon "Char") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyCon "String") (TyEffect () (Some "e") (TyCon "Bool")))))
(DFunDef false "any" ((PVar "p") (PVar "s")) (EApp (EVar "isSome") (EApp (EApp (EVar "find") (EVar "p")) (EVar "s"))))
(DTypeSig true "find" (TyFun (TyFun (TyCon "Char") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyCon "String") (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyCon "Char"))))))
(DFunDef false "find" ((PVar "p") (PVar "s")) (ELetGroup ((lgb "n" (clause () (EApp (EVar "stringByteLength") (EVar "s")))) (lgb "go" (clause ((PVar "off")) (EIf (EBinOp ">=" (EVar "off") (EVar "n")) (EVar "None") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "packed") (EApp (EApp (EVar "stringCodepointAtByte") (EVar "s")) (EVar "off"))) (DoLet false false (PVar "c") (EApp (EVar "scalarChar") (EBinOp "/" (EVar "packed") (ELit (LInt 8))))) (DoExpr (EIf (EApp (EVar "p") (EVar "c")) (EApp (EVar "Some") (EVar "c")) (EApp (EVar "go") (EBinOp "+" (EVar "off") (EBinOp "%" (EVar "packed") (ELit (LInt 8)))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig true "findIndex" (TyFun (TyFun (TyCon "Char") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyCon "String") (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "findIndex" ((PVar "p") (PVar "s")) (ELetGroup ((lgb "n" (clause () (EApp (EVar "stringByteLength") (EVar "s")))) (lgb "go" (clause ((PVar "off") (PVar "i")) (EIf (EBinOp ">=" (EVar "off") (EVar "n")) (EVar "None") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "packed") (EApp (EApp (EVar "stringCodepointAtByte") (EVar "s")) (EVar "off"))) (DoExpr (EIf (EApp (EVar "p") (EApp (EVar "scalarChar") (EBinOp "/" (EVar "packed") (ELit (LInt 8))))) (EApp (EVar "Some") (EVar "i")) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "off") (EBinOp "%" (EVar "packed") (ELit (LInt 8))))) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (ELit (LInt 0)))))
(DTypeSig true "countWhere" (TyFun (TyFun (TyCon "Char") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyCon "String") (TyEffect () (Some "e") (TyCon "Int")))))
(DFunDef false "countWhere" ((PVar "p") (PVar "s")) (ELetGroup ((lgb "n" (clause () (EApp (EVar "stringByteLength") (EVar "s")))) (lgb "go" (clause ((PVar "off") (PVar "k")) (EIf (EBinOp ">=" (EVar "off") (EVar "n")) (EVar "k") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "packed") (EApp (EApp (EVar "stringCodepointAtByte") (EVar "s")) (EVar "off"))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "+" (EVar "off") (EBinOp "%" (EVar "packed") (ELit (LInt 8))))) (EIf (EApp (EVar "p") (EApp (EVar "scalarChar") (EBinOp "/" (EVar "packed") (ELit (LInt 8))))) (EBinOp "+" (EVar "k") (ELit (LInt 1))) (EVar "k"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (ELit (LInt 0)))))
(DTypeSig true "chars" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Char"))))
(DFunDef false "chars" ((PVar "s")) (EApp (EApp (EApp (EVar "charsFrom") (EVar "s")) (EApp (EVar "stringByteLength") (EVar "s"))) (ELit (LInt 0))))
(DTypeSig false "charsFrom" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Char"))))))
(DFunDef false "charsFrom" ((PVar "s") (PVar "n") (PVar "off0")) (ELetGroup ((lgb "go" (clause ((PVar "off")) (EIf (EBinOp ">=" (EVar "off") (EVar "n")) (EListLit) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "packed") (EApp (EApp (EVar "stringCodepointAtByte") (EVar "s")) (EVar "off"))) (DoExpr (EBinOp "::" (EApp (EVar "scalarChar") (EBinOp "/" (EVar "packed") (ELit (LInt 8)))) (EApp (EVar "go") (EBinOp "+" (EVar "off") (EBinOp "%" (EVar "packed") (ELit (LInt 8)))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "off0"))))
(DTypeSig false "prefixEnd" (TyFun (TyFun (TyCon "Char") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyCon "String") (TyEffect () (Some "e") (TyCon "Int")))))
(DFunDef false "prefixEnd" ((PVar "p") (PVar "s")) (ELetGroup ((lgb "n" (clause () (EApp (EVar "stringByteLength") (EVar "s")))) (lgb "go" (clause ((PVar "off")) (EIf (EBinOp ">=" (EVar "off") (EVar "n")) (EVar "n") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "packed") (EApp (EApp (EVar "stringCodepointAtByte") (EVar "s")) (EVar "off"))) (DoExpr (EIf (EApp (EVar "p") (EApp (EVar "scalarChar") (EBinOp "/" (EVar "packed") (ELit (LInt 8))))) (EApp (EVar "go") (EBinOp "+" (EVar "off") (EBinOp "%" (EVar "packed") (ELit (LInt 8))))) (EVar "off")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig false "suffixStart" (TyFun (TyFun (TyCon "Char") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyCon "String") (TyEffect () (Some "e") (TyCon "Int")))))
(DFunDef false "suffixStart" ((PVar "p") (PVar "s")) (ELetGroup ((lgb "n" (clause () (EApp (EVar "stringByteLength") (EVar "s")))) (lgb "go" (clause ((PVar "off") (PVar "start")) (EIf (EBinOp ">=" (EVar "off") (EVar "n")) (EVar "start") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "packed") (EApp (EApp (EVar "stringCodepointAtByte") (EVar "s")) (EVar "off"))) (DoLet false false (PVar "next") (EBinOp "+" (EVar "off") (EBinOp "%" (EVar "packed") (ELit (LInt 8))))) (DoExpr (EApp (EApp (EVar "go") (EVar "next")) (EIf (EApp (EVar "p") (EApp (EVar "scalarChar") (EBinOp "/" (EVar "packed") (ELit (LInt 8))))) (EVar "start") (EVar "next"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (ELit (LInt 0)))))
(DTypeSig false "scalarChar" (TyFun (TyCon "Int") (TyCon "Char")))
(DFunDef false "scalarChar" ((PVar "cp")) (EApp (EApp (EVar "optionOrPanic") (ELit (LString "string: the string holds a non-scalar codepoint"))) (EApp (EVar "charFromCode") (EVar "cp"))))
(DData Abstract "StrCursor" () ((variant "StrCursor" (ConPos (TyCon "String") (TyCon "Int")))) ())
(DTypeSig true "startCursor" (TyFun (TyCon "String") (TyCon "StrCursor")))
(DFunDef false "startCursor" ((PVar "s")) (EApp (EApp (EVar "StrCursor") (EVar "s")) (ELit (LInt 0))))
(DTypeSig true "nextChar" (TyFun (TyCon "StrCursor") (TyApp (TyCon "Option") (TyTuple (TyCon "Char") (TyCon "StrCursor")))))
(DFunDef false "nextChar" ((PCon "StrCursor" (PVar "s") (PVar "off"))) (EIf (EBinOp ">=" (EVar "off") (EApp (EVar "stringByteLength") (EVar "s"))) (EVar "None") (EBlock (DoLet false false (PTuple (PVar "c") (PVar "w")) (EApp (EApp (EVar "codepointAt") (EVar "s")) (EVar "off"))) (DoExpr (EApp (EVar "Some") (ETuple (EVar "c") (EApp (EApp (EVar "StrCursor") (EVar "s")) (EBinOp "+" (EVar "off") (EVar "w")))))))))
(DTypeSig true "toSeq" (TyFun (TyCon "String") (TyApp (TyCon "Seq") (TyCon "Char"))))
(DFunDef false "toSeq" ((PVar "s")) (EApp (EApp (EVar "unfold") (EVar "nextChar")) (EApp (EVar "startCursor") (EVar "s"))))
(DTypeSig false "codepointAt" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyTuple (TyCon "Char") (TyCon "Int")))))
(DFunDef false "codepointAt" ((PVar "s") (PVar "off")) (EBlock (DoLet false false (PVar "packed") (EApp (EApp (EVar "stringCodepointAtByte") (EVar "s")) (EVar "off"))) (DoLet false false (PVar "cp") (EBinOp "/" (EVar "packed") (ELit (LInt 8)))) (DoExpr (EMatch (EApp (EVar "charFromCode") (EVar "cp")) (arm (PCon "Some" (PVar "c")) () (ETuple (EVar "c") (EBinOp "-" (EVar "packed") (EBinOp "*" (EVar "cp") (ELit (LInt 8)))))) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "string.nextChar: the string holds a non-scalar codepoint"))))))))
(DTypeSig true "sliceBetween" (TyFun (TyCon "StrCursor") (TyFun (TyCon "StrCursor") (TyCon "String"))))
(DFunDef false "sliceBetween" ((PCon "StrCursor" (PVar "s") (PVar "a")) (PCon "StrCursor" PWild (PVar "b"))) (EApp (EApp (EApp (EVar "stringSliceBytes") (EVar "a")) (EVar "b")) (EVar "s")))
(DTypeSig false "caseChunk" (TyCon "Int"))
(DFunDef false "caseChunk" () (ELit (LInt 1024)))
(DData Private "CaseKind" () ((variant "Upper" (ConPos)) (variant "Lower" (ConPos)) (variant "Title" (ConPos))) ())
(DTypeSig false "kindIndex" (TyFun (TyCon "CaseKind") (TyCon "Int")))
(DFunDef false "kindIndex" ((PCon "Upper")) (ELit (LInt 0)))
(DFunDef false "kindIndex" ((PCon "Lower")) (ELit (LInt 1)))
(DFunDef false "kindIndex" ((PCon "Title")) (ELit (LInt 2)))
(DData Private "Scan" () ((variant "ScanCased" (ConPos)) (variant "ScanNotCased" (ConPos)) (variant "ScanUndecided" (ConPos))) ())
(DData Private "CaseWalk" () ((variant "CaseWalk" (ConNamed (field "kind" (TyCon "CaseKind")) (field "chars" (TyApp (TyCon "Array") (TyCon "Char"))) (field "out" (TyApp (TyCon "Array") (TyCon "Char")))))) ())
(DTypeSig false "asciiLimit" (TyCon "Int"))
(DFunDef false "asciiLimit" () (ELit (LInt 128)))
(DTypeSig false "sigmaCapital" (TyCon "Int"))
(DFunDef false "sigmaCapital" () (ELit (LInt 931)))
(DTypeSig false "sigmaSmall" (TyCon "Int"))
(DFunDef false "sigmaSmall" () (ELit (LInt 963)))
(DTypeSig false "sigmaFinal" (TyCon "Int"))
(DFunDef false "sigmaFinal" () (ELit (LInt 962)))
(DTypeSig false "caseStride" (TyCon "Int"))
(DFunDef false "caseStride" () (ELit (LInt 5)))
(DTypeSig false "specialStride" (TyCon "Int"))
(DFunDef false "specialStride" () (ELit (LInt 5)))
(DTypeSig false "propStride" (TyCon "Int"))
(DFunDef false "propStride" () (ELit (LInt 3)))
(DTypeSig false "rowField" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "rowField" ((PVar "table") (PVar "stride") (PVar "row") (PVar "field")) (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EBinOp "*" (EVar "row") (EVar "stride")) (EVar "field"))) (EVar "table"))))
(DTypeSig false "caseRowOf" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "caseRowOf" ((PVar "cp")) (ELetGroup ((lgb "go" (clause ((PVar "lo") (PVar "hi")) (EIf (EBinOp ">=" (EVar "lo") (EVar "hi")) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1))) (EBlock (DoLet false false (PVar "mid") (EBinOp "/" (EBinOp "+" (EVar "lo") (EVar "hi")) (ELit (LInt 2)))) (DoLet false false (PVar "base") (EBinOp "*" (EVar "mid") (EVar "caseStride"))) (DoExpr (EIf (EBinOp "<" (EVar "cp") (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "base")) (EVar "caseRows")))) (EApp (EApp (EVar "go") (EVar "lo")) (EVar "mid")) (EIf (EBinOp ">" (EVar "cp") (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "base") (ELit (LInt 1)))) (EVar "caseRows")))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "mid") (ELit (LInt 1)))) (EVar "hi")) (EVar "mid"))))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EBinOp "/" (EApp (EVar "arrayLength") (EVar "caseRows")) (EVar "caseStride")))))
(DTypeSig false "simpleMap" (TyFun (TyCon "CaseKind") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "simpleMap" ((PVar "kind") (PVar "cp")) (EBlock (DoLet false false (PVar "r") (EApp (EVar "caseRowOf") (EVar "cp"))) (DoExpr (EIf (EBinOp "<" (EVar "r") (ELit (LInt 0))) (EVar "cp") (EBlock (DoLet false false (PVar "du") (EApp (EApp (EApp (EApp (EVar "rowField") (EVar "caseRows")) (EVar "caseStride")) (EVar "r")) (ELit (LInt 2)))) (DoExpr (EIf (EBinOp "==" (EVar "du") (EVar "caseAltMark")) (EBlock (DoLet false false (PVar "even") (EApp (EVar "isEven") (EBinOp "-" (EVar "cp") (EApp (EApp (EApp (EApp (EVar "rowField") (EVar "caseRows")) (EVar "caseStride")) (EVar "r")) (ELit (LInt 0)))))) (DoExpr (EIf (EApp (EVar "isLowerKind") (EVar "kind")) (EIf (EVar "even") (EBinOp "+" (EVar "cp") (ELit (LInt 1))) (EVar "cp")) (EIf (EVar "even") (EVar "cp") (EBinOp "-" (EVar "cp") (ELit (LInt 1))))))) (EBinOp "-" (EBinOp "+" (EVar "cp") (EApp (EApp (EApp (EApp (EVar "rowField") (EVar "caseRows")) (EVar "caseStride")) (EVar "r")) (EBinOp "+" (ELit (LInt 2)) (EApp (EVar "kindIndex") (EVar "kind"))))) (EVar "caseBias")))))))))
(DTypeSig false "specialOf" (TyFun (TyCon "CaseKind") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "specialOf" ((PVar "kind") (PVar "cp")) (EIf (EBinOp "||" (EBinOp "<" (EVar "cp") (EVar "specialLo")) (EBinOp ">" (EVar "cp") (EVar "specialHi"))) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1))) (EApp (EVar "specialRowOf") (EBinOp "+" (EBinOp "*" (EVar "cp") (ELit (LInt 4))) (EApp (EVar "kindIndex") (EVar "kind"))))))
(DTypeSig false "specialRowOf" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "specialRowOf" ((PVar "key")) (ELetGroup ((lgb "go" (clause ((PVar "lo") (PVar "hi")) (EIf (EBinOp ">=" (EVar "lo") (EVar "hi")) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1))) (EBlock (DoLet false false (PVar "mid") (EBinOp "/" (EBinOp "+" (EVar "lo") (EVar "hi")) (ELit (LInt 2)))) (DoLet false false (PVar "k") (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "*" (EVar "mid") (EVar "specialStride"))) (EVar "specialRows")))) (DoExpr (EIf (EBinOp "<" (EVar "key") (EVar "k")) (EApp (EApp (EVar "go") (EVar "lo")) (EVar "mid")) (EIf (EBinOp ">" (EVar "key") (EVar "k")) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "mid") (ELit (LInt 1)))) (EVar "hi")) (EVar "mid"))))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EBinOp "/" (EApp (EVar "arrayLength") (EVar "specialRows")) (EVar "specialStride")))))
(DTypeSig false "propOf" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "propOf" ((PVar "cp")) (ELetGroup ((lgb "go" (clause ((PVar "lo") (PVar "hi")) (EIf (EBinOp ">=" (EVar "lo") (EVar "hi")) (ELit (LInt 0)) (EBlock (DoLet false false (PVar "mid") (EBinOp "/" (EBinOp "+" (EVar "lo") (EVar "hi")) (ELit (LInt 2)))) (DoLet false false (PVar "base") (EBinOp "*" (EVar "mid") (EVar "propStride"))) (DoExpr (EIf (EBinOp "<" (EVar "cp") (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "base")) (EVar "propRows")))) (EApp (EApp (EVar "go") (EVar "lo")) (EVar "mid")) (EIf (EBinOp ">" (EVar "cp") (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "base") (ELit (LInt 1)))) (EVar "propRows")))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "mid") (ELit (LInt 1)))) (EVar "hi")) (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "base") (ELit (LInt 2)))) (EVar "propRows"))))))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EBinOp "/" (EApp (EVar "arrayLength") (EVar "propRows")) (EVar "propStride")))))
(DTypeSig false "isCased" (TyFun (TyCon "Int") (TyCon "Bool")))
(DFunDef false "isCased" ((PVar "cp")) (EBinOp "==" (EBinOp "%" (EApp (EVar "propOf") (EVar "cp")) (ELit (LInt 2))) (ELit (LInt 1))))
(DTypeSig false "isIgnorable" (TyFun (TyCon "Int") (TyCon "Bool")))
(DFunDef false "isIgnorable" ((PVar "cp")) (EBinOp "==" (EBinOp "%" (EBinOp "/" (EApp (EVar "propOf") (EVar "cp")) (ELit (LInt 2))) (ELit (LInt 2))) (ELit (LInt 1))))
(DTypeSig false "putCode" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Char") (TyFun (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "putCode" ((PVar "out") (PVar "k") (PVar "orig") (PVar "code")) (EBlock (DoExpr (EIf (EBinOp "==" (EVar "code") (EApp (EVar "charCode") (EVar "orig"))) (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "k")) (EVar "orig")) (EVar "out")) (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "k")) (EApp (EApp (EVar "optionOr") (EVar "orig")) (EApp (EVar "charFromCode") (EVar "code")))) (EVar "out")))) (DoExpr (EBinOp "+" (EVar "k") (ELit (LInt 1))))))
(DTypeSig false "putMapped" (TyFun (TyCon "CaseWalk") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "putMapped" ((PVar "w") (PVar "i") (PVar "k")) (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EFieldAccess (EVar "w") "chars"))) (DoLet false false (PVar "cp") (EApp (EVar "charCode") (EVar "c"))) (DoExpr (EIf (EBinOp "<" (EVar "cp") (EVar "asciiLimit")) (EApp (EApp (EApp (EApp (EVar "putCode") (EFieldAccess (EVar "w") "out")) (EVar "k")) (EVar "c")) (EApp (EApp (EVar "asciiMap") (EFieldAccess (EVar "w") "kind")) (EVar "cp"))) (EIf (EBinOp "&&" (EApp (EVar "isLowerKind") (EFieldAccess (EVar "w") "kind")) (EBinOp "==" (EVar "cp") (EVar "sigmaCapital"))) (EApp (EApp (EApp (EApp (EVar "putCode") (EFieldAccess (EVar "w") "out")) (EVar "k")) (EVar "c")) (EIf (EApp (EApp (EVar "finalSigma") (EFieldAccess (EVar "w") "chars")) (EVar "i")) (EVar "sigmaFinal") (EVar "sigmaSmall"))) (EBlock (DoLet false false (PVar "sp") (EApp (EApp (EVar "specialOf") (EFieldAccess (EVar "w") "kind")) (EVar "cp"))) (DoExpr (EIf (EBinOp ">=" (EVar "sp") (ELit (LInt 0))) (EApp (EApp (EApp (EApp (EVar "putSpecial") (EFieldAccess (EVar "w") "out")) (EVar "k")) (EVar "c")) (EBinOp "*" (EVar "sp") (EVar "specialStride"))) (EApp (EApp (EApp (EApp (EVar "putCode") (EFieldAccess (EVar "w") "out")) (EVar "k")) (EVar "c")) (EApp (EApp (EVar "simpleMap") (EFieldAccess (EVar "w") "kind")) (EVar "cp")))))))))))
(DTypeSig false "isLowerKind" (TyFun (TyCon "CaseKind") (TyCon "Bool")))
(DFunDef false "isLowerKind" ((PCon "Lower")) (EVar "True"))
(DFunDef false "isLowerKind" (PWild) (EVar "False"))
(DTypeSig false "asciiMap" (TyFun (TyCon "CaseKind") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "asciiMap" ((PVar "kind") (PVar "cp")) (EIf (EApp (EVar "isLowerKind") (EVar "kind")) (EApp (EVar "asciiLowerCode") (EVar "cp")) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "cp") (ELit (LInt 97))) (EBinOp "<=" (EVar "cp") (ELit (LInt 122)))) (EBinOp "-" (EVar "cp") (ELit (LInt 32))) (EVar "cp"))))
(DTypeSig false "putSpecial" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Char") (TyFun (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "putSpecial" ((PVar "out") (PVar "k") (PVar "orig") (PVar "base")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "base") (ELit (LInt 1)))) (EVar "specialRows")))) (DoLet false false (PVar "k1") (EApp (EApp (EApp (EApp (EVar "putCode") (EVar "out")) (EVar "k")) (EVar "orig")) (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "base") (ELit (LInt 2)))) (EVar "specialRows"))))) (DoExpr (EIf (EBinOp "<" (EVar "n") (ELit (LInt 2))) (EVar "k1") (EBlock (DoLet false false (PVar "k2") (EApp (EApp (EApp (EApp (EVar "putCode") (EVar "out")) (EVar "k1")) (EVar "orig")) (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "base") (ELit (LInt 3)))) (EVar "specialRows"))))) (DoExpr (EIf (EBinOp "<" (EVar "n") (ELit (LInt 3))) (EVar "k2") (EApp (EApp (EApp (EApp (EVar "putCode") (EVar "out")) (EVar "k2")) (EVar "orig")) (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "base") (ELit (LInt 4)))) (EVar "specialRows")))))))))))
(DTypeSig false "finalSigma" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "finalSigma" ((PVar "chars") (PVar "i")) (EBinOp "&&" (EApp (EApp (EApp (EVar "casedFrom") (EVar "chars")) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "not") (EApp (EApp (EApp (EVar "casedFrom") (EVar "chars")) (ELit (LInt 1))) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))))
(DTypeSig false "casedFrom" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "casedFrom" ((PVar "chars") (PVar "step") (PVar "first")) (ELetGroup ((lgb "n" (clause () (EApp (EVar "arrayLength") (EVar "chars")))) (lgb "go" (clause ((PVar "j")) (EIf (EBinOp "||" (EBinOp "<" (EVar "j") (ELit (LInt 0))) (EBinOp ">=" (EVar "j") (EVar "n"))) (EVar "False") (EBlock (DoLet false false (PVar "stop") (EApp (EApp (EVar "max") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (EApp (EApp (EVar "min") (EVar "n")) (EBinOp "+" (EVar "j") (EBinOp "*" (EVar "step") (EVar "caseChunk")))))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "scanCased") (EVar "chars")) (EVar "step")) (EVar "j")) (EVar "stop")) (arm (PCon "ScanCased") () (EVar "True")) (arm (PCon "ScanNotCased") () (EVar "False")) (arm (PCon "ScanUndecided") () (EApp (EVar "go") (EVar "stop")))))))))) (EApp (EVar "go") (EVar "first"))))
(DTypeSig false "scanCased" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Scan"))))))
(DFunDef false "scanCased" ((PVar "chars") (PVar "step") (PVar "first") (PVar "stop")) (ELetGroup ((lgb "go" (clause ((PVar "j")) (EIf (EBinOp "==" (EVar "j") (EVar "stop")) (EVar "ScanUndecided") (EBlock (DoLet false false (PVar "cp") (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "j")) (EVar "chars")))) (DoExpr (EIf (EApp (EVar "isIgnorable") (EVar "cp")) (EApp (EVar "go") (EBinOp "+" (EVar "j") (EVar "step"))) (EIf (EApp (EVar "isCased") (EVar "cp")) (EVar "ScanCased") (EVar "ScanNotCased"))))))))) (EApp (EVar "go") (EVar "first"))))
(DTypeSig false "mapAll" (TyFun (TyCon "CaseKind") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "mapAll" ((PVar "kind") (PVar "s")) (EBlock (DoLet false false (PVar "chars") (EApp (EVar "stringToChars") (EVar "s"))) (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "chars"))) (DoLet false false (PVar "out") (EApp (EApp (EVar "arrayMake") (EBinOp "*" (EVar "n") (ELit (LInt 3)))) (ELit (LChar " ")))) (DoLet false false (PVar "k") (EApp (EApp (EVar "fillChunks") (ERecordCreate "CaseWalk" ((fa "kind" (EVar "kind")) (fa "chars" (EVar "chars")) (fa "out" (EVar "out"))))) (EVar "n"))) (DoLet false false (PVar "res") (EApp (EApp (EVar "arrayMake") (EVar "k")) (ELit (LChar " ")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "arrayBlit") (EVar "out")) (ELit (LInt 0))) (EVar "res")) (ELit (LInt 0))) (EVar "k"))) (DoExpr (EApp (EVar "stringFromChars") (EVar "res")))))
(DTypeSig false "fillChunks" (TyFun (TyCon "CaseWalk") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "fillChunks" ((PVar "w") (PVar "n")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "k")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "k") (EBlock (DoLet false false (PVar "end") (EApp (EApp (EVar "min") (EBinOp "+" (EVar "i") (EVar "caseChunk"))) (EVar "n"))) (DoExpr (EApp (EApp (EVar "go") (EVar "end")) (EApp (EApp (EApp (EApp (EVar "fillFrom") (EVar "w")) (EVar "end")) (EVar "i")) (EVar "k"))))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (ELit (LInt 0)))))
(DTypeSig false "fillFrom" (TyFun (TyCon "CaseWalk") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "fillFrom" ((PVar "w") (PVar "end") (PVar "i0") (PVar "k0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "k")) (EIf (EBinOp ">=" (EVar "i") (EVar "end")) (EVar "k") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EApp (EApp (EVar "putMapped") (EVar "w")) (EVar "i")) (EVar "k"))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "k0"))))
(DTypeSig false "isAsciiText" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isAsciiText" ((PVar "s")) (EBinOp "==" (EApp (EVar "stringByteLength") (EVar "s")) (EApp (EVar "stringLength") (EVar "s"))))
(DTypeSig false "caseBias" (TyCon "Int"))
(DFunDef false "caseBias" () (ELit (LInt 524288)))
(DTypeSig false "caseAltMark" (TyCon "Int"))
(DFunDef false "caseAltMark" () (ELit (LInt 1048575)))
(DTypeSig false "specialLo" (TyCon "Int"))
(DFunDef false "specialLo" () (ELit (LInt 223)))
(DTypeSig false "specialHi" (TyCon "Int"))
(DFunDef false "specialHi" () (ELit (LInt 64279)))
(DTypeSig false "caseRows" (TyApp (TyCon "Array") (TyCon "Char")))
(DFunDef false "caseRows" () (EApp (EVar "stringToChars") (ELit (LString "AZ򀀀򀀠򀀀az񿿠򀀀񿿠µµ򀋧򀀀򀋧ÀÖ򀀀򀀠򀀀ØÞ򀀀򀀠򀀀àö񿿠򀀀񿿠øþ񿿠򀀀񿿠ÿÿ򀁹򀀀򀁹Āį󿿿򀀀򀀀İİ򀀀񿼹򀀀ıı񿼘򀀀񿼘Ĳķ󿿿򀀀򀀀Ĺň󿿿򀀀򀀀Ŋŷ󿿿򀀀򀀀ŸŸ򀀀񿾇򀀀Źž󿿿򀀀򀀀ſſ񿻔򀀀񿻔ƀƀ򀃃򀀀򀃃ƁƁ򀀀򀃒򀀀Ƃƅ󿿿򀀀򀀀ƆƆ򀀀򀃎򀀀Ƈƈ󿿿򀀀򀀀ƉƊ򀀀򀃍򀀀Ƌƌ󿿿򀀀򀀀ƎƎ򀀀򀁏򀀀ƏƏ򀀀򀃊򀀀ƐƐ򀀀򀃋򀀀Ƒƒ󿿿򀀀򀀀ƓƓ򀀀򀃍򀀀ƔƔ򀀀򀃏򀀀ƕƕ򀁡򀀀򀁡ƖƖ򀀀򀃓򀀀ƗƗ򀀀򀃑򀀀Ƙƙ󿿿򀀀򀀀ƚƚ򀂣򀀀򀂣ƛƛ򊙁򀀀򊙁ƜƜ򀀀򀃓򀀀ƝƝ򀀀򀃕򀀀ƞƞ򀂂򀀀򀂂ƟƟ򀀀򀃖򀀀Ơƥ󿿿򀀀򀀀ƦƦ򀀀򀃚򀀀Ƨƨ󿿿򀀀򀀀ƩƩ򀀀򀃚򀀀Ƭƭ󿿿򀀀򀀀ƮƮ򀀀򀃚򀀀Ưư󿿿򀀀򀀀ƱƲ򀀀򀃙򀀀Ƴƶ󿿿򀀀򀀀ƷƷ򀀀򀃛򀀀Ƹƹ󿿿򀀀򀀀Ƽƽ󿿿򀀀򀀀ƿƿ򀀸򀀀򀀸ǄǄ򀀀򀀂򀀁ǅǅ񿿿򀀁򀀀ǆǆ񿿾򀀀񿿿ǇǇ򀀀򀀂򀀁ǈǈ񿿿򀀁򀀀ǉǉ񿿾򀀀񿿿ǊǊ򀀀򀀂򀀁ǋǋ񿿿򀀁򀀀ǌǌ񿿾򀀀񿿿Ǎǜ󿿿򀀀򀀀ǝǝ񿾱򀀀񿾱Ǟǯ󿿿򀀀򀀀ǱǱ򀀀򀀂򀀁ǲǲ񿿿򀀁򀀀ǳǳ񿿾򀀀񿿿Ǵǵ󿿿򀀀򀀀ǶǶ򀀀񿾟򀀀ǷǷ򀀀񿿈򀀀Ǹȟ󿿿򀀀򀀀ȠȠ򀀀񿽾򀀀Ȣȳ󿿿򀀀򀀀ȺȺ򀀀򂨫򀀀Ȼȼ󿿿򀀀򀀀ȽȽ򀀀񿽝򀀀ȾȾ򀀀򂨨򀀀ȿɀ򂨿򀀀򂨿Ɂɂ󿿿򀀀򀀀ɃɃ򀀀񿼽򀀀ɄɄ򀀀򀁅򀀀ɅɅ򀀀򀁇򀀀Ɇɏ󿿿򀀀򀀀ɐɐ򂨟򀀀򂨟ɑɑ򂨜򀀀򂨜ɒɒ򂨞򀀀򂨞ɓɓ񿼮򀀀񿼮ɔɔ񿼲򀀀񿼲ɖɗ񿼳򀀀񿼳əə񿼶򀀀񿼶ɛɛ񿼵򀀀񿼵ɜɜ򊕏򀀀򊕏ɠɠ񿼳򀀀񿼳ɡɡ򊕋򀀀򊕋ɣɣ񿼱򀀀񿼱ɤɤ򊕧򀀀򊕧ɥɥ򊔨򀀀򊔨ɦɦ򊕄򀀀򊕄ɨɨ񿼯򀀀񿼯ɩɩ񿼭򀀀񿼭ɪɪ򊕄򀀀򊕄ɫɫ򂧷򀀀򂧷ɬɬ򊕁򀀀򊕁ɯɯ񿼭򀀀񿼭ɱɱ򂧽򀀀򂧽ɲɲ񿼫򀀀񿼫ɵɵ񿼪򀀀񿼪ɽɽ򂧧򀀀򂧧ʀʀ񿼦򀀀񿼦ʂʂ򊕃򀀀򊕃ʃʃ񿼦򀀀񿼦ʇʇ򊔪򀀀򊔪ʈʈ񿼦򀀀񿼦ʉʉ񿾻򀀀񿾻ʊʋ񿼧򀀀񿼧ʌʌ񿾹򀀀񿾹ʒʒ񿼥򀀀񿼥ʝʝ򊔕򀀀򊔕ʞʞ򊔒򀀀򊔒ͅͅ򀁔򀀀򀁔Ͱͳ󿿿򀀀򀀀Ͷͷ󿿿򀀀򀀀ͻͽ򀂂򀀀򀂂ͿͿ򀀀򀁴򀀀ΆΆ򀀀򀀦򀀀ΈΊ򀀀򀀥򀀀ΌΌ򀀀򀁀򀀀ΎΏ򀀀򀀿򀀀ΑΡ򀀀򀀠򀀀ΣΫ򀀀򀀠򀀀άά񿿚򀀀񿿚έί񿿛򀀀񿿛αρ񿿠򀀀񿿠ςς񿿡򀀀񿿡σϋ񿿠򀀀񿿠όό񿿀򀀀񿿀ύώ񿿁򀀀񿿁ϏϏ򀀀򀀈򀀀ϐϐ񿿂򀀀񿿂ϑϑ񿿇򀀀񿿇ϕϕ񿿑򀀀񿿑ϖϖ񿿊򀀀񿿊ϗϗ񿿸򀀀񿿸Ϙϯ󿿿򀀀򀀀ϰϰ񿾪򀀀񿾪ϱϱ񿾰򀀀񿾰ϲϲ򀀇򀀀򀀇ϳϳ񿾌򀀀񿾌ϴϴ򀀀񿿄򀀀ϵϵ񿾠򀀀񿾠Ϸϸ󿿿򀀀򀀀ϹϹ򀀀񿿹򀀀Ϻϻ󿿿򀀀򀀀ϽϿ򀀀񿽾򀀀ЀЏ򀀀򀁐򀀀АЯ򀀀򀀠򀀀ая񿿠򀀀񿿠ѐџ񿾰򀀀񿾰Ѡҁ󿿿򀀀򀀀Ҋҿ󿿿򀀀򀀀ӀӀ򀀀򀀏򀀀Ӂӎ󿿿򀀀򀀀ӏӏ񿿱򀀀񿿱Ӑԯ󿿿򀀀򀀀ԱՖ򀀀򀀰򀀀աֆ񿿐򀀀񿿐ႠჅ򀀀򁱠򀀀ჇჇ򀀀򁱠򀀀ჍჍ򀀀򁱠򀀀აჺ򀯀򀀀򀀀ჽჿ򀯀򀀀򀀀ᎠᏯ򀀀򉟐򀀀ᏰᏵ򀀀򀀈򀀀ᏸᏽ񿿸򀀀񿿸ᲀᲀ񾞒򀀀񾞒ᲁᲁ񾞓򀀀񾞓ᲂᲂ񾞜򀀀񾞜ᲃᲄ񾞞򀀀񾞞ᲅᲅ񾞝򀀀񾞝ᲆᲆ񾞤򀀀񾞤ᲇᲇ񾟛򀀀񾟛ᲈᲈ򈧂򀀀򈧂Ᲊᲊ󿿿򀀀򀀀ᲐᲺ򀀀񿑀򀀀ᲽᲿ򀀀񿑀򀀀ᵹᵹ򈨄򀀀򈨄ᵽᵽ򀻦򀀀򀻦ᶎᶎ򈨸򀀀򈨸Ḁẕ󿿿򀀀򀀀ẛẛ񿿅򀀀񿿅ẞẞ򀀀񾉁򀀀Ạỿ󿿿򀀀򀀀ἀἇ򀀈򀀀򀀈ἈἏ򀀀񿿸򀀀ἐἕ򀀈򀀀򀀈ἘἝ򀀀񿿸򀀀ἠἧ򀀈򀀀򀀈ἨἯ򀀀񿿸򀀀ἰἷ򀀈򀀀򀀈ἸἿ򀀀񿿸򀀀ὀὅ򀀈򀀀򀀈ὈὍ򀀀񿿸򀀀ὑὑ򀀈򀀀򀀈ὓὓ򀀈򀀀򀀈ὕὕ򀀈򀀀򀀈ὗὗ򀀈򀀀򀀈ὙὙ򀀀񿿸򀀀ὛὛ򀀀񿿸򀀀ὝὝ򀀀񿿸򀀀ὟὟ򀀀񿿸򀀀ὠὧ򀀈򀀀򀀈ὨὯ򀀀񿿸򀀀ὰά򀁊򀀀򀁊ὲή򀁖򀀀򀁖ὶί򀁤򀀀򀁤ὸό򀂀򀀀򀂀ὺύ򀁰򀀀򀁰ὼώ򀁾򀀀򀁾ᾀᾇ򀀈򀀀򀀈ᾈᾏ򀀀񿿸򀀀ᾐᾗ򀀈򀀀򀀈ᾘᾟ򀀀񿿸򀀀ᾠᾧ򀀈򀀀򀀈ᾨᾯ򀀀񿿸򀀀ᾰᾱ򀀈򀀀򀀈ᾳᾳ򀀉򀀀򀀉ᾸᾹ򀀀񿿸򀀀ᾺΆ򀀀񿾶򀀀ᾼᾼ򀀀񿿷򀀀ιι񾏛򀀀񾏛ῃῃ򀀉򀀀򀀉ῈΉ򀀀񿾪򀀀ῌῌ򀀀񿿷򀀀ῐῑ򀀈򀀀򀀈ῘῙ򀀀񿿸򀀀ῚΊ򀀀񿾜򀀀ῠῡ򀀈򀀀򀀈ῥῥ򀀇򀀀򀀇ῨῩ򀀀񿿸򀀀ῪΎ򀀀񿾐򀀀ῬῬ򀀀񿿹򀀀ῳῳ򀀉򀀀򀀉ῸΌ򀀀񿾀򀀀ῺΏ򀀀񿾂򀀀ῼῼ򀀀񿿷򀀀ΩΩ򀀀񾊣򀀀KK򀀀񽽁򀀀ÅÅ򀀀񽾺򀀀ℲℲ򀀀򀀜򀀀ⅎⅎ񿿤򀀀񿿤ⅠⅯ򀀀򀀐򀀀ⅰⅿ񿿰򀀀񿿰Ↄↄ󿿿򀀀򀀀ⒶⓏ򀀀򀀚򀀀ⓐⓩ񿿦򀀀񿿦ⰀⰯ򀀀򀀰򀀀ⰰⱟ񿿐򀀀񿿐Ⱡⱡ󿿿򀀀򀀀ⱢⱢ򀀀񽘉򀀀ⱣⱣ򀀀񿄚򀀀ⱤⱤ򀀀񽘙򀀀ⱥⱥ񽗕򀀀񽗕ⱦⱦ񽗘򀀀񽗘Ⱨⱬ󿿿򀀀򀀀ⱭⱭ򀀀񽗤򀀀ⱮⱮ򀀀񽘃򀀀ⱯⱯ򀀀񽗡򀀀ⱰⱰ򀀀񽗢򀀀Ⱳⱳ󿿿򀀀򀀀Ⱶⱶ󿿿򀀀򀀀ⱾⱿ򀀀񽗁򀀀Ⲁⳣ󿿿򀀀򀀀Ⳬⳮ󿿿򀀀򀀀Ⳳⳳ󿿿򀀀򀀀ⴀⴥ񾎠򀀀񾎠ⴧⴧ񾎠򀀀񾎠ⴭⴭ񾎠򀀀񾎠Ꙁꙭ󿿿򀀀򀀀Ꚁꚛ󿿿򀀀򀀀Ꜣꜯ󿿿򀀀򀀀Ꜳꝯ󿿿򀀀򀀀Ꝺꝼ󿿿򀀀򀀀ꝽꝽ򀀀񷗼򀀀Ꝿꞇ󿿿򀀀򀀀Ꞌꞌ󿿿򀀀򀀀ꞍꞍ򀀀񵫘򀀀Ꞑꞓ󿿿򀀀򀀀ꞔꞔ򀀰򀀀򀀰Ꞗꞩ󿿿򀀀򀀀ꞪꞪ򀀀񵪼򀀀ꞫꞫ򀀀񵪱򀀀ꞬꞬ򀀀񵪵򀀀ꞭꞭ򀀀񵪿򀀀ꞮꞮ򀀀񵪼򀀀ꞰꞰ򀀀񵫮򀀀ꞱꞱ򀀀񵫖򀀀ꞲꞲ򀀀񵫫򀀀ꞳꞳ򀀀򀎠򀀀Ꞵꟃ󿿿򀀀򀀀ꟄꟄ򀀀񿿐򀀀ꟅꟅ򀀀񵪽򀀀ꟆꟆ򀀀񷗈򀀀Ꟈꟊ󿿿򀀀򀀀ꟋꟋ򀀀񵪙򀀀Ꟍꟛ󿿿򀀀򀀀ꟜꟜ򀀀񵦿򀀀Ꟶꟶ󿿿򀀀򀀀ꭓꭓ񿱠򀀀񿱠ꭰꮿ񶠰򀀀񶠰ＡＺ򀀀򀀠򀀀ａｚ񿿠򀀀񿿠𐐀𐐧򀀀򀀨򀀀𐐨𐑏񿿘򀀀񿿘𐒰𐓓򀀀򀀨򀀀𐓘𐓻񿿘򀀀񿿘𐕰𐕺򀀀򀀧򀀀𐕼𐖊򀀀򀀧򀀀𐖌𐖒򀀀򀀧򀀀𐖔𐖕򀀀򀀧򀀀𐖗𐖡񿿙򀀀񿿙𐖣𐖱񿿙򀀀񿿙𐖳𐖹񿿙򀀀񿿙𐖻𐖼񿿙򀀀񿿙𐲀𐲲򀀀򀁀򀀀𐳀𐳲񿿀򀀀񿿀𐵐𐵥򀀀򀀠򀀀𐵰𐶅񿿠򀀀񿿠𑢠𑢿򀀀򀀠򀀀𑣀𑣟񿿠򀀀񿿠𖹀𖹟򀀀򀀠򀀀𖹠𖹿񿿠򀀀񿿠𖺠𖺸򀀀򀀛򀀀𖺻𖻓񿿥򀀀񿿥𞤀𞤡򀀀򀀢򀀀𞤢𞥃񿿞򀀀񿿞"))))
(DTypeSig false "specialRows" (TyApp (TyCon "Array") (TyCon "Char")))
(DFunDef false "specialRows" () (EApp (EVar "stringToChars") (ELit (LString "ͼ\u{02}SS󿿿;\u{02}Ss󿿿Ӂ\u{02}i̇󿿿Ԥ\u{02}ʼN󿿿Ԧ\u{02}ʼN󿿿߀\u{02}J̌󿿿߂\u{02}J̌󿿿เ\u{03}Ϊ́โ\u{03}Ϊ́ເ\u{03}Ϋ́ໂ\u{03}Ϋ́ᘜ\u{02}ԵՒ󿿿ᘞ\u{02}Եւ󿿿穘\u{02}H̱󿿿穚\u{02}H̱󿿿穜\u{02}T̈󿿿穞\u{02}T̈󿿿穠\u{02}W̊󿿿穢\u{02}W̊󿿿穤\u{02}Y̊󿿿穦\u{02}Y̊󿿿穨\u{02}Aʾ󿿿穪\u{02}Aʾ󿿿絀\u{02}Υ̓󿿿終\u{02}Υ̓󿿿絈\u{03}Υ̓̀絊\u{03}Υ̓̀結\u{03}Υ̓́絒\u{03}Υ̓́絘\u{03}Υ̓͂絚\u{03}Υ̓͂縀\u{02}ἈΙ󿿿縄\u{02}ἉΙ󿿿縈\u{02}ἊΙ󿿿縌\u{02}ἋΙ󿿿縐\u{02}ἌΙ󿿿縔\u{02}ἍΙ󿿿縘\u{02}ἎΙ󿿿縜\u{02}ἏΙ󿿿縠\u{02}ἈΙ󿿿縤\u{02}ἉΙ󿿿縨\u{02}ἊΙ󿿿縬\u{02}ἋΙ󿿿縰\u{02}ἌΙ󿿿縴\u{02}ἍΙ󿿿縸\u{02}ἎΙ󿿿縼\u{02}ἏΙ󿿿繀\u{02}ἨΙ󿿿繄\u{02}ἩΙ󿿿繈\u{02}ἪΙ󿿿繌\u{02}ἫΙ󿿿繐\u{02}ἬΙ󿿿織\u{02}ἭΙ󿿿繘\u{02}ἮΙ󿿿繜\u{02}ἯΙ󿿿繠\u{02}ἨΙ󿿿繤\u{02}ἩΙ󿿿繨\u{02}ἪΙ󿿿繬\u{02}ἫΙ󿿿繰\u{02}ἬΙ󿿿繴\u{02}ἭΙ󿿿繸\u{02}ἮΙ󿿿繼\u{02}ἯΙ󿿿纀\u{02}ὨΙ󿿿纄\u{02}ὩΙ󿿿纈\u{02}ὪΙ󿿿續\u{02}ὫΙ󿿿纐\u{02}ὬΙ󿿿纔\u{02}ὭΙ󿿿纘\u{02}ὮΙ󿿿纜\u{02}ὯΙ󿿿纠\u{02}ὨΙ󿿿纤\u{02}ὩΙ󿿿纨\u{02}ὪΙ󿿿纬\u{02}ὫΙ󿿿纰\u{02}ὬΙ󿿿纴\u{02}ὭΙ󿿿纸\u{02}ὮΙ󿿿纼\u{02}ὯΙ󿿿终\u{02}ᾺΙ󿿿绊\u{02}Ὰͅ󿿿绌\u{02}ΑΙ󿿿绐\u{02}ΆΙ󿿿绒\u{02}Άͅ󿿿绘\u{02}Α͂󿿿绚\u{02}Α͂󿿿络\u{03}Α͂Ι绞\u{03}ᾼ͂绰\u{02}ΑΙ󿿿缈\u{02}ῊΙ󿿿缊\u{02}Ὴͅ󿿿缌\u{02}ΗΙ󿿿缐\u{02}ΉΙ󿿿缒\u{02}Ήͅ󿿿缘\u{02}Η͂󿿿缚\u{02}Η͂󿿿缜\u{03}Η͂Ι缞\u{03}ῌ͂缰\u{02}ΗΙ󿿿罈\u{03}Ϊ̀罊\u{03}Ϊ̀罌\u{03}Ϊ́罎\u{03}Ϊ́罘\u{02}Ι͂󿿿罚\u{02}Ι͂󿿿罜\u{03}Ϊ͂罞\u{03}Ϊ͂羈\u{03}Ϋ̀羊\u{03}Ϋ̀羌\u{03}Ϋ́美\u{03}Ϋ́羐\u{02}Ρ̓󿿿羒\u{02}Ρ̓󿿿羘\u{02}Υ͂󿿿羚\u{02}Υ͂󿿿羜\u{03}Ϋ͂羞\u{03}Ϋ͂翈\u{02}ῺΙ󿿿翊\u{02}Ὼͅ󿿿翌\u{02}ΩΙ󿿿翐\u{02}ΏΙ󿿿習\u{02}Ώͅ󿿿翘\u{02}Ω͂󿿿翚\u{02}Ω͂󿿿翜\u{03}Ω͂Ι翞\u{03}ῼ͂翰\u{02}ΩΙ󿿿𾰀\u{02}FF󿿿𾰂\u{02}Ff󿿿𾰄\u{02}FI󿿿𾰆\u{02}Fi󿿿𾰈\u{02}FL󿿿𾰊\u{02}Fl󿿿𾰌\u{03}FFI𾰎\u{03}Ffi𾰐\u{03}FFL𾰒\u{03}Ffl𾰔\u{02}ST󿿿𾰖\u{02}St󿿿𾰘\u{02}ST󿿿𾰚\u{02}St󿿿𾱌\u{02}ՄՆ󿿿𾱎\u{02}Մն󿿿𾱐\u{02}ՄԵ󿿿𾱒\u{02}Մե󿿿𾱔\u{02}ՄԻ󿿿𾱖\u{02}Մի󿿿𾱘\u{02}ՎՆ󿿿𾱚\u{02}Վն󿿿𾱜\u{02}ՄԽ󿿿𾱞\u{02}Մխ󿿿"))))
(DTypeSig false "propRows" (TyApp (TyCon "Array") (TyCon "Char")))
(DFunDef false "propRows" () (EApp (EVar "stringToChars") (ELit (LString "''\u{02}..\u{02}::\u{02}AZ\u{01}^^\u{02}``\u{02}az\u{01}¨¨\u{02}ªª\u{01}­­\u{02}¯¯\u{02}´´\u{02}µµ\u{01}·¸\u{02}ºº\u{01}ÀÖ\u{01}Øö\u{01}øƺ\u{01}Ƽƿ\u{01}Ǆʓ\u{01}ʖʯ\u{01}ʰʸ\u{03}ʹʿ\u{02}ˀˁ\u{03}˂˟\u{02}ˠˤ\u{03}˥̈́\u{02}ͅͅ\u{03}͆ͯ\u{02}Ͱͳ\u{01}ʹ͵\u{02}Ͷͷ\u{01}ͺͺ\u{03}ͻͽ\u{01}ͿͿ\u{01}΄΅\u{02}ΆΆ\u{01}··\u{02}ΈΊ\u{01}ΌΌ\u{01}ΎΡ\u{01}Σϵ\u{01}Ϸҁ\u{01}҃҉\u{02}Ҋԯ\u{01}ԱՖ\u{01}ՙՙ\u{02}՟՟\u{02}ՠֈ\u{01}ֽ֑\u{02}ֿֿ\u{02}ׁׂ\u{02}ׅׄ\u{02}ׇׇ\u{02}״״\u{02}؀؅\u{02}ؚؐ\u{02}؜؜\u{02}ــ\u{02}ًٟ\u{02}ٰٰ\u{02}ۖ۝\u{02}۟ۨ\u{02}۪ۭ\u{02}܏܏\u{02}ܑܑ\u{02}ܰ݊\u{02}ަް\u{02}߫ߵ\u{02}ߺߺ\u{02}߽߽\u{02}ࠖ࠭\u{02}࡙࡛\u{02}࢈࢈\u{02}࢐࢑\u{02}ࢗ࢟\u{02}ࣉं\u{02}ऺऺ\u{02}़़\u{02}ुै\u{02}््\u{02}॑ॗ\u{02}ॢॣ\u{02}ॱॱ\u{02}ঁঁ\u{02}়়\u{02}ুৄ\u{02}্্\u{02}ৢৣ\u{02}৾৾\u{02}ਁਂ\u{02}਼਼\u{02}ੁੂ\u{02}ੇੈ\u{02}ੋ੍\u{02}ੑੑ\u{02}ੰੱ\u{02}ੵੵ\u{02}ઁં\u{02}઼઼\u{02}ુૅ\u{02}ેૈ\u{02}્્\u{02}ૢૣ\u{02}ૺ૿\u{02}ଁଁ\u{02}଼଼\u{02}ିି\u{02}ୁୄ\u{02}୍୍\u{02}୕ୖ\u{02}ୢୣ\u{02}ஂஂ\u{02}ீீ\u{02}்்\u{02}ఀఀ\u{02}ఄఄ\u{02}఼఼\u{02}ాీ\u{02}ెై\u{02}ొ్\u{02}ౕౖ\u{02}ౢౣ\u{02}ಁಁ\u{02}಼಼\u{02}ಿಿ\u{02}ೆೆ\u{02}ೌ್\u{02}ೢೣ\u{02}ഀഁ\u{02}഻഼\u{02}ുൄ\u{02}്്\u{02}ൢൣ\u{02}ඁඁ\u{02}්්\u{02}ිු\u{02}ූූ\u{02}ัั\u{02}ิฺ\u{02}ๆ๎\u{02}ັັ\u{02}ິຼ\u{02}ໆໆ\u{02}່໎\u{02}༘༙\u{02}༵༵\u{02}༷༷\u{02}༹༹\u{02}ཱཾ\u{02}྄ྀ\u{02}྆྇\u{02}ྍྗ\u{02}ྙྼ\u{02}࿆࿆\u{02}ိူ\u{02}ဲ့\u{02}္်\u{02}ွှ\u{02}ၘၙ\u{02}ၞၠ\u{02}ၱၴ\u{02}ႂႂ\u{02}ႅႆ\u{02}ႍႍ\u{02}ႝႝ\u{02}ႠჅ\u{01}ჇჇ\u{01}ჍჍ\u{01}აჺ\u{01}ჼჼ\u{03}ჽჿ\u{01}፝፟\u{02}ᎠᏵ\u{01}ᏸᏽ\u{01}ᜒ᜔\u{02}ᜲᜳ\u{02}ᝒᝓ\u{02}ᝲᝳ\u{02}឴឵\u{02}ិួ\u{02}ំំ\u{02}៉៓\u{02}ៗៗ\u{02}៝៝\u{02}᠋᠏\u{02}ᡃᡃ\u{02}ᢅᢆ\u{02}ᢩᢩ\u{02}ᤠᤢ\u{02}ᤧᤨ\u{02}ᤲᤲ\u{02}᤻᤹\u{02}ᨘᨗ\u{02}ᨛᨛ\u{02}ᩖᩖ\u{02}ᩘᩞ\u{02}᩠᩠\u{02}ᩢᩢ\u{02}ᩥᩬ\u{02}ᩳ᩼\u{02}᩿᩿\u{02}ᪧᪧ\u{02}᪰᫝\u{02}᫠᫫\u{02}ᬀᬃ\u{02}᬴᬴\u{02}ᬶᬺ\u{02}ᬼᬼ\u{02}ᭂᭂ\u{02}᭫᭳\u{02}ᮀᮁ\u{02}ᮢᮥ\u{02}ᮨᮩ\u{02}᮫ᮭ\u{02}᯦᯦\u{02}ᯨᯩ\u{02}ᯭᯭ\u{02}ᯯᯱ\u{02}ᰬᰳ\u{02}ᰶ᰷\u{02}ᱸᱽ\u{02}ᲀᲊ\u{01}ᲐᲺ\u{01}ᲽᲿ\u{01}᳐᳒\u{02}᳔᳠\u{02}᳢᳨\u{02}᳭᳭\u{02}᳴᳴\u{02}᳸᳹\u{02}ᴀᴫ\u{01}ᴬᵪ\u{03}ᵫᵷ\u{01}ᵸᵸ\u{03}ᵹᶚ\u{01}ᶛᶿ\u{03}᷿᷀\u{02}Ḁἕ\u{01}ἘἝ\u{01}ἠὅ\u{01}ὈὍ\u{01}ὐὗ\u{01}ὙὙ\u{01}ὛὛ\u{01}ὝὝ\u{01}Ὗώ\u{01}ᾀᾴ\u{01}ᾶᾼ\u{01}᾽᾽\u{02}ιι\u{01}᾿῁\u{02}ῂῄ\u{01}ῆῌ\u{01}῍῏\u{02}ῐΐ\u{01}ῖΊ\u{01}῝῟\u{02}ῠῬ\u{01}῭`\u{02}ῲῴ\u{01}ῶῼ\u{01}´῾\u{02}​‏\u{02}‘’\u{02}․․\u{02}‧‧\u{02}‪‮\u{02}⁠⁤\u{02}⁦⁯\u{02}ⁱⁱ\u{03}ⁿⁿ\u{03}ₐₜ\u{03}⃐⃰\u{02}ℂℂ\u{01}ℇℇ\u{01}ℊℓ\u{01}ℕℕ\u{01}ℙℝ\u{01}ℤℤ\u{01}ΩΩ\u{01}ℨℨ\u{01}Kℭ\u{01}ℯℴ\u{01}ℹℹ\u{01}ℼℿ\u{01}ⅅⅉ\u{01}ⅎⅎ\u{01}Ⅰⅿ\u{01}Ↄↄ\u{01}Ⓐⓩ\u{01}Ⰰⱻ\u{01}ⱼⱽ\u{03}Ȿⳤ\u{01}Ⳬⳮ\u{01}⳯⳱\u{02}Ⳳⳳ\u{01}ⴀⴥ\u{01}ⴧⴧ\u{01}ⴭⴭ\u{01}ⵯⵯ\u{02}⵿⵿\u{02}ⷠⷿ\u{02}ⸯⸯ\u{02}々々\u{02}〪〭\u{02}〱〵\u{02}〻〻\u{02}゙ゞ\u{02}ーヾ\u{02}ꀕꀕ\u{02}ꓸꓽ\u{02}ꘌꘌ\u{02}Ꙁꙭ\u{01}꙯꙲\u{02}ꙴ꙽\u{02}ꙿꙿ\u{02}Ꚁꚛ\u{01}ꚜꚝ\u{03}ꚞꚟ\u{02}꛰꛱\u{02}꜀꜡\u{02}Ꜣꝯ\u{01}ꝰꝰ\u{03}ꝱꞇ\u{01}ꞈ꞊\u{02}Ꞌꞎ\u{01}ꞐꟜ\u{01}꟱ꟴ\u{03}Ꟶꟶ\u{01}ꟸꟹ\u{03}ꟺꟺ\u{01}ꠂꠂ\u{02}꠆꠆\u{02}ꠋꠋ\u{02}ꠥꠦ\u{02}꠬꠬\u{02}꣄ꣅ\u{02}꣠꣱\u{02}ꣿꣿ\u{02}ꤦ꤭\u{02}ꥇꥑ\u{02}ꦀꦂ\u{02}꦳꦳\u{02}ꦶꦹ\u{02}ꦼꦽ\u{02}ꧏꧏ\u{02}ꧥꧦ\u{02}ꨩꨮ\u{02}ꨱꨲ\u{02}ꨵꨶ\u{02}ꩃꩃ\u{02}ꩌꩌ\u{02}ꩰꩰ\u{02}ꩼꩼ\u{02}ꪰꪰ\u{02}ꪴꪲ\u{02}ꪷꪸ\u{02}ꪾ꪿\u{02}꫁꫁\u{02}ꫝꫝ\u{02}ꫬꫭ\u{02}ꫳꫴ\u{02}꫶꫶\u{02}ꬰꭚ\u{01}꭛꭛\u{02}ꭜꭟ\u{03}ꭠꭨ\u{01}ꭩꭩ\u{03}꭪꭫\u{02}ꭰꮿ\u{01}ꯥꯥ\u{02}ꯨꯨ\u{02}꯭꯭\u{02}ﬀﬆ\u{01}ﬓﬗ\u{01}ﬞﬞ\u{02}﮲﯂\u{02}︀️\u{02}︓︓\u{02}︠︯\u{02}﹒﹒\u{02}﹕﹕\u{02}﻿﻿\u{02}＇＇\u{02}．．\u{02}：：\u{02}ＡＺ\u{01}＾＾\u{02}｀｀\u{02}ａｚ\u{01}ｰｰ\u{02}ﾞﾟ\u{02}￣￣\u{02}￹￻\u{02}𐇽𐇽\u{02}𐋠𐋠\u{02}𐍶𐍺\u{02}𐐀𐑏\u{01}𐒰𐓓\u{01}𐓘𐓻\u{01}𐕰𐕺\u{01}𐕼𐖊\u{01}𐖌𐖒\u{01}𐖔𐖕\u{01}𐖗𐖡\u{01}𐖣𐖱\u{01}𐖳𐖹\u{01}𐖻𐖼\u{01}𐞀𐞀\u{03}𐞁𐞂\u{02}𐞃𐞅\u{03}𐞇𐞰\u{03}𐞲𐞺\u{03}𐨁𐨃\u{02}𐨅𐨆\u{02}𐨌𐨏\u{02}𐨺𐨸\u{02}𐨿𐨿\u{02}𐫦𐫥\u{02}𐲀𐲲\u{01}𐳀𐳲\u{01}𐴤𐴧\u{02}𐵎𐵎\u{02}𐵐𐵥\u{01}𐵩𐵭\u{02}𐵯𐵯\u{02}𐵰𐶅\u{01}𐺫𐺬\u{02}𐻅𐻅\u{02}𐻺𐻿\u{02}𐽆𐽐\u{02}𐾅𐾂\u{02}𑀁𑀁\u{02}𑀸𑁆\u{02}𑁰𑁰\u{02}𑁳𑁴\u{02}𑁿𑂁\u{02}𑂳𑂶\u{02}𑂺𑂹\u{02}𑂽𑂽\u{02}𑃂𑃂\u{02}𑃍𑃍\u{02}𑄀𑄂\u{02}𑄧𑄫\u{02}𑄭𑄴\u{02}𑅳𑅳\u{02}𑆀𑆁\u{02}𑆶𑆾\u{02}𑇉𑇌\u{02}𑇏𑇏\u{02}𑈯𑈱\u{02}𑈴𑈴\u{02}𑈶𑈷\u{02}𑈾𑈾\u{02}𑉁𑉁\u{02}𑋟𑋟\u{02}𑋣𑋪\u{02}𑌀𑌁\u{02}𑌻𑌼\u{02}𑍀𑍀\u{02}𑍦𑍬\u{02}𑍰𑍴\u{02}𑎻𑏀\u{02}𑏎𑏎\u{02}𑏐𑏐\u{02}𑏒𑏒\u{02}𑏡𑏢\u{02}𑐸𑐿\u{02}𑑂𑑄\u{02}𑑆𑑆\u{02}𑑞𑑞\u{02}𑒳𑒸\u{02}𑒺𑒺\u{02}𑒿𑓀\u{02}𑓃𑓂\u{02}𑖲𑖵\u{02}𑖼𑖽\u{02}𑗀𑖿\u{02}𑗜𑗝\u{02}𑘳𑘺\u{02}𑘽𑘽\u{02}𑘿𑙀\u{02}𑚫𑚫\u{02}𑚭𑚭\u{02}𑚰𑚵\u{02}𑚷𑚷\u{02}𑜝𑜝\u{02}𑜟𑜟\u{02}𑜢𑜥\u{02}𑜧𑜫\u{02}𑠯𑠷\u{02}𑠺𑠹\u{02}𑢠𑣟\u{01}𑤻𑤼\u{02}𑤾𑤾\u{02}𑥃𑥃\u{02}𑧔𑧗\u{02}𑧚𑧛\u{02}𑧠𑧠\u{02}𑨁𑨊\u{02}𑨳𑨸\u{02}𑨻𑨾\u{02}𑩇𑩇\u{02}𑩑𑩖\u{02}𑩙𑩛\u{02}𑪊𑪖\u{02}𑪘𑪙\u{02}𑭠𑭠\u{02}𑭢𑭤\u{02}𑭦𑭦\u{02}𑰰𑰶\u{02}𑰸𑰽\u{02}𑰿𑰿\u{02}𑲒𑲧\u{02}𑲪𑲰\u{02}𑲲𑲳\u{02}𑲵𑲶\u{02}𑴱𑴶\u{02}𑴺𑴺\u{02}𑴼𑴽\u{02}𑴿𑵅\u{02}𑵇𑵇\u{02}𑶐𑶑\u{02}𑶕𑶕\u{02}𑶗𑶗\u{02}𑷙𑷙\u{02}𑻳𑻴\u{02}𑼀𑼁\u{02}𑼶𑼺\u{02}𑽀𑽀\u{02}𑽂𑽂\u{02}𑽚𑽚\u{02}𓐰𓑀\u{02}𓑇𓑕\u{02}𖄢\u{02}𖄭𖄯\u{02}𖫰𖫴\u{02}𖬰𖬶\u{02}𖭀𖭃\u{02}𖵀𖵂\u{02}𖵫𖵬\u{02}𖹀𖹿\u{01}𖺠𖺸\u{01}𖺻𖻓\u{01}𖽏𖽏\u{02}𖾏𖾟\u{02}𖿠𖿡\u{02}𖿣𖿤\u{02}𖿲𖿳\u{02}𚿰𚿳\u{02}𚿵𚿻\u{02}𚿽𚿾\u{02}𛲝𛲞\u{02}𛲠𛲣\u{02}𜼀𜼭\u{02}𜼰𜽆\u{02}𝅧𝅩\u{02}𝅳𝆂\u{02}𝆋𝆅\u{02}𝆪𝆭\u{02}𝉂𝉄\u{02}𝐀𝑔\u{01}𝑖𝒜\u{01}𝒞𝒟\u{01}𝒢𝒢\u{01}𝒥𝒦\u{01}𝒩𝒬\u{01}𝒮𝒹\u{01}𝒻𝒻\u{01}𝒽𝓃\u{01}𝓅𝔅\u{01}𝔇𝔊\u{01}𝔍𝔔\u{01}𝔖𝔜\u{01}𝔞𝔹\u{01}𝔻𝔾\u{01}𝕀𝕄\u{01}𝕆𝕆\u{01}𝕊𝕐\u{01}𝕒𝚥\u{01}𝚨𝛀\u{01}𝛂𝛚\u{01}𝛜𝛺\u{01}𝛼𝜔\u{01}𝜖𝜴\u{01}𝜶𝝎\u{01}𝝐𝝮\u{01}𝝰𝞈\u{01}𝞊𝞨\u{01}𝞪𝟂\u{01}𝟄𝟋\u{01}𝨀𝨶\u{02}𝨻𝩬\u{02}𝩵𝩵\u{02}𝪄𝪄\u{02}𝪛𝪟\u{02}𝪡𝪯\u{02}𝼀𝼉\u{01}𝼋𝼞\u{01}𝼥𝼪\u{01}𞀀𞀆\u{02}𞀈𞀘\u{02}𞀛𞀡\u{02}𞀣𞀤\u{02}𞀦𞀪\u{02}𞀰𞁭\u{03}𞂏𞂏\u{02}𞄰𞄽\u{02}𞊮𞊮\u{02}𞋬𞋯\u{02}𞓫𞓯\u{02}𞗯𞗮\u{02}𞛣𞛣\u{02}𞛦𞛦\u{02}𞛮𞛯\u{02}𞛵𞛵\u{02}𞛿𞛿\u{02}𞣐𞣖\u{02}𞤀𞥃\u{01}𞥄𞥋\u{02}🄰🅉\u{01}🅐🅩\u{01}🅰🆉\u{01}🏻🏿\u{02}󠀁󠀁\u{02}󠀠󠁿\u{02}󠄀󠇯\u{02}"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("core") ((mem "Ordering" true) (mem "Option" false))))
(DUse false (UseGroup ("char") ((mem "isAlphaNumAscii" false) (mem "isDigit" false) (mem "isSpace" false) (mem "isUpperAscii" false))))
(DUse false (UseGroup ("seq") ((mem "Seq" false) (mem "unfold" false))))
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
(DFunDef false "byteLength" ((PVar "s")) (EApp (EVar "stringByteLength") (EVar "s")))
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
(DTypeSig true "indexOfFrom" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "indexOfFrom" ((PVar "from") (PVar "needle") (PVar "haystack")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "stringLength") (EVar "haystack"))) (DoExpr (EIf (EBinOp ">" (EVar "from") (EVar "n")) (EVar "None") (EBlock (DoLet false false (PVar "lo") (EIf (EBinOp "<" (EVar "from") (ELit (LInt 0))) (ELit (LInt 0)) (EVar "from"))) (DoExpr (EIf (EBinOp "==" (EVar "needle") (ELit (LString ""))) (EApp (EVar "Some") (EVar "lo")) (EApp (EApp (EApp (EApp (EVar "findFrom") (EVar "needle")) (EVar "n")) (EVar "lo")) (EVar "haystack")))))))))
(DTypeSig true "indicesOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "indicesOf" ((PVar "needle") (PVar "haystack")) (EIf (EBinOp "==" (EVar "needle") (ELit (LString ""))) (EListLit) (EApp (EApp (EApp (EApp (EApp (EVar "indicesFrom") (EVar "needle")) (EApp (EVar "stringLength") (EVar "needle"))) (EApp (EVar "stringLength") (EVar "haystack"))) (ELit (LInt 0))) (EVar "haystack"))))
(DTypeSig false "findWindow" (TyCon "Int"))
(DFunDef false "findWindow" () (ELit (LInt 64)))
(DTypeSig false "indicesFrom" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Int"))))))))
(DFunDef false "indicesFrom" ((PVar "needle") (PVar "m") (PVar "n") (PVar "lo0") (PVar "haystack")) (ELetGroup ((lgb "go" (clause ((PVar "lo")) (EMatch (EApp (EApp (EApp (EApp (EVar "findFrom") (EVar "needle")) (EVar "n")) (EVar "lo")) (EVar "haystack")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "i")) () (EBinOp "::" (EVar "i") (EApp (EVar "go") (EBinOp "+" (EVar "i") (EVar "m"))))))))) (EApp (EVar "go") (EVar "lo0"))))
(DTypeSig false "findFrom" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int")))))))
(DFunDef false "findFrom" ((PVar "needle") (PVar "n") (PVar "lo") (PVar "haystack")) (EIf (EBinOp "==" (EApp (EVar "stringByteLength") (EVar "haystack")) (EVar "n")) (EBlock (DoLet false false (PVar "i") (EApp (EApp (EApp (EVar "stringFindBytesFrom") (EVar "needle")) (EVar "haystack")) (EVar "lo"))) (DoExpr (EIf (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EVar "None") (EApp (EVar "Some") (EVar "i"))))) (EApp (EApp (EApp (EApp (EApp (EVar "findWindowed") (EVar "needle")) (EVar "n")) (EVar "lo")) (EVar "haystack")) (EBinOp "+" (EApp (EVar "stringLength") (EVar "needle")) (EVar "findWindow")))))
(DTypeSig false "findWindowed" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int"))))))))
(DFunDef false "findWindowed" ((PVar "needle") (PVar "n") (PVar "lo") (PVar "haystack") (PVar "w0")) (ELetGroup ((lgb "go" (clause ((PVar "w")) (EBlock (DoLet false false (PVar "hi") (EApp (EApp (EMethodRef "min") (EBinOp "+" (EVar "lo") (EVar "w"))) (EVar "n"))) (DoExpr (EMatch (EApp (EApp (EVar "stringIndexOf") (EVar "needle")) (EApp (EApp (EApp (EVar "stringSlice") (EVar "lo")) (EVar "hi")) (EVar "haystack"))) (arm (PCon "Some" (PVar "i")) () (EApp (EVar "Some") (EBinOp "+" (EVar "lo") (EVar "i")))) (arm (PCon "None") () (EIf (EBinOp ">=" (EVar "hi") (EVar "n")) (EVar "None") (EApp (EVar "go") (EBinOp "*" (EVar "w") (ELit (LInt 2)))))))))))) (EApp (EVar "go") (EVar "w0"))))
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
(DFunDef false "lastNonSpaceStr" ((PVar "blank") (PVar "s") (PVar "i0") (PVar "lo")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp "<" (EVar "i") (EVar "lo")) (EBinOp "-" (EVar "lo") (ELit (LInt 1))) (EIf (EApp (EVar "blank") (EApp (EApp (EVar "charAtStr") (EVar "s")) (EVar "i"))) (EApp (EVar "go") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "i") (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "firstNonSpace" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "firstNonSpace" ((PVar "a") (PVar "i0") (PVar "n")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "n") (EIf (EApp (EVar "isSpace") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "a"))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "i") (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "firstSpace" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "firstSpace" ((PVar "a") (PVar "i0") (PVar "n")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "n") (EIf (EApp (EVar "isSpace") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "a"))) (EVar "i") (EIf (EVar "otherwise") (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig true "toUpper" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "toUpper" ((PVar "s")) (EIf (EApp (EVar "isAsciiText") (EVar "s")) (EApp (EVar "stringToUpper") (EVar "s")) (EApp (EApp (EVar "mapAll") (EVar "Upper")) (EVar "s"))))
(DTypeSig true "toUpperAscii" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "toUpperAscii" ((PVar "s")) (EApp (EVar "stringToUpper") (EVar "s")))
(DTypeSig true "toLower" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "toLower" ((PVar "s")) (EIf (EApp (EVar "isAsciiText") (EVar "s")) (EApp (EVar "stringToLower") (EVar "s")) (EApp (EApp (EVar "mapAll") (EVar "Lower")) (EVar "s"))))
(DTypeSig true "toLowerAscii" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "toLowerAscii" ((PVar "s")) (EApp (EVar "stringToLower") (EVar "s")))
(DTypeSig true "equalsIgnoreCaseAscii" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "equalsIgnoreCaseAscii" ((PVar "a") (PVar "b")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "stringByteLength") (EVar "a"))) (DoExpr (EBinOp "&&" (EBinOp "==" (EVar "n") (EApp (EVar "stringByteLength") (EVar "b"))) (EApp (EApp (EApp (EVar "foldedEqualFrom") (EVar "a")) (EVar "b")) (EVar "n"))))))
(DTypeSig false "foldedEqualFrom" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "foldedEqualFrom" ((PVar "a") (PVar "b") (PVar "n")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "True") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "pa") (EApp (EApp (EVar "stringCodepointAtByte") (EVar "a")) (EVar "i"))) (DoLet false false (PVar "ca") (EBinOp "/" (EVar "pa") (ELit (LInt 8)))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "asciiLowerCode") (EVar "ca")) (EApp (EVar "asciiLowerCode") (EBinOp "/" (EApp (EApp (EVar "stringCodepointAtByte") (EVar "b")) (EVar "i")) (ELit (LInt 8))))) (EApp (EVar "go") (EBinOp "-" (EBinOp "+" (EVar "i") (EVar "pa")) (EBinOp "*" (EVar "ca") (ELit (LInt 8))))) (EVar "False")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig true "asciiLowerCode" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "asciiLowerCode" ((PVar "c")) (EBinOp "+" (EVar "c") (EIf (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LInt 65))) (EBinOp "<=" (EVar "c") (ELit (LInt 90)))) (ELit (LInt 32)) (ELit (LInt 0)))))
(DTypeSig true "capitalize" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "capitalize" ((PVar "s")) (EIf (EBinOp "==" (EVar "s") (ELit (LString ""))) (ELit (LString "")) (EBinOp "++" (EApp (EApp (EVar "mapAll") (EVar "Title")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "s"))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (EApp (EVar "stringLength") (EVar "s"))) (EVar "s")))))
(DTypeSig true "replaceFirst" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "replaceFirst" ((PVar "old") (PVar "new") (PVar "s")) (EIf (EBinOp "==" (EVar "old") (ELit (LString ""))) (EVar "s") (EMatch (EApp (EApp (EVar "indexOf") (EVar "old")) (EVar "s")) (arm (PCon "None") () (EVar "s")) (arm (PCon "Some" (PVar "i")) () (EApp (EApp (EApp (EApp (EVar "spliceAt") (EVar "i")) (EApp (EVar "stringLength") (EVar "old"))) (EVar "new")) (EVar "s"))))))
(DTypeSig false "spliceAt" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))))
(DFunDef false "spliceAt" ((PVar "i") (PVar "oldLen") (PVar "new") (PVar "s")) (EApp (EVar "stringConcat") (EListLit (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "i")) (EVar "s")) (EVar "new") (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EVar "i") (EVar "oldLen"))) (EApp (EVar "stringLength") (EVar "s"))) (EVar "s")))))
(DTypeSig true "replaceOnce" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "replaceOnce" ((PVar "old") (PVar "new") (PVar "s")) (EApp (EApp (EApp (EApp (EVar "replaceExactly") (ELit (LInt 1))) (EVar "old")) (EVar "new")) (EVar "s")))
(DTypeSig true "replaceExactly" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))
(DFunDef false "replaceExactly" ((PVar "count") (PVar "old") (PVar "new") (PVar "s")) (EBlock (DoLet false false (PVar "found") (EApp (EApp (EVar "countOccurrences") (EVar "old")) (EVar "s"))) (DoExpr (EIf (EBinOp "==" (EVar "found") (EDictApp "count")) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "replaceAll") (EVar "old")) (EVar "new")) (EVar "s"))) (EApp (EVar "Err") (EApp (EApp (EApp (EApp (EVar "occurrenceError") (EDictApp "count")) (EVar "old")) (EVar "s")) (EVar "found")))))))
(DTypeSig true "replaceWordExactly" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))
(DFunDef false "replaceWordExactly" ((PVar "count") (PVar "old") (PVar "new") (PVar "s")) (ELetGroup ((lgb "go" (clause ((PCons (PVar "piece") (PAs "rest" (PCons (PVar "next") (PVar "others")))) (PVar "left") (PVar "found") (PVar "held") (PVar "acc")) (EBlock (DoLet false false (PVar "before") (EIf (EBinOp "==" (EVar "piece") (ELit (LString ""))) (EVar "left") (EVar "piece"))) (DoLet false false (PVar "after") (EIf (EBinOp "&&" (EBinOp "==" (EVar "next") (ELit (LString ""))) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "others")))) (EVar "old") (EVar "next"))) (DoExpr (EIf (EBinOp "||" (EApp (EApp (EVar "joinsWord") (EVar "before")) (EVar "old")) (EApp (EApp (EVar "joinsWord") (EVar "old")) (EVar "after"))) (EApp (EApp (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "old")) (EVar "found")) (EBinOp "+" (EVar "held") (ELit (LInt 1)))) (EBinOp "::" (EVar "old") (EBinOp "::" (EVar "piece") (EVar "acc")))) (EApp (EApp (EApp (EApp (EApp (EVar "go") (EVar "rest")) (EVar "old")) (EBinOp "+" (EVar "found") (ELit (LInt 1)))) (EVar "held")) (EBinOp "::" (EVar "new") (EBinOp "::" (EVar "piece") (EVar "acc")))))))) (clause ((PVar "pieces") PWild (PVar "found") (PVar "held") (PVar "acc")) (EIf (EBinOp "==" (EVar "found") (EDictApp "count")) (EApp (EVar "Ok") (EApp (EVar "stringConcat") (EBinOp "++" (EApp (EVar "reversedList") (EVar "acc")) (EVar "pieces")))) (EApp (EVar "Err") (EApp (EApp (EApp (EApp (EVar "wordCountError") (EDictApp "count")) (EVar "old")) (EVar "found")) (EVar "held"))))))) (EApp (EApp (EApp (EApp (EApp (EVar "go") (EIf (EBinOp "==" (EVar "old") (ELit (LString ""))) (EListLit (EVar "s")) (EApp (EApp (EVar "split") (EVar "old")) (EVar "s")))) (ELit (LString ""))) (ELit (LInt 0))) (ELit (LInt 0))) (EListLit))))
(DTypeSig false "wordCountError" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String"))))))
(DFunDef false "wordCountError" ((PVar "wanted") (PVar "old") (PVar "found") (PVar "held")) (EBlock (DoLet false false (PVar "noun") (EIf (EBinOp "==" (EVar "wanted") (ELit (LInt 1))) (ELit (LString "occurrence")) (ELit (LString "occurrences")))) (DoLet false false (PVar "inside") (EMatch (EVar "held") (arm (PLit (LInt 0)) () (ELit (LString ""))) (arm (PLit (LInt 1)) () (ELit (LString ", and 1 inside a longer word"))) (arm PWild () (EBinOp "++" (EBinOp "++" (ELit (LString ", and ")) (EApp (EVar "$core.display") (EVar "held"))) (ELit (LString " inside longer words")))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "expected ")) (EApp (EVar "$core.display") (EVar "wanted"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "noun"))) (ELit (LString " of the word `"))) (EApp (EVar "$core.display") (EApp (EVar "quotedNeedle") (EVar "old")))) (ELit (LString "`, found "))) (EApp (EVar "$core.display") (EVar "found"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "inside"))) (ELit (LString ""))))))
(DTypeSig false "joinsWord" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "joinsWord" ((PVar "a") (PVar "b")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "stringLength") (EVar "a"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EVar "a") (ELit (LString ""))) (EBinOp "/=" (EVar "b") (ELit (LString "")))) (EApp (EVar "isWordText") (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "n")) (EVar "a")))) (EApp (EVar "isWordText") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "b")))))))
(DTypeSig false "isWordText" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isWordText" ((PVar "c")) (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LString "_"))) (EApp (EApp (EDictApp "any") (EVar "isAlphaNumAscii")) (EVar "c"))))
(DTypeSig true "replaceLines" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))))
(DFunDef false "replaceLines" ((PVar "first") (PVar "last") (PVar "expected") (PVar "new") (PVar "s")) (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EVar "s"))) (DoLet false false (PVar "total") (EBinOp "-" (EApp (EVar "listLength") (EVar "rows")) (EIf (EBinOp "||" (EBinOp "==" (EVar "s") (ELit (LString ""))) (EApp (EApp (EVar "endsWith") (ELit (LString "\n"))) (EVar "s"))) (ELit (LInt 1)) (ELit (LInt 0))))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EBinOp "<" (EVar "first") (ELit (LInt 1))) (EBinOp "<" (EVar "last") (EVar "first"))) (EBinOp ">" (EVar "last") (EVar "total"))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "no lines ")) (EApp (EVar "$core.display") (EVar "first"))) (ELit (LString " to "))) (EApp (EVar "$core.display") (EVar "last"))) (ELit (LString " in a text of "))) (EApp (EVar "$core.display") (EVar "total"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EIf (EBinOp "==" (EVar "total") (ELit (LInt 1))) (ELit (LString "line")) (ELit (LString "lines"))))) (ELit (LString "")))) (EBlock (DoLet false false (PVar "found") (EApp (EApp (EApp (EVar "nthOr") (ELit (LString ""))) (EBinOp "-" (EVar "first") (ELit (LInt 1)))) (EVar "rows"))) (DoExpr (EIf (EBinOp "==" (EVar "found") (EVar "expected")) (EBlock (DoLet false false (PTuple (PVar "above") (PVar "rest")) (EApp (EApp (EApp (EVar "splitRows") (EBinOp "-" (EVar "first") (ELit (LInt 1)))) (EVar "rows")) (EListLit))) (DoLet false false (PTuple PWild (PVar "below")) (EApp (EApp (EApp (EVar "splitRows") (EBinOp "+" (EBinOp "-" (EVar "last") (EVar "first")) (ELit (LInt 1)))) (EVar "rest")) (EListLit))) (DoExpr (EApp (EVar "Ok") (EApp (EVar "stringConcat") (EListLit (EApp (EVar "unlines") (EVar "above")) (EVar "new") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EVar "below"))))))) (EBlock (DoLet false false (PVar "elsewhere") (EMatch (EApp (EApp (EApp (EVar "rowOf") (EVar "expected")) (EVar "rows")) (ELit (LInt 1))) (arm (PCon "Some" (PVar "n")) () (EBinOp "++" (EBinOp "++" (ELit (LString "; line ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " is")))) (arm (PCon "None") () (ELit (LString ""))))) (DoExpr (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "expected line ")) (EApp (EVar "$core.display") (EVar "first"))) (ELit (LString " to be "))) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "expected")))) (ELit (LString ", found "))) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "found")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "elsewhere"))) (ELit (LString "")))))))))))))
(DTypeSig false "splitRows" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "splitRows" ((PVar "n") (PCons (PVar "row") (PVar "rest")) (PVar "acc")) (EIf (EBinOp ">" (EVar "n") (ELit (LInt 0))) (EApp (EApp (EApp (EVar "splitRows") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "rest")) (EBinOp "::" (EVar "row") (EVar "acc"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "splitRows" (PWild (PVar "rows") (PVar "acc")) (ETuple (EApp (EVar "reversedList") (EVar "acc")) (EVar "rows")))
(DTypeSig false "rowOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "rowOf" (PWild (PList) PWild) (EVar "None"))
(DFunDef false "rowOf" ((PVar "row") (PCons (PVar "r") (PVar "rest")) (PVar "n")) (EIf (EBinOp "==" (EVar "r") (EVar "row")) (EApp (EVar "Some") (EVar "n")) (EApp (EApp (EApp (EVar "rowOf") (EVar "row")) (EVar "rest")) (EBinOp "+" (EVar "n") (ELit (LInt 1))))))
(DTypeSig true "replaceEach" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "replaceEach" ((PVar "pairs") (PVar "s")) (ELetGroup ((lgb "go" (clause (PWild (PList) (PVar "text")) (EApp (EVar "Ok") (EVar "text"))) (clause ((PVar "i") (PCons (PTuple (PVar "old") (PVar "new")) (PVar "rest")) (PVar "text")) (EMatch (EApp (EApp (EApp (EVar "replaceOnce") (EVar "old")) (EVar "new")) (EVar "text")) (arm (PCon "Ok" (PVar "next")) () (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")) (EVar "next"))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "replacement ")) (EApp (EVar "$core.display") (EVar "i"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))))))) (EApp (EApp (EApp (EVar "go") (ELit (LInt 1))) (EVar "pairs")) (EVar "s"))))
(DTypeSig true "insertAfter" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "insertAfter" ((PVar "anchor") (PVar "new") (PVar "s")) (EApp (EApp (EApp (EVar "replaceOnce") (EVar "anchor")) (EBinOp "++" (EVar "anchor") (EVar "new"))) (EVar "s")))
(DTypeSig true "insertBefore" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "insertBefore" ((PVar "anchor") (PVar "new") (PVar "s")) (EApp (EApp (EApp (EVar "replaceOnce") (EVar "anchor")) (EBinOp "++" (EVar "new") (EVar "anchor"))) (EVar "s")))
(DTypeSig false "occurrenceError" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String"))))))
(DFunDef false "occurrenceError" ((PVar "wanted") (PVar "old") (PVar "s") (PVar "found")) (EBlock (DoLet false false (PVar "noun") (EIf (EBinOp "==" (EVar "wanted") (ELit (LInt 1))) (ELit (LString "occurrence")) (ELit (LString "occurrences")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "expected ")) (EApp (EVar "$core.display") (EVar "wanted"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "noun"))) (ELit (LString " of `"))) (EApp (EVar "$core.display") (EApp (EVar "quotedNeedle") (EVar "old")))) (ELit (LString "`, found "))) (EApp (EVar "$core.display") (EVar "found"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "whereabouts") (EVar "old")) (EVar "s")) (EVar "found")))) (ELit (LString ""))))))
(DTypeSig false "whereabouts" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "whereabouts" ((PVar "old") (PVar "s") (PVar "found")) (EIf (EBinOp "==" (EVar "old") (ELit (LString ""))) (ELit (LString "")) (EIf (EBinOp "==" (EVar "found") (ELit (LInt 0))) (EApp (EApp (EVar "nearMiss") (EVar "old")) (EVar "s")) (EIf (EApp (EApp (EVar "contains") (ELit (LString "\n"))) (EVar "s")) (EApp (EVar "lineList") (EApp (EVar "reversedList") (EApp (EApp (EVar "occurrenceLines") (EVar "old")) (EVar "s")))) (EIf (EVar "otherwise") (ELit (LString "")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "occurrenceLines" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "occurrenceLines" ((PVar "old") (PVar "s")) (ELetGroup ((lgb "go" (clause ((PVar "from") (PVar "seen")) (EMatch (EApp (EApp (EApp (EVar "indexOfFrom") (EVar "from")) (EVar "old")) (EVar "s")) (arm (PCon "Some" (PVar "i")) ((GBool (EBinOp "<" (EApp (EVar "listLength") (EVar "seen")) (ELit (LInt 6))))) (EBlock (DoLet false false (PVar "past") (EBinOp "+" (EVar "i") (EApp (EVar "stringLength") (EVar "old")))) (DoLet false false (PVar "next") (EIf (EApp (EApp (EVar "contains") (ELit (LString "\n"))) (EVar "old")) (EApp (EVar "Some") (EVar "past")) (EApp (EApp (EApp (EVar "indexOfFrom") (EVar "past")) (ELit (LString "\n"))) (EVar "s")))) (DoExpr (EMatch (EVar "next") (arm (PCon "Some" (PVar "j")) () (EApp (EApp (EVar "go") (EVar "j")) (EBinOp "::" (EApp (EApp (EVar "lineOf") (EVar "i")) (EVar "s")) (EVar "seen")))) (arm (PCon "None") () (EBinOp "::" (EApp (EApp (EVar "lineOf") (EVar "i")) (EVar "s")) (EVar "seen"))))))) (arm PWild () (EVar "seen")))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EListLit))))
(DTypeSig false "lineList" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "String")))
(DFunDef false "lineList" ((PList (PVar "only"))) (EBinOp "++" (EBinOp "++" (ELit (LString ", on line ")) (EApp (EVar "$core.display") (EVar "only"))) (ELit (LString ""))))
(DFunDef false "lineList" ((PList (PVar "a") (PVar "b") (PVar "c") (PVar "d") (PVar "e") PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString ", the first on lines ")) (EApp (EVar "$core.display") (EApp (EVar "commaAnd") (EListLit (EVar "a") (EVar "b") (EVar "c") (EVar "d") (EVar "e"))))) (ELit (LString ""))))
(DFunDef false "lineList" ((PVar "lines")) (EBinOp "++" (EBinOp "++" (ELit (LString ", on lines ")) (EApp (EVar "$core.display") (EApp (EVar "commaAnd") (EVar "lines")))) (ELit (LString ""))))
(DTypeSig false "commaAnd" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "String")))
(DFunDef false "commaAnd" ((PList)) (ELit (LString "")))
(DFunDef false "commaAnd" ((PList (PVar "a"))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString ""))))
(DFunDef false "commaAnd" ((PList (PVar "a") (PVar "b"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString " and "))) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString ""))))
(DFunDef false "commaAnd" ((PCons (PVar "a") (PVar "rest"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EApp (EVar "commaAnd") (EVar "rest")))) (ELit (LString ""))))
(DTypeSig false "reversedList" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "reversedList" ((PVar "xs")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "x")) (EBinOp "::" (EVar "x") (EVar "acc")))) (EListLit)) (EVar "xs")))
(DTypeSig false "listLength" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Int")))
(DFunDef false "listLength" ((PVar "xs")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "n") PWild) (EBinOp "+" (EVar "n") (ELit (LInt 1))))) (ELit (LInt 0))) (EVar "xs")))
(DTypeSig false "nthOr" (TyFun (TyVar "a") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyVar "a")))))
(DFunDef false "nthOr" ((PVar "fallback") PWild (PList)) (EVar "fallback"))
(DFunDef false "nthOr" (PWild (PLit (LInt 0)) (PCons (PVar "x") PWild)) (EVar "x"))
(DFunDef false "nthOr" ((PVar "fallback") (PVar "i") (PCons PWild (PVar "rest"))) (EApp (EApp (EApp (EVar "nthOr") (EVar "fallback")) (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "rest")))
(DTypeSig false "lineOf" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "lineOf" ((PVar "i") (PVar "s")) (EBinOp "+" (ELit (LInt 1)) (EApp (EApp (EVar "countOccurrences") (ELit (LString "\n"))) (EApp (EApp (EVar "take") (EVar "i")) (EVar "s")))))
(DTypeSig false "lineAt" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "lineAt" ((PVar "i") (PVar "s")) (EBlock (DoLet false false (PVar "start") (EMatch (EApp (EApp (EVar "lastIndexOf") (ELit (LString "\n"))) (EApp (EApp (EVar "take") (EVar "i")) (EVar "s"))) (arm (PCon "None") () (ELit (LInt 0))) (arm (PCon "Some" (PVar "j")) () (EBinOp "+" (EVar "j") (ELit (LInt 1)))))) (DoExpr (EApp (EVar "toLineFeed") (EApp (EApp (EVar "drop") (EVar "start")) (EVar "s"))))))
(DTypeSig false "toLineFeed" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "toLineFeed" ((PVar "s")) (EMatch (EApp (EApp (EVar "indexOf") (ELit (LString "\n"))) (EVar "s")) (arm (PCon "None") () (EVar "s")) (arm (PCon "Some" (PVar "i")) () (EApp (EApp (EVar "take") (EVar "i")) (EVar "s")))))
(DTypeSig false "lineStartOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "lineStartOf" ((PVar "text") (PVar "s")) (EIf (EApp (EApp (EVar "startsWith") (EVar "text")) (EVar "s")) (EApp (EVar "Some") (ELit (LInt 0))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (ELit (LInt 1))))) (EApp (EApp (EVar "indexOf") (EBinOp "++" (EBinOp "++" (ELit (LString "\n")) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString "")))) (EVar "s")))))
(DTypeSig false "nearMiss" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "nearMiss" ((PVar "old") (PVar "s")) (EBlock (DoLet false false (PVar "lines") (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EVar "old"))) (DoLet false false (PVar "ends") (EApp (EVar "reversedList") (EApp (EApp (EApp (EVar "leadEnds") (ELit (LInt 0))) (EVar "lines")) (EListLit (ELit (LInt 0)))))) (DoLet false true (PVar "lead") (ELam ((PVar "k")) (EApp (EApp (EVar "take") (EApp (EApp (EApp (EVar "nthOr") (ELit (LInt 0))) (EVar "k")) (EVar "ends"))) (EVar "old")))) (DoLet false false (PVar "most") (EApp (EApp (EApp (EVar "mostLeading") (ELam ((PVar "k")) (EApp (EVar "isSome") (EApp (EApp (EVar "lineStartOf") (EApp (EVar "lead") (EVar "k"))) (EVar "s"))))) (ELit (LInt 0))) (EBinOp "-" (EApp (EVar "listLength") (EVar "ends")) (ELit (LInt 1))))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "trim") (EApp (EVar "lead") (EVar "most"))) (ELit (LString ""))) (EApp (EApp (EVar "nearestLine") (EApp (EVar "trim") (EApp (EVar "firstInked") (EVar "lines")))) (EVar "s")) (EApp (EApp (EApp (EApp (EVar "placed") (EVar "most")) (EApp (EVar "lead") (EVar "most"))) (EApp (EApp (EApp (EVar "nthOr") (ELit (LString ""))) (EVar "most")) (EVar "lines"))) (EVar "s"))))))
(DTypeSig false "leadEnds" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "leadEnds" ((PVar "at") (PCons (PVar "line") (PAs "rest" (PCons PWild PWild))) (PVar "acc")) (EBlock (DoLet false false (PVar "end") (EBinOp "+" (EBinOp "+" (EVar "at") (EApp (EVar "stringLength") (EVar "line"))) (ELit (LInt 1)))) (DoExpr (EApp (EApp (EApp (EVar "leadEnds") (EVar "end")) (EVar "rest")) (EBinOp "::" (EVar "end") (EVar "acc"))))))
(DFunDef false "leadEnds" (PWild PWild (PVar "acc")) (EVar "acc"))
(DTypeSig false "mostLeading" (TyFun (TyFun (TyCon "Int") (TyCon "Bool")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "mostLeading" ((PVar "present") (PVar "lo") (PVar "hi")) (EIf (EBinOp ">=" (EVar "lo") (EVar "hi")) (EVar "lo") (EBlock (DoLet false false (PVar "mid") (EBinOp "/" (EBinOp "+" (EBinOp "+" (EVar "lo") (EVar "hi")) (ELit (LInt 1))) (ELit (LInt 2)))) (DoExpr (EIf (EApp (EVar "present") (EVar "mid")) (EApp (EApp (EApp (EVar "mostLeading") (EVar "present")) (EVar "mid")) (EVar "hi")) (EApp (EApp (EApp (EVar "mostLeading") (EVar "present")) (EVar "lo")) (EBinOp "-" (EVar "mid") (ELit (LInt 1)))))))))
(DTypeSig false "placed" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))))
(DFunDef false "placed" ((PVar "k") (PVar "shared") (PVar "wanted") (PVar "s")) (EBlock (DoLet false false (PVar "first") (EIf (EBinOp "==" (EVar "k") (ELit (LInt 1))) (ELit (LString "line is")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString " lines are"))))) (DoLet false false (PVar "tail") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "shared"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "wanted"))) (ELit (LString "")))) (DoExpr (EIf (EBinOp "&&" (EBinOp "/=" (EVar "wanted") (ELit (LString ""))) (EBinOp "||" (EBinOp "==" (EVar "s") (EVar "tail")) (EApp (EApp (EVar "endsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "\n")) (EApp (EVar "$core.display") (EVar "tail"))) (ELit (LString "")))) (EVar "s")))) (EBlock (DoLet false false (PVar "at") (EApp (EApp (EVar "lineOf") (EBinOp "-" (EApp (EVar "stringLength") (EVar "s")) (EApp (EVar "stringLength") (EVar "tail")))) (EVar "s"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "; its first ")) (EApp (EVar "$core.display") (EBinOp "+" (EVar "k") (ELit (LInt 1))))) (ELit (LString " lines are at line "))) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString ", where the string ends with no line feed"))))) (EMatch (EApp (EApp (EVar "lineStartOf") (EVar "shared")) (EVar "s")) (arm (PCon "None") () (ELit (LString ""))) (arm (PCon "Some" (PVar "i")) () (EBlock (DoLet false false (PVar "found") (EApp (EVar "toLineFeed") (EApp (EApp (EVar "drop") (EBinOp "+" (EVar "i") (EApp (EVar "stringLength") (EVar "shared")))) (EVar "s")))) (DoLet false false (PVar "column") (EApp (EApp (EVar "sharedPrefix") (EVar "wanted")) (EVar "found"))) (DoExpr (EIf (EBinOp "==" (EVar "wanted") (EVar "found")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "; its first ")) (EApp (EVar "$core.display") (EVar "first"))) (ELit (LString " at line "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "lineOf") (EVar "i")) (EVar "s")))) (ELit (LString ", where the string ends"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "; its first ")) (EApp (EVar "$core.display") (EVar "first"))) (ELit (LString " at line "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "lineOf") (EVar "i")) (EVar "s")))) (ELit (LString ", and its line "))) (EApp (EVar "$core.display") (EBinOp "+" (EVar "k") (ELit (LInt 1))))) (ELit (LString " differs at column "))) (EApp (EVar "$core.display") (EBinOp "+" (EVar "column") (ELit (LInt 1))))) (ELit (LString ":\n  wanted: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "quoteAround") (EVar "column")) (EVar "wanted")))) (ELit (LString "\n  found:  "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "quoteAround") (EVar "column")) (EVar "found")))) (ELit (LString ""))))))))))))
(DTypeSig false "quoteAround" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "quoteAround" ((PVar "column") (PVar "line")) (EIf (EBinOp "<" (EVar "column") (ELit (LInt 160))) (EApp (EMethodRef "debug") (EApp (EApp (EVar "take") (ELit (LInt 200))) (EVar "line"))) (EApp (EMethodRef "debug") (EBinOp "++" (EBinOp "++" (ELit (LString "…")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EVar "column") (ELit (LInt 40)))) (EBinOp "+" (EVar "column") (ELit (LInt 160)))) (EVar "line")))) (ELit (LString ""))))))
(DTypeSig false "firstInked" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "firstInked" ((PList)) (ELit (LString "")))
(DFunDef false "firstInked" ((PCons (PVar "l") (PVar "rest"))) (EIf (EBinOp "==" (EApp (EVar "trim") (EVar "l")) (ELit (LString ""))) (EApp (EVar "firstInked") (EVar "rest")) (EVar "l")))
(DTypeSig false "nearestLine" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "nearestLine" ((PLit (LString "")) PWild) (ELit (LString "")))
(DFunDef false "nearestLine" ((PVar "inked") (PVar "s")) (EMatch (EApp (EApp (EVar "indexOf") (EVar "inked")) (EVar "s")) (arm (PCon "Some" (PVar "i")) () (EApp (EApp (EVar "nearestIs") (EApp (EApp (EVar "lineOf") (EVar "i")) (EVar "s"))) (EApp (EApp (EVar "lineAt") (EVar "i")) (EVar "s")))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EApp (EVar "likestStart") (EApp (EVar "toChars") (EVar "inked"))) (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EVar "s"))) (ELit (LInt 1))) (ETuple (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LString "")))) (arm (PTuple (PVar "shared") (PVar "at") (PVar "line")) ((GBool (EBinOp ">=" (EBinOp "*" (EVar "shared") (ELit (LInt 2))) (EApp (EVar "stringLength") (EVar "inked"))))) (EApp (EApp (EVar "nearestIs") (EVar "at")) (EVar "line"))) (arm PWild () (ELit (LString "")))))))
(DTypeSig false "nearestIs" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "nearestIs" ((PVar "at") (PVar "line")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "; the nearest is line ")) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EApp (EApp (EVar "take") (ELit (LInt 200))) (EVar "line"))))) (ELit (LString ""))))
(DTypeSig false "likestStart" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "String")))))))
(DFunDef false "likestStart" (PWild (PList) PWild (PVar "best")) (EVar "best"))
(DFunDef false "likestStart" ((PVar "inked") (PCons (PVar "line") (PVar "rest")) (PVar "at") (PAs "best" (PTuple (PVar "most") PWild PWild))) (EBlock (DoLet false false (PVar "shared") (EApp (EApp (EVar "sharedChars") (EVar "inked")) (EApp (EVar "toChars") (EApp (EVar "trimLeft") (EVar "line"))))) (DoLet false false (PVar "better") (EIf (EBinOp ">" (EVar "shared") (EVar "most")) (ETuple (EVar "shared") (EVar "at") (EVar "line")) (EVar "best"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "likestStart") (EVar "inked")) (EVar "rest")) (EBinOp "+" (EVar "at") (ELit (LInt 1)))) (EVar "better")))))
(DTypeSig false "sharedPrefix" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "sharedPrefix" ((PVar "a") (PVar "b")) (EApp (EApp (EVar "sharedChars") (EApp (EVar "toChars") (EVar "a"))) (EApp (EVar "toChars") (EVar "b"))))
(DTypeSig false "sharedChars" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyCon "Int"))))
(DFunDef false "sharedChars" ((PVar "a") (PVar "b")) (ELetGroup ((lgb "n" (clause () (EApp (EApp (EMethodRef "min") (EApp (EVar "arrayLength") (EVar "a"))) (EApp (EVar "arrayLength") (EVar "b"))))) (lgb "go" (clause ((PVar "i")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "i") (EVar "n")) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "a")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "b")))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "i") (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig false "quotedNeedle" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "quotedNeedle" ((PVar "old")) (EBlock (DoLet false false (PVar "shown") (EApp (EApp (EVar "take") (ELit (LInt 60))) (EApp (EVar "firstLine") (EVar "old")))) (DoExpr (EIf (EBinOp "==" (EVar "shown") (EVar "old")) (EVar "shown") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "shown"))) (ELit (LString "…")))))))
(DTypeSig false "firstLine" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "firstLine" ((PVar "s")) (EMatch (EApp (EVar "lines") (EVar "s")) (arm (PList) () (ELit (LString ""))) (arm (PCons (PVar "l") PWild) () (EVar "l"))))
(DTypeSig true "cutBetween" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "String") (TyCon "String")))))))
(DFunDef false "cutBetween" ((PVar "start") (PVar "end") (PVar "s")) (EMatch (EApp (EApp (EVar "indexOf") (EVar "start")) (EVar "s")) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "start anchor `")) (EApp (EVar "$core.display") (EVar "start"))) (ELit (LString "` not found"))))) (arm (PCon "Some" (PVar "i")) () (EBlock (DoLet false false (PVar "bodyStart") (EBinOp "+" (EVar "i") (EApp (EVar "stringLength") (EVar "start")))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "indexOfFrom") (EVar "bodyStart")) (EVar "end")) (EVar "s")) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "end anchor `")) (EApp (EVar "$core.display") (EVar "end"))) (ELit (LString "` not found after start"))))) (arm (PCon "Some" (PVar "j")) () (EApp (EVar "Ok") (ETuple (EApp (EApp (EVar "take") (EVar "i")) (EVar "s")) (EApp (EApp (EApp (EVar "sliceClamped") (EVar "bodyStart")) (EVar "j")) (EVar "s")) (EApp (EApp (EVar "drop") (EBinOp "+" (EVar "j") (EApp (EVar "stringLength") (EVar "end")))) (EVar "s")))))))))))
(DTypeSig true "splitOnce" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "splitOnce" ((PVar "sep") (PVar "s")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (ETuple (EApp (EApp (EVar "take") (EVar "i")) (EVar "s")) (EApp (EApp (EVar "drop") (EBinOp "+" (EVar "i") (EApp (EVar "stringLength") (EVar "sep")))) (EVar "s"))))) (EApp (EApp (EVar "indexOf") (EVar "sep")) (EVar "s"))))
(DTypeSig true "replaceAll" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "replaceAll" ((PVar "old") (PVar "new") (PVar "s")) (EIf (EBinOp "==" (EVar "old") (ELit (LString ""))) (EVar "s") (EApp (EApp (EApp (EVar "replaceAllGo") (EVar "old")) (EVar "new")) (EVar "s"))))
(DTypeSig false "replaceAllGo" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "replaceAllGo" ((PVar "old") (PVar "new") (PVar "s")) (EApp (EVar "stringConcat") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "replaceAllGoFrom") (EVar "s")) (EApp (EVar "stringByteLength") (EVar "s"))) (EVar "old")) (EApp (EVar "stringByteLength") (EVar "old"))) (EVar "new")) (ELit (LInt 0))) (EListLit))))
(DTypeSig false "replaceAllGoFrom" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))))))
(DFunDef false "replaceAllGoFrom" ((PVar "s") (PVar "n") (PVar "old") (PVar "ol") (PVar "new") (PVar "start0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "start") (PVar "acc")) (EBlock (DoLet false false (PVar "i") (EApp (EApp (EApp (EVar "stringFindBytesFrom") (EVar "old")) (EVar "s")) (EVar "start"))) (DoExpr (EIf (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EIf (EBinOp "==" (EVar "start") (ELit (LInt 0))) (EListLit (EVar "s")) (EApp (EVar "reverseStrings") (EBinOp "::" (EApp (EApp (EApp (EVar "stringSliceBytes") (EVar "start")) (EVar "n")) (EVar "s")) (EVar "acc")))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (EVar "ol"))) (EBinOp "::" (EVar "new") (EBinOp "::" (EApp (EApp (EApp (EVar "stringSliceBytes") (EVar "start")) (EVar "i")) (EVar "s")) (EVar "acc")))))))))) (EApp (EApp (EVar "go") (EVar "start0")) (EVar "acc0"))))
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
(DFunDef false "split" ((PVar "sep") (PVar "s")) (EIf (EBinOp "==" (EVar "sep") (ELit (LString ""))) (EListLit (EVar "s")) (EApp (EApp (EApp (EApp (EApp (EVar "splitFrom") (EVar "s")) (EApp (EVar "stringByteLength") (EVar "s"))) (EVar "sep")) (EApp (EVar "stringByteLength") (EVar "sep"))) (ELit (LInt 0)))))
(DTypeSig false "splitFrom" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "splitFrom" ((PVar "s") (PVar "n") (PVar "sep") (PVar "sepLen") (PVar "start0")) (ELetGroup ((lgb "go" (clause ((PVar "start")) (EBlock (DoLet false false (PVar "i") (EApp (EApp (EApp (EVar "stringFindBytesFrom") (EVar "sep")) (EVar "s")) (EVar "start"))) (DoExpr (EIf (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EListLit (EIf (EBinOp "==" (EVar "start") (ELit (LInt 0))) (EVar "s") (EApp (EApp (EApp (EVar "stringSliceBytes") (EVar "start")) (EVar "n")) (EVar "s")))) (EBinOp "::" (EApp (EApp (EApp (EVar "stringSliceBytes") (EVar "start")) (EVar "i")) (EVar "s")) (EApp (EVar "go") (EBinOp "+" (EVar "i") (EVar "sepLen")))))))))) (EApp (EVar "go") (EVar "start0"))))
(DTypeSig false "subChars" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "subChars" ((PVar "a") (PVar "lo") (PVar "hi")) (EIf (EBinOp "<=" (EVar "hi") (EVar "lo")) (ELit (LString "")) (EBlock (DoLet false false (PVar "out") (EApp (EApp (EVar "arrayMake") (EBinOp "-" (EVar "hi") (EVar "lo"))) (ELit (LChar " ")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "arrayBlit") (EVar "a")) (EVar "lo")) (EVar "out")) (ELit (LInt 0))) (EBinOp "-" (EVar "hi") (EVar "lo")))) (DoExpr (EApp (EVar "stringFromChars") (EVar "out"))))))
(DTypeSig true "lines" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "lines" ((PVar "s")) (EMatch (EApp (EApp (EVar "stringIndexOf") (ELit (LString "\n"))) (EVar "s")) (arm (PCon "None") () (EListLit (EApp (EVar "stripCR") (EVar "s")))) (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EVar "linesFrom") (EVar "s")) (EApp (EVar "stringByteLength") (EVar "s"))) (ELit (LInt 0))))))
(DTypeSig true "splitLines" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "splitLines" ((PVar "s")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "stringByteLength") (EVar "s"))) (DoExpr (EIf (EBinOp "==" (EVar "n") (ELit (LInt 0))) (EListLit) (EIf (EApp (EApp (EVar "stringEndsWith") (ELit (LString "\n"))) (EVar "s")) (EApp (EVar "lines") (EApp (EApp (EApp (EVar "stringSliceBytes") (ELit (LInt 0))) (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "s"))) (EApp (EVar "lines") (EVar "s")))))))
(DTypeSig false "linesFrom" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "linesFrom" ((PVar "s") (PVar "n") (PVar "start0")) (ELetGroup ((lgb "go" (clause ((PVar "start")) (EBlock (DoLet false false (PVar "e") (EApp (EApp (EApp (EVar "newlineFrom") (EVar "s")) (EVar "n")) (EVar "start"))) (DoExpr (EIf (EBinOp ">=" (EVar "e") (EVar "n")) (EListLit (EApp (EVar "stripCR") (EApp (EApp (EApp (EVar "stringSliceBytes") (EVar "start")) (EVar "n")) (EVar "s")))) (EBinOp "::" (EApp (EVar "stripCR") (EApp (EApp (EApp (EVar "stringSliceBytes") (EVar "start")) (EVar "e")) (EVar "s"))) (EApp (EVar "go") (EBinOp "+" (EVar "e") (ELit (LInt 1))))))))))) (EApp (EVar "go") (EVar "start0"))))
(DTypeSig false "newlineFrom" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "newlineFrom" ((PVar "s") (PVar "n") (PVar "i0")) (EBlock (DoLet false false (PVar "i") (EApp (EApp (EApp (EVar "stringFindBytesFrom") (ELit (LString "\n"))) (EVar "s")) (EVar "i0"))) (DoExpr (EIf (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EVar "n") (EVar "i")))))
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
(DFunDef false "indentFrom" ((PVar "prefix") (PVar "a") (PVar "n") (PVar "start0")) (ELetGroup ((lgb "go" (clause ((PVar "start")) (EIf (EBinOp ">=" (EVar "start") (EVar "n")) (EListLit) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "e") (EApp (EApp (EApp (EVar "afterLineEnd") (EVar "a")) (EVar "n")) (EVar "start"))) (DoLet false false (PVar "piece") (EApp (EApp (EApp (EVar "subChars") (EVar "a")) (EVar "start")) (EVar "e"))) (DoLet false false (PVar "out") (EIf (EApp (EApp (EApp (EVar "allSpace") (EVar "a")) (EVar "start")) (EVar "e")) (EVar "piece") (EBinOp "++" (EVar "prefix") (EVar "piece")))) (DoExpr (EBinOp "::" (EVar "out") (EApp (EVar "go") (EVar "e"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "start0"))))
(DTypeSig false "allSpace" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "allSpace" ((PVar "a") (PVar "i0") (PVar "e")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "e")) (EVar "True") (EIf (EVar "otherwise") (EBinOp "&&" (EApp (EVar "isSpace") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "a"))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "afterLineEnd" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "afterLineEnd" ((PVar "a") (PVar "n") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "n") (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "a")) (ELit (LChar "\r"))) (EIf (EBinOp "&&" (EBinOp "<" (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EVar "n")) (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "a")) (ELit (LChar "\n")))) (EBinOp "+" (EVar "i") (ELit (LInt 2))) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EApp (EVar "isLineBreak") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "a"))) (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EIf (EVar "otherwise") (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit))))))))) (EApp (EVar "go") (EVar "i0"))))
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
(DTypeSig true "takeWhile" (TyFun (TyFun (TyCon "Char") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyCon "String") (TyEffect () (Some "e") (TyCon "String")))))
(DFunDef false "takeWhile" ((PVar "p") (PVar "s")) (EApp (EApp (EApp (EVar "stringSliceBytes") (ELit (LInt 0))) (EApp (EApp (EVar "prefixEnd") (EVar "p")) (EVar "s"))) (EVar "s")))
(DTypeSig true "dropWhile" (TyFun (TyFun (TyCon "Char") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyCon "String") (TyEffect () (Some "e") (TyCon "String")))))
(DFunDef false "dropWhile" ((PVar "p") (PVar "s")) (EApp (EApp (EApp (EVar "stringSliceBytes") (EApp (EApp (EVar "prefixEnd") (EVar "p")) (EVar "s"))) (EApp (EVar "stringByteLength") (EVar "s"))) (EVar "s")))
(DTypeSig true "span" (TyFun (TyFun (TyCon "Char") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyCon "String") (TyEffect () (Some "e") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "span" ((PVar "p") (PVar "s")) (EBlock (DoLet false false (PVar "at") (EApp (EApp (EVar "prefixEnd") (EVar "p")) (EVar "s"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "stringSliceBytes") (ELit (LInt 0))) (EVar "at")) (EVar "s")) (EApp (EApp (EApp (EVar "stringSliceBytes") (EVar "at")) (EApp (EVar "stringByteLength") (EVar "s"))) (EVar "s"))))))
(DTypeSig true "takeWhileEnd" (TyFun (TyFun (TyCon "Char") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyCon "String") (TyEffect () (Some "e") (TyCon "String")))))
(DFunDef false "takeWhileEnd" ((PVar "p") (PVar "s")) (EApp (EApp (EApp (EVar "stringSliceBytes") (EApp (EApp (EVar "suffixStart") (EVar "p")) (EVar "s"))) (EApp (EVar "stringByteLength") (EVar "s"))) (EVar "s")))
(DTypeSig true "dropWhileEnd" (TyFun (TyFun (TyCon "Char") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyCon "String") (TyEffect () (Some "e") (TyCon "String")))))
(DFunDef false "dropWhileEnd" ((PVar "p") (PVar "s")) (EApp (EApp (EApp (EVar "stringSliceBytes") (ELit (LInt 0))) (EApp (EApp (EVar "suffixStart") (EVar "p")) (EVar "s"))) (EVar "s")))
(DTypeSig true "all" (TyFun (TyFun (TyCon "Char") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyCon "String") (TyEffect () (Some "e") (TyCon "Bool")))))
(DFunDef false "all" ((PVar "p") (PVar "s")) (EBinOp ">=" (EApp (EApp (EVar "prefixEnd") (EVar "p")) (EVar "s")) (EApp (EVar "stringByteLength") (EVar "s"))))
(DTypeSig true "any" (TyFun (TyFun (TyCon "Char") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyCon "String") (TyEffect () (Some "e") (TyCon "Bool")))))
(DFunDef false "any" ((PVar "p") (PVar "s")) (EApp (EVar "isSome") (EApp (EApp (EVar "find") (EVar "p")) (EVar "s"))))
(DTypeSig true "find" (TyFun (TyFun (TyCon "Char") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyCon "String") (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyCon "Char"))))))
(DFunDef false "find" ((PVar "p") (PVar "s")) (ELetGroup ((lgb "n" (clause () (EApp (EVar "stringByteLength") (EVar "s")))) (lgb "go" (clause ((PVar "off")) (EIf (EBinOp ">=" (EVar "off") (EVar "n")) (EVar "None") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "packed") (EApp (EApp (EVar "stringCodepointAtByte") (EVar "s")) (EVar "off"))) (DoLet false false (PVar "c") (EApp (EVar "scalarChar") (EBinOp "/" (EVar "packed") (ELit (LInt 8))))) (DoExpr (EIf (EApp (EVar "p") (EVar "c")) (EApp (EVar "Some") (EVar "c")) (EApp (EVar "go") (EBinOp "+" (EVar "off") (EBinOp "%" (EVar "packed") (ELit (LInt 8)))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig true "findIndex" (TyFun (TyFun (TyCon "Char") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyCon "String") (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "findIndex" ((PVar "p") (PVar "s")) (ELetGroup ((lgb "n" (clause () (EApp (EVar "stringByteLength") (EVar "s")))) (lgb "go" (clause ((PVar "off") (PVar "i")) (EIf (EBinOp ">=" (EVar "off") (EVar "n")) (EVar "None") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "packed") (EApp (EApp (EVar "stringCodepointAtByte") (EVar "s")) (EVar "off"))) (DoExpr (EIf (EApp (EVar "p") (EApp (EVar "scalarChar") (EBinOp "/" (EVar "packed") (ELit (LInt 8))))) (EApp (EVar "Some") (EVar "i")) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "off") (EBinOp "%" (EVar "packed") (ELit (LInt 8))))) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (ELit (LInt 0)))))
(DTypeSig true "countWhere" (TyFun (TyFun (TyCon "Char") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyCon "String") (TyEffect () (Some "e") (TyCon "Int")))))
(DFunDef false "countWhere" ((PVar "p") (PVar "s")) (ELetGroup ((lgb "n" (clause () (EApp (EVar "stringByteLength") (EVar "s")))) (lgb "go" (clause ((PVar "off") (PVar "k")) (EIf (EBinOp ">=" (EVar "off") (EVar "n")) (EVar "k") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "packed") (EApp (EApp (EVar "stringCodepointAtByte") (EVar "s")) (EVar "off"))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "+" (EVar "off") (EBinOp "%" (EVar "packed") (ELit (LInt 8))))) (EIf (EApp (EVar "p") (EApp (EVar "scalarChar") (EBinOp "/" (EVar "packed") (ELit (LInt 8))))) (EBinOp "+" (EVar "k") (ELit (LInt 1))) (EVar "k"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (ELit (LInt 0)))))
(DTypeSig true "chars" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Char"))))
(DFunDef false "chars" ((PVar "s")) (EApp (EApp (EApp (EVar "charsFrom") (EVar "s")) (EApp (EVar "stringByteLength") (EVar "s"))) (ELit (LInt 0))))
(DTypeSig false "charsFrom" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Char"))))))
(DFunDef false "charsFrom" ((PVar "s") (PVar "n") (PVar "off0")) (ELetGroup ((lgb "go" (clause ((PVar "off")) (EIf (EBinOp ">=" (EVar "off") (EVar "n")) (EListLit) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "packed") (EApp (EApp (EVar "stringCodepointAtByte") (EVar "s")) (EVar "off"))) (DoExpr (EBinOp "::" (EApp (EVar "scalarChar") (EBinOp "/" (EVar "packed") (ELit (LInt 8)))) (EApp (EVar "go") (EBinOp "+" (EVar "off") (EBinOp "%" (EVar "packed") (ELit (LInt 8)))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "off0"))))
(DTypeSig false "prefixEnd" (TyFun (TyFun (TyCon "Char") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyCon "String") (TyEffect () (Some "e") (TyCon "Int")))))
(DFunDef false "prefixEnd" ((PVar "p") (PVar "s")) (ELetGroup ((lgb "n" (clause () (EApp (EVar "stringByteLength") (EVar "s")))) (lgb "go" (clause ((PVar "off")) (EIf (EBinOp ">=" (EVar "off") (EVar "n")) (EVar "n") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "packed") (EApp (EApp (EVar "stringCodepointAtByte") (EVar "s")) (EVar "off"))) (DoExpr (EIf (EApp (EVar "p") (EApp (EVar "scalarChar") (EBinOp "/" (EVar "packed") (ELit (LInt 8))))) (EApp (EVar "go") (EBinOp "+" (EVar "off") (EBinOp "%" (EVar "packed") (ELit (LInt 8))))) (EVar "off")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig false "suffixStart" (TyFun (TyFun (TyCon "Char") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyCon "String") (TyEffect () (Some "e") (TyCon "Int")))))
(DFunDef false "suffixStart" ((PVar "p") (PVar "s")) (ELetGroup ((lgb "n" (clause () (EApp (EVar "stringByteLength") (EVar "s")))) (lgb "go" (clause ((PVar "off") (PVar "start")) (EIf (EBinOp ">=" (EVar "off") (EVar "n")) (EVar "start") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "packed") (EApp (EApp (EVar "stringCodepointAtByte") (EVar "s")) (EVar "off"))) (DoLet false false (PVar "next") (EBinOp "+" (EVar "off") (EBinOp "%" (EVar "packed") (ELit (LInt 8))))) (DoExpr (EApp (EApp (EVar "go") (EVar "next")) (EIf (EApp (EVar "p") (EApp (EVar "scalarChar") (EBinOp "/" (EVar "packed") (ELit (LInt 8))))) (EVar "start") (EVar "next"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (ELit (LInt 0)))))
(DTypeSig false "scalarChar" (TyFun (TyCon "Int") (TyCon "Char")))
(DFunDef false "scalarChar" ((PVar "cp")) (EApp (EApp (EVar "optionOrPanic") (ELit (LString "string: the string holds a non-scalar codepoint"))) (EApp (EVar "charFromCode") (EVar "cp"))))
(DData Abstract "StrCursor" () ((variant "StrCursor" (ConPos (TyCon "String") (TyCon "Int")))) ())
(DTypeSig true "startCursor" (TyFun (TyCon "String") (TyCon "StrCursor")))
(DFunDef false "startCursor" ((PVar "s")) (EApp (EApp (EVar "StrCursor") (EVar "s")) (ELit (LInt 0))))
(DTypeSig true "nextChar" (TyFun (TyCon "StrCursor") (TyApp (TyCon "Option") (TyTuple (TyCon "Char") (TyCon "StrCursor")))))
(DFunDef false "nextChar" ((PCon "StrCursor" (PVar "s") (PVar "off"))) (EIf (EBinOp ">=" (EVar "off") (EApp (EVar "stringByteLength") (EVar "s"))) (EVar "None") (EBlock (DoLet false false (PTuple (PVar "c") (PVar "w")) (EApp (EApp (EVar "codepointAt") (EVar "s")) (EVar "off"))) (DoExpr (EApp (EVar "Some") (ETuple (EVar "c") (EApp (EApp (EVar "StrCursor") (EVar "s")) (EBinOp "+" (EVar "off") (EVar "w")))))))))
(DTypeSig true "toSeq" (TyFun (TyCon "String") (TyApp (TyCon "Seq") (TyCon "Char"))))
(DFunDef false "toSeq" ((PVar "s")) (EApp (EApp (EVar "unfold") (EVar "nextChar")) (EApp (EVar "startCursor") (EVar "s"))))
(DTypeSig false "codepointAt" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyTuple (TyCon "Char") (TyCon "Int")))))
(DFunDef false "codepointAt" ((PVar "s") (PVar "off")) (EBlock (DoLet false false (PVar "packed") (EApp (EApp (EVar "stringCodepointAtByte") (EVar "s")) (EVar "off"))) (DoLet false false (PVar "cp") (EBinOp "/" (EVar "packed") (ELit (LInt 8)))) (DoExpr (EMatch (EApp (EVar "charFromCode") (EVar "cp")) (arm (PCon "Some" (PVar "c")) () (ETuple (EVar "c") (EBinOp "-" (EVar "packed") (EBinOp "*" (EVar "cp") (ELit (LInt 8)))))) (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "string.nextChar: the string holds a non-scalar codepoint"))))))))
(DTypeSig true "sliceBetween" (TyFun (TyCon "StrCursor") (TyFun (TyCon "StrCursor") (TyCon "String"))))
(DFunDef false "sliceBetween" ((PCon "StrCursor" (PVar "s") (PVar "a")) (PCon "StrCursor" PWild (PVar "b"))) (EApp (EApp (EApp (EVar "stringSliceBytes") (EVar "a")) (EVar "b")) (EVar "s")))
(DTypeSig false "caseChunk" (TyCon "Int"))
(DFunDef false "caseChunk" () (ELit (LInt 1024)))
(DData Private "CaseKind" () ((variant "Upper" (ConPos)) (variant "Lower" (ConPos)) (variant "Title" (ConPos))) ())
(DTypeSig false "kindIndex" (TyFun (TyCon "CaseKind") (TyCon "Int")))
(DFunDef false "kindIndex" ((PCon "Upper")) (ELit (LInt 0)))
(DFunDef false "kindIndex" ((PCon "Lower")) (ELit (LInt 1)))
(DFunDef false "kindIndex" ((PCon "Title")) (ELit (LInt 2)))
(DData Private "Scan" () ((variant "ScanCased" (ConPos)) (variant "ScanNotCased" (ConPos)) (variant "ScanUndecided" (ConPos))) ())
(DData Private "CaseWalk" () ((variant "CaseWalk" (ConNamed (field "kind" (TyCon "CaseKind")) (field "chars" (TyApp (TyCon "Array") (TyCon "Char"))) (field "out" (TyApp (TyCon "Array") (TyCon "Char")))))) ())
(DTypeSig false "asciiLimit" (TyCon "Int"))
(DFunDef false "asciiLimit" () (ELit (LInt 128)))
(DTypeSig false "sigmaCapital" (TyCon "Int"))
(DFunDef false "sigmaCapital" () (ELit (LInt 931)))
(DTypeSig false "sigmaSmall" (TyCon "Int"))
(DFunDef false "sigmaSmall" () (ELit (LInt 963)))
(DTypeSig false "sigmaFinal" (TyCon "Int"))
(DFunDef false "sigmaFinal" () (ELit (LInt 962)))
(DTypeSig false "caseStride" (TyCon "Int"))
(DFunDef false "caseStride" () (ELit (LInt 5)))
(DTypeSig false "specialStride" (TyCon "Int"))
(DFunDef false "specialStride" () (ELit (LInt 5)))
(DTypeSig false "propStride" (TyCon "Int"))
(DFunDef false "propStride" () (ELit (LInt 3)))
(DTypeSig false "rowField" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "rowField" ((PVar "table") (PVar "stride") (PVar "row") (PVar "field")) (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EBinOp "*" (EVar "row") (EVar "stride")) (EVar "field"))) (EVar "table"))))
(DTypeSig false "caseRowOf" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "caseRowOf" ((PVar "cp")) (ELetGroup ((lgb "go" (clause ((PVar "lo") (PVar "hi")) (EIf (EBinOp ">=" (EVar "lo") (EVar "hi")) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1))) (EBlock (DoLet false false (PVar "mid") (EBinOp "/" (EBinOp "+" (EVar "lo") (EVar "hi")) (ELit (LInt 2)))) (DoLet false false (PVar "base") (EBinOp "*" (EVar "mid") (EVar "caseStride"))) (DoExpr (EIf (EBinOp "<" (EVar "cp") (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "base")) (EVar "caseRows")))) (EApp (EApp (EVar "go") (EVar "lo")) (EVar "mid")) (EIf (EBinOp ">" (EVar "cp") (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "base") (ELit (LInt 1)))) (EVar "caseRows")))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "mid") (ELit (LInt 1)))) (EVar "hi")) (EVar "mid"))))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EBinOp "/" (EApp (EVar "arrayLength") (EVar "caseRows")) (EVar "caseStride")))))
(DTypeSig false "simpleMap" (TyFun (TyCon "CaseKind") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "simpleMap" ((PVar "kind") (PVar "cp")) (EBlock (DoLet false false (PVar "r") (EApp (EVar "caseRowOf") (EVar "cp"))) (DoExpr (EIf (EBinOp "<" (EVar "r") (ELit (LInt 0))) (EVar "cp") (EBlock (DoLet false false (PVar "du") (EApp (EApp (EApp (EApp (EVar "rowField") (EVar "caseRows")) (EVar "caseStride")) (EVar "r")) (ELit (LInt 2)))) (DoExpr (EIf (EBinOp "==" (EVar "du") (EVar "caseAltMark")) (EBlock (DoLet false false (PVar "even") (EApp (EVar "isEven") (EBinOp "-" (EVar "cp") (EApp (EApp (EApp (EApp (EVar "rowField") (EVar "caseRows")) (EVar "caseStride")) (EVar "r")) (ELit (LInt 0)))))) (DoExpr (EIf (EApp (EVar "isLowerKind") (EVar "kind")) (EIf (EVar "even") (EBinOp "+" (EVar "cp") (ELit (LInt 1))) (EVar "cp")) (EIf (EVar "even") (EVar "cp") (EBinOp "-" (EVar "cp") (ELit (LInt 1))))))) (EBinOp "-" (EBinOp "+" (EVar "cp") (EApp (EApp (EApp (EApp (EVar "rowField") (EVar "caseRows")) (EVar "caseStride")) (EVar "r")) (EBinOp "+" (ELit (LInt 2)) (EApp (EVar "kindIndex") (EVar "kind"))))) (EVar "caseBias")))))))))
(DTypeSig false "specialOf" (TyFun (TyCon "CaseKind") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "specialOf" ((PVar "kind") (PVar "cp")) (EIf (EBinOp "||" (EBinOp "<" (EVar "cp") (EVar "specialLo")) (EBinOp ">" (EVar "cp") (EVar "specialHi"))) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1))) (EApp (EVar "specialRowOf") (EBinOp "+" (EBinOp "*" (EVar "cp") (ELit (LInt 4))) (EApp (EVar "kindIndex") (EVar "kind"))))))
(DTypeSig false "specialRowOf" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "specialRowOf" ((PVar "key")) (ELetGroup ((lgb "go" (clause ((PVar "lo") (PVar "hi")) (EIf (EBinOp ">=" (EVar "lo") (EVar "hi")) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1))) (EBlock (DoLet false false (PVar "mid") (EBinOp "/" (EBinOp "+" (EVar "lo") (EVar "hi")) (ELit (LInt 2)))) (DoLet false false (PVar "k") (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "*" (EVar "mid") (EVar "specialStride"))) (EVar "specialRows")))) (DoExpr (EIf (EBinOp "<" (EVar "key") (EVar "k")) (EApp (EApp (EVar "go") (EVar "lo")) (EVar "mid")) (EIf (EBinOp ">" (EVar "key") (EVar "k")) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "mid") (ELit (LInt 1)))) (EVar "hi")) (EVar "mid"))))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EBinOp "/" (EApp (EVar "arrayLength") (EVar "specialRows")) (EVar "specialStride")))))
(DTypeSig false "propOf" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "propOf" ((PVar "cp")) (ELetGroup ((lgb "go" (clause ((PVar "lo") (PVar "hi")) (EIf (EBinOp ">=" (EVar "lo") (EVar "hi")) (ELit (LInt 0)) (EBlock (DoLet false false (PVar "mid") (EBinOp "/" (EBinOp "+" (EVar "lo") (EVar "hi")) (ELit (LInt 2)))) (DoLet false false (PVar "base") (EBinOp "*" (EVar "mid") (EVar "propStride"))) (DoExpr (EIf (EBinOp "<" (EVar "cp") (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "base")) (EVar "propRows")))) (EApp (EApp (EVar "go") (EVar "lo")) (EVar "mid")) (EIf (EBinOp ">" (EVar "cp") (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "base") (ELit (LInt 1)))) (EVar "propRows")))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "mid") (ELit (LInt 1)))) (EVar "hi")) (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "base") (ELit (LInt 2)))) (EVar "propRows"))))))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EBinOp "/" (EApp (EVar "arrayLength") (EVar "propRows")) (EVar "propStride")))))
(DTypeSig false "isCased" (TyFun (TyCon "Int") (TyCon "Bool")))
(DFunDef false "isCased" ((PVar "cp")) (EBinOp "==" (EBinOp "%" (EApp (EVar "propOf") (EVar "cp")) (ELit (LInt 2))) (ELit (LInt 1))))
(DTypeSig false "isIgnorable" (TyFun (TyCon "Int") (TyCon "Bool")))
(DFunDef false "isIgnorable" ((PVar "cp")) (EBinOp "==" (EBinOp "%" (EBinOp "/" (EApp (EVar "propOf") (EVar "cp")) (ELit (LInt 2))) (ELit (LInt 2))) (ELit (LInt 1))))
(DTypeSig false "putCode" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Char") (TyFun (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "putCode" ((PVar "out") (PVar "k") (PVar "orig") (PVar "code")) (EBlock (DoExpr (EIf (EBinOp "==" (EVar "code") (EApp (EVar "charCode") (EVar "orig"))) (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "k")) (EVar "orig")) (EVar "out")) (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "k")) (EApp (EApp (EVar "optionOr") (EVar "orig")) (EApp (EVar "charFromCode") (EVar "code")))) (EVar "out")))) (DoExpr (EBinOp "+" (EVar "k") (ELit (LInt 1))))))
(DTypeSig false "putMapped" (TyFun (TyCon "CaseWalk") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "putMapped" ((PVar "w") (PVar "i") (PVar "k")) (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EFieldAccess (EVar "w") "chars"))) (DoLet false false (PVar "cp") (EApp (EVar "charCode") (EVar "c"))) (DoExpr (EIf (EBinOp "<" (EVar "cp") (EVar "asciiLimit")) (EApp (EApp (EApp (EApp (EVar "putCode") (EFieldAccess (EVar "w") "out")) (EVar "k")) (EVar "c")) (EApp (EApp (EVar "asciiMap") (EFieldAccess (EVar "w") "kind")) (EVar "cp"))) (EIf (EBinOp "&&" (EApp (EVar "isLowerKind") (EFieldAccess (EVar "w") "kind")) (EBinOp "==" (EVar "cp") (EVar "sigmaCapital"))) (EApp (EApp (EApp (EApp (EVar "putCode") (EFieldAccess (EVar "w") "out")) (EVar "k")) (EVar "c")) (EIf (EApp (EApp (EVar "finalSigma") (EFieldAccess (EVar "w") "chars")) (EVar "i")) (EVar "sigmaFinal") (EVar "sigmaSmall"))) (EBlock (DoLet false false (PVar "sp") (EApp (EApp (EVar "specialOf") (EFieldAccess (EVar "w") "kind")) (EVar "cp"))) (DoExpr (EIf (EBinOp ">=" (EVar "sp") (ELit (LInt 0))) (EApp (EApp (EApp (EApp (EVar "putSpecial") (EFieldAccess (EVar "w") "out")) (EVar "k")) (EVar "c")) (EBinOp "*" (EVar "sp") (EVar "specialStride"))) (EApp (EApp (EApp (EApp (EVar "putCode") (EFieldAccess (EVar "w") "out")) (EVar "k")) (EVar "c")) (EApp (EApp (EVar "simpleMap") (EFieldAccess (EVar "w") "kind")) (EVar "cp")))))))))))
(DTypeSig false "isLowerKind" (TyFun (TyCon "CaseKind") (TyCon "Bool")))
(DFunDef false "isLowerKind" ((PCon "Lower")) (EVar "True"))
(DFunDef false "isLowerKind" (PWild) (EVar "False"))
(DTypeSig false "asciiMap" (TyFun (TyCon "CaseKind") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "asciiMap" ((PVar "kind") (PVar "cp")) (EIf (EApp (EVar "isLowerKind") (EVar "kind")) (EApp (EVar "asciiLowerCode") (EVar "cp")) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "cp") (ELit (LInt 97))) (EBinOp "<=" (EVar "cp") (ELit (LInt 122)))) (EBinOp "-" (EVar "cp") (ELit (LInt 32))) (EVar "cp"))))
(DTypeSig false "putSpecial" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Char") (TyFun (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "putSpecial" ((PVar "out") (PVar "k") (PVar "orig") (PVar "base")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "base") (ELit (LInt 1)))) (EVar "specialRows")))) (DoLet false false (PVar "k1") (EApp (EApp (EApp (EApp (EVar "putCode") (EVar "out")) (EVar "k")) (EVar "orig")) (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "base") (ELit (LInt 2)))) (EVar "specialRows"))))) (DoExpr (EIf (EBinOp "<" (EVar "n") (ELit (LInt 2))) (EVar "k1") (EBlock (DoLet false false (PVar "k2") (EApp (EApp (EApp (EApp (EVar "putCode") (EVar "out")) (EVar "k1")) (EVar "orig")) (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "base") (ELit (LInt 3)))) (EVar "specialRows"))))) (DoExpr (EIf (EBinOp "<" (EVar "n") (ELit (LInt 3))) (EVar "k2") (EApp (EApp (EApp (EApp (EVar "putCode") (EVar "out")) (EVar "k2")) (EVar "orig")) (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "base") (ELit (LInt 4)))) (EVar "specialRows")))))))))))
(DTypeSig false "finalSigma" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "finalSigma" ((PVar "chars") (PVar "i")) (EBinOp "&&" (EApp (EApp (EApp (EVar "casedFrom") (EVar "chars")) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "not") (EApp (EApp (EApp (EVar "casedFrom") (EVar "chars")) (ELit (LInt 1))) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))))
(DTypeSig false "casedFrom" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "casedFrom" ((PVar "chars") (PVar "step") (PVar "first")) (ELetGroup ((lgb "n" (clause () (EApp (EVar "arrayLength") (EVar "chars")))) (lgb "go" (clause ((PVar "j")) (EIf (EBinOp "||" (EBinOp "<" (EVar "j") (ELit (LInt 0))) (EBinOp ">=" (EVar "j") (EVar "n"))) (EVar "False") (EBlock (DoLet false false (PVar "stop") (EApp (EApp (EMethodRef "max") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (EApp (EApp (EMethodRef "min") (EVar "n")) (EBinOp "+" (EVar "j") (EBinOp "*" (EVar "step") (EVar "caseChunk")))))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "scanCased") (EVar "chars")) (EVar "step")) (EVar "j")) (EVar "stop")) (arm (PCon "ScanCased") () (EVar "True")) (arm (PCon "ScanNotCased") () (EVar "False")) (arm (PCon "ScanUndecided") () (EApp (EVar "go") (EVar "stop")))))))))) (EApp (EVar "go") (EVar "first"))))
(DTypeSig false "scanCased" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Scan"))))))
(DFunDef false "scanCased" ((PVar "chars") (PVar "step") (PVar "first") (PVar "stop")) (ELetGroup ((lgb "go" (clause ((PVar "j")) (EIf (EBinOp "==" (EVar "j") (EVar "stop")) (EVar "ScanUndecided") (EBlock (DoLet false false (PVar "cp") (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "j")) (EVar "chars")))) (DoExpr (EIf (EApp (EVar "isIgnorable") (EVar "cp")) (EApp (EVar "go") (EBinOp "+" (EVar "j") (EVar "step"))) (EIf (EApp (EVar "isCased") (EVar "cp")) (EVar "ScanCased") (EVar "ScanNotCased"))))))))) (EApp (EVar "go") (EVar "first"))))
(DTypeSig false "mapAll" (TyFun (TyCon "CaseKind") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "mapAll" ((PVar "kind") (PVar "s")) (EBlock (DoLet false false (PVar "chars") (EApp (EVar "stringToChars") (EVar "s"))) (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "chars"))) (DoLet false false (PVar "out") (EApp (EApp (EVar "arrayMake") (EBinOp "*" (EVar "n") (ELit (LInt 3)))) (ELit (LChar " ")))) (DoLet false false (PVar "k") (EApp (EApp (EVar "fillChunks") (ERecordCreate "CaseWalk" ((fa "kind" (EVar "kind")) (fa "chars" (EVar "chars")) (fa "out" (EVar "out"))))) (EVar "n"))) (DoLet false false (PVar "res") (EApp (EApp (EVar "arrayMake") (EVar "k")) (ELit (LChar " ")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "arrayBlit") (EVar "out")) (ELit (LInt 0))) (EVar "res")) (ELit (LInt 0))) (EVar "k"))) (DoExpr (EApp (EVar "stringFromChars") (EVar "res")))))
(DTypeSig false "fillChunks" (TyFun (TyCon "CaseWalk") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "fillChunks" ((PVar "w") (PVar "n")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "k")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "k") (EBlock (DoLet false false (PVar "end") (EApp (EApp (EMethodRef "min") (EBinOp "+" (EVar "i") (EVar "caseChunk"))) (EVar "n"))) (DoExpr (EApp (EApp (EVar "go") (EVar "end")) (EApp (EApp (EApp (EApp (EVar "fillFrom") (EVar "w")) (EVar "end")) (EVar "i")) (EVar "k"))))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (ELit (LInt 0)))))
(DTypeSig false "fillFrom" (TyFun (TyCon "CaseWalk") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "fillFrom" ((PVar "w") (PVar "end") (PVar "i0") (PVar "k0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "k")) (EIf (EBinOp ">=" (EVar "i") (EVar "end")) (EVar "k") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EApp (EApp (EVar "putMapped") (EVar "w")) (EVar "i")) (EVar "k"))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "k0"))))
(DTypeSig false "isAsciiText" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isAsciiText" ((PVar "s")) (EBinOp "==" (EApp (EVar "stringByteLength") (EVar "s")) (EApp (EVar "stringLength") (EVar "s"))))
(DTypeSig false "caseBias" (TyCon "Int"))
(DFunDef false "caseBias" () (ELit (LInt 524288)))
(DTypeSig false "caseAltMark" (TyCon "Int"))
(DFunDef false "caseAltMark" () (ELit (LInt 1048575)))
(DTypeSig false "specialLo" (TyCon "Int"))
(DFunDef false "specialLo" () (ELit (LInt 223)))
(DTypeSig false "specialHi" (TyCon "Int"))
(DFunDef false "specialHi" () (ELit (LInt 64279)))
(DTypeSig false "caseRows" (TyApp (TyCon "Array") (TyCon "Char")))
(DFunDef false "caseRows" () (EApp (EVar "stringToChars") (ELit (LString "AZ򀀀򀀠򀀀az񿿠򀀀񿿠µµ򀋧򀀀򀋧ÀÖ򀀀򀀠򀀀ØÞ򀀀򀀠򀀀àö񿿠򀀀񿿠øþ񿿠򀀀񿿠ÿÿ򀁹򀀀򀁹Āį󿿿򀀀򀀀İİ򀀀񿼹򀀀ıı񿼘򀀀񿼘Ĳķ󿿿򀀀򀀀Ĺň󿿿򀀀򀀀Ŋŷ󿿿򀀀򀀀ŸŸ򀀀񿾇򀀀Źž󿿿򀀀򀀀ſſ񿻔򀀀񿻔ƀƀ򀃃򀀀򀃃ƁƁ򀀀򀃒򀀀Ƃƅ󿿿򀀀򀀀ƆƆ򀀀򀃎򀀀Ƈƈ󿿿򀀀򀀀ƉƊ򀀀򀃍򀀀Ƌƌ󿿿򀀀򀀀ƎƎ򀀀򀁏򀀀ƏƏ򀀀򀃊򀀀ƐƐ򀀀򀃋򀀀Ƒƒ󿿿򀀀򀀀ƓƓ򀀀򀃍򀀀ƔƔ򀀀򀃏򀀀ƕƕ򀁡򀀀򀁡ƖƖ򀀀򀃓򀀀ƗƗ򀀀򀃑򀀀Ƙƙ󿿿򀀀򀀀ƚƚ򀂣򀀀򀂣ƛƛ򊙁򀀀򊙁ƜƜ򀀀򀃓򀀀ƝƝ򀀀򀃕򀀀ƞƞ򀂂򀀀򀂂ƟƟ򀀀򀃖򀀀Ơƥ󿿿򀀀򀀀ƦƦ򀀀򀃚򀀀Ƨƨ󿿿򀀀򀀀ƩƩ򀀀򀃚򀀀Ƭƭ󿿿򀀀򀀀ƮƮ򀀀򀃚򀀀Ưư󿿿򀀀򀀀ƱƲ򀀀򀃙򀀀Ƴƶ󿿿򀀀򀀀ƷƷ򀀀򀃛򀀀Ƹƹ󿿿򀀀򀀀Ƽƽ󿿿򀀀򀀀ƿƿ򀀸򀀀򀀸ǄǄ򀀀򀀂򀀁ǅǅ񿿿򀀁򀀀ǆǆ񿿾򀀀񿿿ǇǇ򀀀򀀂򀀁ǈǈ񿿿򀀁򀀀ǉǉ񿿾򀀀񿿿ǊǊ򀀀򀀂򀀁ǋǋ񿿿򀀁򀀀ǌǌ񿿾򀀀񿿿Ǎǜ󿿿򀀀򀀀ǝǝ񿾱򀀀񿾱Ǟǯ󿿿򀀀򀀀ǱǱ򀀀򀀂򀀁ǲǲ񿿿򀀁򀀀ǳǳ񿿾򀀀񿿿Ǵǵ󿿿򀀀򀀀ǶǶ򀀀񿾟򀀀ǷǷ򀀀񿿈򀀀Ǹȟ󿿿򀀀򀀀ȠȠ򀀀񿽾򀀀Ȣȳ󿿿򀀀򀀀ȺȺ򀀀򂨫򀀀Ȼȼ󿿿򀀀򀀀ȽȽ򀀀񿽝򀀀ȾȾ򀀀򂨨򀀀ȿɀ򂨿򀀀򂨿Ɂɂ󿿿򀀀򀀀ɃɃ򀀀񿼽򀀀ɄɄ򀀀򀁅򀀀ɅɅ򀀀򀁇򀀀Ɇɏ󿿿򀀀򀀀ɐɐ򂨟򀀀򂨟ɑɑ򂨜򀀀򂨜ɒɒ򂨞򀀀򂨞ɓɓ񿼮򀀀񿼮ɔɔ񿼲򀀀񿼲ɖɗ񿼳򀀀񿼳əə񿼶򀀀񿼶ɛɛ񿼵򀀀񿼵ɜɜ򊕏򀀀򊕏ɠɠ񿼳򀀀񿼳ɡɡ򊕋򀀀򊕋ɣɣ񿼱򀀀񿼱ɤɤ򊕧򀀀򊕧ɥɥ򊔨򀀀򊔨ɦɦ򊕄򀀀򊕄ɨɨ񿼯򀀀񿼯ɩɩ񿼭򀀀񿼭ɪɪ򊕄򀀀򊕄ɫɫ򂧷򀀀򂧷ɬɬ򊕁򀀀򊕁ɯɯ񿼭򀀀񿼭ɱɱ򂧽򀀀򂧽ɲɲ񿼫򀀀񿼫ɵɵ񿼪򀀀񿼪ɽɽ򂧧򀀀򂧧ʀʀ񿼦򀀀񿼦ʂʂ򊕃򀀀򊕃ʃʃ񿼦򀀀񿼦ʇʇ򊔪򀀀򊔪ʈʈ񿼦򀀀񿼦ʉʉ񿾻򀀀񿾻ʊʋ񿼧򀀀񿼧ʌʌ񿾹򀀀񿾹ʒʒ񿼥򀀀񿼥ʝʝ򊔕򀀀򊔕ʞʞ򊔒򀀀򊔒ͅͅ򀁔򀀀򀁔Ͱͳ󿿿򀀀򀀀Ͷͷ󿿿򀀀򀀀ͻͽ򀂂򀀀򀂂ͿͿ򀀀򀁴򀀀ΆΆ򀀀򀀦򀀀ΈΊ򀀀򀀥򀀀ΌΌ򀀀򀁀򀀀ΎΏ򀀀򀀿򀀀ΑΡ򀀀򀀠򀀀ΣΫ򀀀򀀠򀀀άά񿿚򀀀񿿚έί񿿛򀀀񿿛αρ񿿠򀀀񿿠ςς񿿡򀀀񿿡σϋ񿿠򀀀񿿠όό񿿀򀀀񿿀ύώ񿿁򀀀񿿁ϏϏ򀀀򀀈򀀀ϐϐ񿿂򀀀񿿂ϑϑ񿿇򀀀񿿇ϕϕ񿿑򀀀񿿑ϖϖ񿿊򀀀񿿊ϗϗ񿿸򀀀񿿸Ϙϯ󿿿򀀀򀀀ϰϰ񿾪򀀀񿾪ϱϱ񿾰򀀀񿾰ϲϲ򀀇򀀀򀀇ϳϳ񿾌򀀀񿾌ϴϴ򀀀񿿄򀀀ϵϵ񿾠򀀀񿾠Ϸϸ󿿿򀀀򀀀ϹϹ򀀀񿿹򀀀Ϻϻ󿿿򀀀򀀀ϽϿ򀀀񿽾򀀀ЀЏ򀀀򀁐򀀀АЯ򀀀򀀠򀀀ая񿿠򀀀񿿠ѐџ񿾰򀀀񿾰Ѡҁ󿿿򀀀򀀀Ҋҿ󿿿򀀀򀀀ӀӀ򀀀򀀏򀀀Ӂӎ󿿿򀀀򀀀ӏӏ񿿱򀀀񿿱Ӑԯ󿿿򀀀򀀀ԱՖ򀀀򀀰򀀀աֆ񿿐򀀀񿿐ႠჅ򀀀򁱠򀀀ჇჇ򀀀򁱠򀀀ჍჍ򀀀򁱠򀀀აჺ򀯀򀀀򀀀ჽჿ򀯀򀀀򀀀ᎠᏯ򀀀򉟐򀀀ᏰᏵ򀀀򀀈򀀀ᏸᏽ񿿸򀀀񿿸ᲀᲀ񾞒򀀀񾞒ᲁᲁ񾞓򀀀񾞓ᲂᲂ񾞜򀀀񾞜ᲃᲄ񾞞򀀀񾞞ᲅᲅ񾞝򀀀񾞝ᲆᲆ񾞤򀀀񾞤ᲇᲇ񾟛򀀀񾟛ᲈᲈ򈧂򀀀򈧂Ᲊᲊ󿿿򀀀򀀀ᲐᲺ򀀀񿑀򀀀ᲽᲿ򀀀񿑀򀀀ᵹᵹ򈨄򀀀򈨄ᵽᵽ򀻦򀀀򀻦ᶎᶎ򈨸򀀀򈨸Ḁẕ󿿿򀀀򀀀ẛẛ񿿅򀀀񿿅ẞẞ򀀀񾉁򀀀Ạỿ󿿿򀀀򀀀ἀἇ򀀈򀀀򀀈ἈἏ򀀀񿿸򀀀ἐἕ򀀈򀀀򀀈ἘἝ򀀀񿿸򀀀ἠἧ򀀈򀀀򀀈ἨἯ򀀀񿿸򀀀ἰἷ򀀈򀀀򀀈ἸἿ򀀀񿿸򀀀ὀὅ򀀈򀀀򀀈ὈὍ򀀀񿿸򀀀ὑὑ򀀈򀀀򀀈ὓὓ򀀈򀀀򀀈ὕὕ򀀈򀀀򀀈ὗὗ򀀈򀀀򀀈ὙὙ򀀀񿿸򀀀ὛὛ򀀀񿿸򀀀ὝὝ򀀀񿿸򀀀ὟὟ򀀀񿿸򀀀ὠὧ򀀈򀀀򀀈ὨὯ򀀀񿿸򀀀ὰά򀁊򀀀򀁊ὲή򀁖򀀀򀁖ὶί򀁤򀀀򀁤ὸό򀂀򀀀򀂀ὺύ򀁰򀀀򀁰ὼώ򀁾򀀀򀁾ᾀᾇ򀀈򀀀򀀈ᾈᾏ򀀀񿿸򀀀ᾐᾗ򀀈򀀀򀀈ᾘᾟ򀀀񿿸򀀀ᾠᾧ򀀈򀀀򀀈ᾨᾯ򀀀񿿸򀀀ᾰᾱ򀀈򀀀򀀈ᾳᾳ򀀉򀀀򀀉ᾸᾹ򀀀񿿸򀀀ᾺΆ򀀀񿾶򀀀ᾼᾼ򀀀񿿷򀀀ιι񾏛򀀀񾏛ῃῃ򀀉򀀀򀀉ῈΉ򀀀񿾪򀀀ῌῌ򀀀񿿷򀀀ῐῑ򀀈򀀀򀀈ῘῙ򀀀񿿸򀀀ῚΊ򀀀񿾜򀀀ῠῡ򀀈򀀀򀀈ῥῥ򀀇򀀀򀀇ῨῩ򀀀񿿸򀀀ῪΎ򀀀񿾐򀀀ῬῬ򀀀񿿹򀀀ῳῳ򀀉򀀀򀀉ῸΌ򀀀񿾀򀀀ῺΏ򀀀񿾂򀀀ῼῼ򀀀񿿷򀀀ΩΩ򀀀񾊣򀀀KK򀀀񽽁򀀀ÅÅ򀀀񽾺򀀀ℲℲ򀀀򀀜򀀀ⅎⅎ񿿤򀀀񿿤ⅠⅯ򀀀򀀐򀀀ⅰⅿ񿿰򀀀񿿰Ↄↄ󿿿򀀀򀀀ⒶⓏ򀀀򀀚򀀀ⓐⓩ񿿦򀀀񿿦ⰀⰯ򀀀򀀰򀀀ⰰⱟ񿿐򀀀񿿐Ⱡⱡ󿿿򀀀򀀀ⱢⱢ򀀀񽘉򀀀ⱣⱣ򀀀񿄚򀀀ⱤⱤ򀀀񽘙򀀀ⱥⱥ񽗕򀀀񽗕ⱦⱦ񽗘򀀀񽗘Ⱨⱬ󿿿򀀀򀀀ⱭⱭ򀀀񽗤򀀀ⱮⱮ򀀀񽘃򀀀ⱯⱯ򀀀񽗡򀀀ⱰⱰ򀀀񽗢򀀀Ⱳⱳ󿿿򀀀򀀀Ⱶⱶ󿿿򀀀򀀀ⱾⱿ򀀀񽗁򀀀Ⲁⳣ󿿿򀀀򀀀Ⳬⳮ󿿿򀀀򀀀Ⳳⳳ󿿿򀀀򀀀ⴀⴥ񾎠򀀀񾎠ⴧⴧ񾎠򀀀񾎠ⴭⴭ񾎠򀀀񾎠Ꙁꙭ󿿿򀀀򀀀Ꚁꚛ󿿿򀀀򀀀Ꜣꜯ󿿿򀀀򀀀Ꜳꝯ󿿿򀀀򀀀Ꝺꝼ󿿿򀀀򀀀ꝽꝽ򀀀񷗼򀀀Ꝿꞇ󿿿򀀀򀀀Ꞌꞌ󿿿򀀀򀀀ꞍꞍ򀀀񵫘򀀀Ꞑꞓ󿿿򀀀򀀀ꞔꞔ򀀰򀀀򀀰Ꞗꞩ󿿿򀀀򀀀ꞪꞪ򀀀񵪼򀀀ꞫꞫ򀀀񵪱򀀀ꞬꞬ򀀀񵪵򀀀ꞭꞭ򀀀񵪿򀀀ꞮꞮ򀀀񵪼򀀀ꞰꞰ򀀀񵫮򀀀ꞱꞱ򀀀񵫖򀀀ꞲꞲ򀀀񵫫򀀀ꞳꞳ򀀀򀎠򀀀Ꞵꟃ󿿿򀀀򀀀ꟄꟄ򀀀񿿐򀀀ꟅꟅ򀀀񵪽򀀀ꟆꟆ򀀀񷗈򀀀Ꟈꟊ󿿿򀀀򀀀ꟋꟋ򀀀񵪙򀀀Ꟍꟛ󿿿򀀀򀀀ꟜꟜ򀀀񵦿򀀀Ꟶꟶ󿿿򀀀򀀀ꭓꭓ񿱠򀀀񿱠ꭰꮿ񶠰򀀀񶠰ＡＺ򀀀򀀠򀀀ａｚ񿿠򀀀񿿠𐐀𐐧򀀀򀀨򀀀𐐨𐑏񿿘򀀀񿿘𐒰𐓓򀀀򀀨򀀀𐓘𐓻񿿘򀀀񿿘𐕰𐕺򀀀򀀧򀀀𐕼𐖊򀀀򀀧򀀀𐖌𐖒򀀀򀀧򀀀𐖔𐖕򀀀򀀧򀀀𐖗𐖡񿿙򀀀񿿙𐖣𐖱񿿙򀀀񿿙𐖳𐖹񿿙򀀀񿿙𐖻𐖼񿿙򀀀񿿙𐲀𐲲򀀀򀁀򀀀𐳀𐳲񿿀򀀀񿿀𐵐𐵥򀀀򀀠򀀀𐵰𐶅񿿠򀀀񿿠𑢠𑢿򀀀򀀠򀀀𑣀𑣟񿿠򀀀񿿠𖹀𖹟򀀀򀀠򀀀𖹠𖹿񿿠򀀀񿿠𖺠𖺸򀀀򀀛򀀀𖺻𖻓񿿥򀀀񿿥𞤀𞤡򀀀򀀢򀀀𞤢𞥃񿿞򀀀񿿞"))))
(DTypeSig false "specialRows" (TyApp (TyCon "Array") (TyCon "Char")))
(DFunDef false "specialRows" () (EApp (EVar "stringToChars") (ELit (LString "ͼ\u{02}SS󿿿;\u{02}Ss󿿿Ӂ\u{02}i̇󿿿Ԥ\u{02}ʼN󿿿Ԧ\u{02}ʼN󿿿߀\u{02}J̌󿿿߂\u{02}J̌󿿿เ\u{03}Ϊ́โ\u{03}Ϊ́ເ\u{03}Ϋ́ໂ\u{03}Ϋ́ᘜ\u{02}ԵՒ󿿿ᘞ\u{02}Եւ󿿿穘\u{02}H̱󿿿穚\u{02}H̱󿿿穜\u{02}T̈󿿿穞\u{02}T̈󿿿穠\u{02}W̊󿿿穢\u{02}W̊󿿿穤\u{02}Y̊󿿿穦\u{02}Y̊󿿿穨\u{02}Aʾ󿿿穪\u{02}Aʾ󿿿絀\u{02}Υ̓󿿿終\u{02}Υ̓󿿿絈\u{03}Υ̓̀絊\u{03}Υ̓̀結\u{03}Υ̓́絒\u{03}Υ̓́絘\u{03}Υ̓͂絚\u{03}Υ̓͂縀\u{02}ἈΙ󿿿縄\u{02}ἉΙ󿿿縈\u{02}ἊΙ󿿿縌\u{02}ἋΙ󿿿縐\u{02}ἌΙ󿿿縔\u{02}ἍΙ󿿿縘\u{02}ἎΙ󿿿縜\u{02}ἏΙ󿿿縠\u{02}ἈΙ󿿿縤\u{02}ἉΙ󿿿縨\u{02}ἊΙ󿿿縬\u{02}ἋΙ󿿿縰\u{02}ἌΙ󿿿縴\u{02}ἍΙ󿿿縸\u{02}ἎΙ󿿿縼\u{02}ἏΙ󿿿繀\u{02}ἨΙ󿿿繄\u{02}ἩΙ󿿿繈\u{02}ἪΙ󿿿繌\u{02}ἫΙ󿿿繐\u{02}ἬΙ󿿿織\u{02}ἭΙ󿿿繘\u{02}ἮΙ󿿿繜\u{02}ἯΙ󿿿繠\u{02}ἨΙ󿿿繤\u{02}ἩΙ󿿿繨\u{02}ἪΙ󿿿繬\u{02}ἫΙ󿿿繰\u{02}ἬΙ󿿿繴\u{02}ἭΙ󿿿繸\u{02}ἮΙ󿿿繼\u{02}ἯΙ󿿿纀\u{02}ὨΙ󿿿纄\u{02}ὩΙ󿿿纈\u{02}ὪΙ󿿿續\u{02}ὫΙ󿿿纐\u{02}ὬΙ󿿿纔\u{02}ὭΙ󿿿纘\u{02}ὮΙ󿿿纜\u{02}ὯΙ󿿿纠\u{02}ὨΙ󿿿纤\u{02}ὩΙ󿿿纨\u{02}ὪΙ󿿿纬\u{02}ὫΙ󿿿纰\u{02}ὬΙ󿿿纴\u{02}ὭΙ󿿿纸\u{02}ὮΙ󿿿纼\u{02}ὯΙ󿿿终\u{02}ᾺΙ󿿿绊\u{02}Ὰͅ󿿿绌\u{02}ΑΙ󿿿绐\u{02}ΆΙ󿿿绒\u{02}Άͅ󿿿绘\u{02}Α͂󿿿绚\u{02}Α͂󿿿络\u{03}Α͂Ι绞\u{03}ᾼ͂绰\u{02}ΑΙ󿿿缈\u{02}ῊΙ󿿿缊\u{02}Ὴͅ󿿿缌\u{02}ΗΙ󿿿缐\u{02}ΉΙ󿿿缒\u{02}Ήͅ󿿿缘\u{02}Η͂󿿿缚\u{02}Η͂󿿿缜\u{03}Η͂Ι缞\u{03}ῌ͂缰\u{02}ΗΙ󿿿罈\u{03}Ϊ̀罊\u{03}Ϊ̀罌\u{03}Ϊ́罎\u{03}Ϊ́罘\u{02}Ι͂󿿿罚\u{02}Ι͂󿿿罜\u{03}Ϊ͂罞\u{03}Ϊ͂羈\u{03}Ϋ̀羊\u{03}Ϋ̀羌\u{03}Ϋ́美\u{03}Ϋ́羐\u{02}Ρ̓󿿿羒\u{02}Ρ̓󿿿羘\u{02}Υ͂󿿿羚\u{02}Υ͂󿿿羜\u{03}Ϋ͂羞\u{03}Ϋ͂翈\u{02}ῺΙ󿿿翊\u{02}Ὼͅ󿿿翌\u{02}ΩΙ󿿿翐\u{02}ΏΙ󿿿習\u{02}Ώͅ󿿿翘\u{02}Ω͂󿿿翚\u{02}Ω͂󿿿翜\u{03}Ω͂Ι翞\u{03}ῼ͂翰\u{02}ΩΙ󿿿𾰀\u{02}FF󿿿𾰂\u{02}Ff󿿿𾰄\u{02}FI󿿿𾰆\u{02}Fi󿿿𾰈\u{02}FL󿿿𾰊\u{02}Fl󿿿𾰌\u{03}FFI𾰎\u{03}Ffi𾰐\u{03}FFL𾰒\u{03}Ffl𾰔\u{02}ST󿿿𾰖\u{02}St󿿿𾰘\u{02}ST󿿿𾰚\u{02}St󿿿𾱌\u{02}ՄՆ󿿿𾱎\u{02}Մն󿿿𾱐\u{02}ՄԵ󿿿𾱒\u{02}Մե󿿿𾱔\u{02}ՄԻ󿿿𾱖\u{02}Մի󿿿𾱘\u{02}ՎՆ󿿿𾱚\u{02}Վն󿿿𾱜\u{02}ՄԽ󿿿𾱞\u{02}Մխ󿿿"))))
(DTypeSig false "propRows" (TyApp (TyCon "Array") (TyCon "Char")))
(DFunDef false "propRows" () (EApp (EVar "stringToChars") (ELit (LString "''\u{02}..\u{02}::\u{02}AZ\u{01}^^\u{02}``\u{02}az\u{01}¨¨\u{02}ªª\u{01}­­\u{02}¯¯\u{02}´´\u{02}µµ\u{01}·¸\u{02}ºº\u{01}ÀÖ\u{01}Øö\u{01}øƺ\u{01}Ƽƿ\u{01}Ǆʓ\u{01}ʖʯ\u{01}ʰʸ\u{03}ʹʿ\u{02}ˀˁ\u{03}˂˟\u{02}ˠˤ\u{03}˥̈́\u{02}ͅͅ\u{03}͆ͯ\u{02}Ͱͳ\u{01}ʹ͵\u{02}Ͷͷ\u{01}ͺͺ\u{03}ͻͽ\u{01}ͿͿ\u{01}΄΅\u{02}ΆΆ\u{01}··\u{02}ΈΊ\u{01}ΌΌ\u{01}ΎΡ\u{01}Σϵ\u{01}Ϸҁ\u{01}҃҉\u{02}Ҋԯ\u{01}ԱՖ\u{01}ՙՙ\u{02}՟՟\u{02}ՠֈ\u{01}ֽ֑\u{02}ֿֿ\u{02}ׁׂ\u{02}ׅׄ\u{02}ׇׇ\u{02}״״\u{02}؀؅\u{02}ؚؐ\u{02}؜؜\u{02}ــ\u{02}ًٟ\u{02}ٰٰ\u{02}ۖ۝\u{02}۟ۨ\u{02}۪ۭ\u{02}܏܏\u{02}ܑܑ\u{02}ܰ݊\u{02}ަް\u{02}߫ߵ\u{02}ߺߺ\u{02}߽߽\u{02}ࠖ࠭\u{02}࡙࡛\u{02}࢈࢈\u{02}࢐࢑\u{02}ࢗ࢟\u{02}ࣉं\u{02}ऺऺ\u{02}़़\u{02}ुै\u{02}््\u{02}॑ॗ\u{02}ॢॣ\u{02}ॱॱ\u{02}ঁঁ\u{02}়়\u{02}ুৄ\u{02}্্\u{02}ৢৣ\u{02}৾৾\u{02}ਁਂ\u{02}਼਼\u{02}ੁੂ\u{02}ੇੈ\u{02}ੋ੍\u{02}ੑੑ\u{02}ੰੱ\u{02}ੵੵ\u{02}ઁં\u{02}઼઼\u{02}ુૅ\u{02}ેૈ\u{02}્્\u{02}ૢૣ\u{02}ૺ૿\u{02}ଁଁ\u{02}଼଼\u{02}ିି\u{02}ୁୄ\u{02}୍୍\u{02}୕ୖ\u{02}ୢୣ\u{02}ஂஂ\u{02}ீீ\u{02}்்\u{02}ఀఀ\u{02}ఄఄ\u{02}఼఼\u{02}ాీ\u{02}ెై\u{02}ొ్\u{02}ౕౖ\u{02}ౢౣ\u{02}ಁಁ\u{02}಼಼\u{02}ಿಿ\u{02}ೆೆ\u{02}ೌ್\u{02}ೢೣ\u{02}ഀഁ\u{02}഻഼\u{02}ുൄ\u{02}്്\u{02}ൢൣ\u{02}ඁඁ\u{02}්්\u{02}ිු\u{02}ූූ\u{02}ัั\u{02}ิฺ\u{02}ๆ๎\u{02}ັັ\u{02}ິຼ\u{02}ໆໆ\u{02}່໎\u{02}༘༙\u{02}༵༵\u{02}༷༷\u{02}༹༹\u{02}ཱཾ\u{02}྄ྀ\u{02}྆྇\u{02}ྍྗ\u{02}ྙྼ\u{02}࿆࿆\u{02}ိူ\u{02}ဲ့\u{02}္်\u{02}ွှ\u{02}ၘၙ\u{02}ၞၠ\u{02}ၱၴ\u{02}ႂႂ\u{02}ႅႆ\u{02}ႍႍ\u{02}ႝႝ\u{02}ႠჅ\u{01}ჇჇ\u{01}ჍჍ\u{01}აჺ\u{01}ჼჼ\u{03}ჽჿ\u{01}፝፟\u{02}ᎠᏵ\u{01}ᏸᏽ\u{01}ᜒ᜔\u{02}ᜲᜳ\u{02}ᝒᝓ\u{02}ᝲᝳ\u{02}឴឵\u{02}ិួ\u{02}ំំ\u{02}៉៓\u{02}ៗៗ\u{02}៝៝\u{02}᠋᠏\u{02}ᡃᡃ\u{02}ᢅᢆ\u{02}ᢩᢩ\u{02}ᤠᤢ\u{02}ᤧᤨ\u{02}ᤲᤲ\u{02}᤻᤹\u{02}ᨘᨗ\u{02}ᨛᨛ\u{02}ᩖᩖ\u{02}ᩘᩞ\u{02}᩠᩠\u{02}ᩢᩢ\u{02}ᩥᩬ\u{02}ᩳ᩼\u{02}᩿᩿\u{02}ᪧᪧ\u{02}᪰᫝\u{02}᫠᫫\u{02}ᬀᬃ\u{02}᬴᬴\u{02}ᬶᬺ\u{02}ᬼᬼ\u{02}ᭂᭂ\u{02}᭫᭳\u{02}ᮀᮁ\u{02}ᮢᮥ\u{02}ᮨᮩ\u{02}᮫ᮭ\u{02}᯦᯦\u{02}ᯨᯩ\u{02}ᯭᯭ\u{02}ᯯᯱ\u{02}ᰬᰳ\u{02}ᰶ᰷\u{02}ᱸᱽ\u{02}ᲀᲊ\u{01}ᲐᲺ\u{01}ᲽᲿ\u{01}᳐᳒\u{02}᳔᳠\u{02}᳢᳨\u{02}᳭᳭\u{02}᳴᳴\u{02}᳸᳹\u{02}ᴀᴫ\u{01}ᴬᵪ\u{03}ᵫᵷ\u{01}ᵸᵸ\u{03}ᵹᶚ\u{01}ᶛᶿ\u{03}᷿᷀\u{02}Ḁἕ\u{01}ἘἝ\u{01}ἠὅ\u{01}ὈὍ\u{01}ὐὗ\u{01}ὙὙ\u{01}ὛὛ\u{01}ὝὝ\u{01}Ὗώ\u{01}ᾀᾴ\u{01}ᾶᾼ\u{01}᾽᾽\u{02}ιι\u{01}᾿῁\u{02}ῂῄ\u{01}ῆῌ\u{01}῍῏\u{02}ῐΐ\u{01}ῖΊ\u{01}῝῟\u{02}ῠῬ\u{01}῭`\u{02}ῲῴ\u{01}ῶῼ\u{01}´῾\u{02}​‏\u{02}‘’\u{02}․․\u{02}‧‧\u{02}‪‮\u{02}⁠⁤\u{02}⁦⁯\u{02}ⁱⁱ\u{03}ⁿⁿ\u{03}ₐₜ\u{03}⃐⃰\u{02}ℂℂ\u{01}ℇℇ\u{01}ℊℓ\u{01}ℕℕ\u{01}ℙℝ\u{01}ℤℤ\u{01}ΩΩ\u{01}ℨℨ\u{01}Kℭ\u{01}ℯℴ\u{01}ℹℹ\u{01}ℼℿ\u{01}ⅅⅉ\u{01}ⅎⅎ\u{01}Ⅰⅿ\u{01}Ↄↄ\u{01}Ⓐⓩ\u{01}Ⰰⱻ\u{01}ⱼⱽ\u{03}Ȿⳤ\u{01}Ⳬⳮ\u{01}⳯⳱\u{02}Ⳳⳳ\u{01}ⴀⴥ\u{01}ⴧⴧ\u{01}ⴭⴭ\u{01}ⵯⵯ\u{02}⵿⵿\u{02}ⷠⷿ\u{02}ⸯⸯ\u{02}々々\u{02}〪〭\u{02}〱〵\u{02}〻〻\u{02}゙ゞ\u{02}ーヾ\u{02}ꀕꀕ\u{02}ꓸꓽ\u{02}ꘌꘌ\u{02}Ꙁꙭ\u{01}꙯꙲\u{02}ꙴ꙽\u{02}ꙿꙿ\u{02}Ꚁꚛ\u{01}ꚜꚝ\u{03}ꚞꚟ\u{02}꛰꛱\u{02}꜀꜡\u{02}Ꜣꝯ\u{01}ꝰꝰ\u{03}ꝱꞇ\u{01}ꞈ꞊\u{02}Ꞌꞎ\u{01}ꞐꟜ\u{01}꟱ꟴ\u{03}Ꟶꟶ\u{01}ꟸꟹ\u{03}ꟺꟺ\u{01}ꠂꠂ\u{02}꠆꠆\u{02}ꠋꠋ\u{02}ꠥꠦ\u{02}꠬꠬\u{02}꣄ꣅ\u{02}꣠꣱\u{02}ꣿꣿ\u{02}ꤦ꤭\u{02}ꥇꥑ\u{02}ꦀꦂ\u{02}꦳꦳\u{02}ꦶꦹ\u{02}ꦼꦽ\u{02}ꧏꧏ\u{02}ꧥꧦ\u{02}ꨩꨮ\u{02}ꨱꨲ\u{02}ꨵꨶ\u{02}ꩃꩃ\u{02}ꩌꩌ\u{02}ꩰꩰ\u{02}ꩼꩼ\u{02}ꪰꪰ\u{02}ꪴꪲ\u{02}ꪷꪸ\u{02}ꪾ꪿\u{02}꫁꫁\u{02}ꫝꫝ\u{02}ꫬꫭ\u{02}ꫳꫴ\u{02}꫶꫶\u{02}ꬰꭚ\u{01}꭛꭛\u{02}ꭜꭟ\u{03}ꭠꭨ\u{01}ꭩꭩ\u{03}꭪꭫\u{02}ꭰꮿ\u{01}ꯥꯥ\u{02}ꯨꯨ\u{02}꯭꯭\u{02}ﬀﬆ\u{01}ﬓﬗ\u{01}ﬞﬞ\u{02}﮲﯂\u{02}︀️\u{02}︓︓\u{02}︠︯\u{02}﹒﹒\u{02}﹕﹕\u{02}﻿﻿\u{02}＇＇\u{02}．．\u{02}：：\u{02}ＡＺ\u{01}＾＾\u{02}｀｀\u{02}ａｚ\u{01}ｰｰ\u{02}ﾞﾟ\u{02}￣￣\u{02}￹￻\u{02}𐇽𐇽\u{02}𐋠𐋠\u{02}𐍶𐍺\u{02}𐐀𐑏\u{01}𐒰𐓓\u{01}𐓘𐓻\u{01}𐕰𐕺\u{01}𐕼𐖊\u{01}𐖌𐖒\u{01}𐖔𐖕\u{01}𐖗𐖡\u{01}𐖣𐖱\u{01}𐖳𐖹\u{01}𐖻𐖼\u{01}𐞀𐞀\u{03}𐞁𐞂\u{02}𐞃𐞅\u{03}𐞇𐞰\u{03}𐞲𐞺\u{03}𐨁𐨃\u{02}𐨅𐨆\u{02}𐨌𐨏\u{02}𐨺𐨸\u{02}𐨿𐨿\u{02}𐫦𐫥\u{02}𐲀𐲲\u{01}𐳀𐳲\u{01}𐴤𐴧\u{02}𐵎𐵎\u{02}𐵐𐵥\u{01}𐵩𐵭\u{02}𐵯𐵯\u{02}𐵰𐶅\u{01}𐺫𐺬\u{02}𐻅𐻅\u{02}𐻺𐻿\u{02}𐽆𐽐\u{02}𐾅𐾂\u{02}𑀁𑀁\u{02}𑀸𑁆\u{02}𑁰𑁰\u{02}𑁳𑁴\u{02}𑁿𑂁\u{02}𑂳𑂶\u{02}𑂺𑂹\u{02}𑂽𑂽\u{02}𑃂𑃂\u{02}𑃍𑃍\u{02}𑄀𑄂\u{02}𑄧𑄫\u{02}𑄭𑄴\u{02}𑅳𑅳\u{02}𑆀𑆁\u{02}𑆶𑆾\u{02}𑇉𑇌\u{02}𑇏𑇏\u{02}𑈯𑈱\u{02}𑈴𑈴\u{02}𑈶𑈷\u{02}𑈾𑈾\u{02}𑉁𑉁\u{02}𑋟𑋟\u{02}𑋣𑋪\u{02}𑌀𑌁\u{02}𑌻𑌼\u{02}𑍀𑍀\u{02}𑍦𑍬\u{02}𑍰𑍴\u{02}𑎻𑏀\u{02}𑏎𑏎\u{02}𑏐𑏐\u{02}𑏒𑏒\u{02}𑏡𑏢\u{02}𑐸𑐿\u{02}𑑂𑑄\u{02}𑑆𑑆\u{02}𑑞𑑞\u{02}𑒳𑒸\u{02}𑒺𑒺\u{02}𑒿𑓀\u{02}𑓃𑓂\u{02}𑖲𑖵\u{02}𑖼𑖽\u{02}𑗀𑖿\u{02}𑗜𑗝\u{02}𑘳𑘺\u{02}𑘽𑘽\u{02}𑘿𑙀\u{02}𑚫𑚫\u{02}𑚭𑚭\u{02}𑚰𑚵\u{02}𑚷𑚷\u{02}𑜝𑜝\u{02}𑜟𑜟\u{02}𑜢𑜥\u{02}𑜧𑜫\u{02}𑠯𑠷\u{02}𑠺𑠹\u{02}𑢠𑣟\u{01}𑤻𑤼\u{02}𑤾𑤾\u{02}𑥃𑥃\u{02}𑧔𑧗\u{02}𑧚𑧛\u{02}𑧠𑧠\u{02}𑨁𑨊\u{02}𑨳𑨸\u{02}𑨻𑨾\u{02}𑩇𑩇\u{02}𑩑𑩖\u{02}𑩙𑩛\u{02}𑪊𑪖\u{02}𑪘𑪙\u{02}𑭠𑭠\u{02}𑭢𑭤\u{02}𑭦𑭦\u{02}𑰰𑰶\u{02}𑰸𑰽\u{02}𑰿𑰿\u{02}𑲒𑲧\u{02}𑲪𑲰\u{02}𑲲𑲳\u{02}𑲵𑲶\u{02}𑴱𑴶\u{02}𑴺𑴺\u{02}𑴼𑴽\u{02}𑴿𑵅\u{02}𑵇𑵇\u{02}𑶐𑶑\u{02}𑶕𑶕\u{02}𑶗𑶗\u{02}𑷙𑷙\u{02}𑻳𑻴\u{02}𑼀𑼁\u{02}𑼶𑼺\u{02}𑽀𑽀\u{02}𑽂𑽂\u{02}𑽚𑽚\u{02}𓐰𓑀\u{02}𓑇𓑕\u{02}𖄢\u{02}𖄭𖄯\u{02}𖫰𖫴\u{02}𖬰𖬶\u{02}𖭀𖭃\u{02}𖵀𖵂\u{02}𖵫𖵬\u{02}𖹀𖹿\u{01}𖺠𖺸\u{01}𖺻𖻓\u{01}𖽏𖽏\u{02}𖾏𖾟\u{02}𖿠𖿡\u{02}𖿣𖿤\u{02}𖿲𖿳\u{02}𚿰𚿳\u{02}𚿵𚿻\u{02}𚿽𚿾\u{02}𛲝𛲞\u{02}𛲠𛲣\u{02}𜼀𜼭\u{02}𜼰𜽆\u{02}𝅧𝅩\u{02}𝅳𝆂\u{02}𝆋𝆅\u{02}𝆪𝆭\u{02}𝉂𝉄\u{02}𝐀𝑔\u{01}𝑖𝒜\u{01}𝒞𝒟\u{01}𝒢𝒢\u{01}𝒥𝒦\u{01}𝒩𝒬\u{01}𝒮𝒹\u{01}𝒻𝒻\u{01}𝒽𝓃\u{01}𝓅𝔅\u{01}𝔇𝔊\u{01}𝔍𝔔\u{01}𝔖𝔜\u{01}𝔞𝔹\u{01}𝔻𝔾\u{01}𝕀𝕄\u{01}𝕆𝕆\u{01}𝕊𝕐\u{01}𝕒𝚥\u{01}𝚨𝛀\u{01}𝛂𝛚\u{01}𝛜𝛺\u{01}𝛼𝜔\u{01}𝜖𝜴\u{01}𝜶𝝎\u{01}𝝐𝝮\u{01}𝝰𝞈\u{01}𝞊𝞨\u{01}𝞪𝟂\u{01}𝟄𝟋\u{01}𝨀𝨶\u{02}𝨻𝩬\u{02}𝩵𝩵\u{02}𝪄𝪄\u{02}𝪛𝪟\u{02}𝪡𝪯\u{02}𝼀𝼉\u{01}𝼋𝼞\u{01}𝼥𝼪\u{01}𞀀𞀆\u{02}𞀈𞀘\u{02}𞀛𞀡\u{02}𞀣𞀤\u{02}𞀦𞀪\u{02}𞀰𞁭\u{03}𞂏𞂏\u{02}𞄰𞄽\u{02}𞊮𞊮\u{02}𞋬𞋯\u{02}𞓫𞓯\u{02}𞗯𞗮\u{02}𞛣𞛣\u{02}𞛦𞛦\u{02}𞛮𞛯\u{02}𞛵𞛵\u{02}𞛿𞛿\u{02}𞣐𞣖\u{02}𞤀𞥃\u{01}𞥄𞥋\u{02}🄰🅉\u{01}🅐🅩\u{01}🅰🆉\u{01}🏻🏿\u{02}󠀁󠀁\u{02}󠀠󠁿\u{02}󠄀󠇯\u{02}"))))
