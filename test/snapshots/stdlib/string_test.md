# META
source_lines=2330
stages=DESUGAR,MARK
# SOURCE
-- Tests for the substring search and replace functions in `stdlib/string.mdk`.
--
-- Positions are codepoint indices, so the multibyte cases below are where a
-- byte offset would show.

import string.{
  StrCursor, caseChunk, isSpace, isAlphaAscii, isAlphaNumAscii, isUpperAscii,
  isLowerAscii, isPunctAscii, toChars, byteLength, center, countOccurrences,
  cutBetween, dedent, drop, endsWith, fromChars, groupThousands, indent, repeat,
  replaceOnce, indexOf, indexOfFrom, indicesOf, join, lastIndexOf, lines,
  padLeft, padRight, replaceFirst, replaceAll, reverse, nextChar, sliceBetween,
  startCursor, split, splitAt, splitOnce, toSeq, startsWith, stripCR,
  stripPrefix, stripSuffix, take, toInt, toLower, toUpper, toFixed,
  toSignificant, toLowerAscii, toUpperAscii, trim, trimAscii, trimLeft,
  trimRight, unlines, unwords, words, equalsIgnoreCaseAscii, fromIntRadix,
  toIntRadix, capitalize
}
import string as S
import list as L
import math.{floorMod}
import seq as Q
import test.{
  expectAll, expectEach, expectEqual, expectFalse, expectNotEqual, expectTrue
}

-- # Fixed cases

test "lastIndexOf finds overlapping occurrences" =
  expectEqual (Some 1) (lastIndexOf "aa" "aaa")

test "lastIndexOf counts codepoints, not bytes" =
  expectEqual (Some 2) (lastIndexOf "é" "éaé")

test "lastIndexOf of an empty needle is the end of the string" =
  expectEqual (Some 5) (lastIndexOf "" "héllo")

test "lastIndexOf of an absent needle is None" =
  expectEqual None (lastIndexOf "z" "hello")

test "countOccurrences does not count overlaps" =
  expectEqual 2 (countOccurrences "aa" "aaaaa")

test "countOccurrences of an absent needle is 0" =
  expectEqual 0 (countOccurrences "z" "hello")

test "replaceAll replaces non-overlapping occurrences left to right" =
  expectEqual "bba" (replaceAll "aa" "b" "aaaaa")

test "replaceAll handles multibyte needles" =
  expectEqual "-a-" (replaceAll "日" "-" "日a日")

test "replaceAll with an absent needle leaves the string alone" =
  expectEqual "hello" (replaceAll "z" "y" "hello")

test "replaceAll can delete" = expectEqual "hllo" (replaceAll "e" "" "hello")

-- # Slicing

test "stringSlice takes the codepoints in a half-open range" =
  expectEqual "cd" (stringSlice 2 4 "abcdef")

test "stringSlice counts codepoints, not bytes" =
  expectEqual "él" (stringSlice 1 3 "héllo")

test "stringSlice of a wide-character tail" =
  expectEqual "本語" (stringSlice 1 3 "日本語")

test "stringSlice clamps both ends to the string" =
  expectEqual "ab" (stringSlice (0 - 2) 2 "abc")

test "stringSlice past the end is empty" =
  expectEqual "" (stringSlice 4 99 "abc")

test "stringSlice with the end before the start is empty" =
  expectEqual "" (stringSlice 2 1 "abc")

test "stringSlice of a multibyte string is right in either walk direction" =
  let s = "aé日😀z"
  expectEqual
    ["a", "é", "日", "😀", "z", "😀", "日", "é", "a"]
    [
      stringSlice 0 1 s,
      stringSlice 1 2 s,
      stringSlice 2 3 s,
      stringSlice 3 4 s,
      stringSlice 4 5 s,
      stringSlice 3 4 s,
      stringSlice 2 3 s,
      stringSlice 1 2 s,
      stringSlice 0 1 s,
    ]

test "stringSlice stays right when two multibyte strings alternate" =
  let s = "éaé日"
  let t = "日éa😀"
  expectEqual
    ["日", "é", "é", "a", "日", "😀"]
    [
      stringSlice 3 4 s,
      stringSlice 1 2 t,
      stringSlice 2 3 s,
      stringSlice 2 3 t,
      stringSlice 0 1 t,
      stringSlice 3 4 t,
    ]

test "stringSlice jumps far in both directions on a multibyte string" =
  let s = "日本語日本語日本語"
  expectEqual
    ["語", "日", "語", "日本語"]
    [stringSlice 8 9 s, stringSlice 0 1 s, stringSlice 5 6 s, stringSlice 6 9 s]

test "stringSlice of the whole cell and of its ends" =
  let s = "aé日😀"
  expectEqual
    [s, "", "", s, "😀", "a"]
    [
      stringSlice 0 4 s,
      stringSlice 4 4 s,
      stringSlice 0 0 s,
      stringSlice 0 99 s,
      stringSlice 3 4 s,
      stringSlice 0 1 s,
    ]

-- # take, drop, splitAt

test "byteLength of the empty string is 0" = expectEqual 0 (byteLength "")

test "byteLength counts UTF-8 bytes, not codepoints" =
  expectEqual 6 (byteLength "héllo")

test "byteLength of a four-byte codepoint is 4" = expectEqual 4 (byteLength "😀")

test "byteLength of ASCII equals its codepoint count" =
  expectEqual 5 (byteLength "hello")

test "byteLength of a string that is a slice of a multibyte cell" =
  expectEqual 3 (byteLength (stringSlice 1 2 "é日本"))

test "take 0 is empty" = expectEqual "" (take 0 "héllo")

test "take a negative count is empty" = expectEqual "" (take (0 - 2) "abc")

test "take past the end is the whole string" = expectEqual "é日" (take 99 "é日")

test "take counts codepoints across multibyte text" =
  expectEqual "aé日" (take 3 "aé日😀")

test "take of an empty string is empty" = expectEqual "" (take 3 "")

test "drop 0 is the whole string" = expectEqual "héllo" (drop 0 "héllo")

test "drop a negative count is the whole string" =
  expectEqual "abc" (drop (0 - 2) "abc")

test "drop past the end is empty" = expectEqual "" (drop 99 "abc")

test "drop counts codepoints across multibyte text" =
  expectEqual "日" (drop 1 "é日")

test "drop of an empty string is empty" = expectEqual "" (drop 3 "")

test "split starts at the first matching codepoint and resumes after the whole separator" = expectAll
  [
    expectEqual ["前🐟", "尾", ""] (split "βα" "前🐟βα尾βα"),
    expectEqual ["", "", "a"] (split "aa" "aaaaa"),
    expectEqual ["前", "後"] (split "\0" "前\0後"),
    expectEqual ["前🐟"] (split "" "前🐟"),
    expectEqual ["前🐟"] (split "β" "前🐟"),
  ]

test "split tells a separator from text that begins like it" = expectAll [
  expectEqual ["è", ""] (split "é" "èé"),
  expectEqual ["a", ""] (split "ab" "aab"),
  expectEqual ["xa"] (split "ab" "xa"),
  expectEqual ["a", "b"] (split "日" "a日b"),
  expectEqual ["", "é", ""] (split "日本" "日本é日本"),
  expectEqual ["日", "本"] (split "é" "日é本"),
]

-- Separators over `linePool`'s characters: one and two codepoints, of one,
-- two and three bytes.
sepPool : List String
sepPool = ["a", "\n", "é", "日", "aa", "a\n", "éa", "日é", "\r日"]

prop "the pieces of a split, joined with the separator, are the string" (ks : List Int) =
  let s = lineSample ks
  all (sep => join sep (split sep s) == s) sepPool

prop "split yields one more piece than there are separators" (ks : List Int) =
  let s = lineSample ks
  all (sep => length (split sep s) == countOccurrences sep s + 1) sepPool

prop "splitOnce gives the first piece of a split and the rest joined back" (ks : List Int) =
  let s = lineSample ks
  all
    (sep => match split sep s
      [_] => splitOnce sep s == None
      first :: rest => splitOnce sep s == Some (first, join sep rest)
      [] => False)
    sepPool

test "splitOnce of an empty separator splits at the start" =
  expectEqual (Some ("", "abc")) (splitOnce "" "abc")

prop "replaceAll is a split joined with the replacement" (ks : List Int) =
  let s = lineSample ks
  all (sep => replaceAll sep "<>" s == join "<>" (split sep s)) sepPool

test "replaceAll keeps the text around a needle that begins twice" =
  expectEqual "aXX a" (replaceAll "ab" "X" "aabab a")

test "splitAt 0 gives an empty head" = expectEqual ("", "日本") (splitAt 0 "日本")

test "splitAt a negative count gives an empty head" =
  expectEqual ("", "ab") (splitAt (0 - 1) "ab")

test "splitAt past the end gives an empty tail" =
  expectEqual ("é日", "") (splitAt 9 "é日")

test "splitAt splits between codepoints of multibyte text" =
  expectEqual ("aé", "日") (splitAt 2 "aé日")

test "splitAt of an empty string is two empty strings" =
  expectEqual ("", "") (splitAt 0 "")

test "splitAt pieces rejoin to the original" =
  let s = "aé日😀z"
  let (h, t) = splitAt 3 s
  expectEqual s (h ++ t)

-- # fromChars

test "fromChars of no characters is empty" = expectEqual "" (fromChars [])

test "fromChars encodes each codepoint once" =
  expectEqual "aé日😀" (fromChars ['a', 'é', '日', '😀'])

test "fromChars counts codepoints, not bytes" =
  expectEqual 4 (stringLength (fromChars ['a', 'é', '日', '😀']))

test "fromChars result slices by codepoint" =
  expectEqual "é日" (stringSlice 1 3 (fromChars ['a', 'é', '日', '😀']))

test "fromChars of only multibyte characters" =
  expectEqual 2 (stringLength (fromChars ['😀', '😀']))

test "padLeft fills on the left and leaves a long string alone" =
  expectEqual ("...ab", "abc") (padLeft 5 '.' "ab", padLeft 2 '.' "abc")

test "padLeft with a width at or below zero is unchanged" =
  expectEqual ("ab", "ab") (padLeft 0 '.' "ab", padLeft (0 - 3) '.' "ab")

test "padLeft of the empty string" = expectEqual "..." (padLeft 3 '.' "")

test "padLeft counts codepoints for a multibyte pad character" =
  expectEqual "日日ab" (padLeft 4 '日' "ab")

test "padRight fills on the right and leaves a long string alone" =
  expectEqual ("ab...", "abc") (padRight 5 '.' "ab", padRight 2 '.' "abc")

test "padRight with a width at or below zero is unchanged" =
  expectEqual "ab" (padRight (0 - 3) '.' "ab")

test "padRight counts codepoints for a multibyte pad character" =
  expectEqual "é→→→" (padRight 4 '→' "é")

test "center puts the odd pad character on the right" =
  expectEqual ".ab.." (center 5 '.' "ab")

test "center splits an even pad evenly" =
  expectEqual ("..ab..", ".ab.") (center 6 '.' "ab", center 4 '.' "ab")

test "center of the empty string" = expectEqual "..." (center 3 '.' "")

test "center with a width at or below the length is unchanged" =
  expectEqual ("abc", "abc") (center 2 '.' "abc", center (0 - 1) '.' "abc")

test "replace of an empty needle is unchanged" =
  expectEqual "hi" (replaceFirst "" "x" "hi")

test "replace of an absent needle is unchanged" =
  expectEqual "hello" (replaceFirst "z" "y" "hello")

test "replace touches only the first occurrence" =
  expectEqual "ba" (replaceFirst "aa" "b" "aaa")

test "replace counts codepoints around a multibyte hit" =
  expectEqual "a-b日" (replaceFirst "日" "-" "a日b日")

test "replace can delete the first occurrence" =
  expectEqual "xy" (replaceFirst "ab" "" "xaby")

test "lines of the empty string is one empty line" = expectEqual [""] (lines "")

test "lines removes one trailing carriage return per line" =
  expectEqual ["a", "b", ""] (lines "a\r\nb\r\n")

test "lines keeps a second carriage return" =
  expectEqual ["a\r", "b"] (lines "a\r\r\nb")

test "lines of a lone carriage return is one empty line" =
  expectEqual [""] (lines "\r")

test "lines does not split on a bare carriage return" =
  expectEqual ["a\rb"] (lines "a\rb")

test "lines of multibyte text with carriage returns" =
  expectEqual ["é", "日"] (lines "é\r\n日\r")

-- The two line-ending characters, with one- and multi-byte text around them.
linePool : Array Char
linePool = toChars "a\n\ré日"

lineSample : List Int -> String
lineSample ks =
  fromChars
    (map (k => arrayGetUnsafe (abs k % arrayLength linePool) linePool) ks)

prop "lines is the newline split, one trailing carriage return off each piece" (ks : List Int) =
  let s = lineSample ks
  lines s == map stripCR (split "\n" s)

test "unlines of no lines is empty" = expectEqual "" (unlines [])

test "unlines ends every line, including empty ones" =
  expectEqual "\n\n" (unlines ["", ""])

test "unlines keeps a carriage return inside a line" =
  expectEqual "a\r\n" (unlines ["a\r"])

-- # Trimming

test "trim removes both ends" = expectEqual "hi" (trim "  hi  ")

test "trimLeft keeps the trailing whitespace" =
  expectEqual "hi  " (trimLeft "  hi  ")

test "trimRight keeps the leading whitespace" =
  expectEqual "  hi" (trimRight "  hi  ")

test "trim of the empty string is empty" =
  expectEqual ("", "", "") (trim "", trimLeft "", trimRight "")

test "trim of all-space is empty" =
  expectEqual ("", "", "") (trim "   \t", trimLeft "   \t", trimRight "   \t")

test "trim of no whitespace is the string" = expectEqual "hi" (trim "hi")

test "trim with only leading space" =
  expectEqual ("a", "a", " a") (trim " a", trimLeft " a", trimRight " a")

test "trim with only trailing space" =
  expectEqual
    ("a", "a \t", "a")
    (trim "a \t", trimLeft "a \t", trimRight "a \t")

test "trim of a multibyte body keeps its codepoints" =
  expectEqual "héllo→" (trim "  héllo→ ")

test "trimRight of a multibyte tail with spaces" =
  expectEqual "日本語" (trimRight "日本語 \n")

test "trimLeft of a multibyte head with spaces" =
  expectEqual "→ x" (trimLeft "\t→ x")

test "trim treats tab, newline, carriage return and vertical tab as space" =
  expectEqual "x" (trim "\r\n\t\u{0b}\u{0c} x \r\n")

test "trim removes a no-break space" = expectEqual "x" (trim " x")

-- `c`, then `x`, then `c`: a code point at both ends with a letter inside.
edged : Int -> Option String
edged k = map (c => fromChars [c, 'x', c]) (charFromCode k)

test "trimAscii removes code points 9 to 13 and 32 from both ends" =
  expectEach
    (map
      (k => (intToString k, expectEqual (Some "x") (map trimAscii (edged k))))
      [9, 10, 11, 12, 13, 32])

test "trimAscii keeps the separators 28 to 31 and the non-ASCII spaces" =
  expectEach
    (map
      (k => (
        intToString k,
        expectAll [
          expectNotEqual None (edged k),
          expectEqual (edged k) (map trimAscii (edged k)),
        ],
      ))
      [28, 29, 30, 31, 133, 160, 12288])

test "trimAscii keeps an interior space and gives empty for blank input" = expectEach
  [
    ("interior", expectEqual "a b" (trimAscii "a b")),
    ("empty", expectEqual "" (trimAscii "")),
    ("all space", expectEqual "" (trimAscii " \t\r\n")),
  ]

test "words splits on a no-break space and an ideographic space" =
  expectEqual ["a", "b", "c"] (words "a b　c")

test "isSpace accepts exactly the 29 whitespace code points" =
  expectEqual spaceCodePoints (acceptedCodePoints isSpace)

test "the Ascii predicates accept exactly their ASCII code points" = expectAll [
  expectEqual asciiAlphaCodes (acceptedCodePoints isAlphaAscii),
  expectEqual asciiAlphaNumCodes (acceptedCodePoints isAlphaNumAscii),
  expectEqual asciiUpperCodes (acceptedCodePoints isUpperAscii),
  expectEqual asciiLowerCodes (acceptedCodePoints isLowerAscii),
  expectEqual asciiPunctCodes (acceptedCodePoints isPunctAscii),
]

-- Written from the definition of `isAlphaAscii`: the ASCII letters.
asciiAlphaCodes : List Int
asciiAlphaCodes = asciiUpperCodes ++ asciiLowerCodes

-- Written from the definition of `isAlphaNumAscii`: the ASCII letters and digits.
asciiAlphaNumCodes : List Int
asciiAlphaNumCodes = [48..=57] ++ asciiAlphaCodes

-- Written from the definition of `isUpperAscii`: the ASCII uppercase letters.
asciiUpperCodes : List Int
asciiUpperCodes = [65..=90]

-- Written from the definition of `isLowerAscii`: the ASCII lowercase letters.
asciiLowerCodes : List Int
asciiLowerCodes = [97..=122]

-- The 32 ASCII punctuation characters: printable, not a letter, digit or space.
asciiPunctCodes : List Int
asciiPunctCodes = [33..=47] ++ [58..=64] ++ [91..=96] ++ [123..=126]

-- Python's whitespace set, written out from its definition.
spaceCodePoints : List Int
spaceCodePoints =
  [9, 10, 11, 12, 13, 28, 29, 30, 31, 32, 133, 160, 5760]
    ++ [8192..=8202]
    ++ [8232, 8233, 8239, 8287, 12288]

-- The largest Unicode code point.
maxCodePoint : Int
maxCodePoint = 1114111

-- The code points per block that the sweep walks.
sweepBlockSize : Int
sweepBlockSize = 4096

-- Every code point 0..=maxCodePoint that `p` accepts, swept in blocks so that no
-- recursion is deeper than one block (the eval engine has no tail calls).
acceptedCodePoints : (Char -> Bool) -> List Int
acceptedCodePoints p = acceptedBlocks p (maxCodePoint / sweepBlockSize) []

-- The accepted code points of blocks `b` down to 0, ascending, onto `acc`.
acceptedBlocks : (Char -> Bool) -> Int -> List Int -> List Int
acceptedBlocks p b acc
  | b < 0 = acc
  | otherwise =
    acceptedBlocks
      p
      (b - 1)
      (acceptedIn
        p
        (b * sweepBlockSize)
        (min (b * sweepBlockSize + (sweepBlockSize - 1)) maxCodePoint)
        acc)

-- The code points from `hi` down to `lo` that `p` accepts, ascending.
acceptedIn : (Char -> Bool) -> Int -> Int -> List Int -> List Int
acceptedIn p lo hi acc0 = go hi acc0
  where
    go h acc
      | h < lo = acc
      | otherwise = match charFromCode h
        Some c => go (h - 1) (if p c then h :: acc else acc)
        None => go (h - 1) acc

test "trim of a single space character" =
  expectEqual ("", "", "") (trim " ", trimLeft " ", trimRight " ")

-- # Properties

-- Characters drawn from the whitespace set and its near neighbours.
trimPool : Array Char
trimPool =
  arrayFromList
    (flatMap
      (k => match charFromCode k
        Some c => [c]
        None => [])
      [
        97, 98, 9, 10, 11, 13, 28, 31, 32, 133, 160, 1680, 6158, 8192, 8202,
        8203, 8232, 8239, 8287, 12288, 65279, 173
      ])

trimSample : List Int -> String
trimSample ks =
  fromChars
    (map (k => arrayGetUnsafe (abs k % arrayLength trimPool) trimPool) ks)

prop "trim neither starts nor ends with whitespace and is a substring" (ks : List Int) =
  let s = trimSample ks
  let t = trim s
  let ends = toChars t
  (t == ""
      || not (isSpace (arrayGetUnsafe 0 ends))
        && not (isSpace (arrayGetUnsafe (arrayLength ends - 1) ends)))
    && isSome (indexOf t s)

prop "countOccurrences agrees with replaceAll on the removed length" (s : String) =
  stringLength s - stringLength (replaceAll "ab" "" s)
    == 2 * countOccurrences "ab" s

prop "lastIndexOf hit is an occurrence and no later one exists" (s : String) =
  match lastIndexOf "ab" s
    None => countOccurrences "ab" s == 0
    Some i =>
      stringSlice i (i + 2) s == "ab"
        && indexOf "ab" (stringSlice (i + 1) (stringLength s) s) == None

-- # Native byte-level searches

test "startsWith the empty prefix is True" = expectTrue (startsWith "" "")

test "startsWith a prefix longer than the string is False" =
  expectFalse (startsWith "hello!" "hello")

test "startsWith compares whole codepoints of multibyte text" =
  expectEqual (True, False) (startsWith "日" "日本", startsWith "日本" "日")

test "endsWith the empty suffix is True" = expectTrue (endsWith "" "")

test "endsWith a suffix longer than the string is False" =
  expectFalse (endsWith "xhello" "hello")

test "endsWith of a multibyte suffix" =
  expectEqual (True, False) (endsWith "語" "日本語", endsWith "本" "日本語")

test "stripPrefix and stripSuffix on multibyte text" =
  expectEqual
    (Some "本語", Some "日本")
    (stripPrefix "日" "日本語", stripSuffix "語" "日本語")

test "countOccurrences of an empty needle is 0" =
  expectEqual 0 (countOccurrences "" "héllo")

test "countOccurrences does not count overlapping matches in multibyte text" =
  expectEqual 2 (countOccurrences "éé" "ééé é ééé")

test "countOccurrences finds multibyte needles" =
  expectEqual 3 (countOccurrences "日" "日a日日")

test "lastIndexOf of a needle longer than the haystack is None" =
  expectEqual None (lastIndexOf "hello!" "hello")

test "lastIndexOf keeps the last overlapping match in a run" =
  expectEqual (Some 3) (lastIndexOf "aa" "aaaaa")

test "lastIndexOf returns the codepoint index past a multibyte prefix" =
  expectEqual (Some 3) (lastIndexOf "日" "日本語日")

-- Reference semantics for countOccurrences and lastIndexOf, compared
-- codepoint by codepoint.  They are the definitions the native externs
-- replaced, so the differential below pins the new behaviour to them.

refStartsWith : String -> String -> Bool
-- Oracle: the codepoint definition the native extern replaced, kept on purpose.
-- lint-disable-next-line rule-stdlib-reimpl
refStartsWith p s = stringSlice 0 (stringLength p) s == p

refEndsWith : String -> String -> Bool
-- Oracle: the codepoint definition the native extern replaced, kept on purpose.
-- lint-disable-next-line rule-stdlib-reimpl
refEndsWith p s =
  stringSlice (stringLength s - stringLength p) (stringLength s) s == p

refCountOccurrences : String -> String -> Int
-- Oracle: the codepoint definition the native extern replaced, kept on purpose.
-- lint-disable-next-line rule-stdlib-reimpl
refCountOccurrences needle hay
  | needle == "" = 0
  | otherwise = refCountGo needle hay 0 0

refCountGo : String -> String -> Int -> Int -> Int
refCountGo needle hay i0 acc0 = go i0 acc0
  where
    go i acc
      | i + stringLength needle > stringLength hay = acc
      -- Bound: reference oracle over short test strings, kept as the codepoint definition.
      -- lint-disable-next-line rule-reslice-in-loop
      | stringSlice i (i + stringLength needle) hay == needle =
        go (i + stringLength needle) (acc + 1)
      | otherwise = go (i + 1) acc

refLastIndexOf : String -> String -> Option Int
-- Oracle: the codepoint definition the native extern replaced, kept on purpose.
-- lint-disable-next-line rule-stdlib-reimpl
refLastIndexOf needle hay
  | needle == "" = Some (stringLength hay)
  | otherwise = refLastGo needle hay 0 None

refLastGo : String -> String -> Int -> Option Int -> Option Int
refLastGo needle hay i0 acc0 = go i0 acc0
  where
    go i acc
      | i + stringLength needle > stringLength hay = acc
      -- Bound: reference oracle over short test strings, kept as the codepoint definition.
      -- lint-disable-next-line rule-reslice-in-loop
      | stringSlice i (i + stringLength needle) hay == needle =
        go (i + 1) (Some i)
      | otherwise = go (i + 1) acc

edgePairs : List (String, String)
edgePairs = [
  ("", ""),
  ("", "abc"),
  ("a", ""),
  ("aa", "aaaa"),
  ("aa", "aaa"),
  ("aa", "a"),
  ("aba", "ababa"),
  ("ab", "xabab"),
  ("x", "xxxxx"),
  ("ll", "lllll"),
  ("z", "hello"),
  ("é", "éaé"),
  ("é", "ééé"),
  ("éé", "ééé"),
  ("日本", "日本語日本"),
  ("日", "a日日b"),
  ("😀", "a😀😀b"),
  ("ééé", "éé"),
  ("abc", "ab"),
  ("é", ""),
]

refPairs : (String -> String -> a) -> List (String, String) -> List a
refPairs _ [] = []
refPairs f ((n, h) :: rest) = f n h :: refPairs f rest

test "startsWith agrees with the codepoint reference on edge inputs" =
  expectEqual (refPairs refStartsWith edgePairs) (refPairs startsWith edgePairs)

test "endsWith agrees with the codepoint reference on edge inputs" =
  expectEqual (refPairs refEndsWith edgePairs) (refPairs endsWith edgePairs)

test "countOccurrences agrees with the codepoint reference on edge inputs" =
  expectEqual
    (refPairs refCountOccurrences edgePairs)
    (refPairs countOccurrences edgePairs)

test "lastIndexOf agrees with the codepoint reference on edge inputs" =
  expectEqual
    (refPairs refLastIndexOf edgePairs)
    (refPairs lastIndexOf edgePairs)

-- # Native toInt, reverse and join

test "toInt reads a signed decimal" =
  expectEqual (Some 42, Some (-7), Some 7) (toInt "42", toInt "-7", toInt "+7")

test "toInt of an empty or sign-only string is None" =
  expectEqual (None, None, None) (toInt "", toInt "-", toInt "+")

test "toInt rejects trailing and leading junk" =
  expectEqual
    (None, None, None, None)
    (toInt "12x", toInt "x12", toInt "--1", toInt " 1")

test "toInt rejects a non-ASCII digit" =
  expectEqual (None, None) (toInt "1é", toInt "٣")

test "toInt accepts leading zeros and negative zero" =
  expectEqual (Some 7, Some 0, Some 0) (toInt "007", toInt "-0", toInt "+0")

test "toInt holds the Int bounds" =
  expectEqual
    (Some 4611686018427387903, Some -4611686018427387904)
    (toInt "4611686018427387903", toInt "-4611686018427387904")

test "toInt rejects one past either Int bound" =
  expectEqual
    (None, None)
    (toInt "4611686018427387904", toInt "-4611686018427387905")

test "toInt rejects a value far outside the Int range" =
  expectEqual
    (None, None, None)
    (
      toInt "99999999999999999999",
      toInt "-99999999999999999999",
      toInt "9223372036854775807",
    )

test "reverse keeps multibyte codepoints whole" =
  expectEqual ("óH", "本日", "b😀a") (reverse "Hó", reverse "日本", reverse "a😀b")

test "reverse of the empty string is empty" = expectEqual "" (reverse "")

test "join puts the separator between each adjacent pair" =
  expectEqual
    ("a, b, c", "", "a-b")
    (join ", " ["a", "b", "c"], join "" ["", ""], join "-" ["a", "b"])

test "join of nothing and of one part" =
  expectEqual ("", "x") (join ", " [], join ", " ["x"])

test "unwords joins with single spaces" =
  expectEqual "a b  c" (unwords ["a", "b", "", "c"])

-- Reference definitions for toInt, reverse and join: the Medaka code the
-- native externs replaced, kept so the differential below pins the new
-- behaviour to it.  They walk Arrays of Char, one codepoint at a time.

refIsDigit : Char -> Bool
-- Oracle: the digit test the Medaka parser used, kept on purpose.
-- lint-disable-next-line rule-stdlib-reimpl
refIsDigit c = c >= '0' && c <= '9'

refToInt : String -> Option Int
-- Oracle: the Medaka parser the native stringToInt replaced, kept on purpose.
-- lint-disable-next-line rule-stdlib-reimpl
refToInt s =
  let a = stringToChars s
  refParseInt a (arrayLength a)

refParseInt : Array Char -> Int -> Option Int
refParseInt a n = if n == 0 then None else refParseSign a n (arrayGetUnsafe 0 a)

refParseSign : Array Char -> Int -> Char -> Option Int
refParseSign a n c
  | c == '-' = refParseDigits a n 1 0 False True
  | c == '+' = refParseDigits a n 1 0 False False
  | otherwise = refParseDigits a n 0 0 False False

refParseDigits : Array Char -> Int -> Int -> Int -> Bool -> Bool -> Option Int
refParseDigits a n i acc seen negative
  | i >= n = refFinishInt seen acc negative
  | otherwise = refParseDigitStep a n i acc seen negative (arrayGetUnsafe i a)

refParseDigitStep : Array Char ->
  Int ->
  Int ->
  Int ->
  Bool ->
  Bool ->
  Char ->
  Option Int
refParseDigitStep a n i acc _seen negative c =
  if refIsDigit c then
    let d = charCode c - 48
    let limit = if negative then intMinBound else 0 - intMaxBound
    let multMin = limit / 10
    if acc < multMin then
      None
    else
      let acc2 = acc * 10
      if acc2 < limit + d then
        None
      else
        refParseDigits a n (i + 1) (acc2 - d) True negative
  else
    None

refFinishInt : Bool -> Int -> Bool -> Option Int
refFinishInt seen acc negative =
  if not seen then None else if negative then Some acc else Some (0 - acc)

refReverse : String -> String
-- Oracle: the codepoint reversal the native stringReverse replaced.
-- lint-disable-next-line rule-stdlib-reimpl
refReverse s =
  let a = stringToChars s
  let n = arrayLength a
  stringFromChars (arrayMakeWith n (i => arrayGetUnsafe (n - 1 - i) a))

refIntersperse : a -> List a -> List a
-- Oracle: the separator walk the Medaka join used, kept on purpose.
-- lint-disable-next-line rule-stdlib-reimpl
refIntersperse _ [] = []
refIntersperse _ (x :: []) = [x]
refIntersperse sep (x :: xs) = x :: sep :: refIntersperse sep xs

refJoin : String -> List String -> String
-- Oracle: the intersperse-then-concat definition the native stringJoin replaced.
-- lint-disable-next-line rule-stdlib-reimpl
refJoin sep parts = stringConcat (refIntersperse sep parts)

intTextEdges : List String
intTextEdges = [
  "",
  "-",
  "+",
  "0",
  "-0",
  "+0",
  "007",
  "-7",
  "+7",
  "42",
  "12x",
  "x12",
  "--1",
  "+-1",
  "-+1",
  " 1",
  "1 ",
  "1é",
  "é1",
  "٣",
  "1\n",
  "00000000000000000000001",
  "4611686018427387903",
  "4611686018427387904",
  "-4611686018427387904",
  "-4611686018427387905",
  "461168601842738790",
  "-461168601842738790",
  "4611686018427387900",
  "9223372036854775807",
  "-9223372036854775808",
  "99999999999999999999",
  "-99999999999999999999",
  "1234567890",
]

reverseEdges : List String
reverseEdges = [
  "",
  "a",
  "ab",
  "abc",
  "héllo",
  "日本語",
  "a😀b",
  "é",
  "👍🏽x",
  "ééé",
  "a\nb",
  "日a本",
]

joinEdges : List (String, List String)
joinEdges = [
  (", ", []),
  (", ", ["a"]),
  ("", ["a", "b"]),
  (", ", ["a", "b", "c"]),
  ("é", ["日", "本"]),
  ("日本", ["", "x", ""]),
  ("-", ["", ""]),
  (" ", ["a😀", "b"]),
  ("", []),
  ("", [""]),
]

test "toInt agrees with the Medaka reference on edge inputs" =
  expectEqual (refPairs2 refToInt intTextEdges) (refPairs2 toInt intTextEdges)

test "reverse agrees with the codepoint reference on edge inputs" =
  expectEqual
    (refPairs2 refReverse reverseEdges)
    (refPairs2 reverse reverseEdges)

test "join agrees with the intersperse reference on edge inputs" =
  expectEqual (refJoinPairs refJoin joinEdges) (refJoinPairs join joinEdges)

refPairs2 : (String -> a) -> List String -> List a
refPairs2 f xs = map f xs

refJoinPairs : (String -> List String -> String) ->
  List (String, List String) ->
  List String
refJoinPairs _ [] = []
refJoinPairs f ((sep, parts) :: rest) = f sep parts :: refJoinPairs f rest

prop "toInt reads back every decimal Int" (n : Int) =
  toInt (intToString n) == Some n

-- The double reverse is the property subject: `s` in its place would make
-- `s == s` a tautology, so the prop keeps both reversals.
-- lint-disable-next-line rule-double-reverse
prop "reverse is an involution" (s : String) = reverse (reverse s) == s

prop "join with the empty separator is concat" (s : String) =
  join "" [s, s] == s ++ s

test "join keeps an exact codepoint length on multibyte text" =
  expectEqual 7 (stringLength (join "→" ["é", "日本", "", "x"]))

test "join with an empty separator keeps an exact codepoint length" =
  expectEqual 2 (stringLength (join "" ["é", "日"]))

test "reverse keeps an exact codepoint length on multibyte text" =
  expectEqual 4 (stringLength (reverse "é日→😀"))

-- stringToChars: the Array of Char the extern builds.  The codepoint cases pin
-- every element, so a byte read where a codepoint belongs shows up.

charCodesFrom : Array Char -> Int -> List Int
charCodesFrom a i
  | i >= arrayLength a = []
  | otherwise = charCode (arrayGetUnsafe i a) :: charCodesFrom a (i + 1)

charCodesOf : String -> List Int
charCodesOf s = charCodesFrom (stringToChars s) 0

test "stringToChars of the empty string is an empty array" =
  expectEqual 0 (arrayLength (stringToChars ""))

test "stringToChars of the empty string round-trips" =
  expectEqual "" (stringFromChars (stringToChars ""))

test "stringToChars of ASCII yields one Char per byte" =
  expectEqual [104, 101, 108, 108, 111] (charCodesOf "hello")

test "stringToChars of a long ASCII string keeps its length" =
  expectEqual
    40
    (arrayLength (stringToChars "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMN"))

test "stringToChars of a long ASCII string round-trips" =
  expectEqual
    "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMN"
    (stringFromChars (stringToChars "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMN"))

test "stringToChars of a 2-byte-only string" =
  expectEqual [233, 26085] (charCodesOf "é日")

test "stringToChars of a 4-byte-only string" =
  expectEqual [128512, 127881] (charCodesOf "😀🎉")

test "stringToChars of a mixed 1/2/3/4-byte string yields codepoints" =
  expectEqual [97, 233, 8364, 128512, 98] (charCodesOf "aé€😀b")

test "stringToChars of a mixed string round-trips" =
  expectEqual "aé€😀b" (stringFromChars (stringToChars "aé€😀b"))

test "stringToChars with a non-ASCII lead byte then ASCII" =
  expectEqual [233, 97, 98, 99] (charCodesOf "éabc")

test "stringToChars with ASCII then a 3-byte tail" =
  expectEqual [97, 98, 99, 8364] (charCodesOf "abc€")

-- # Native searches over haystacks longer than one 8-byte block

alphabet36 : String
alphabet36 = "abcdefghijklmnopqrstuvwxyz0123456789"

test "indexOf finds a needle at the start of a long string" =
  expectEqual (Some 0) (indexOf "abc" alphabet36)

test "indexOf finds a needle in the middle of a long string" =
  expectEqual (Some 12) (indexOf "mno" alphabet36)

test "indexOf finds a needle at the end of a long string" =
  expectEqual (Some 33) (indexOf "789" alphabet36)

test "indexOf misses a needle absent from a long string" =
  expectEqual None (indexOf "9a" alphabet36)

test "lastIndexOf and countOccurrences find one hit at the end" =
  expectEqual
    (Some 33, 1)
    (lastIndexOf "789" alphabet36, countOccurrences "789" alphabet36)

test "an empty needle on a long string is at 0, at the end, and counts 0" =
  expectEqual
    (Some 0, Some 36, 0)
    (
      indexOf "" alphabet36,
      lastIndexOf "" alphabet36,
      countOccurrences "" alphabet36,
    )

test "a needle equal to a long haystack hits once at 0" =
  expectEqual
    (Some 0, Some 0, 1, True)
    (
      indexOf alphabet36 alphabet36,
      lastIndexOf alphabet36 alphabet36,
      countOccurrences alphabet36 alphabet36,
      startsWith alphabet36 alphabet36,
    )

test "a needle longer than a long haystack misses everywhere" =
  let longer = alphabet36 ++ "!"
  expectEqual
    (None, None, 0, False, False)
    (
      indexOf longer alphabet36,
      lastIndexOf longer alphabet36,
      countOccurrences longer alphabet36,
      startsWith longer alphabet36,
      endsWith longer alphabet36,
    )

test "countOccurrences of an overlapping run takes non-overlapping matches" =
  let run = "aaaaaaaaaaaaaaaaaaaaa"
  expectEqual
    (Some 0, Some (stringLength run - 3), stringLength run / 3)
    (
      indexOf "aaa" run,
      lastIndexOf "aaa" run,
      countOccurrences "aaa" run,
    )

test "lastIndexOf finds the end hit across a block boundary" =
  let s = "abxxxxxxxxxxxxxxxxxxxxxxxxab"
  expectEqual
    (Some 0, Some (stringLength s - 2), 2)
    (indexOf "ab" s, lastIndexOf "ab" s, countOccurrences "ab" s)

test "a window whose first and last bytes match but whose middle does not" =
  let hay = "aYbaYbaXb" ++ "qqqqqqqqqq"
  expectEqual (Some 6, 1) (indexOf "aXb" hay, countOccurrences "aXb" hay)

test "indexOf of a multibyte needle past a block returns a codepoint index" =
  let s = "abcdefgé日xyz"
  expectEqual
    (Some 8, Some 9, Some 7)
    (indexOf "日" s, indexOf "xyz" s, lastIndexOf "é" s)

test "multibyte needles on a long multibyte string" =
  let t = "日本語日本語日本語日本語"
  expectEqual
    (Some 2, Some 8, 3)
    (indexOf "語日" t, lastIndexOf "語日" t, countOccurrences "語日" t)

test "startsWith and endsWith on a long string" =
  expectEqual
    (True, True, False, False)
    (
      startsWith "abcdefghi" alphabet36,
      endsWith "6789" alphabet36,
      startsWith "bcd" alphabet36,
      endsWith "abc" alphabet36,
    )

prop "indexOf of a prefix is 0" (s : String) =
  indexOf (stringSlice 0 3 s) s == Some 0

prop "lastIndexOf of a two-codepoint suffix ends at the end" (s : String) =
  if stringLength s < 2 then
    True
  else
    lastIndexOf (stringSlice (stringLength s - 2) (stringLength s) s) s
      == Some (stringLength s - 2)

-- # Native concat, case map and charToStr
--
-- Each assertion pairs the string with its stringLength, because the codepoint
-- count stored in the cell is what stringLength reads back.

strAndLen : String -> (String, Int)
strAndLen s = (s, stringLength s)

test "stringConcat of no strings is empty" =
  expectEqual ("", 0) (strAndLen (stringConcat []))

test "stringConcat of one empty string is empty" =
  expectEqual ("", 0) (strAndLen (stringConcat [""]))

test "stringConcat of ASCII strings" =
  expectEqual ("abcdef", 6) (strAndLen (stringConcat ["ab", "cd", "ef"]))

test "stringConcat skips empty pieces" =
  expectEqual ("é日", 2) (strAndLen (stringConcat ["", "é", "", "日"]))

test "stringConcat of mixed multibyte pieces counts codepoints" =
  expectEqual ("é日本😀x", 5) (strAndLen (stringConcat ["é", "日本", "😀", "x"]))

test "toUpper of ASCII" =
  expectEqual ("HELLO, WORLD", 12) (strAndLen (toUpper "hello, world"))

test "toLower of ASCII" = expectEqual ("hello", 5) (strAndLen (toLower "HeLLo"))

test "toUpper of mixed text uppercases accented letters and keeps other scripts" =
  expectEqual ("HÉLLO 日本 😀 ABC", 14) (strAndLen (toUpper "héllo 日本 😀 abc"))

test "toLower of mixed text lowercases accented capitals and keeps other scripts" =
  expectEqual ("école 日本 😀 abc", 14) (strAndLen (toLower "ÉCOLE 日本 😀 ABC"))

test "toUpper of text with one accented letter and no other case" =
  expectEqual ("日本語 É 😀", 7) (strAndLen (toUpper "日本語 é 😀"))

test "toLower of accented capitals after text with no case" =
  expectEqual ("日本語éè", 5) (strAndLen (toLower "日本語ÉÈ"))

codeAt : Int -> String -> Int
codeAt i text = charCode (arrayGetUnsafe i (toChars text))

mediaSigma : Int
mediaSigma = charCode 'σ'

wordFinalSigma : Int
wordFinalSigma = charCode 'ς'

test "toLower gives sigma when the next chunk of the walk holds a cased letter" =
  let lowered = toLower (repeat (caseChunk - 1) "Α" ++ "ΣΑ")
  expectEqual mediaSigma (codeAt (caseChunk - 1) lowered)

test "toLower gives final sigma when the cased letter is in the previous chunk" =
  let lowered = toLower (repeat caseChunk "Α" ++ "Σ")
  expectEqual wordFinalSigma (codeAt caseChunk lowered)

test "toUpper and toLower of a 100000-codepoint string keep the walk off the stack" =
  let text = repeat 2273 "héllo wörld straße ΟΔΥΣΣΕΥΣ 日本語 ﬁx Ünïcödé! "
  expectEach [
    ("length", expectEqual 100012 (stringLength text)),
    ("toUpper", expectEqual 104558 (stringLength (toUpper text))),
    ("toLower", expectEqual 100012 (stringLength (toLower text))),
  ]

test "toUpper maps each code point, expanding the one-to-many cases" = expectEach
  [
    (
      "word with sharp s, one-to-many",
      expectEqual "STRASSE" (toUpper "straße"),
    ),
    ("accented letters in a word", expectEqual "HÉLLO" (toUpper "héllo")),
    ("sharp s alone", expectEqual "SS" (toUpper "ß")),
    ("one-to-many: n preceded by apostrophe", expectEqual "ʼN" (toUpper "ŉ")),
    ("one-to-many: j with caron", expectEqual "J̌" (toUpper "ǰ")),
    ("ligature fi", expectEqual "FI" (toUpper "ﬁ")),
    ("ligature ffi", expectEqual "FFI" (toUpper "ﬃ")),
    ("digraph with caron, lower form", expectEqual "Ǆ" (toUpper "ǆ")),
    ("digraph with caron, titlecase form", expectEqual "Ǆ" (toUpper "ǅ")),
    ("dotless i", expectEqual "I" (toUpper "ı")),
    ("ASCII i", expectEqual "I" (toUpper "i")),
    ("one code point to three", expectEqual "Ϊ́" (toUpper "ΐ")),
    ("iota subscript, one to two", expectEqual "ΑΙ" (toUpper "ᾳ")),
    ("Deseret astral letter", expectEqual "𐐀" (toUpper "𐐨")),
    ("Adlam astral letter", expectEqual "𞤀" (toUpper "𞤢")),
    ("combining acute after a letter", expectEqual "É" (toUpper "é")),
    ("empty string", expectEqual "" (toUpper "")),
    (
      "CJK, emoji and digits are unchanged",
      expectEqual "日本 😀 123" (toUpper "日本 😀 123"),
    ),
    (
      "mixed text with accent and other scripts",
      expectEqual "HÉLLO 👋 WÖRLD" (toUpper "héllo 👋 wörld"),
    ),
    (
      "ASCII sentence with mixed case",
      expectEqual "HELLO, MEDAKA" (toUpper "Hello, Medaka"),
    ),
    ("run of ligatures", expectEqual "FFFIFLFFIFFLSTST" (toUpper "ﬀﬁﬂﬃﬄﬅﬆ")),
    ("Georgian Mkhedruli to Mtavruli", expectEqual "Ა" (toUpper "ა")),
    ("Latin letter with a separate upper form", expectEqual "Ꞔ" (toUpper "ꞔ")),
    ("titlecase Dz digraph", expectEqual "Ǳ" (toUpper "ǲ")),
  ]

test "toLower maps each code point, and sigma takes its final form by context" = expectEach
  [
    (
      "accented capital letters in a word",
      expectEqual "héllo" (toLower "HÉLLO"),
    ),
    ("dotted capital I lowers to i and a dot", expectEqual "i̇" (toLower "İ")),
    ("ASCII capital I", expectEqual "i" (toLower "I")),
    ("titlecase digraph with caron, lower form", expectEqual "ǆ" (toLower "ǅ")),
    ("capital digraph with caron, lower form", expectEqual "ǆ" (toLower "Ǆ")),
    ("Deseret astral capital", expectEqual "𐐨" (toLower "𐐀")),
    ("Adlam astral capital", expectEqual "𞤢" (toLower "𞤀")),
    ("combining acute after a capital letter", expectEqual "é" (toLower "É")),
    ("empty string", expectEqual "" (toLower "")),
    (
      "Greek word with medial and final sigma",
      expectEqual "οδυσσευς" (toLower "ΟΔΥΣΣΕΥΣ"),
    ),
    (
      "lone capital sigma with no letter around it",
      expectEqual "σ" (toLower "Σ"),
    ),
    ("final sigma at the end of a word", expectEqual "ας" (toLower "ΑΣ")),
    ("final sigma before a full stop", expectEqual "ας." (toLower "ΑΣ.")),
    (
      "final sigma before a space and a capital",
      expectEqual "ας ας" (toLower "ΑΣ ΑΣ"),
    ),
    ("medial sigma before a capital alpha", expectEqual "ασα" (toLower "ΑΣΑ")),
    (
      "final sigma before a combining accent",
      expectEqual "ας́" (toLower "ΑΣ́"),
    ),
    ("final sigma after a combining accent", expectEqual "άς" (toLower "ΆΣ")),
    (
      "medial sigma, a cased letter follows through an accent",
      expectEqual "ασ́α" (toLower "ΑΣ́Α"),
    ),
    (
      "sigma after a full stop, no cased letter before",
      expectEqual ".σ" (toLower ".Σ"),
    ),
    ("sigma after a digit", expectEqual "1σ" (toLower "1Σ")),
    ("final sigma before a digit", expectEqual "ας1" (toLower "ΑΣ1")),
    (
      "final sigma before an apostrophe at the end",
      expectEqual "ας'" (toLower "ΑΣ'"),
    ),
    (
      "medial sigma before an apostrophe and a capital",
      expectEqual "ασ'α" (toLower "ΑΣ'Α"),
    ),
    ("lone sigma before a full stop", expectEqual "σ." (toLower "Σ.")),
    (
      "medial sigma before a capital alpha, nothing before",
      expectEqual "σα" (toLower "ΣΑ"),
    ),
    (
      "final sigma before a soft hyphen",
      expectEqual "ας\u{ad}" (toLower "ΑΣ\u{ad}"),
    ),
    ("final sigma after an ASCII letter", expectEqual "aς" (toLower "aΣ")),
    ("final sigma before an emoji", expectEqual "ας😀" (toLower "ΑΣ😀")),
    ("capital sharp s lowers to sharp s", expectEqual "ß" (toLower "ẞ")),
    (
      "ASCII capital K, the look-alike of the Kelvin sign",
      expectEqual "k" (toLower "K"),
    ),
    (
      "capital A with ring, the look-alike of the Angstrom sign",
      expectEqual "å" (toLower "Å"),
    ),
    ("two capital sigmas in a row", expectEqual "σς" (toLower "ΣΣ")),
    ("three capital sigmas in a row", expectEqual "σσς" (toLower "ΣΣΣ")),
    ("Cherokee capital letter lowers to small", expectEqual "ꮿ" (toLower "Ꮿ")),
    ("Cherokee small letter is unchanged", expectEqual "ꭰ" (toLower "ꭰ")),
    (
      "lowercase sentence is unchanged",
      expectEqual
        "the quick brown fox jumps over the lazy dog the fox"
        (toLower "the quick brown fox jumps over the lazy dog the fox"),
    ),
    (
      "final sigma before a combining ypogegrammeni",
      expectEqual "αςͅ" (toLower "ΑΣͅ"),
    ),
    (
      "final sigma after a combining ypogegrammeni",
      expectEqual "ᾳς" (toLower "ᾼΣ"),
    ),
    ("Kelvin sign lowers to k", expectEqual "k" (toLower "K")),
    ("Angstrom sign lowers to a with ring", expectEqual "å" (toLower "Å")),
  ]

test "capitalize titlecases only the first code point" = expectEach [
  (
    "first letter only, sharp s later in the word",
    expectEqual "Straße" (capitalize "straße"),
  ),
  (
    "sharp s first gives the title form Ss",
    expectEqual "Ssa" (capitalize "ßa"),
  ),
  (
    "digraph with caron first gives titlecase",
    expectEqual "ǅungla" (capitalize "ǆungla"),
  ),
  (
    "titlecase digraph is already titlecase",
    expectEqual "ǅungla" (capitalize "ǅungla"),
  ),
  (
    "capital digraph first gives titlecase",
    expectEqual "ǅungla" (capitalize "Ǆungla"),
  ),
  (
    "accented letter first gives the capital",
    expectEqual "Élan" (capitalize "élan"),
  ),
  (
    "ASCII word, first letter capitalized",
    expectEqual "Hello" (capitalize "hello"),
  ),
  ("empty string", expectEqual "" (capitalize "")),
  (
    "ligature fi first gives titlecase Fi",
    expectEqual "Fire" (capitalize "ﬁre"),
  ),
  (
    "n with apostrophe first, two-code-point title form",
    expectEqual "ʼNa" (capitalize "ŉa"),
  ),
  ("dotless i first gives capital I", expectEqual "Ia" (capitalize "ıa")),
  ("lj digraph first gives titlecase Lj", expectEqual "ǈa" (capitalize "ǉa")),
  ("nj digraph first gives titlecase Nj", expectEqual "ǋa" (capitalize "ǌa")),
  ("dz digraph first gives titlecase Dz", expectEqual "ǲa" (capitalize "ǳa")),
  (
    "iota subscript first gives its titlecase form",
    expectEqual "ᾼa" (capitalize "ᾳa"),
  ),
  ("astral letter first gives its capital", expectEqual "𐐀a" (capitalize "𐐨a")),
  (
    "rest of the word is kept as it is",
    expectEqual "HELLO" (capitalize "hELLO"),
  ),
  (
    "digit first, the letter after it is not capitalized",
    expectEqual "1a" (capitalize "1a"),
  ),
  (
    "combining accent after the first letter",
    expectEqual "Éa" (capitalize "éa"),
  ),
  (
    "Georgian Mkhedruli letter keeps its title form",
    expectEqual "ა" (capitalize "ა"),
  ),
  (
    "sigma first gives capital sigma, rest kept",
    expectEqual "Σς" (capitalize "σς"),
  ),
]

test "toUpper of toLower is not toUpper: the dotted capital I case" =
  let s = "İϝl)Ὺ"
  expectNotEqual (toUpper (toLower s)) (toUpper s)

test "toLower of toUpper is not toLower: the Cyrillic and Greek counterexample" =
  let s = "ҐέЬΑƅᾴᾲṢ"
  expectNotEqual (toLower (toUpper s)) (toLower s)

test "toLower does not distribute over concatenation, because final sigma reads what follows" =
  let a = "ΑΣ"
  let b = "Α"
  expectNotEqual (toLower (a ++ b)) (toLower a ++ toLower b)

test "toUpper does not keep the code point length: sharp s becomes two code points" =
  expectNotEqual (stringLength (toUpper "ß")) (stringLength "ß")

test "toUpper does not keep the byte length: ligature fi is three bytes and becomes two" =
  expectNotEqual (byteLength (toUpper "ﬁ")) (byteLength "ﬁ")

prop "toUpper is idempotent" (s : String) = toUpper (toUpper s) == toUpper s

prop "toLower is idempotent" (s : String) = toLower (toLower s) == toLower s

prop "capitalize is idempotent" (s : String) =
  capitalize (capitalize s) == capitalize s

prop "toUpper distributes over concatenation" (a : String) (b : String) =
  toUpper (a ++ b) == toUpper a ++ toUpper b

prop "toUpper does not shorten a string in code points" (s : String) =
  stringLength (toUpper s) >= stringLength s

prop "toLower does not shorten a string in code points" (s : String) =
  stringLength (toLower s) >= stringLength s

prop "capitalize is the first code point capitalized and the rest unchanged" (s : String) =
  capitalize s == capitalize (take 1 s) ++ drop 1 s

test "charToStr of an ASCII char" =
  expectEqual ("a", 1) (strAndLen (charToStr 'a'))

test "charToStr of a two-byte char" =
  expectEqual ("é", 1) (strAndLen (charToStr 'é'))

test "charToStr of a three-byte char" =
  expectEqual ("日", 1) (strAndLen (charToStr '日'))

test "charToStr of a four-byte char" =
  expectEqual ("😀", 1) (strAndLen (charToStr '😀'))

-- # Cursors

-- The codepoints a cursor walk visits.
cursorCodes : StrCursor -> List Int
cursorCodes c = match nextChar c
  None => []
  Some (ch, rest) => charCode ch :: cursorCodes rest

-- The cursor after `n` steps; the start cursor's own position past the end.
advance : Int -> StrCursor -> StrCursor
advance 0 c = c
advance n c = match nextChar c
  None => c
  Some (_, rest) => advance (n - 1) rest

-- The walk's characters joined back into a string.
cursorRebuild : StrCursor -> String
cursorRebuild c = match nextChar c
  None => ""
  Some (ch, rest) => charToStr ch ++ cursorRebuild rest

test "nextChar walks ASCII" =
  expectEqual [97, 98, 99] (cursorCodes (startCursor "abc"))

test "nextChar walks 1-, 2-, 3- and 4-byte codepoints" =
  expectEqual [97, 233, 26085, 128512] (cursorCodes (startCursor "aé日😀"))

test "nextChar on the empty string is None" =
  expectEqual [] (cursorCodes (startCursor ""))

test "nextChar at the end of the string is None" =
  startCursor "aé日😀" |> advance 4 |> nextChar |> isNone |> expectTrue

test "walking with nextChar rebuilds the string" =
  expectEqual "aé日😀 end" (cursorRebuild (startCursor "aé日😀 end"))

test "sliceBetween across multibyte characters" =
  let c = startCursor "aé日😀z"
  expectEqual "é日😀" (sliceBetween (advance 1 c) (advance 4 c))

test "sliceBetween of a cursor with itself is empty" =
  let c = advance 2 (startCursor "aé日")
  expectEqual ("", 0) (strAndLen (sliceBetween c c))

test "sliceBetween from the start to the end is the whole string" =
  let c = startCursor "aé日😀"
  expectEqual ("aé日😀", 4) (strAndLen (sliceBetween c (advance 4 c)))

test "sliceBetween keeps the codepoint count of the slice" =
  let c = startCursor "aé日😀z"
  expectEqual ("é日", 2) (strAndLen (sliceBetween (advance 1 c) (advance 3 c)))

test "a cursor from another string that bounds a valid range slices" =
  let other = advance 1 (startCursor "xy")
  expectEqual "h" (sliceBetween (startCursor "héllo") other)

-- # replaceOnce and cutBetween

test "replaceOnce names only the first line of a long multi-line old text" =
  expectEqual
    (Err "expected 1 occurrence of `\{take 60 (repeat 70 "a")}…`, found 0")
    (replaceOnce "\{repeat 70 "a"}\nsecond" "x" "nothing")

test "replaceOnce quotes an uncut needle with no ellipsis" =
  expectEqual
    (Err "expected 1 occurrence of `z`, found 0")
    (replaceOnce "z" "Z" "hello")

test "replaceOnce quotes a needle of exactly 60 characters with no ellipsis" =
  let needle = repeat 60 "a"
  expectEqual
    (Err "expected 1 occurrence of `\{needle}`, found 0")
    (replaceOnce needle "x" "nothing")

test "replaceOnce cuts a 61-character needle to 60 with an ellipsis" =
  expectEqual
    (Err "expected 1 occurrence of `\{repeat 60 "a"}…`, found 0")
    (replaceOnce (repeat 61 "a") "x" "nothing")

test "replaceOnce quotes the first line of a multi-line needle with an ellipsis" =
  expectEqual
    (Err "expected 1 occurrence of `first…`, found 0")
    (replaceOnce "first\nsecond" "x" "nothing")

test "replaceOnce quotes an empty needle with no ellipsis" =
  expectEqual
    (Err "expected 1 occurrence of ``, found 0")
    (replaceOnce "" "x" "hello")

test "replaceOnce counts non-overlapping occurrences" =
  expectEqual (Ok "baa") (replaceOnce "aaa" "b" "aaaaa")

test "cutBetween counts codepoints, not bytes" =
  expectEqual (Ok ("é", "ü", "ö")) (cutBetween "<" ">" "é<ü>ö")

-- # toFixed

test "toFixed rounds the exact binary value, so 2.675 gives 2.67" =
  expectEqual "2.67" (toFixed 2 2.675)

test "toFixed sends exact ties to the even digit" =
  expectEqual
    ["0.12", "0.38", "0.62"]
    [toFixed 2 0.125, toFixed 2 0.375, toFixed 2 0.625]

test "toFixed keeps the sign of negative zero and of a value that rounds to zero" =
  expectEqual ["-0.00", "-0"] [toFixed 2 (-0.0), toFixed 0 (-0.4)]

test "toFixed treats a negative digit count as 0" =
  expectEqual "2" (toFixed (-1) 1.5)

test "toFixed clamps the digit count to 100" =
  expectEqual ("1.5" ++ repeat 99 "0") (toFixed 120 1.5)

test "toFixed prints NaN and the infinities as floatToString does" =
  expectEqual
    ["nan", "inf", "-inf"]
    [toFixed 2 (0.0 / 0.0), toFixed 2 (1.0 / 0.0), toFixed 2 (-1.0 / 0.0)]

-- # toSignificant

test "toSignificant sends an exact tie to the even digit" =
  expectEqual
    ["2", "0.12", "489584", "1707.43"]
    [
      toSignificant 1 2.5,
      toSignificant 2 0.125,
      toSignificant 6 489583.5,
      toSignificant 6 1707.435,
    ]

test "toSignificant rounds the exact binary value, not the shortest decimal" =
  expectEqual
    ["99999.9", "0.000999", "1.234e+04", "9.99999e-08"]
    [
      toSignificant 6 99999.95,
      toSignificant 3 0.0009995,
      toSignificant 4 12345.0,
      toSignificant 6 9.999995e-08,
    ]

test "toSignificant drops trailing zeros and the point with them" =
  expectEqual
    ["2", "0.5", "100000", "0.0001"]
    [
      toSignificant 6 2.0,
      toSignificant 6 0.5,
      toSignificant 6 100000.0,
      toSignificant 6 0.0001,
    ]

test "toSignificant uses fixed notation for exponents from -4 below the digit count" =
  expectEqual
    ["12345", "123456789012", "0.000123457"]
    [
      toSignificant 5 12345.0,
      toSignificant 12 123456789012.0,
      toSignificant 6 0.000123456789,
    ]

test "toSignificant writes exponent notation with a sign and two digits at least" =
  expectEqual
    ["1e+06", "1.23e+06", "1e-05", "1.5e-05", "1e+100", "1.23457e+11"]
    [
      toSignificant 6 1000000.0,
      toSignificant 3 1234567.0,
      toSignificant 6 1e-05,
      toSignificant 6 1.5e-05,
      toSignificant 6 1e+100,
      toSignificant 6 123456789012.0,
    ]

test "toSignificant carries a rounded-up digit into the next exponent" =
  expectEqual "1e+06" (toSignificant 6 999999.5)

test "toSignificant writes zero and negative zero" =
  expectEqual ["0", "-0"] [toSignificant 6 0.0, toSignificant 6 (-0.0)]

test "toSignificant keeps the sign of a negative value" =
  expectEqual "-123457" (toSignificant 6 (-123456.789))

test "toSignificant shows the exact binary value of 0.1 at 17 digits" =
  expectEqual "0.10000000000000001" (toSignificant 17 0.1)

test "toSignificant handles a subnormal and the largest Float" =
  expectEqual
    ["9.99989e-321", "4.94066e-324", "1.79769e+308"]
    [
      toSignificant 6 1e-320,
      toSignificant 6 5e-324,
      toSignificant 6 1.7976931348623157e+308,
    ]

test "toSignificant counts a digit count below 1 as 1" =
  expectEqual ["4", "4"] [toSignificant 0 3.7, toSignificant (-5) 3.7]

test "toSignificant clamps the digit count to 100" =
  expectEqual
    "0.1000000000000000055511151231257827021181583404541015625"
    (toSignificant 500 0.1)

test "toSignificant prints NaN and the infinities as floatToString does" =
  expectEqual
    ["nan", "inf", "-inf"]
    [
      toSignificant 6 (0.0 / 0.0),
      toSignificant 6 (1.0 / 0.0),
      toSignificant 6 (-1.0 / 0.0),
    ]

-- # Digit grouping

test "groupThousands groups the digits in threes from the right" =
  expectEqual "1,234,567" (groupThousands 1234567)

test "groupThousands leaves values under 1000 in magnitude unchanged" =
  expectEqual
    ["0", "999", "-999"]
    [groupThousands 0, groupThousands 999, groupThousands (-999)]

test "groupThousands keeps the minus sign in front of the groups" =
  expectEqual "-1,234,567" (groupThousands (-1234567))

test "groupThousands puts a comma at each group boundary" =
  expectEqual
    ["1,000,000", "10,000"]
    [groupThousands 1000000, groupThousands 10000]

test "groupThousands writes the most negative Int from its digits" =
  expectEqual "-4,611,686,018,427,387,904" (groupThousands intMinBound)

-- # dedent and indent

-- A raw block indented under its opening quotes reads as its text.
test "dedent reads a raw block indented under its opening quotes" =
  let block = r"""
        foo = 1
        bar = 2
        """
  expectEqual "foo = 1\nbar = 2\n" (dedent block)

-- Python: textwrap.dedent("\nx") gives "\nx" after the one newline is dropped.
test "dedent drops one leading newline and no more" =
  expectEqual "\nx" (dedent "\n\nx")

-- Python: textwrap.dedent("  a\n    b\n") gives "a\n  b\n".
test "dedent removes the margin every line shares and keeps the rest" =
  expectEqual "a\n  b\n" (dedent "  a\n    b\n")

-- Python: the margins "    " and "\t  " share no prefix, so nothing is removed.
test "dedent leaves a mixed tab-and-space margin alone" =
  expectEqual "    a\n\t  b\n" (dedent "    a\n\t  b\n")

-- Python: "\tx" and "  y" share no prefix, so nothing is removed.
test "dedent with a tab against spaces removes nothing" =
  expectEqual "\tx\n  y\n" (dedent "\tx\n  y\n")

-- Python: the shared margin "  \t" is removed from both lines.
test "dedent removes a tab-and-space margin shared by every line" =
  expectEqual "x\ny\n" (dedent "  \tx\n  \ty\n")

-- Python: "  a\n\n   b\n  \n" gives "a\n\n b\n\n".
test "dedent empties blank and whitespace-only lines" =
  expectEqual "a\n\n b\n\n" (dedent "  a\n\n   b\n  \n")

-- Python: a tab-only middle line becomes empty, and the margin is two spaces.
test "dedent keeps a blank middle line empty" =
  expectEqual "a\n\nb\n" (dedent "  a\n\t\n  b\n")

-- Python: "\r\n  a\r\n  b\r\n" is unchanged, because the CR makes the margin "".
test "dedent treats a CR as ordinary content, so a CRLF margin is empty" =
  expectEqual "\r\n  a\r\n  b\r\n" (dedent "\r\n  a\r\n  b\r\n")

test "dedent of an empty string is empty" = expectEqual "" (dedent "")

-- Python: textwrap.dedent("   ") gives "".
test "dedent of only whitespace is empty" = expectEqual "" (dedent "   ")

-- Python: textwrap.dedent("  a\n  b") gives "a\nb" with no newline added.
test "dedent keeps a last line with no newline without one" =
  expectEqual "a\nb" (dedent "  a\n  b")

-- Python: textwrap.dedent("  a\n   ") gives "a\n".
test "dedent empties a whitespace-only last line with no newline" =
  expectEqual "a\n" (dedent "  a\n   ")

-- Python: textwrap.dedent("a\n  b") gives "a\n  b".
test "dedent leaves text with no shared margin alone" =
  expectEqual "a\n  b" (dedent "a\n  b")

-- Python: textwrap.indent("a\nb", "> ") gives "> a\n> b".
test "indent prefixes each line that is not blank" =
  expectEqual "> a\n> b" (indent "> " "a\nb")

-- Python: textwrap.indent("a\n\n  \nb", "> ") gives "> a\n\n  \n> b".
test "indent leaves blank and whitespace-only lines exactly as they are" =
  expectEqual "> a\n\n  \n> b" (indent "> " "a\n\n  \nb")

-- Python: a tab-only line is whitespace-only, so it is left as it is.
test "indent leaves a tab-only line exactly as it is" =
  expectEqual "> a\n\t\n> b\n" (indent "> " "a\n\t\nb\n")

-- Python: textwrap.indent gives "> a\n" for "a\n" and "> a" for "a".
test "indent keeps the line endings and adds none to a last line" =
  expectEqual ["> a\n", "> a"] [indent "> " "a\n", indent "> " "a"]

-- Python: textwrap.indent("a\r\n\r\nb\r\n", "> ") gives "> a\r\n\r\n> b\r\n".
test "indent leaves a CRLF blank line alone" =
  expectEqual "> a\r\n\r\n> b\r\n" (indent "> " "a\r\n\r\nb\r\n")

-- Python: textwrap.indent("a\rb", "> ") gives "> a\r> b".
test "indent ends a line at a lone CR" =
  expectEqual "> a\r> b" (indent "> " "a\rb")

test "indent treats Unicode whitespace-only lines as blank" =
  expectEqual "> a\n \n　\n> b" (indent "> " "a\n \n　\nb")

test "indent ends a line at each separator Python splits on" = expectEach [
  ("vt", expectEqual "> a\u{0b}> b" (indent "> " "a\u{0b}b")),
  ("ff", expectEqual "> a\u{0c}> b" (indent "> " "a\u{0c}b")),
  ("fs", expectEqual "> a\u{1c}> b" (indent "> " "a\u{1c}b")),
  ("nel", expectEqual "> a\u{85}> b" (indent "> " "a\u{85}b")),
  ("ls", expectEqual "> a\u{2028}> b" (indent "> " "a\u{2028}b")),
  ("ps", expectEqual "> a\u{2029}> b" (indent "> " "a\u{2029}b")),
]

test "indent of an empty string is empty" = expectEqual "" (indent "> " "")

-- Python: textwrap.indent("x\n\n\ty\n", "    ") gives "    x\n\n    \ty\n".
test "indent prefixes a line that starts with a tab" =
  expectEqual "    x\n\n    \ty\n" (indent "    " "x\n\n\ty\n")

test "indent with an empty prefix leaves the text alone" =
  expectEqual "a\n b" (indent "" "a\n b")

-- # Characters by predicate

-- A character outside ASCII: two, three and four bytes wide in UTF-8.
isWide : Char -> Bool
isWide c = charCode c >= 128

isNarrow : Char -> Bool
isNarrow c = charCode c < 128

test "the character predicates on the empty string" = expectAll [
  expectEqual "" (S.takeWhile S.isDigit ""),
  expectEqual "" (S.dropWhile S.isDigit ""),
  expectEqual ("", "") (S.span S.isDigit ""),
  expectEqual "" (S.takeWhileEnd S.isDigit ""),
  expectEqual "" (S.dropWhileEnd S.isDigit ""),
  expectTrue (S.all S.isDigit ""),
  expectFalse (S.any S.isDigit ""),
  expectEqual None (S.find S.isDigit ""),
  expectEqual None (S.findIndex S.isDigit ""),
  expectEqual 0 (S.countWhere S.isDigit ""),
  expectEqual [] (S.chars ""),
]

test "the character predicates when every character satisfies it" = expectAll [
  expectEqual "123" (S.takeWhile S.isDigit "123"),
  expectEqual "" (S.dropWhile S.isDigit "123"),
  expectEqual ("123", "") (S.span S.isDigit "123"),
  expectEqual "123" (S.takeWhileEnd S.isDigit "123"),
  expectEqual "" (S.dropWhileEnd S.isDigit "123"),
  expectTrue (S.all S.isDigit "123"),
  expectTrue (S.any S.isDigit "123"),
  expectEqual (Some '1') (S.find S.isDigit "123"),
  expectEqual (Some 0) (S.findIndex S.isDigit "123"),
  expectEqual 3 (S.countWhere S.isDigit "123"),
  expectEqual ['1', '2', '3'] (S.chars "123"),
]

test "the character predicates when no character satisfies it" = expectAll [
  expectEqual "" (S.takeWhile S.isDigit "abc"),
  expectEqual "abc" (S.dropWhile S.isDigit "abc"),
  expectEqual ("", "abc") (S.span S.isDigit "abc"),
  expectEqual "" (S.takeWhileEnd S.isDigit "abc"),
  expectEqual "abc" (S.dropWhileEnd S.isDigit "abc"),
  expectFalse (S.all S.isDigit "abc"),
  expectFalse (S.any S.isDigit "abc"),
  expectEqual None (S.find S.isDigit "abc"),
  expectEqual None (S.findIndex S.isDigit "abc"),
  expectEqual 0 (S.countWhere S.isDigit "abc"),
  expectEqual ['a', 'b', 'c'] (S.chars "abc"),
]

test "a prefix run ends exactly after a two-, three- or four-byte character" = expectAll
  [
    expectEqual "é" (S.takeWhile isWide "éa"),
    expectEqual "a" (S.dropWhile isWide "éa"),
    expectEqual ("é", "a") (S.span isWide "éa"),
    expectEqual "€" (S.takeWhile isWide "€a"),
    expectEqual "a" (S.dropWhile isWide "€a"),
    expectEqual ("€", "a") (S.span isWide "€a"),
    expectEqual "😀" (S.takeWhile isWide "😀a"),
    expectEqual "a" (S.dropWhile isWide "😀a"),
    expectEqual ("😀", "a") (S.span isWide "😀a"),
    expectEqual "é€😀" (S.takeWhile isWide "é€😀x"),
    expectEqual "x" (S.dropWhile isWide "é€😀x"),
  ]

test "a suffix run starts exactly at a two-, three- or four-byte character" = expectAll
  [
    expectEqual "é" (S.takeWhileEnd isWide "aé"),
    expectEqual "a" (S.dropWhileEnd isWide "aé"),
    expectEqual "€" (S.takeWhileEnd isWide "a€"),
    expectEqual "a" (S.dropWhileEnd isWide "a€"),
    expectEqual "😀" (S.takeWhileEnd isWide "a😀"),
    expectEqual "a" (S.dropWhileEnd isWide "a😀"),
    expectEqual "é€😀" (S.takeWhileEnd isWide "xé€😀"),
    expectEqual "x" (S.dropWhileEnd isWide "xé€😀"),
  ]

test "a run of ASCII around wide characters is cut at the wide ones" = expectAll
  [
    expectEqual "a" (S.takeWhile isNarrow "aé€😀b"),
    expectEqual "é€😀b" (S.dropWhile isNarrow "aé€😀b"),
    expectEqual ("a", "é€😀b") (S.span isNarrow "aé€😀b"),
    expectEqual "b" (S.takeWhileEnd isNarrow "aé€😀b"),
    expectEqual "aé€😀" (S.dropWhileEnd isNarrow "aé€😀b"),
    expectEqual "" (S.takeWhile isWide "aé€😀b"),
    expectEqual "aé€😀b" (S.dropWhile isWide "aé€😀b"),
  ]

test "all, any and find see wide characters" = expectAll [
  expectTrue (S.all isWide "é€😀"),
  expectFalse (S.all isWide "é€😀x"),
  expectTrue (S.any isWide "ab😀"),
  expectFalse (S.any isWide "abc"),
  expectEqual (Some 'é') (S.find isWide "abé"),
  expectEqual (Some '€') (S.find isWide "ab€c"),
  expectEqual (Some '😀') (S.find isWide "ab😀"),
]

test "findIndex counts characters, not bytes" = expectAll [
  expectEqual (Some 3) (S.findIndex S.isDigit "é€😀7"),
  expectEqual (Some 2) (S.findIndex (== '😀') "é€😀7"),
  expectEqual (Some 4) (S.findIndex (== '7') "aé€😀7"),
  expectEqual (Some 1) (S.findIndex isWide "a😀"),
  expectEqual None (S.findIndex S.isDigit "é€😀"),
]

test "countWhere counts wide characters once each" = expectAll [
  expectEqual 3 (S.countWhere isWide "aé€😀b"),
  expectEqual 4 (S.countWhere isWide "😀😀é€"),
  expectEqual 3 (S.countWhere S.isDigit "é1€2😀3"),
]

test "chars of a string with two-, three- and four-byte characters" =
  expectEqual ['a', 'é', '€', '😀'] (S.chars "aé€😀")

-- Characters drawn from ASCII letters, digits, a space and the three
-- multibyte widths.
samplePool : Array Char
samplePool = arrayFromList ['a', 'b', '1', '2', ' ', 'é', '€', '😀']

sample : List Int -> String
sample ks =
  fromChars
    (map (k => arrayGetUnsafe (abs k % arrayLength samplePool) samplePool) ks)

predPool : List (Char -> Bool)
predPool = [S.isDigit, isWide, isNarrow, (== 'a'), (/= 'a'), (== '€'), (/= '😀')]

-- Whether `f` holds for every predicate in `predPool`.
forEachPred : ((Char -> Bool) -> Bool) -> Bool
forEachPred f = all f predPool

prop "a prefix and what follows it are the string" (ks : List Int) =
  let s = sample ks
  forEachPred (p => S.takeWhile p s ++ S.dropWhile p s == s)

prop "span is takeWhile and dropWhile together" (ks : List Int) =
  let s = sample ks
  forEachPred (p => S.span p s == (S.takeWhile p s, S.dropWhile p s))

prop "what precedes a suffix and the suffix are the string" (ks : List Int) =
  let s = sample ks
  forEachPred (p => S.dropWhileEnd p s ++ S.takeWhileEnd p s == s)

prop "takeWhile agrees with the list function on the characters" (ks : List Int) =
  let s = sample ks
  forEachPred (p => S.takeWhile p s == fromChars (L.takeWhile p (S.chars s)))

prop "dropWhile agrees with the list function on the characters" (ks : List Int) =
  let s = sample ks
  forEachPred (p => S.dropWhile p s == fromChars (L.dropWhile p (S.chars s)))

prop "span agrees with the list function on the characters" (ks : List Int) =
  let s = sample ks
  forEachPred (p =>
    let (a, b) = L.span p (S.chars s)
    S.span p s == (fromChars a, fromChars b))

prop "takeWhileEnd agrees with the list function on the characters" (ks : List Int) =
  let s = sample ks
  forEachPred (p =>
    S.takeWhileEnd p s == fromChars (L.takeWhileEnd p (S.chars s)))

prop "dropWhileEnd agrees with the list function on the characters" (ks : List Int) =
  let s = sample ks
  forEachPred (p =>
    S.dropWhileEnd p s == fromChars (L.dropWhileEnd p (S.chars s)))

prop "all, any and find agree with the list functions on the characters" (ks : List Int) =
  let s = sample ks
  forEachPred (p =>
    S.all p s == all p (S.chars s)
      && S.any p s == any p (S.chars s)
      && S.find p s == find p (S.chars s))

prop "findIndex agrees with the list function on the characters" (ks : List Int) =
  let s = sample ks
  forEachPred (p => S.findIndex p s == L.findIndex p (S.chars s))

prop "countWhere agrees with count on the characters" (ks : List Int) =
  let s = sample ks
  forEachPred (p => S.countWhere p s == count p (S.chars s))

prop "chars is the character array as a list" (ks : List Int) =
  let s = sample ks
  S.chars s == toList (toChars s)

-- # Radix conversion

test "fromIntRadix writes the digits of a value in the radix" = expectAll [
  expectEqual (Some "ff") (fromIntRadix 16 255),
  expectEqual (Some "-101") (fromIntRadix 2 (-5)),
  expectEqual (Some "z") (fromIntRadix 36 35),
  expectEqual (Some "0") (fromIntRadix 10 0),
  expectEqual (Some "0") (fromIntRadix 2 0),
  expectEqual (Some "-1") (fromIntRadix 36 (-1)),
]

test "fromIntRadix refuses a radix outside 2 to 36" = expectAll [
  expectEqual None (fromIntRadix 1 5),
  expectEqual None (fromIntRadix 37 5),
  expectEqual None (fromIntRadix 0 5),
  expectEqual None (fromIntRadix (-2) 5),
]

test "toIntRadix reads either case of a letter digit" = expectAll [
  expectEqual (Some 255) (toIntRadix 16 "FF"),
  expectEqual (Some 255) (toIntRadix 16 "ff"),
  expectEqual (Some 255) (toIntRadix 16 "fF"),
  expectEqual (Some (-255)) (toIntRadix 16 "-Ff"),
]

test "toIntRadix allows a negative zero and leading zeros" = expectAll [
  expectEqual (Some 0) (toIntRadix 10 "-0"),
  expectEqual (Some 7) (toIntRadix 10 "007"),
  expectEqual (Some (-7)) (toIntRadix 10 "-007"),
]

test "toIntRadix refuses text that is not a plain signed number" = expectAll [
  expectEqual None (toIntRadix 10 ""),
  expectEqual None (toIntRadix 10 "-"),
  expectEqual None (toIntRadix 10 "+1"),
  expectEqual None (toIntRadix 16 "0x1f"),
  expectEqual None (toIntRadix 10 "1_000"),
  expectEqual None (toIntRadix 10 " 1"),
  expectEqual None (toIntRadix 10 "1 "),
  expectEqual None (toIntRadix 10 "--1"),
  expectEqual None (toIntRadix 36 "é"),
]

test "toIntRadix refuses a digit outside the radix" = expectAll [
  expectEqual None (toIntRadix 2 "12"),
  expectEqual None (toIntRadix 16 "g"),
  expectEqual None (toIntRadix 10 "1a"),
  expectEqual (Some 35) (toIntRadix 36 "Z"),
]

test "toIntRadix refuses a radix outside 2 to 36" = expectAll [
  expectEqual None (toIntRadix 1 "0"),
  expectEqual None (toIntRadix 37 "0"),
  expectEqual None (toIntRadix 0 "0"),
  expectEqual None (toIntRadix (-10) "0"),
]

-- The text one past the largest `Int` is a one with zeros after it in
-- radix 2 and a 4 with zeros after it in radix 16; one past the smallest has
-- a final digit one higher.
test "the largest and smallest Int round-trip, and one past either is refused" = expectAll
  [
    expectEqual (Some intMaxBound) (toIntRadix 10 "4611686018427387903"),
    expectEqual (Some intMinBound) (toIntRadix 10 "-4611686018427387904"),
    expectEqual None (toIntRadix 10 "4611686018427387904"),
    expectEqual None (toIntRadix 10 "-4611686018427387905"),
    expectEqual (Some intMaxBound) (toIntRadix 2 (repeat 62 "1")),
    expectEqual (Some intMinBound) (toIntRadix 2 ("-1" ++ repeat 62 "0")),
    expectEqual None (toIntRadix 2 ("1" ++ repeat 62 "0")),
    expectEqual None (toIntRadix 2 ("-1" ++ repeat 61 "0" ++ "1")),
    expectEqual (Some intMaxBound) (toIntRadix 16 "3fffffffffffffff"),
    expectEqual (Some intMinBound) (toIntRadix 16 "-4000000000000000"),
    expectEqual None (toIntRadix 16 "4000000000000000"),
    expectEqual None (toIntRadix 16 "-4000000000000001"),
    expectEqual (Some intMaxBound) (toIntRadix 36 "z1ci99jj7473"),
    expectEqual (Some intMinBound) (toIntRadix 36 "-z1ci99jj7474"),
    expectEqual None (toIntRadix 36 "z1ci99jj7474"),
    expectEqual None (toIntRadix 36 "-z1ci99jj7475"),
    expectEqual None (toIntRadix 10 "99999999999999999999"),
    expectEqual None (toIntRadix 36 "zzzzzzzzzzzzzzzzzzzz"),
  ]

test "fromIntRadix writes the largest and smallest Int" = expectAll [
  expectEqual (Some "4611686018427387903") (fromIntRadix 10 intMaxBound),
  expectEqual (Some "-4611686018427387904") (fromIntRadix 10 intMinBound),
  expectEqual (Some ("-1" ++ repeat 62 "0")) (fromIntRadix 2 intMinBound),
  expectEqual (Some "-4000000000000000") (fromIntRadix 16 intMinBound),
  expectEqual (Some "-z1ci99jj7474") (fromIntRadix 36 intMinBound),
  expectEqual (Some "z1ci99jj7473") (fromIntRadix 36 intMaxBound),
]

roundTrips : Int -> Int -> Bool
roundTrips radix n = match fromIntRadix radix n
  None => False
  Some text => eq (toIntRadix radix text) (Some n)

prop "toIntRadix reads back fromIntRadix in a radix drawn from 2 to 36" (r : Int) (n : Int) =
  roundTrips (floorMod r 35 + 2) n

test "every radix round-trips the extremes and zero" = expectEach [
  ("max", expectTrue (all (r => roundTrips r intMaxBound) [2..=36])),
  ("min", expectTrue (all (r => roundTrips r intMinBound) [2..=36])),
  ("zero", expectTrue (all (r => roundTrips r 0) [2..=36])),
]

-- # Case-insensitive ASCII comparison

test "equalsIgnoreCaseAscii ignores the case of ASCII letters" = expectAll [
  expectTrue (equalsIgnoreCaseAscii "Content-Length" "content-length"),
  expectTrue (equalsIgnoreCaseAscii "ABC" "abc"),
  expectTrue (equalsIgnoreCaseAscii "aBc-1" "AbC-1"),
  expectTrue (equalsIgnoreCaseAscii "" ""),
]

test "equalsIgnoreCaseAscii is False for different lengths and letters" = expectAll
  [
    expectFalse (equalsIgnoreCaseAscii "a" "ab"),
    expectFalse (equalsIgnoreCaseAscii "ab" "a"),
    expectFalse (equalsIgnoreCaseAscii "" "a"),
    expectFalse (equalsIgnoreCaseAscii "abc" "abd"),
  ]

test "equalsIgnoreCaseAscii folds only the letters, not the bytes beside them" = expectAll
  [
    expectFalse (equalsIgnoreCaseAscii "@" "`"),
    expectFalse (equalsIgnoreCaseAscii "[" "{"),
    expectFalse (equalsIgnoreCaseAscii "A" "`"),
    expectFalse (equalsIgnoreCaseAscii "Z" "{"),
  ]

test "equalsIgnoreCaseAscii gives a non-ASCII character only itself" = expectAll
  [
    expectFalse (equalsIgnoreCaseAscii "É" "é"),
    expectTrue (equalsIgnoreCaseAscii "É" "É"),
    expectTrue (equalsIgnoreCaseAscii "aÉ→😀B" "AÉ→😀b"),
    expectFalse (equalsIgnoreCaseAscii "aÉ→😀B" "AÉ→😀é"),
    expectFalse (equalsIgnoreCaseAscii "é" "e"),
  ]

prop "equalsIgnoreCaseAscii agrees with comparing the lowered strings" (a : String) (b : String) =
  eq (equalsIgnoreCaseAscii a b) (eq (toLowerAscii a) (toLowerAscii b))

-- # The ASCII case forms

-- `Arbitrary String` generates non-ASCII text, so the agreement props map every
-- code point into the ASCII range first.
asciiOnly : String -> String
asciiOnly s =
  toChars s
    |> toList
    |> map (c =>
      optionOrPanic "an ASCII code point" (charFromCode (charCode c % 128)))
    |> fromChars

prop "toUpperAscii agrees with toUpper on ASCII input" (s : String) =
  toUpperAscii (asciiOnly s) == toUpper (asciiOnly s)

prop "toLowerAscii agrees with toLower on ASCII input" (s : String) =
  toLowerAscii (asciiOnly s) == toLower (asciiOnly s)

prop "toUpperAscii is idempotent" (s : String) =
  toUpperAscii (toUpperAscii s) == toUpperAscii s

prop "toLowerAscii is idempotent" (s : String) =
  toLowerAscii (toLowerAscii s) == toLowerAscii s

prop "toUpperAscii and toLowerAscii keep the code point length" (s : String) =
  eq (stringLength (toUpperAscii s)) (stringLength s)
    && eq (stringLength (toLowerAscii s)) (stringLength s)

prop "toLowerAscii of toUpperAscii is toLowerAscii" (s : String) =
  toLowerAscii (toUpperAscii s) == toLowerAscii s

test "toUpperAscii and toLowerAscii map the ASCII letters" = expectAll [
  expectEqual "HELLO, WORLD 123" (toUpperAscii "hello, World 123"),
  expectEqual "hello, world 123" (toLowerAscii "HELLO, World 123"),
]

test "toUpperAscii and toLowerAscii never change a non-ASCII code point" = expectAll
  [
    expectEqual "ß" (toUpperAscii "ß"),
    expectEqual "ß" (toLowerAscii "ß"),
    expectEqual "É" (toUpperAscii "É"),
    expectEqual "É" (toLowerAscii "É"),
    expectEqual "é" (toUpperAscii "é"),
    expectEqual "😀" (toUpperAscii "😀"),
    expectEqual "😀" (toLowerAscii "😀"),
    expectEqual "STRAßE" (toUpperAscii "straße"),
    expectEqual "hÉllo" (toLowerAscii "HÉllo"),
  ]

-- # toSeq

test "string toSeq yields the code points in order" = expectAll [
  expectEqual ['h', 'é', 'l', 'l', 'o'] (toList (toSeq "héllo")),
  expectEqual [] (toList (toSeq "")),
  expectEqual ['a', '😀', 'b'] (toList (toSeq "a😀b")),
]

big : Int
big = 100000

test "string toSeq over a string of 100000 code points" =
  let s = repeat big "é"
  expectAll [
    expectEqual big (length (toSeq s)),
    expectEqual ['é', 'é'] (toList (Q.take 2 (toSeq s))),
  ]

prop "string toSeq yields the code points that toChars does" (s : String) =
  toList (toSeq s) == toList (toChars s)

-- # indexOfFrom and indicesOf

test "indexOfFrom walks the occurrences of a needle one by one" =
  expectEqual
    [Some 2, Some 2, Some 3, None]
    (map (k => indexOfFrom k "l" "hello") [0, 2, 3, 4])

test "indexOfFrom reports a position in the whole string, not from the offset" =
  expectEqual (Some 6) (indexOfFrom 5 "ab" "ab xx ab")

test "indexOfFrom treats a negative offset as 0" =
  expectEqual (Some 0) (indexOfFrom (0 - 5) "h" "hello")

test "indexOfFrom past the end finds nothing" =
  expectEqual
    [None, None, None]
    [
      indexOfFrom 5 "o" "hello",
      indexOfFrom 6 "o" "hello",
      indexOfFrom 99 "" "hello",
    ]

test "indexOfFrom of an empty needle is the offset, clamped below, none past the end" =
  expectEqual
    [Some 0, Some 0, Some 2, Some 5, None]
    [
      indexOfFrom (0 - 3) "" "hello",
      indexOfFrom 0 "" "hello",
      indexOfFrom 2 "" "hello",
      indexOfFrom 5 "" "hello",
      indexOfFrom 6 "" "hello",
    ]

test "indexOfFrom of an empty needle in an empty string" =
  expectEqual [Some 0, None] [indexOfFrom 0 "" "", indexOfFrom 1 "" ""]

test "indexOfFrom of a needle longer than the rest of the string is None" =
  expectEqual None (indexOfFrom 3 "lo!" "hello")

test "indexOfFrom agrees with indexOf from offset 0" =
  expectEqual
    (map (n => indexOf n "abcabc") ["a", "ca", "c!", ""])
    (map (n => indexOfFrom 0 n "abcabc") ["a", "ca", "c!", ""])

test "indexOfFrom counts codepoints past two-, three- and four-byte characters" =
  expectEqual
    [Some 1, Some 2, Some 3, Some 4, None, None]
    [
      indexOfFrom 0 "é" "aé€😀b",
      indexOfFrom 2 "€" "aé€😀b",
      indexOfFrom 3 "😀" "aé€😀b",
      indexOfFrom 1 "b" "aé€😀b",
      indexOfFrom 2 "é" "aé€😀b",
      indexOfFrom 1 "a" "aé€😀b",
    ]

test "indexOfFrom skips earlier multibyte occurrences" =
  expectEqual
    [Some 1, Some 3, Some 5, Some 4]
    [
      indexOfFrom 1 "é" "ééé€€😀😀",
      indexOfFrom 3 "€" "ééé€€😀😀",
      indexOfFrom 5 "😀" "ééé€€😀😀",
      indexOfFrom 2 "€😀" "ééé€€😀😀",
    ]

test "indexOfFrom finds a needle that straddles the end of the first window" =
  expectEqual
    [Some 65, Some 65]
    [
      indexOfFrom 0 "abc" (repeat 65 "." ++ "abc"),
      indexOfFrom 0 "abc" (repeat 65 "é" ++ "abc"),
    ]

test "indexOfFrom finds a hit far past the first window" =
  expectEqual (Some 5000) (indexOfFrom 3 "xy" (repeat 5000 "." ++ "xy" ++ ".."))

test "indexOfFrom finds a multibyte hit far past the first window" =
  expectEqual (Some 3001) (indexOfFrom 7 "日本" (repeat 3000 "é" ++ "a日本é"))

test "indexOfFrom misses an absent needle in a long string" =
  expectEqual
    [None, None]
    [
      indexOfFrom 10 "xy" (repeat 5000 "x"),
      indexOfFrom 10 "xy" (repeat 5000 "é"),
    ]

test "indicesOf finds each occurrence" =
  expectEqual [0, 3, 5] (indicesOf "ab" "abxabab")

test "indicesOf does not report overlapping matches" =
  expectEqual
    [[0, 2], [0, 2], [0]]
    (map (h => indicesOf "aa" h) ["aaaa", "aaaaa", "aaa"])

test "indicesOf of an empty needle is empty" =
  expectEqual [[], []] [indicesOf "" "hello", indicesOf "" ""]

test "indicesOf of an absent or too long needle is empty" =
  expectEqual
    [[], [], []]
    [indicesOf "z" "hello", indicesOf "hello!" "hello", indicesOf "a" ""]

test "indicesOf counts codepoints past multibyte characters" =
  expectEqual
    [[0, 2, 3], [0, 3, 5], [1, 3], [4, 5]]
    [
      indicesOf "é" "éaéé",
      indicesOf "日本" "日本語日本日本",
      indicesOf "😀" "a😀b😀",
      indicesOf "b" "aé€😀bb",
    ]

test "indicesOf finds every match of a dense long string" =
  expectEqual
    (map (* 100) [0..=199])
    (indicesOf "x" (repeat 200 ("x" ++ repeat 99 "é")))

test "indicesOf finds a match that straddles a window end" =
  expectEqual
    [[65, 200], [65, 200]]
    (map
      (c => indicesOf "abc" (join "abc" [repeat 65 c, repeat 132 c, ""]))
      [".", "é"])

-- A string of the characters `pieceAt` names: ASCII and two-, three- and
-- four-byte characters.
searchSample : List Int -> String
searchSample ks = join "" (map (k => pieceAt (abs k % 5)) ks)

pieceAt : Int -> String
pieceAt 0 = "a"
pieceAt 1 = "b"
pieceAt 2 = "é"
pieceAt 3 = "日"
pieceAt _ = "😀"

searchNeedles : List String
searchNeedles = ["a", "aa", "ab", "ba", "é", "éé", "日a", "😀", "b😀a", "abab"]

prop "indicesOf has as many positions as countOccurrences counts" (ks : List Int) =
  let h = searchSample ks
  all (n => length (indicesOf n h) == countOccurrences n h) searchNeedles

prop "every position indicesOf returns holds the needle, and they do not overlap" (ks : List Int) =
  let h = searchSample ks
  all (n => matchesAt n h (indicesOf n h)) searchNeedles

-- Whether `h` holds `n` at each of the positions, and no two of them are
-- closer together than the length of `n`.
matchesAt : String -> String -> List Int -> Bool
matchesAt n h ps =
  let m = stringLength n
  all (p => stringSlice p (p + m) h == n) ps
    && all (p => all (q => q <= p || q >= p + m) ps) ps

-- # Effectful predicates

-- The characters a walk handed to its predicate, in call order, with the
-- walk's answer. The predicate sleeps for no time, which gives it an effect
-- its type shows.
askedBy : ((Char -> <Clock> Bool) -> <Clock> a) -> <Clock> (a, List Char)
askedBy walk =
  let asked : Ref (List Char) = Ref []
  let isA c =
    sleepMs 0
    asked := c :: !asked
    c == 'a'
  let answer = walk isA
  (answer, L.reverse !asked)

test "a prefix walk stops asking at the first character that fails" = expectEach
  [
    (
      "takeWhile",
      expectEqual ("aa", ['a', 'a', 'b']) (askedBy (p => S.takeWhile p "aabab")),
    ),
    (
      "dropWhile",
      expectEqual
        ("bab", ['a', 'a', 'b'])
        (askedBy (p => S.dropWhile p "aabab")),
    ),
    (
      "span",
      expectEqual
        (("aa", "bab"), ['a', 'a', 'b'])
        (askedBy (p => S.span p "aabab")),
    ),
    (
      "all",
      expectEqual (False, ['a', 'a', 'b']) (askedBy (p => S.all p "aabab")),
    ),
  ]

test "a search stops asking at the first character that satisfies" = expectEach
  [
    ("any", expectEqual (True, ['b', 'a']) (askedBy (p => S.any p "bab"))),
    (
      "find",
      expectEqual (Some 'a', ['b', 'a']) (askedBy (p => S.find p "bab")),
    ),
    (
      "findIndex",
      expectEqual (Some 1, ['b', 'a']) (askedBy (p => S.findIndex p "bab")),
    ),
  ]

test "a suffix walk and a count ask every character once, from the first" = expectEach
  [
    (
      "takeWhileEnd",
      expectEqual ("a", ['a', 'b', 'a']) (askedBy (p => S.takeWhileEnd p "aba")),
    ),
    (
      "dropWhileEnd",
      expectEqual
        ("ab", ['a', 'b', 'a'])
        (askedBy (p => S.dropWhileEnd p "aba")),
    ),
    (
      "countWhere",
      expectEqual (2, ['a', 'b', 'a']) (askedBy (p => S.countWhere p "aba")),
    ),
  ]
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("string") ((mem "StrCursor" false) (mem "caseChunk" false) (mem "isSpace" false) (mem "isAlphaAscii" false) (mem "isAlphaNumAscii" false) (mem "isUpperAscii" false) (mem "isLowerAscii" false) (mem "isPunctAscii" false) (mem "toChars" false) (mem "byteLength" false) (mem "center" false) (mem "countOccurrences" false) (mem "cutBetween" false) (mem "dedent" false) (mem "drop" false) (mem "endsWith" false) (mem "fromChars" false) (mem "groupThousands" false) (mem "indent" false) (mem "repeat" false) (mem "replaceOnce" false) (mem "indexOf" false) (mem "indexOfFrom" false) (mem "indicesOf" false) (mem "join" false) (mem "lastIndexOf" false) (mem "lines" false) (mem "padLeft" false) (mem "padRight" false) (mem "replaceFirst" false) (mem "replaceAll" false) (mem "reverse" false) (mem "nextChar" false) (mem "sliceBetween" false) (mem "startCursor" false) (mem "split" false) (mem "splitAt" false) (mem "splitOnce" false) (mem "toSeq" false) (mem "startsWith" false) (mem "stripCR" false) (mem "stripPrefix" false) (mem "stripSuffix" false) (mem "take" false) (mem "toInt" false) (mem "toLower" false) (mem "toUpper" false) (mem "toFixed" false) (mem "toSignificant" false) (mem "toLowerAscii" false) (mem "toUpperAscii" false) (mem "trim" false) (mem "trimAscii" false) (mem "trimLeft" false) (mem "trimRight" false) (mem "unlines" false) (mem "unwords" false) (mem "words" false) (mem "equalsIgnoreCaseAscii" false) (mem "fromIntRadix" false) (mem "toIntRadix" false) (mem "capitalize" false))))
(DUse false (UseAlias ("string") "S"))
(DUse false (UseAlias ("list") "L"))
(DUse false (UseGroup ("math") ((mem "floorMod" false))))
(DUse false (UseAlias ("seq") "Q"))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEach" false) (mem "expectEqual" false) (mem "expectFalse" false) (mem "expectNotEqual" false) (mem "expectTrue" false))))
(DTest false "lastIndexOf finds overlapping occurrences" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 1)))) (EApp (EApp (EVar "lastIndexOf") (ELit (LString "aa"))) (ELit (LString "aaa")))))
(DTest false "lastIndexOf counts codepoints, not bytes" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 2)))) (EApp (EApp (EVar "lastIndexOf") (ELit (LString "é"))) (ELit (LString "éaé")))))
(DTest false "lastIndexOf of an empty needle is the end of the string" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 5)))) (EApp (EApp (EVar "lastIndexOf") (ELit (LString ""))) (ELit (LString "héllo")))))
(DTest false "lastIndexOf of an absent needle is None" (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "lastIndexOf") (ELit (LString "z"))) (ELit (LString "hello")))))
(DTest false "countOccurrences does not count overlaps" (EApp (EApp (EVar "expectEqual") (ELit (LInt 2))) (EApp (EApp (EVar "countOccurrences") (ELit (LString "aa"))) (ELit (LString "aaaaa")))))
(DTest false "countOccurrences of an absent needle is 0" (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EApp (EVar "countOccurrences") (ELit (LString "z"))) (ELit (LString "hello")))))
(DTest false "replaceAll replaces non-overlapping occurrences left to right" (EApp (EApp (EVar "expectEqual") (ELit (LString "bba"))) (EApp (EApp (EApp (EVar "replaceAll") (ELit (LString "aa"))) (ELit (LString "b"))) (ELit (LString "aaaaa")))))
(DTest false "replaceAll handles multibyte needles" (EApp (EApp (EVar "expectEqual") (ELit (LString "-a-"))) (EApp (EApp (EApp (EVar "replaceAll") (ELit (LString "日"))) (ELit (LString "-"))) (ELit (LString "日a日")))))
(DTest false "replaceAll with an absent needle leaves the string alone" (EApp (EApp (EVar "expectEqual") (ELit (LString "hello"))) (EApp (EApp (EApp (EVar "replaceAll") (ELit (LString "z"))) (ELit (LString "y"))) (ELit (LString "hello")))))
(DTest false "replaceAll can delete" (EApp (EApp (EVar "expectEqual") (ELit (LString "hllo"))) (EApp (EApp (EApp (EVar "replaceAll") (ELit (LString "e"))) (ELit (LString ""))) (ELit (LString "hello")))))
(DTest false "stringSlice takes the codepoints in a half-open range" (EApp (EApp (EVar "expectEqual") (ELit (LString "cd"))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 2))) (ELit (LInt 4))) (ELit (LString "abcdef")))))
(DTest false "stringSlice counts codepoints, not bytes" (EApp (EApp (EVar "expectEqual") (ELit (LString "él"))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (ELit (LInt 3))) (ELit (LString "héllo")))))
(DTest false "stringSlice of a wide-character tail" (EApp (EApp (EVar "expectEqual") (ELit (LString "本語"))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (ELit (LInt 3))) (ELit (LString "日本語")))))
(DTest false "stringSlice clamps both ends to the string" (EApp (EApp (EVar "expectEqual") (ELit (LString "ab"))) (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 2)))) (ELit (LInt 2))) (ELit (LString "abc")))))
(DTest false "stringSlice past the end is empty" (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 4))) (ELit (LInt 99))) (ELit (LString "abc")))))
(DTest false "stringSlice with the end before the start is empty" (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 2))) (ELit (LInt 1))) (ELit (LString "abc")))))
(DTest false "stringSlice of a multibyte string is right in either walk direction" (EBlock (DoLet false false (PVar "s") (ELit (LString "aé日😀z"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "a")) (ELit (LString "é")) (ELit (LString "日")) (ELit (LString "😀")) (ELit (LString "z")) (ELit (LString "😀")) (ELit (LString "日")) (ELit (LString "é")) (ELit (LString "a")))) (EListLit (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "s")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (ELit (LInt 2))) (EVar "s")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 2))) (ELit (LInt 3))) (EVar "s")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 3))) (ELit (LInt 4))) (EVar "s")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 4))) (ELit (LInt 5))) (EVar "s")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 3))) (ELit (LInt 4))) (EVar "s")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 2))) (ELit (LInt 3))) (EVar "s")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (ELit (LInt 2))) (EVar "s")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "s")))))))
(DTest false "stringSlice stays right when two multibyte strings alternate" (EBlock (DoLet false false (PVar "s") (ELit (LString "éaé日"))) (DoLet false false (PVar "t") (ELit (LString "日éa😀"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "日")) (ELit (LString "é")) (ELit (LString "é")) (ELit (LString "a")) (ELit (LString "日")) (ELit (LString "😀")))) (EListLit (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 3))) (ELit (LInt 4))) (EVar "s")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (ELit (LInt 2))) (EVar "t")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 2))) (ELit (LInt 3))) (EVar "s")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 2))) (ELit (LInt 3))) (EVar "t")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "t")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 3))) (ELit (LInt 4))) (EVar "t")))))))
(DTest false "stringSlice jumps far in both directions on a multibyte string" (EBlock (DoLet false false (PVar "s") (ELit (LString "日本語日本語日本語"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "語")) (ELit (LString "日")) (ELit (LString "語")) (ELit (LString "日本語")))) (EListLit (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 8))) (ELit (LInt 9))) (EVar "s")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "s")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 5))) (ELit (LInt 6))) (EVar "s")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 6))) (ELit (LInt 9))) (EVar "s")))))))
(DTest false "stringSlice of the whole cell and of its ends" (EBlock (DoLet false false (PVar "s") (ELit (LString "aé日😀"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (EVar "s") (ELit (LString "")) (ELit (LString "")) (EVar "s") (ELit (LString "😀")) (ELit (LString "a")))) (EListLit (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 4))) (EVar "s")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 4))) (ELit (LInt 4))) (EVar "s")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 0))) (EVar "s")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 99))) (EVar "s")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 3))) (ELit (LInt 4))) (EVar "s")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "s")))))))
(DTest false "byteLength of the empty string is 0" (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "byteLength") (ELit (LString "")))))
(DTest false "byteLength counts UTF-8 bytes, not codepoints" (EApp (EApp (EVar "expectEqual") (ELit (LInt 6))) (EApp (EVar "byteLength") (ELit (LString "héllo")))))
(DTest false "byteLength of a four-byte codepoint is 4" (EApp (EApp (EVar "expectEqual") (ELit (LInt 4))) (EApp (EVar "byteLength") (ELit (LString "😀")))))
(DTest false "byteLength of ASCII equals its codepoint count" (EApp (EApp (EVar "expectEqual") (ELit (LInt 5))) (EApp (EVar "byteLength") (ELit (LString "hello")))))
(DTest false "byteLength of a string that is a slice of a multibyte cell" (EApp (EApp (EVar "expectEqual") (ELit (LInt 3))) (EApp (EVar "byteLength") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (ELit (LInt 2))) (ELit (LString "é日本"))))))
(DTest false "take 0 is empty" (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EApp (EVar "take") (ELit (LInt 0))) (ELit (LString "héllo")))))
(DTest false "take a negative count is empty" (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EApp (EVar "take") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 2)))) (ELit (LString "abc")))))
(DTest false "take past the end is the whole string" (EApp (EApp (EVar "expectEqual") (ELit (LString "é日"))) (EApp (EApp (EVar "take") (ELit (LInt 99))) (ELit (LString "é日")))))
(DTest false "take counts codepoints across multibyte text" (EApp (EApp (EVar "expectEqual") (ELit (LString "aé日"))) (EApp (EApp (EVar "take") (ELit (LInt 3))) (ELit (LString "aé日😀")))))
(DTest false "take of an empty string is empty" (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EApp (EVar "take") (ELit (LInt 3))) (ELit (LString "")))))
(DTest false "drop 0 is the whole string" (EApp (EApp (EVar "expectEqual") (ELit (LString "héllo"))) (EApp (EApp (EVar "drop") (ELit (LInt 0))) (ELit (LString "héllo")))))
(DTest false "drop a negative count is the whole string" (EApp (EApp (EVar "expectEqual") (ELit (LString "abc"))) (EApp (EApp (EVar "drop") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 2)))) (ELit (LString "abc")))))
(DTest false "drop past the end is empty" (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EApp (EVar "drop") (ELit (LInt 99))) (ELit (LString "abc")))))
(DTest false "drop counts codepoints across multibyte text" (EApp (EApp (EVar "expectEqual") (ELit (LString "日"))) (EApp (EApp (EVar "drop") (ELit (LInt 1))) (ELit (LString "é日")))))
(DTest false "drop of an empty string is empty" (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EApp (EVar "drop") (ELit (LInt 3))) (ELit (LString "")))))
(DTest false "split starts at the first matching codepoint and resumes after the whole separator" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "前🐟")) (ELit (LString "尾")) (ELit (LString "")))) (EApp (EApp (EVar "split") (ELit (LString "βα"))) (ELit (LString "前🐟βα尾βα")))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "")) (ELit (LString "")) (ELit (LString "a")))) (EApp (EApp (EVar "split") (ELit (LString "aa"))) (ELit (LString "aaaaa")))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "前")) (ELit (LString "後")))) (EApp (EApp (EVar "split") (ELit (LString "\0"))) (ELit (LString "前\0後")))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "前🐟")))) (EApp (EApp (EVar "split") (ELit (LString ""))) (ELit (LString "前🐟")))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "前🐟")))) (EApp (EApp (EVar "split") (ELit (LString "β"))) (ELit (LString "前🐟")))))))
(DTest false "split tells a separator from text that begins like it" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "è")) (ELit (LString "")))) (EApp (EApp (EVar "split") (ELit (LString "é"))) (ELit (LString "èé")))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "a")) (ELit (LString "")))) (EApp (EApp (EVar "split") (ELit (LString "ab"))) (ELit (LString "aab")))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "xa")))) (EApp (EApp (EVar "split") (ELit (LString "ab"))) (ELit (LString "xa")))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "a")) (ELit (LString "b")))) (EApp (EApp (EVar "split") (ELit (LString "日"))) (ELit (LString "a日b")))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "")) (ELit (LString "é")) (ELit (LString "")))) (EApp (EApp (EVar "split") (ELit (LString "日本"))) (ELit (LString "日本é日本")))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "日")) (ELit (LString "本")))) (EApp (EApp (EVar "split") (ELit (LString "é"))) (ELit (LString "日é本")))))))
(DTypeSig false "sepPool" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "sepPool" () (EListLit (ELit (LString "a")) (ELit (LString "\n")) (ELit (LString "é")) (ELit (LString "日")) (ELit (LString "aa")) (ELit (LString "a\n")) (ELit (LString "éa")) (ELit (LString "日é")) (ELit (LString "\r日"))))
(DProp false "the pieces of a split, joined with the separator, are the string" ((pp "ks" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "lineSample") (EVar "ks"))) (DoExpr (EApp (EApp (EVar "all") (ELam ((PVar "sep")) (EBinOp "==" (EApp (EApp (EVar "join") (EVar "sep")) (EApp (EApp (EVar "split") (EVar "sep")) (EVar "s"))) (EVar "s")))) (EVar "sepPool")))))
(DProp false "split yields one more piece than there are separators" ((pp "ks" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "lineSample") (EVar "ks"))) (DoExpr (EApp (EApp (EVar "all") (ELam ((PVar "sep")) (EBinOp "==" (EApp (EVar "length") (EApp (EApp (EVar "split") (EVar "sep")) (EVar "s"))) (EBinOp "+" (EApp (EApp (EVar "countOccurrences") (EVar "sep")) (EVar "s")) (ELit (LInt 1)))))) (EVar "sepPool")))))
(DProp false "splitOnce gives the first piece of a split and the rest joined back" ((pp "ks" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "lineSample") (EVar "ks"))) (DoExpr (EApp (EApp (EVar "all") (ELam ((PVar "sep")) (EMatch (EApp (EApp (EVar "split") (EVar "sep")) (EVar "s")) (arm (PList PWild) () (EBinOp "==" (EApp (EApp (EVar "splitOnce") (EVar "sep")) (EVar "s")) (EVar "None"))) (arm (PCons (PVar "first") (PVar "rest")) () (EBinOp "==" (EApp (EApp (EVar "splitOnce") (EVar "sep")) (EVar "s")) (EApp (EVar "Some") (ETuple (EVar "first") (EApp (EApp (EVar "join") (EVar "sep")) (EVar "rest")))))) (arm (PList) () (EVar "False"))))) (EVar "sepPool")))))
(DTest false "splitOnce of an empty separator splits at the start" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (ELit (LString "")) (ELit (LString "abc"))))) (EApp (EApp (EVar "splitOnce") (ELit (LString ""))) (ELit (LString "abc")))))
(DProp false "replaceAll is a split joined with the replacement" ((pp "ks" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "lineSample") (EVar "ks"))) (DoExpr (EApp (EApp (EVar "all") (ELam ((PVar "sep")) (EBinOp "==" (EApp (EApp (EApp (EVar "replaceAll") (EVar "sep")) (ELit (LString "<>"))) (EVar "s")) (EApp (EApp (EVar "join") (ELit (LString "<>"))) (EApp (EApp (EVar "split") (EVar "sep")) (EVar "s")))))) (EVar "sepPool")))))
(DTest false "replaceAll keeps the text around a needle that begins twice" (EApp (EApp (EVar "expectEqual") (ELit (LString "aXX a"))) (EApp (EApp (EApp (EVar "replaceAll") (ELit (LString "ab"))) (ELit (LString "X"))) (ELit (LString "aabab a")))))
(DTest false "splitAt 0 gives an empty head" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "")) (ELit (LString "日本")))) (EApp (EApp (EVar "splitAt") (ELit (LInt 0))) (ELit (LString "日本")))))
(DTest false "splitAt a negative count gives an empty head" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "")) (ELit (LString "ab")))) (EApp (EApp (EVar "splitAt") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (ELit (LString "ab")))))
(DTest false "splitAt past the end gives an empty tail" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "é日")) (ELit (LString "")))) (EApp (EApp (EVar "splitAt") (ELit (LInt 9))) (ELit (LString "é日")))))
(DTest false "splitAt splits between codepoints of multibyte text" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "aé")) (ELit (LString "日")))) (EApp (EApp (EVar "splitAt") (ELit (LInt 2))) (ELit (LString "aé日")))))
(DTest false "splitAt of an empty string is two empty strings" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "")) (ELit (LString "")))) (EApp (EApp (EVar "splitAt") (ELit (LInt 0))) (ELit (LString "")))))
(DTest false "splitAt pieces rejoin to the original" (EBlock (DoLet false false (PVar "s") (ELit (LString "aé日😀z"))) (DoLet false false (PTuple (PVar "h") (PVar "t")) (EApp (EApp (EVar "splitAt") (ELit (LInt 3))) (EVar "s"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EVar "s")) (EBinOp "++" (EVar "h") (EVar "t"))))))
(DTest false "fromChars of no characters is empty" (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EVar "fromChars") (EListLit))))
(DTest false "fromChars encodes each codepoint once" (EApp (EApp (EVar "expectEqual") (ELit (LString "aé日😀"))) (EApp (EVar "fromChars") (EListLit (ELit (LChar "a")) (ELit (LChar "é")) (ELit (LChar "日")) (ELit (LChar "😀"))))))
(DTest false "fromChars counts codepoints, not bytes" (EApp (EApp (EVar "expectEqual") (ELit (LInt 4))) (EApp (EVar "stringLength") (EApp (EVar "fromChars") (EListLit (ELit (LChar "a")) (ELit (LChar "é")) (ELit (LChar "日")) (ELit (LChar "😀")))))))
(DTest false "fromChars result slices by codepoint" (EApp (EApp (EVar "expectEqual") (ELit (LString "é日"))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (ELit (LInt 3))) (EApp (EVar "fromChars") (EListLit (ELit (LChar "a")) (ELit (LChar "é")) (ELit (LChar "日")) (ELit (LChar "😀")))))))
(DTest false "fromChars of only multibyte characters" (EApp (EApp (EVar "expectEqual") (ELit (LInt 2))) (EApp (EVar "stringLength") (EApp (EVar "fromChars") (EListLit (ELit (LChar "😀")) (ELit (LChar "😀")))))))
(DTest false "padLeft fills on the left and leaves a long string alone" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "...ab")) (ELit (LString "abc")))) (ETuple (EApp (EApp (EApp (EVar "padLeft") (ELit (LInt 5))) (ELit (LChar "."))) (ELit (LString "ab"))) (EApp (EApp (EApp (EVar "padLeft") (ELit (LInt 2))) (ELit (LChar "."))) (ELit (LString "abc"))))))
(DTest false "padLeft with a width at or below zero is unchanged" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "ab")) (ELit (LString "ab")))) (ETuple (EApp (EApp (EApp (EVar "padLeft") (ELit (LInt 0))) (ELit (LChar "."))) (ELit (LString "ab"))) (EApp (EApp (EApp (EVar "padLeft") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 3)))) (ELit (LChar "."))) (ELit (LString "ab"))))))
(DTest false "padLeft of the empty string" (EApp (EApp (EVar "expectEqual") (ELit (LString "..."))) (EApp (EApp (EApp (EVar "padLeft") (ELit (LInt 3))) (ELit (LChar "."))) (ELit (LString "")))))
(DTest false "padLeft counts codepoints for a multibyte pad character" (EApp (EApp (EVar "expectEqual") (ELit (LString "日日ab"))) (EApp (EApp (EApp (EVar "padLeft") (ELit (LInt 4))) (ELit (LChar "日"))) (ELit (LString "ab")))))
(DTest false "padRight fills on the right and leaves a long string alone" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "ab...")) (ELit (LString "abc")))) (ETuple (EApp (EApp (EApp (EVar "padRight") (ELit (LInt 5))) (ELit (LChar "."))) (ELit (LString "ab"))) (EApp (EApp (EApp (EVar "padRight") (ELit (LInt 2))) (ELit (LChar "."))) (ELit (LString "abc"))))))
(DTest false "padRight with a width at or below zero is unchanged" (EApp (EApp (EVar "expectEqual") (ELit (LString "ab"))) (EApp (EApp (EApp (EVar "padRight") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 3)))) (ELit (LChar "."))) (ELit (LString "ab")))))
(DTest false "padRight counts codepoints for a multibyte pad character" (EApp (EApp (EVar "expectEqual") (ELit (LString "é→→→"))) (EApp (EApp (EApp (EVar "padRight") (ELit (LInt 4))) (ELit (LChar "→"))) (ELit (LString "é")))))
(DTest false "center puts the odd pad character on the right" (EApp (EApp (EVar "expectEqual") (ELit (LString ".ab.."))) (EApp (EApp (EApp (EVar "center") (ELit (LInt 5))) (ELit (LChar "."))) (ELit (LString "ab")))))
(DTest false "center splits an even pad evenly" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "..ab..")) (ELit (LString ".ab.")))) (ETuple (EApp (EApp (EApp (EVar "center") (ELit (LInt 6))) (ELit (LChar "."))) (ELit (LString "ab"))) (EApp (EApp (EApp (EVar "center") (ELit (LInt 4))) (ELit (LChar "."))) (ELit (LString "ab"))))))
(DTest false "center of the empty string" (EApp (EApp (EVar "expectEqual") (ELit (LString "..."))) (EApp (EApp (EApp (EVar "center") (ELit (LInt 3))) (ELit (LChar "."))) (ELit (LString "")))))
(DTest false "center with a width at or below the length is unchanged" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "abc")) (ELit (LString "abc")))) (ETuple (EApp (EApp (EApp (EVar "center") (ELit (LInt 2))) (ELit (LChar "."))) (ELit (LString "abc"))) (EApp (EApp (EApp (EVar "center") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (ELit (LChar "."))) (ELit (LString "abc"))))))
(DTest false "replace of an empty needle is unchanged" (EApp (EApp (EVar "expectEqual") (ELit (LString "hi"))) (EApp (EApp (EApp (EVar "replaceFirst") (ELit (LString ""))) (ELit (LString "x"))) (ELit (LString "hi")))))
(DTest false "replace of an absent needle is unchanged" (EApp (EApp (EVar "expectEqual") (ELit (LString "hello"))) (EApp (EApp (EApp (EVar "replaceFirst") (ELit (LString "z"))) (ELit (LString "y"))) (ELit (LString "hello")))))
(DTest false "replace touches only the first occurrence" (EApp (EApp (EVar "expectEqual") (ELit (LString "ba"))) (EApp (EApp (EApp (EVar "replaceFirst") (ELit (LString "aa"))) (ELit (LString "b"))) (ELit (LString "aaa")))))
(DTest false "replace counts codepoints around a multibyte hit" (EApp (EApp (EVar "expectEqual") (ELit (LString "a-b日"))) (EApp (EApp (EApp (EVar "replaceFirst") (ELit (LString "日"))) (ELit (LString "-"))) (ELit (LString "a日b日")))))
(DTest false "replace can delete the first occurrence" (EApp (EApp (EVar "expectEqual") (ELit (LString "xy"))) (EApp (EApp (EApp (EVar "replaceFirst") (ELit (LString "ab"))) (ELit (LString ""))) (ELit (LString "xaby")))))
(DTest false "lines of the empty string is one empty line" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "")))) (EApp (EVar "lines") (ELit (LString "")))))
(DTest false "lines removes one trailing carriage return per line" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "a")) (ELit (LString "b")) (ELit (LString "")))) (EApp (EVar "lines") (ELit (LString "a\r\nb\r\n")))))
(DTest false "lines keeps a second carriage return" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "a\r")) (ELit (LString "b")))) (EApp (EVar "lines") (ELit (LString "a\r\r\nb")))))
(DTest false "lines of a lone carriage return is one empty line" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "")))) (EApp (EVar "lines") (ELit (LString "\r")))))
(DTest false "lines does not split on a bare carriage return" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "a\rb")))) (EApp (EVar "lines") (ELit (LString "a\rb")))))
(DTest false "lines of multibyte text with carriage returns" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "é")) (ELit (LString "日")))) (EApp (EVar "lines") (ELit (LString "é\r\n日\r")))))
(DTypeSig false "linePool" (TyApp (TyCon "Array") (TyCon "Char")))
(DFunDef false "linePool" () (EApp (EVar "toChars") (ELit (LString "a\n\ré日"))))
(DTypeSig false "lineSample" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "String")))
(DFunDef false "lineSample" ((PVar "ks")) (EApp (EVar "fromChars") (EApp (EApp (EVar "map") (ELam ((PVar "k")) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "%" (EApp (EVar "abs") (EVar "k")) (EApp (EVar "arrayLength") (EVar "linePool")))) (EVar "linePool")))) (EVar "ks"))))
(DProp false "lines is the newline split, one trailing carriage return off each piece" ((pp "ks" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "lineSample") (EVar "ks"))) (DoExpr (EBinOp "==" (EApp (EVar "lines") (EVar "s")) (EApp (EApp (EVar "map") (EVar "stripCR")) (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EVar "s")))))))
(DTest false "unlines of no lines is empty" (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EVar "unlines") (EListLit))))
(DTest false "unlines ends every line, including empty ones" (EApp (EApp (EVar "expectEqual") (ELit (LString "\n\n"))) (EApp (EVar "unlines") (EListLit (ELit (LString "")) (ELit (LString ""))))))
(DTest false "unlines keeps a carriage return inside a line" (EApp (EApp (EVar "expectEqual") (ELit (LString "a\r\n"))) (EApp (EVar "unlines") (EListLit (ELit (LString "a\r"))))))
(DTest false "trim removes both ends" (EApp (EApp (EVar "expectEqual") (ELit (LString "hi"))) (EApp (EVar "trim") (ELit (LString "  hi  ")))))
(DTest false "trimLeft keeps the trailing whitespace" (EApp (EApp (EVar "expectEqual") (ELit (LString "hi  "))) (EApp (EVar "trimLeft") (ELit (LString "  hi  ")))))
(DTest false "trimRight keeps the leading whitespace" (EApp (EApp (EVar "expectEqual") (ELit (LString "  hi"))) (EApp (EVar "trimRight") (ELit (LString "  hi  ")))))
(DTest false "trim of the empty string is empty" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "")) (ELit (LString "")) (ELit (LString "")))) (ETuple (EApp (EVar "trim") (ELit (LString ""))) (EApp (EVar "trimLeft") (ELit (LString ""))) (EApp (EVar "trimRight") (ELit (LString ""))))))
(DTest false "trim of all-space is empty" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "")) (ELit (LString "")) (ELit (LString "")))) (ETuple (EApp (EVar "trim") (ELit (LString "   \t"))) (EApp (EVar "trimLeft") (ELit (LString "   \t"))) (EApp (EVar "trimRight") (ELit (LString "   \t"))))))
(DTest false "trim of no whitespace is the string" (EApp (EApp (EVar "expectEqual") (ELit (LString "hi"))) (EApp (EVar "trim") (ELit (LString "hi")))))
(DTest false "trim with only leading space" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "a")) (ELit (LString "a")) (ELit (LString " a")))) (ETuple (EApp (EVar "trim") (ELit (LString " a"))) (EApp (EVar "trimLeft") (ELit (LString " a"))) (EApp (EVar "trimRight") (ELit (LString " a"))))))
(DTest false "trim with only trailing space" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "a")) (ELit (LString "a \t")) (ELit (LString "a")))) (ETuple (EApp (EVar "trim") (ELit (LString "a \t"))) (EApp (EVar "trimLeft") (ELit (LString "a \t"))) (EApp (EVar "trimRight") (ELit (LString "a \t"))))))
(DTest false "trim of a multibyte body keeps its codepoints" (EApp (EApp (EVar "expectEqual") (ELit (LString "héllo→"))) (EApp (EVar "trim") (ELit (LString "  héllo→ ")))))
(DTest false "trimRight of a multibyte tail with spaces" (EApp (EApp (EVar "expectEqual") (ELit (LString "日本語"))) (EApp (EVar "trimRight") (ELit (LString "日本語 \n")))))
(DTest false "trimLeft of a multibyte head with spaces" (EApp (EApp (EVar "expectEqual") (ELit (LString "→ x"))) (EApp (EVar "trimLeft") (ELit (LString "\t→ x")))))
(DTest false "trim treats tab, newline, carriage return and vertical tab as space" (EApp (EApp (EVar "expectEqual") (ELit (LString "x"))) (EApp (EVar "trim") (ELit (LString "\r\n\t\u{0b}\u{0c} x \r\n")))))
(DTest false "trim removes a no-break space" (EApp (EApp (EVar "expectEqual") (ELit (LString "x"))) (EApp (EVar "trim") (ELit (LString " x")))))
(DTypeSig false "edged" (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "edged" ((PVar "k")) (EApp (EApp (EVar "map") (ELam ((PVar "c")) (EApp (EVar "fromChars") (EListLit (EVar "c") (ELit (LChar "x")) (EVar "c"))))) (EApp (EVar "charFromCode") (EVar "k"))))
(DTest false "trimAscii removes code points 9 to 13 and 32 from both ends" (EApp (EVar "expectEach") (EApp (EApp (EVar "map") (ELam ((PVar "k")) (ETuple (EApp (EVar "intToString") (EVar "k")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "x")))) (EApp (EApp (EVar "map") (EVar "trimAscii")) (EApp (EVar "edged") (EVar "k"))))))) (EListLit (ELit (LInt 9)) (ELit (LInt 10)) (ELit (LInt 11)) (ELit (LInt 12)) (ELit (LInt 13)) (ELit (LInt 32))))))
(DTest false "trimAscii keeps the separators 28 to 31 and the non-ASCII spaces" (EApp (EVar "expectEach") (EApp (EApp (EVar "map") (ELam ((PVar "k")) (ETuple (EApp (EVar "intToString") (EVar "k")) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectNotEqual") (EVar "None")) (EApp (EVar "edged") (EVar "k"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "edged") (EVar "k"))) (EApp (EApp (EVar "map") (EVar "trimAscii")) (EApp (EVar "edged") (EVar "k"))))))))) (EListLit (ELit (LInt 28)) (ELit (LInt 29)) (ELit (LInt 30)) (ELit (LInt 31)) (ELit (LInt 133)) (ELit (LInt 160)) (ELit (LInt 12288))))))
(DTest false "trimAscii keeps an interior space and gives empty for blank input" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "interior")) (EApp (EApp (EVar "expectEqual") (ELit (LString "a b"))) (EApp (EVar "trimAscii") (ELit (LString "a b"))))) (ETuple (ELit (LString "empty")) (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EVar "trimAscii") (ELit (LString ""))))) (ETuple (ELit (LString "all space")) (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EVar "trimAscii") (ELit (LString " \t\r\n"))))))))
(DTest false "words splits on a no-break space and an ideographic space" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "a")) (ELit (LString "b")) (ELit (LString "c")))) (EApp (EVar "words") (ELit (LString "a b　c")))))
(DTest false "isSpace accepts exactly the 29 whitespace code points" (EApp (EApp (EVar "expectEqual") (EVar "spaceCodePoints")) (EApp (EVar "acceptedCodePoints") (EVar "isSpace"))))
(DTest false "the Ascii predicates accept exactly their ASCII code points" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "asciiAlphaCodes")) (EApp (EVar "acceptedCodePoints") (EVar "isAlphaAscii"))) (EApp (EApp (EVar "expectEqual") (EVar "asciiAlphaNumCodes")) (EApp (EVar "acceptedCodePoints") (EVar "isAlphaNumAscii"))) (EApp (EApp (EVar "expectEqual") (EVar "asciiUpperCodes")) (EApp (EVar "acceptedCodePoints") (EVar "isUpperAscii"))) (EApp (EApp (EVar "expectEqual") (EVar "asciiLowerCodes")) (EApp (EVar "acceptedCodePoints") (EVar "isLowerAscii"))) (EApp (EApp (EVar "expectEqual") (EVar "asciiPunctCodes")) (EApp (EVar "acceptedCodePoints") (EVar "isPunctAscii"))))))
(DTypeSig false "asciiAlphaCodes" (TyApp (TyCon "List") (TyCon "Int")))
(DFunDef false "asciiAlphaCodes" () (EBinOp "++" (EVar "asciiUpperCodes") (EVar "asciiLowerCodes")))
(DTypeSig false "asciiAlphaNumCodes" (TyApp (TyCon "List") (TyCon "Int")))
(DFunDef false "asciiAlphaNumCodes" () (EBinOp "++" (ERangeList (ELit (LInt 48)) (ELit (LInt 57)) true) (EVar "asciiAlphaCodes")))
(DTypeSig false "asciiUpperCodes" (TyApp (TyCon "List") (TyCon "Int")))
(DFunDef false "asciiUpperCodes" () (ERangeList (ELit (LInt 65)) (ELit (LInt 90)) true))
(DTypeSig false "asciiLowerCodes" (TyApp (TyCon "List") (TyCon "Int")))
(DFunDef false "asciiLowerCodes" () (ERangeList (ELit (LInt 97)) (ELit (LInt 122)) true))
(DTypeSig false "asciiPunctCodes" (TyApp (TyCon "List") (TyCon "Int")))
(DFunDef false "asciiPunctCodes" () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ERangeList (ELit (LInt 33)) (ELit (LInt 47)) true) (ERangeList (ELit (LInt 58)) (ELit (LInt 64)) true)) (ERangeList (ELit (LInt 91)) (ELit (LInt 96)) true)) (ERangeList (ELit (LInt 123)) (ELit (LInt 126)) true)))
(DTypeSig false "spaceCodePoints" (TyApp (TyCon "List") (TyCon "Int")))
(DFunDef false "spaceCodePoints" () (EBinOp "++" (EBinOp "++" (EListLit (ELit (LInt 9)) (ELit (LInt 10)) (ELit (LInt 11)) (ELit (LInt 12)) (ELit (LInt 13)) (ELit (LInt 28)) (ELit (LInt 29)) (ELit (LInt 30)) (ELit (LInt 31)) (ELit (LInt 32)) (ELit (LInt 133)) (ELit (LInt 160)) (ELit (LInt 5760))) (ERangeList (ELit (LInt 8192)) (ELit (LInt 8202)) true)) (EListLit (ELit (LInt 8232)) (ELit (LInt 8233)) (ELit (LInt 8239)) (ELit (LInt 8287)) (ELit (LInt 12288)))))
(DTypeSig false "maxCodePoint" (TyCon "Int"))
(DFunDef false "maxCodePoint" () (ELit (LInt 1114111)))
(DTypeSig false "sweepBlockSize" (TyCon "Int"))
(DFunDef false "sweepBlockSize" () (ELit (LInt 4096)))
(DTypeSig false "acceptedCodePoints" (TyFun (TyFun (TyCon "Char") (TyCon "Bool")) (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "acceptedCodePoints" ((PVar "p")) (EApp (EApp (EApp (EVar "acceptedBlocks") (EVar "p")) (EBinOp "/" (EVar "maxCodePoint") (EVar "sweepBlockSize"))) (EListLit)))
(DTypeSig false "acceptedBlocks" (TyFun (TyFun (TyCon "Char") (TyCon "Bool")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "acceptedBlocks" ((PVar "p") (PVar "b") (PVar "acc")) (EIf (EBinOp "<" (EVar "b") (ELit (LInt 0))) (EVar "acc") (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "acceptedBlocks") (EVar "p")) (EBinOp "-" (EVar "b") (ELit (LInt 1)))) (EApp (EApp (EApp (EApp (EVar "acceptedIn") (EVar "p")) (EBinOp "*" (EVar "b") (EVar "sweepBlockSize"))) (EApp (EApp (EVar "min") (EBinOp "+" (EBinOp "*" (EVar "b") (EVar "sweepBlockSize")) (EBinOp "-" (EVar "sweepBlockSize") (ELit (LInt 1))))) (EVar "maxCodePoint"))) (EVar "acc"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "acceptedIn" (TyFun (TyFun (TyCon "Char") (TyCon "Bool")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")))))))
(DFunDef false "acceptedIn" ((PVar "p") (PVar "lo") (PVar "hi") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "h") (PVar "acc")) (EIf (EBinOp "<" (EVar "h") (EVar "lo")) (EVar "acc") (EIf (EVar "otherwise") (EMatch (EApp (EVar "charFromCode") (EVar "h")) (arm (PCon "Some" (PVar "c")) () (EApp (EApp (EVar "go") (EBinOp "-" (EVar "h") (ELit (LInt 1)))) (EIf (EApp (EVar "p") (EVar "c")) (EBinOp "::" (EVar "h") (EVar "acc")) (EVar "acc")))) (arm (PCon "None") () (EApp (EApp (EVar "go") (EBinOp "-" (EVar "h") (ELit (LInt 1)))) (EVar "acc")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "hi")) (EVar "acc0"))))
(DTest false "trim of a single space character" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "")) (ELit (LString "")) (ELit (LString "")))) (ETuple (EApp (EVar "trim") (ELit (LString " "))) (EApp (EVar "trimLeft") (ELit (LString " "))) (EApp (EVar "trimRight") (ELit (LString " "))))))
(DTypeSig false "trimPool" (TyApp (TyCon "Array") (TyCon "Char")))
(DFunDef false "trimPool" () (EApp (EVar "arrayFromList") (EApp (EApp (EVar "flatMap") (ELam ((PVar "k")) (EMatch (EApp (EVar "charFromCode") (EVar "k")) (arm (PCon "Some" (PVar "c")) () (EListLit (EVar "c"))) (arm (PCon "None") () (EListLit))))) (EListLit (ELit (LInt 97)) (ELit (LInt 98)) (ELit (LInt 9)) (ELit (LInt 10)) (ELit (LInt 11)) (ELit (LInt 13)) (ELit (LInt 28)) (ELit (LInt 31)) (ELit (LInt 32)) (ELit (LInt 133)) (ELit (LInt 160)) (ELit (LInt 1680)) (ELit (LInt 6158)) (ELit (LInt 8192)) (ELit (LInt 8202)) (ELit (LInt 8203)) (ELit (LInt 8232)) (ELit (LInt 8239)) (ELit (LInt 8287)) (ELit (LInt 12288)) (ELit (LInt 65279)) (ELit (LInt 173))))))
(DTypeSig false "trimSample" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "String")))
(DFunDef false "trimSample" ((PVar "ks")) (EApp (EVar "fromChars") (EApp (EApp (EVar "map") (ELam ((PVar "k")) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "%" (EApp (EVar "abs") (EVar "k")) (EApp (EVar "arrayLength") (EVar "trimPool")))) (EVar "trimPool")))) (EVar "ks"))))
(DProp false "trim neither starts nor ends with whitespace and is a substring" ((pp "ks" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "trimSample") (EVar "ks"))) (DoLet false false (PVar "t") (EApp (EVar "trim") (EVar "s"))) (DoLet false false (PVar "ends") (EApp (EVar "toChars") (EVar "t"))) (DoExpr (EBinOp "&&" (EBinOp "||" (EBinOp "==" (EVar "t") (ELit (LString ""))) (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "isSpace") (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "ends")))) (EApp (EVar "not") (EApp (EVar "isSpace") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EApp (EVar "arrayLength") (EVar "ends")) (ELit (LInt 1)))) (EVar "ends")))))) (EApp (EVar "isSome") (EApp (EApp (EVar "indexOf") (EVar "t")) (EVar "s")))))))
(DProp false "countOccurrences agrees with replaceAll on the removed length" ((pp "s" (TyCon "String"))) (EBinOp "==" (EBinOp "-" (EApp (EVar "stringLength") (EVar "s")) (EApp (EVar "stringLength") (EApp (EApp (EApp (EVar "replaceAll") (ELit (LString "ab"))) (ELit (LString ""))) (EVar "s")))) (EBinOp "*" (ELit (LInt 2)) (EApp (EApp (EVar "countOccurrences") (ELit (LString "ab"))) (EVar "s")))))
(DProp false "lastIndexOf hit is an occurrence and no later one exists" ((pp "s" (TyCon "String"))) (EMatch (EApp (EApp (EVar "lastIndexOf") (ELit (LString "ab"))) (EVar "s")) (arm (PCon "None") () (EBinOp "==" (EApp (EApp (EVar "countOccurrences") (ELit (LString "ab"))) (EVar "s")) (ELit (LInt 0)))) (arm (PCon "Some" (PVar "i")) () (EBinOp "&&" (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EVar "i")) (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EVar "s")) (ELit (LString "ab"))) (EBinOp "==" (EApp (EApp (EVar "indexOf") (ELit (LString "ab"))) (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "stringLength") (EVar "s"))) (EVar "s"))) (EVar "None"))))))
(DTest false "startsWith the empty prefix is True" (EApp (EVar "expectTrue") (EApp (EApp (EVar "startsWith") (ELit (LString ""))) (ELit (LString "")))))
(DTest false "startsWith a prefix longer than the string is False" (EApp (EVar "expectFalse") (EApp (EApp (EVar "startsWith") (ELit (LString "hello!"))) (ELit (LString "hello")))))
(DTest false "startsWith compares whole codepoints of multibyte text" (EApp (EApp (EVar "expectEqual") (ETuple (EVar "True") (EVar "False"))) (ETuple (EApp (EApp (EVar "startsWith") (ELit (LString "日"))) (ELit (LString "日本"))) (EApp (EApp (EVar "startsWith") (ELit (LString "日本"))) (ELit (LString "日"))))))
(DTest false "endsWith the empty suffix is True" (EApp (EVar "expectTrue") (EApp (EApp (EVar "endsWith") (ELit (LString ""))) (ELit (LString "")))))
(DTest false "endsWith a suffix longer than the string is False" (EApp (EVar "expectFalse") (EApp (EApp (EVar "endsWith") (ELit (LString "xhello"))) (ELit (LString "hello")))))
(DTest false "endsWith of a multibyte suffix" (EApp (EApp (EVar "expectEqual") (ETuple (EVar "True") (EVar "False"))) (ETuple (EApp (EApp (EVar "endsWith") (ELit (LString "語"))) (ELit (LString "日本語"))) (EApp (EApp (EVar "endsWith") (ELit (LString "本"))) (ELit (LString "日本語"))))))
(DTest false "stripPrefix and stripSuffix on multibyte text" (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LString "本語"))) (EApp (EVar "Some") (ELit (LString "日本"))))) (ETuple (EApp (EApp (EVar "stripPrefix") (ELit (LString "日"))) (ELit (LString "日本語"))) (EApp (EApp (EVar "stripSuffix") (ELit (LString "語"))) (ELit (LString "日本語"))))))
(DTest false "countOccurrences of an empty needle is 0" (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EApp (EVar "countOccurrences") (ELit (LString ""))) (ELit (LString "héllo")))))
(DTest false "countOccurrences does not count overlapping matches in multibyte text" (EApp (EApp (EVar "expectEqual") (ELit (LInt 2))) (EApp (EApp (EVar "countOccurrences") (ELit (LString "éé"))) (ELit (LString "ééé é ééé")))))
(DTest false "countOccurrences finds multibyte needles" (EApp (EApp (EVar "expectEqual") (ELit (LInt 3))) (EApp (EApp (EVar "countOccurrences") (ELit (LString "日"))) (ELit (LString "日a日日")))))
(DTest false "lastIndexOf of a needle longer than the haystack is None" (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "lastIndexOf") (ELit (LString "hello!"))) (ELit (LString "hello")))))
(DTest false "lastIndexOf keeps the last overlapping match in a run" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 3)))) (EApp (EApp (EVar "lastIndexOf") (ELit (LString "aa"))) (ELit (LString "aaaaa")))))
(DTest false "lastIndexOf returns the codepoint index past a multibyte prefix" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 3)))) (EApp (EApp (EVar "lastIndexOf") (ELit (LString "日"))) (ELit (LString "日本語日")))))
(DTypeSig false "refStartsWith" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "refStartsWith" ((PVar "p") (PVar "s")) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EApp (EVar "stringLength") (EVar "p"))) (EVar "s")) (EVar "p")))
(DTypeSig false "refEndsWith" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "refEndsWith" ((PVar "p") (PVar "s")) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EApp (EVar "stringLength") (EVar "s")) (EApp (EVar "stringLength") (EVar "p")))) (EApp (EVar "stringLength") (EVar "s"))) (EVar "s")) (EVar "p")))
(DTypeSig false "refCountOccurrences" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "refCountOccurrences" ((PVar "needle") (PVar "hay")) (EIf (EBinOp "==" (EVar "needle") (ELit (LString ""))) (ELit (LInt 0)) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "refCountGo") (EVar "needle")) (EVar "hay")) (ELit (LInt 0))) (ELit (LInt 0))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "refCountGo" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "refCountGo" ((PVar "needle") (PVar "hay") (PVar "i0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "acc")) (EIf (EBinOp ">" (EBinOp "+" (EVar "i") (EApp (EVar "stringLength") (EVar "needle"))) (EApp (EVar "stringLength") (EVar "hay"))) (EVar "acc") (EIf (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EVar "i")) (EBinOp "+" (EVar "i") (EApp (EVar "stringLength") (EVar "needle")))) (EVar "hay")) (EVar "needle")) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (EApp (EVar "stringLength") (EVar "needle")))) (EBinOp "+" (EVar "acc") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "acc")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "acc0"))))
(DTypeSig false "refLastIndexOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "refLastIndexOf" ((PVar "needle") (PVar "hay")) (EIf (EBinOp "==" (EVar "needle") (ELit (LString ""))) (EApp (EVar "Some") (EApp (EVar "stringLength") (EVar "hay"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "refLastGo") (EVar "needle")) (EVar "hay")) (ELit (LInt 0))) (EVar "None")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "refLastGo" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyApp (TyCon "Option") (TyCon "Int")))))))
(DFunDef false "refLastGo" ((PVar "needle") (PVar "hay") (PVar "i0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "acc")) (EIf (EBinOp ">" (EBinOp "+" (EVar "i") (EApp (EVar "stringLength") (EVar "needle"))) (EApp (EVar "stringLength") (EVar "hay"))) (EVar "acc") (EIf (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EVar "i")) (EBinOp "+" (EVar "i") (EApp (EVar "stringLength") (EVar "needle")))) (EVar "hay")) (EVar "needle")) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "Some") (EVar "i"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "acc")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "acc0"))))
(DTypeSig false "edgePairs" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "edgePairs" () (EListLit (ETuple (ELit (LString "")) (ELit (LString ""))) (ETuple (ELit (LString "")) (ELit (LString "abc"))) (ETuple (ELit (LString "a")) (ELit (LString ""))) (ETuple (ELit (LString "aa")) (ELit (LString "aaaa"))) (ETuple (ELit (LString "aa")) (ELit (LString "aaa"))) (ETuple (ELit (LString "aa")) (ELit (LString "a"))) (ETuple (ELit (LString "aba")) (ELit (LString "ababa"))) (ETuple (ELit (LString "ab")) (ELit (LString "xabab"))) (ETuple (ELit (LString "x")) (ELit (LString "xxxxx"))) (ETuple (ELit (LString "ll")) (ELit (LString "lllll"))) (ETuple (ELit (LString "z")) (ELit (LString "hello"))) (ETuple (ELit (LString "é")) (ELit (LString "éaé"))) (ETuple (ELit (LString "é")) (ELit (LString "ééé"))) (ETuple (ELit (LString "éé")) (ELit (LString "ééé"))) (ETuple (ELit (LString "日本")) (ELit (LString "日本語日本"))) (ETuple (ELit (LString "日")) (ELit (LString "a日日b"))) (ETuple (ELit (LString "😀")) (ELit (LString "a😀😀b"))) (ETuple (ELit (LString "ééé")) (ELit (LString "éé"))) (ETuple (ELit (LString "abc")) (ELit (LString "ab"))) (ETuple (ELit (LString "é")) (ELit (LString "")))))
(DTypeSig false "refPairs" (TyFun (TyFun (TyCon "String") (TyFun (TyCon "String") (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "refPairs" (PWild (PList)) (EListLit))
(DFunDef false "refPairs" ((PVar "f") (PCons (PTuple (PVar "n") (PVar "h")) (PVar "rest"))) (EBinOp "::" (EApp (EApp (EVar "f") (EVar "n")) (EVar "h")) (EApp (EApp (EVar "refPairs") (EVar "f")) (EVar "rest"))))
(DTest false "startsWith agrees with the codepoint reference on edge inputs" (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "refPairs") (EVar "refStartsWith")) (EVar "edgePairs"))) (EApp (EApp (EVar "refPairs") (EVar "startsWith")) (EVar "edgePairs"))))
(DTest false "endsWith agrees with the codepoint reference on edge inputs" (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "refPairs") (EVar "refEndsWith")) (EVar "edgePairs"))) (EApp (EApp (EVar "refPairs") (EVar "endsWith")) (EVar "edgePairs"))))
(DTest false "countOccurrences agrees with the codepoint reference on edge inputs" (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "refPairs") (EVar "refCountOccurrences")) (EVar "edgePairs"))) (EApp (EApp (EVar "refPairs") (EVar "countOccurrences")) (EVar "edgePairs"))))
(DTest false "lastIndexOf agrees with the codepoint reference on edge inputs" (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "refPairs") (EVar "refLastIndexOf")) (EVar "edgePairs"))) (EApp (EApp (EVar "refPairs") (EVar "lastIndexOf")) (EVar "edgePairs"))))
(DTest false "toInt reads a signed decimal" (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 42))) (EApp (EVar "Some") (EUnOp "-" (ELit (LInt 7)))) (EApp (EVar "Some") (ELit (LInt 7))))) (ETuple (EApp (EVar "toInt") (ELit (LString "42"))) (EApp (EVar "toInt") (ELit (LString "-7"))) (EApp (EVar "toInt") (ELit (LString "+7"))))))
(DTest false "toInt of an empty or sign-only string is None" (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EVar "None") (EVar "None"))) (ETuple (EApp (EVar "toInt") (ELit (LString ""))) (EApp (EVar "toInt") (ELit (LString "-"))) (EApp (EVar "toInt") (ELit (LString "+"))))))
(DTest false "toInt rejects trailing and leading junk" (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EVar "None") (EVar "None") (EVar "None"))) (ETuple (EApp (EVar "toInt") (ELit (LString "12x"))) (EApp (EVar "toInt") (ELit (LString "x12"))) (EApp (EVar "toInt") (ELit (LString "--1"))) (EApp (EVar "toInt") (ELit (LString " 1"))))))
(DTest false "toInt rejects a non-ASCII digit" (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EVar "None"))) (ETuple (EApp (EVar "toInt") (ELit (LString "1é"))) (EApp (EVar "toInt") (ELit (LString "٣"))))))
(DTest false "toInt accepts leading zeros and negative zero" (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 7))) (EApp (EVar "Some") (ELit (LInt 0))) (EApp (EVar "Some") (ELit (LInt 0))))) (ETuple (EApp (EVar "toInt") (ELit (LString "007"))) (EApp (EVar "toInt") (ELit (LString "-0"))) (EApp (EVar "toInt") (ELit (LString "+0"))))))
(DTest false "toInt holds the Int bounds" (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 4611686018427387903))) (EApp (EVar "Some") (ELit (LInt -4611686018427387904))))) (ETuple (EApp (EVar "toInt") (ELit (LString "4611686018427387903"))) (EApp (EVar "toInt") (ELit (LString "-4611686018427387904"))))))
(DTest false "toInt rejects one past either Int bound" (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EVar "None"))) (ETuple (EApp (EVar "toInt") (ELit (LString "4611686018427387904"))) (EApp (EVar "toInt") (ELit (LString "-4611686018427387905"))))))
(DTest false "toInt rejects a value far outside the Int range" (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EVar "None") (EVar "None"))) (ETuple (EApp (EVar "toInt") (ELit (LString "99999999999999999999"))) (EApp (EVar "toInt") (ELit (LString "-99999999999999999999"))) (EApp (EVar "toInt") (ELit (LString "9223372036854775807"))))))
(DTest false "reverse keeps multibyte codepoints whole" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "óH")) (ELit (LString "本日")) (ELit (LString "b😀a")))) (ETuple (EApp (EVar "reverse") (ELit (LString "Hó"))) (EApp (EVar "reverse") (ELit (LString "日本"))) (EApp (EVar "reverse") (ELit (LString "a😀b"))))))
(DTest false "reverse of the empty string is empty" (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EVar "reverse") (ELit (LString "")))))
(DTest false "join puts the separator between each adjacent pair" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "a, b, c")) (ELit (LString "")) (ELit (LString "a-b")))) (ETuple (EApp (EApp (EVar "join") (ELit (LString ", "))) (EListLit (ELit (LString "a")) (ELit (LString "b")) (ELit (LString "c")))) (EApp (EApp (EVar "join") (ELit (LString ""))) (EListLit (ELit (LString "")) (ELit (LString "")))) (EApp (EApp (EVar "join") (ELit (LString "-"))) (EListLit (ELit (LString "a")) (ELit (LString "b")))))))
(DTest false "join of nothing and of one part" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "")) (ELit (LString "x")))) (ETuple (EApp (EApp (EVar "join") (ELit (LString ", "))) (EListLit)) (EApp (EApp (EVar "join") (ELit (LString ", "))) (EListLit (ELit (LString "x")))))))
(DTest false "unwords joins with single spaces" (EApp (EApp (EVar "expectEqual") (ELit (LString "a b  c"))) (EApp (EVar "unwords") (EListLit (ELit (LString "a")) (ELit (LString "b")) (ELit (LString "")) (ELit (LString "c"))))))
(DTypeSig false "refIsDigit" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "refIsDigit" ((PVar "c")) (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LChar "0"))) (EBinOp "<=" (EVar "c") (ELit (LChar "9")))))
(DTypeSig false "refToInt" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "refToInt" ((PVar "s")) (EBlock (DoLet false false (PVar "a") (EApp (EVar "stringToChars") (EVar "s"))) (DoExpr (EApp (EApp (EVar "refParseInt") (EVar "a")) (EApp (EVar "arrayLength") (EVar "a"))))))
(DTypeSig false "refParseInt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "refParseInt" ((PVar "a") (PVar "n")) (EIf (EBinOp "==" (EVar "n") (ELit (LInt 0))) (EVar "None") (EApp (EApp (EApp (EVar "refParseSign") (EVar "a")) (EVar "n")) (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "a")))))
(DTypeSig false "refParseSign" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Char") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "refParseSign" ((PVar "a") (PVar "n") (PVar "c")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "-"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "refParseDigits") (EVar "a")) (EVar "n")) (ELit (LInt 1))) (ELit (LInt 0))) (EVar "False")) (EVar "True")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "+"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "refParseDigits") (EVar "a")) (EVar "n")) (ELit (LInt 1))) (ELit (LInt 0))) (EVar "False")) (EVar "False")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "refParseDigits") (EVar "a")) (EVar "n")) (ELit (LInt 0))) (ELit (LInt 0))) (EVar "False")) (EVar "False")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "refParseDigits" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyFun (TyCon "Bool") (TyApp (TyCon "Option") (TyCon "Int")))))))))
(DFunDef false "refParseDigits" ((PVar "a") (PVar "n") (PVar "i") (PVar "acc") (PVar "seen") (PVar "negative")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EApp (EApp (EApp (EVar "refFinishInt") (EVar "seen")) (EVar "acc")) (EVar "negative")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "refParseDigitStep") (EVar "a")) (EVar "n")) (EVar "i")) (EVar "acc")) (EVar "seen")) (EVar "negative")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "a"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "refParseDigitStep" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyFun (TyCon "Bool") (TyFun (TyCon "Char") (TyApp (TyCon "Option") (TyCon "Int"))))))))))
(DFunDef false "refParseDigitStep" ((PVar "a") (PVar "n") (PVar "i") (PVar "acc") (PVar "_seen") (PVar "negative") (PVar "c")) (EIf (EApp (EVar "refIsDigit") (EVar "c")) (EBlock (DoLet false false (PVar "d") (EBinOp "-" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 48)))) (DoLet false false (PVar "limit") (EIf (EVar "negative") (EVar "intMinBound") (EBinOp "-" (ELit (LInt 0)) (EVar "intMaxBound")))) (DoLet false false (PVar "multMin") (EBinOp "/" (EVar "limit") (ELit (LInt 10)))) (DoExpr (EIf (EBinOp "<" (EVar "acc") (EVar "multMin")) (EVar "None") (EBlock (DoLet false false (PVar "acc2") (EBinOp "*" (EVar "acc") (ELit (LInt 10)))) (DoExpr (EIf (EBinOp "<" (EVar "acc2") (EBinOp "+" (EVar "limit") (EVar "d"))) (EVar "None") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "refParseDigits") (EVar "a")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "acc2") (EVar "d"))) (EVar "True")) (EVar "negative")))))))) (EVar "None")))
(DTypeSig false "refFinishInt" (TyFun (TyCon "Bool") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "refFinishInt" ((PVar "seen") (PVar "acc") (PVar "negative")) (EIf (EApp (EVar "not") (EVar "seen")) (EVar "None") (EIf (EVar "negative") (EApp (EVar "Some") (EVar "acc")) (EApp (EVar "Some") (EBinOp "-" (ELit (LInt 0)) (EVar "acc"))))))
(DTypeSig false "refReverse" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "refReverse" ((PVar "s")) (EBlock (DoLet false false (PVar "a") (EApp (EVar "stringToChars") (EVar "s"))) (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "a"))) (DoExpr (EApp (EVar "stringFromChars") (EApp (EApp (EVar "arrayMakeWith") (EVar "n")) (ELam ((PVar "i")) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EBinOp "-" (EVar "n") (ELit (LInt 1))) (EVar "i"))) (EVar "a"))))))))
(DTypeSig false "refIntersperse" (TyFun (TyVar "a") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "refIntersperse" (PWild (PList)) (EListLit))
(DFunDef false "refIntersperse" (PWild (PCons (PVar "x") (PList))) (EListLit (EVar "x")))
(DFunDef false "refIntersperse" ((PVar "sep") (PCons (PVar "x") (PVar "xs"))) (EBinOp "::" (EVar "x") (EBinOp "::" (EVar "sep") (EApp (EApp (EVar "refIntersperse") (EVar "sep")) (EVar "xs")))))
(DTypeSig false "refJoin" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "refJoin" ((PVar "sep") (PVar "parts")) (EApp (EVar "stringConcat") (EApp (EApp (EVar "refIntersperse") (EVar "sep")) (EVar "parts"))))
(DTypeSig false "intTextEdges" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "intTextEdges" () (EListLit (ELit (LString "")) (ELit (LString "-")) (ELit (LString "+")) (ELit (LString "0")) (ELit (LString "-0")) (ELit (LString "+0")) (ELit (LString "007")) (ELit (LString "-7")) (ELit (LString "+7")) (ELit (LString "42")) (ELit (LString "12x")) (ELit (LString "x12")) (ELit (LString "--1")) (ELit (LString "+-1")) (ELit (LString "-+1")) (ELit (LString " 1")) (ELit (LString "1 ")) (ELit (LString "1é")) (ELit (LString "é1")) (ELit (LString "٣")) (ELit (LString "1\n")) (ELit (LString "00000000000000000000001")) (ELit (LString "4611686018427387903")) (ELit (LString "4611686018427387904")) (ELit (LString "-4611686018427387904")) (ELit (LString "-4611686018427387905")) (ELit (LString "461168601842738790")) (ELit (LString "-461168601842738790")) (ELit (LString "4611686018427387900")) (ELit (LString "9223372036854775807")) (ELit (LString "-9223372036854775808")) (ELit (LString "99999999999999999999")) (ELit (LString "-99999999999999999999")) (ELit (LString "1234567890"))))
(DTypeSig false "reverseEdges" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "reverseEdges" () (EListLit (ELit (LString "")) (ELit (LString "a")) (ELit (LString "ab")) (ELit (LString "abc")) (ELit (LString "héllo")) (ELit (LString "日本語")) (ELit (LString "a😀b")) (ELit (LString "é")) (ELit (LString "👍🏽x")) (ELit (LString "ééé")) (ELit (LString "a\nb")) (ELit (LString "日a本"))))
(DTypeSig false "joinEdges" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "joinEdges" () (EListLit (ETuple (ELit (LString ", ")) (EListLit)) (ETuple (ELit (LString ", ")) (EListLit (ELit (LString "a")))) (ETuple (ELit (LString "")) (EListLit (ELit (LString "a")) (ELit (LString "b")))) (ETuple (ELit (LString ", ")) (EListLit (ELit (LString "a")) (ELit (LString "b")) (ELit (LString "c")))) (ETuple (ELit (LString "é")) (EListLit (ELit (LString "日")) (ELit (LString "本")))) (ETuple (ELit (LString "日本")) (EListLit (ELit (LString "")) (ELit (LString "x")) (ELit (LString "")))) (ETuple (ELit (LString "-")) (EListLit (ELit (LString "")) (ELit (LString "")))) (ETuple (ELit (LString " ")) (EListLit (ELit (LString "a😀")) (ELit (LString "b")))) (ETuple (ELit (LString "")) (EListLit)) (ETuple (ELit (LString "")) (EListLit (ELit (LString ""))))))
(DTest false "toInt agrees with the Medaka reference on edge inputs" (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "refPairs2") (EVar "refToInt")) (EVar "intTextEdges"))) (EApp (EApp (EVar "refPairs2") (EVar "toInt")) (EVar "intTextEdges"))))
(DTest false "reverse agrees with the codepoint reference on edge inputs" (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "refPairs2") (EVar "refReverse")) (EVar "reverseEdges"))) (EApp (EApp (EVar "refPairs2") (EVar "reverse")) (EVar "reverseEdges"))))
(DTest false "join agrees with the intersperse reference on edge inputs" (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "refJoinPairs") (EVar "refJoin")) (EVar "joinEdges"))) (EApp (EApp (EVar "refJoinPairs") (EVar "join")) (EVar "joinEdges"))))
(DTypeSig false "refPairs2" (TyFun (TyFun (TyCon "String") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "refPairs2" ((PVar "f") (PVar "xs")) (EApp (EApp (EVar "map") (EVar "f")) (EVar "xs")))
(DTypeSig false "refJoinPairs" (TyFun (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "refJoinPairs" (PWild (PList)) (EListLit))
(DFunDef false "refJoinPairs" ((PVar "f") (PCons (PTuple (PVar "sep") (PVar "parts")) (PVar "rest"))) (EBinOp "::" (EApp (EApp (EVar "f") (EVar "sep")) (EVar "parts")) (EApp (EApp (EVar "refJoinPairs") (EVar "f")) (EVar "rest"))))
(DProp false "toInt reads back every decimal Int" ((pp "n" (TyCon "Int"))) (EBinOp "==" (EApp (EVar "toInt") (EApp (EVar "intToString") (EVar "n"))) (EApp (EVar "Some") (EVar "n"))))
(DProp false "reverse is an involution" ((pp "s" (TyCon "String"))) (EBinOp "==" (EApp (EVar "reverse") (EApp (EVar "reverse") (EVar "s"))) (EVar "s")))
(DProp false "join with the empty separator is concat" ((pp "s" (TyCon "String"))) (EBinOp "==" (EApp (EApp (EVar "join") (ELit (LString ""))) (EListLit (EVar "s") (EVar "s"))) (EBinOp "++" (EVar "s") (EVar "s"))))
(DTest false "join keeps an exact codepoint length on multibyte text" (EApp (EApp (EVar "expectEqual") (ELit (LInt 7))) (EApp (EVar "stringLength") (EApp (EApp (EVar "join") (ELit (LString "→"))) (EListLit (ELit (LString "é")) (ELit (LString "日本")) (ELit (LString "")) (ELit (LString "x")))))))
(DTest false "join with an empty separator keeps an exact codepoint length" (EApp (EApp (EVar "expectEqual") (ELit (LInt 2))) (EApp (EVar "stringLength") (EApp (EApp (EVar "join") (ELit (LString ""))) (EListLit (ELit (LString "é")) (ELit (LString "日")))))))
(DTest false "reverse keeps an exact codepoint length on multibyte text" (EApp (EApp (EVar "expectEqual") (ELit (LInt 4))) (EApp (EVar "stringLength") (EApp (EVar "reverse") (ELit (LString "é日→😀"))))))
(DTypeSig false "charCodesFrom" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "charCodesFrom" ((PVar "a") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "a"))) (EListLit) (EIf (EVar "otherwise") (EBinOp "::" (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "a"))) (EApp (EApp (EVar "charCodesFrom") (EVar "a")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "charCodesOf" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "charCodesOf" ((PVar "s")) (EApp (EApp (EVar "charCodesFrom") (EApp (EVar "stringToChars") (EVar "s"))) (ELit (LInt 0))))
(DTest false "stringToChars of the empty string is an empty array" (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "arrayLength") (EApp (EVar "stringToChars") (ELit (LString ""))))))
(DTest false "stringToChars of the empty string round-trips" (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EVar "stringFromChars") (EApp (EVar "stringToChars") (ELit (LString ""))))))
(DTest false "stringToChars of ASCII yields one Char per byte" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 104)) (ELit (LInt 101)) (ELit (LInt 108)) (ELit (LInt 108)) (ELit (LInt 111)))) (EApp (EVar "charCodesOf") (ELit (LString "hello")))))
(DTest false "stringToChars of a long ASCII string keeps its length" (EApp (EApp (EVar "expectEqual") (ELit (LInt 40))) (EApp (EVar "arrayLength") (EApp (EVar "stringToChars") (ELit (LString "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMN"))))))
(DTest false "stringToChars of a long ASCII string round-trips" (EApp (EApp (EVar "expectEqual") (ELit (LString "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMN"))) (EApp (EVar "stringFromChars") (EApp (EVar "stringToChars") (ELit (LString "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMN"))))))
(DTest false "stringToChars of a 2-byte-only string" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 233)) (ELit (LInt 26085)))) (EApp (EVar "charCodesOf") (ELit (LString "é日")))))
(DTest false "stringToChars of a 4-byte-only string" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 128512)) (ELit (LInt 127881)))) (EApp (EVar "charCodesOf") (ELit (LString "😀🎉")))))
(DTest false "stringToChars of a mixed 1/2/3/4-byte string yields codepoints" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 97)) (ELit (LInt 233)) (ELit (LInt 8364)) (ELit (LInt 128512)) (ELit (LInt 98)))) (EApp (EVar "charCodesOf") (ELit (LString "aé€😀b")))))
(DTest false "stringToChars of a mixed string round-trips" (EApp (EApp (EVar "expectEqual") (ELit (LString "aé€😀b"))) (EApp (EVar "stringFromChars") (EApp (EVar "stringToChars") (ELit (LString "aé€😀b"))))))
(DTest false "stringToChars with a non-ASCII lead byte then ASCII" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 233)) (ELit (LInt 97)) (ELit (LInt 98)) (ELit (LInt 99)))) (EApp (EVar "charCodesOf") (ELit (LString "éabc")))))
(DTest false "stringToChars with ASCII then a 3-byte tail" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 97)) (ELit (LInt 98)) (ELit (LInt 99)) (ELit (LInt 8364)))) (EApp (EVar "charCodesOf") (ELit (LString "abc€")))))
(DTypeSig false "alphabet36" (TyCon "String"))
(DFunDef false "alphabet36" () (ELit (LString "abcdefghijklmnopqrstuvwxyz0123456789")))
(DTest false "indexOf finds a needle at the start of a long string" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 0)))) (EApp (EApp (EVar "indexOf") (ELit (LString "abc"))) (EVar "alphabet36"))))
(DTest false "indexOf finds a needle in the middle of a long string" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 12)))) (EApp (EApp (EVar "indexOf") (ELit (LString "mno"))) (EVar "alphabet36"))))
(DTest false "indexOf finds a needle at the end of a long string" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 33)))) (EApp (EApp (EVar "indexOf") (ELit (LString "789"))) (EVar "alphabet36"))))
(DTest false "indexOf misses a needle absent from a long string" (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "indexOf") (ELit (LString "9a"))) (EVar "alphabet36"))))
(DTest false "lastIndexOf and countOccurrences find one hit at the end" (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 33))) (ELit (LInt 1)))) (ETuple (EApp (EApp (EVar "lastIndexOf") (ELit (LString "789"))) (EVar "alphabet36")) (EApp (EApp (EVar "countOccurrences") (ELit (LString "789"))) (EVar "alphabet36")))))
(DTest false "an empty needle on a long string is at 0, at the end, and counts 0" (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 0))) (EApp (EVar "Some") (ELit (LInt 36))) (ELit (LInt 0)))) (ETuple (EApp (EApp (EVar "indexOf") (ELit (LString ""))) (EVar "alphabet36")) (EApp (EApp (EVar "lastIndexOf") (ELit (LString ""))) (EVar "alphabet36")) (EApp (EApp (EVar "countOccurrences") (ELit (LString ""))) (EVar "alphabet36")))))
(DTest false "a needle equal to a long haystack hits once at 0" (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 0))) (EApp (EVar "Some") (ELit (LInt 0))) (ELit (LInt 1)) (EVar "True"))) (ETuple (EApp (EApp (EVar "indexOf") (EVar "alphabet36")) (EVar "alphabet36")) (EApp (EApp (EVar "lastIndexOf") (EVar "alphabet36")) (EVar "alphabet36")) (EApp (EApp (EVar "countOccurrences") (EVar "alphabet36")) (EVar "alphabet36")) (EApp (EApp (EVar "startsWith") (EVar "alphabet36")) (EVar "alphabet36")))))
(DTest false "a needle longer than a long haystack misses everywhere" (EBlock (DoLet false false (PVar "longer") (EBinOp "++" (EVar "alphabet36") (ELit (LString "!")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EVar "None") (ELit (LInt 0)) (EVar "False") (EVar "False"))) (ETuple (EApp (EApp (EVar "indexOf") (EVar "longer")) (EVar "alphabet36")) (EApp (EApp (EVar "lastIndexOf") (EVar "longer")) (EVar "alphabet36")) (EApp (EApp (EVar "countOccurrences") (EVar "longer")) (EVar "alphabet36")) (EApp (EApp (EVar "startsWith") (EVar "longer")) (EVar "alphabet36")) (EApp (EApp (EVar "endsWith") (EVar "longer")) (EVar "alphabet36")))))))
(DTest false "countOccurrences of an overlapping run takes non-overlapping matches" (EBlock (DoLet false false (PVar "run") (ELit (LString "aaaaaaaaaaaaaaaaaaaaa"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 0))) (EApp (EVar "Some") (EBinOp "-" (EApp (EVar "stringLength") (EVar "run")) (ELit (LInt 3)))) (EBinOp "/" (EApp (EVar "stringLength") (EVar "run")) (ELit (LInt 3))))) (ETuple (EApp (EApp (EVar "indexOf") (ELit (LString "aaa"))) (EVar "run")) (EApp (EApp (EVar "lastIndexOf") (ELit (LString "aaa"))) (EVar "run")) (EApp (EApp (EVar "countOccurrences") (ELit (LString "aaa"))) (EVar "run")))))))
(DTest false "lastIndexOf finds the end hit across a block boundary" (EBlock (DoLet false false (PVar "s") (ELit (LString "abxxxxxxxxxxxxxxxxxxxxxxxxab"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 0))) (EApp (EVar "Some") (EBinOp "-" (EApp (EVar "stringLength") (EVar "s")) (ELit (LInt 2)))) (ELit (LInt 2)))) (ETuple (EApp (EApp (EVar "indexOf") (ELit (LString "ab"))) (EVar "s")) (EApp (EApp (EVar "lastIndexOf") (ELit (LString "ab"))) (EVar "s")) (EApp (EApp (EVar "countOccurrences") (ELit (LString "ab"))) (EVar "s")))))))
(DTest false "a window whose first and last bytes match but whose middle does not" (EBlock (DoLet false false (PVar "hay") (EBinOp "++" (ELit (LString "aYbaYbaXb")) (ELit (LString "qqqqqqqqqq")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 6))) (ELit (LInt 1)))) (ETuple (EApp (EApp (EVar "indexOf") (ELit (LString "aXb"))) (EVar "hay")) (EApp (EApp (EVar "countOccurrences") (ELit (LString "aXb"))) (EVar "hay")))))))
(DTest false "indexOf of a multibyte needle past a block returns a codepoint index" (EBlock (DoLet false false (PVar "s") (ELit (LString "abcdefgé日xyz"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 8))) (EApp (EVar "Some") (ELit (LInt 9))) (EApp (EVar "Some") (ELit (LInt 7))))) (ETuple (EApp (EApp (EVar "indexOf") (ELit (LString "日"))) (EVar "s")) (EApp (EApp (EVar "indexOf") (ELit (LString "xyz"))) (EVar "s")) (EApp (EApp (EVar "lastIndexOf") (ELit (LString "é"))) (EVar "s")))))))
(DTest false "multibyte needles on a long multibyte string" (EBlock (DoLet false false (PVar "t") (ELit (LString "日本語日本語日本語日本語"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 2))) (EApp (EVar "Some") (ELit (LInt 8))) (ELit (LInt 3)))) (ETuple (EApp (EApp (EVar "indexOf") (ELit (LString "語日"))) (EVar "t")) (EApp (EApp (EVar "lastIndexOf") (ELit (LString "語日"))) (EVar "t")) (EApp (EApp (EVar "countOccurrences") (ELit (LString "語日"))) (EVar "t")))))))
(DTest false "startsWith and endsWith on a long string" (EApp (EApp (EVar "expectEqual") (ETuple (EVar "True") (EVar "True") (EVar "False") (EVar "False"))) (ETuple (EApp (EApp (EVar "startsWith") (ELit (LString "abcdefghi"))) (EVar "alphabet36")) (EApp (EApp (EVar "endsWith") (ELit (LString "6789"))) (EVar "alphabet36")) (EApp (EApp (EVar "startsWith") (ELit (LString "bcd"))) (EVar "alphabet36")) (EApp (EApp (EVar "endsWith") (ELit (LString "abc"))) (EVar "alphabet36")))))
(DProp false "indexOf of a prefix is 0" ((pp "s" (TyCon "String"))) (EBinOp "==" (EApp (EApp (EVar "indexOf") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 3))) (EVar "s"))) (EVar "s")) (EApp (EVar "Some") (ELit (LInt 0)))))
(DProp false "lastIndexOf of a two-codepoint suffix ends at the end" ((pp "s" (TyCon "String"))) (EIf (EBinOp "<" (EApp (EVar "stringLength") (EVar "s")) (ELit (LInt 2))) (EVar "True") (EBinOp "==" (EApp (EApp (EVar "lastIndexOf") (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EApp (EVar "stringLength") (EVar "s")) (ELit (LInt 2)))) (EApp (EVar "stringLength") (EVar "s"))) (EVar "s"))) (EVar "s")) (EApp (EVar "Some") (EBinOp "-" (EApp (EVar "stringLength") (EVar "s")) (ELit (LInt 2)))))))
(DTypeSig false "strAndLen" (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "Int"))))
(DFunDef false "strAndLen" ((PVar "s")) (ETuple (EVar "s") (EApp (EVar "stringLength") (EVar "s"))))
(DTest false "stringConcat of no strings is empty" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "")) (ELit (LInt 0)))) (EApp (EVar "strAndLen") (EApp (EVar "stringConcat") (EListLit)))))
(DTest false "stringConcat of one empty string is empty" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "")) (ELit (LInt 0)))) (EApp (EVar "strAndLen") (EApp (EVar "stringConcat") (EListLit (ELit (LString "")))))))
(DTest false "stringConcat of ASCII strings" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "abcdef")) (ELit (LInt 6)))) (EApp (EVar "strAndLen") (EApp (EVar "stringConcat") (EListLit (ELit (LString "ab")) (ELit (LString "cd")) (ELit (LString "ef")))))))
(DTest false "stringConcat skips empty pieces" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "é日")) (ELit (LInt 2)))) (EApp (EVar "strAndLen") (EApp (EVar "stringConcat") (EListLit (ELit (LString "")) (ELit (LString "é")) (ELit (LString "")) (ELit (LString "日")))))))
(DTest false "stringConcat of mixed multibyte pieces counts codepoints" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "é日本😀x")) (ELit (LInt 5)))) (EApp (EVar "strAndLen") (EApp (EVar "stringConcat") (EListLit (ELit (LString "é")) (ELit (LString "日本")) (ELit (LString "😀")) (ELit (LString "x")))))))
(DTest false "toUpper of ASCII" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "HELLO, WORLD")) (ELit (LInt 12)))) (EApp (EVar "strAndLen") (EApp (EVar "toUpper") (ELit (LString "hello, world"))))))
(DTest false "toLower of ASCII" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "hello")) (ELit (LInt 5)))) (EApp (EVar "strAndLen") (EApp (EVar "toLower") (ELit (LString "HeLLo"))))))
(DTest false "toUpper of mixed text uppercases accented letters and keeps other scripts" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "HÉLLO 日本 😀 ABC")) (ELit (LInt 14)))) (EApp (EVar "strAndLen") (EApp (EVar "toUpper") (ELit (LString "héllo 日本 😀 abc"))))))
(DTest false "toLower of mixed text lowercases accented capitals and keeps other scripts" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "école 日本 😀 abc")) (ELit (LInt 14)))) (EApp (EVar "strAndLen") (EApp (EVar "toLower") (ELit (LString "ÉCOLE 日本 😀 ABC"))))))
(DTest false "toUpper of text with one accented letter and no other case" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "日本語 É 😀")) (ELit (LInt 7)))) (EApp (EVar "strAndLen") (EApp (EVar "toUpper") (ELit (LString "日本語 é 😀"))))))
(DTest false "toLower of accented capitals after text with no case" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "日本語éè")) (ELit (LInt 5)))) (EApp (EVar "strAndLen") (EApp (EVar "toLower") (ELit (LString "日本語ÉÈ"))))))
(DTypeSig false "codeAt" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "codeAt" ((PVar "i") (PVar "text")) (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EApp (EVar "toChars") (EVar "text")))))
(DTypeSig false "mediaSigma" (TyCon "Int"))
(DFunDef false "mediaSigma" () (EApp (EVar "charCode") (ELit (LChar "σ"))))
(DTypeSig false "wordFinalSigma" (TyCon "Int"))
(DFunDef false "wordFinalSigma" () (EApp (EVar "charCode") (ELit (LChar "ς"))))
(DTest false "toLower gives sigma when the next chunk of the walk holds a cased letter" (EBlock (DoLet false false (PVar "lowered") (EApp (EVar "toLower") (EBinOp "++" (EApp (EApp (EVar "repeat") (EBinOp "-" (EVar "caseChunk") (ELit (LInt 1)))) (ELit (LString "Α"))) (ELit (LString "ΣΑ"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EVar "mediaSigma")) (EApp (EApp (EVar "codeAt") (EBinOp "-" (EVar "caseChunk") (ELit (LInt 1)))) (EVar "lowered"))))))
(DTest false "toLower gives final sigma when the cased letter is in the previous chunk" (EBlock (DoLet false false (PVar "lowered") (EApp (EVar "toLower") (EBinOp "++" (EApp (EApp (EVar "repeat") (EVar "caseChunk")) (ELit (LString "Α"))) (ELit (LString "Σ"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EVar "wordFinalSigma")) (EApp (EApp (EVar "codeAt") (EVar "caseChunk")) (EVar "lowered"))))))
(DTest false "toUpper and toLower of a 100000-codepoint string keep the walk off the stack" (EBlock (DoLet false false (PVar "text") (EApp (EApp (EVar "repeat") (ELit (LInt 2273))) (ELit (LString "héllo wörld straße ΟΔΥΣΣΕΥΣ 日本語 ﬁx Ünïcödé! ")))) (DoExpr (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "length")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 100012))) (EApp (EVar "stringLength") (EVar "text")))) (ETuple (ELit (LString "toUpper")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 104558))) (EApp (EVar "stringLength") (EApp (EVar "toUpper") (EVar "text"))))) (ETuple (ELit (LString "toLower")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 100012))) (EApp (EVar "stringLength") (EApp (EVar "toLower") (EVar "text"))))))))))
(DTest false "toUpper maps each code point, expanding the one-to-many cases" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "word with sharp s, one-to-many")) (EApp (EApp (EVar "expectEqual") (ELit (LString "STRASSE"))) (EApp (EVar "toUpper") (ELit (LString "straße"))))) (ETuple (ELit (LString "accented letters in a word")) (EApp (EApp (EVar "expectEqual") (ELit (LString "HÉLLO"))) (EApp (EVar "toUpper") (ELit (LString "héllo"))))) (ETuple (ELit (LString "sharp s alone")) (EApp (EApp (EVar "expectEqual") (ELit (LString "SS"))) (EApp (EVar "toUpper") (ELit (LString "ß"))))) (ETuple (ELit (LString "one-to-many: n preceded by apostrophe")) (EApp (EApp (EVar "expectEqual") (ELit (LString "ʼN"))) (EApp (EVar "toUpper") (ELit (LString "ŉ"))))) (ETuple (ELit (LString "one-to-many: j with caron")) (EApp (EApp (EVar "expectEqual") (ELit (LString "J̌"))) (EApp (EVar "toUpper") (ELit (LString "ǰ"))))) (ETuple (ELit (LString "ligature fi")) (EApp (EApp (EVar "expectEqual") (ELit (LString "FI"))) (EApp (EVar "toUpper") (ELit (LString "ﬁ"))))) (ETuple (ELit (LString "ligature ffi")) (EApp (EApp (EVar "expectEqual") (ELit (LString "FFI"))) (EApp (EVar "toUpper") (ELit (LString "ﬃ"))))) (ETuple (ELit (LString "digraph with caron, lower form")) (EApp (EApp (EVar "expectEqual") (ELit (LString "Ǆ"))) (EApp (EVar "toUpper") (ELit (LString "ǆ"))))) (ETuple (ELit (LString "digraph with caron, titlecase form")) (EApp (EApp (EVar "expectEqual") (ELit (LString "Ǆ"))) (EApp (EVar "toUpper") (ELit (LString "ǅ"))))) (ETuple (ELit (LString "dotless i")) (EApp (EApp (EVar "expectEqual") (ELit (LString "I"))) (EApp (EVar "toUpper") (ELit (LString "ı"))))) (ETuple (ELit (LString "ASCII i")) (EApp (EApp (EVar "expectEqual") (ELit (LString "I"))) (EApp (EVar "toUpper") (ELit (LString "i"))))) (ETuple (ELit (LString "one code point to three")) (EApp (EApp (EVar "expectEqual") (ELit (LString "Ϊ́"))) (EApp (EVar "toUpper") (ELit (LString "ΐ"))))) (ETuple (ELit (LString "iota subscript, one to two")) (EApp (EApp (EVar "expectEqual") (ELit (LString "ΑΙ"))) (EApp (EVar "toUpper") (ELit (LString "ᾳ"))))) (ETuple (ELit (LString "Deseret astral letter")) (EApp (EApp (EVar "expectEqual") (ELit (LString "𐐀"))) (EApp (EVar "toUpper") (ELit (LString "𐐨"))))) (ETuple (ELit (LString "Adlam astral letter")) (EApp (EApp (EVar "expectEqual") (ELit (LString "𞤀"))) (EApp (EVar "toUpper") (ELit (LString "𞤢"))))) (ETuple (ELit (LString "combining acute after a letter")) (EApp (EApp (EVar "expectEqual") (ELit (LString "É"))) (EApp (EVar "toUpper") (ELit (LString "é"))))) (ETuple (ELit (LString "empty string")) (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EVar "toUpper") (ELit (LString ""))))) (ETuple (ELit (LString "CJK, emoji and digits are unchanged")) (EApp (EApp (EVar "expectEqual") (ELit (LString "日本 😀 123"))) (EApp (EVar "toUpper") (ELit (LString "日本 😀 123"))))) (ETuple (ELit (LString "mixed text with accent and other scripts")) (EApp (EApp (EVar "expectEqual") (ELit (LString "HÉLLO 👋 WÖRLD"))) (EApp (EVar "toUpper") (ELit (LString "héllo 👋 wörld"))))) (ETuple (ELit (LString "ASCII sentence with mixed case")) (EApp (EApp (EVar "expectEqual") (ELit (LString "HELLO, MEDAKA"))) (EApp (EVar "toUpper") (ELit (LString "Hello, Medaka"))))) (ETuple (ELit (LString "run of ligatures")) (EApp (EApp (EVar "expectEqual") (ELit (LString "FFFIFLFFIFFLSTST"))) (EApp (EVar "toUpper") (ELit (LString "ﬀﬁﬂﬃﬄﬅﬆ"))))) (ETuple (ELit (LString "Georgian Mkhedruli to Mtavruli")) (EApp (EApp (EVar "expectEqual") (ELit (LString "Ა"))) (EApp (EVar "toUpper") (ELit (LString "ა"))))) (ETuple (ELit (LString "Latin letter with a separate upper form")) (EApp (EApp (EVar "expectEqual") (ELit (LString "Ꞔ"))) (EApp (EVar "toUpper") (ELit (LString "ꞔ"))))) (ETuple (ELit (LString "titlecase Dz digraph")) (EApp (EApp (EVar "expectEqual") (ELit (LString "Ǳ"))) (EApp (EVar "toUpper") (ELit (LString "ǲ"))))))))
(DTest false "toLower maps each code point, and sigma takes its final form by context" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "accented capital letters in a word")) (EApp (EApp (EVar "expectEqual") (ELit (LString "héllo"))) (EApp (EVar "toLower") (ELit (LString "HÉLLO"))))) (ETuple (ELit (LString "dotted capital I lowers to i and a dot")) (EApp (EApp (EVar "expectEqual") (ELit (LString "i̇"))) (EApp (EVar "toLower") (ELit (LString "İ"))))) (ETuple (ELit (LString "ASCII capital I")) (EApp (EApp (EVar "expectEqual") (ELit (LString "i"))) (EApp (EVar "toLower") (ELit (LString "I"))))) (ETuple (ELit (LString "titlecase digraph with caron, lower form")) (EApp (EApp (EVar "expectEqual") (ELit (LString "ǆ"))) (EApp (EVar "toLower") (ELit (LString "ǅ"))))) (ETuple (ELit (LString "capital digraph with caron, lower form")) (EApp (EApp (EVar "expectEqual") (ELit (LString "ǆ"))) (EApp (EVar "toLower") (ELit (LString "Ǆ"))))) (ETuple (ELit (LString "Deseret astral capital")) (EApp (EApp (EVar "expectEqual") (ELit (LString "𐐨"))) (EApp (EVar "toLower") (ELit (LString "𐐀"))))) (ETuple (ELit (LString "Adlam astral capital")) (EApp (EApp (EVar "expectEqual") (ELit (LString "𞤢"))) (EApp (EVar "toLower") (ELit (LString "𞤀"))))) (ETuple (ELit (LString "combining acute after a capital letter")) (EApp (EApp (EVar "expectEqual") (ELit (LString "é"))) (EApp (EVar "toLower") (ELit (LString "É"))))) (ETuple (ELit (LString "empty string")) (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EVar "toLower") (ELit (LString ""))))) (ETuple (ELit (LString "Greek word with medial and final sigma")) (EApp (EApp (EVar "expectEqual") (ELit (LString "οδυσσευς"))) (EApp (EVar "toLower") (ELit (LString "ΟΔΥΣΣΕΥΣ"))))) (ETuple (ELit (LString "lone capital sigma with no letter around it")) (EApp (EApp (EVar "expectEqual") (ELit (LString "σ"))) (EApp (EVar "toLower") (ELit (LString "Σ"))))) (ETuple (ELit (LString "final sigma at the end of a word")) (EApp (EApp (EVar "expectEqual") (ELit (LString "ας"))) (EApp (EVar "toLower") (ELit (LString "ΑΣ"))))) (ETuple (ELit (LString "final sigma before a full stop")) (EApp (EApp (EVar "expectEqual") (ELit (LString "ας."))) (EApp (EVar "toLower") (ELit (LString "ΑΣ."))))) (ETuple (ELit (LString "final sigma before a space and a capital")) (EApp (EApp (EVar "expectEqual") (ELit (LString "ας ας"))) (EApp (EVar "toLower") (ELit (LString "ΑΣ ΑΣ"))))) (ETuple (ELit (LString "medial sigma before a capital alpha")) (EApp (EApp (EVar "expectEqual") (ELit (LString "ασα"))) (EApp (EVar "toLower") (ELit (LString "ΑΣΑ"))))) (ETuple (ELit (LString "final sigma before a combining accent")) (EApp (EApp (EVar "expectEqual") (ELit (LString "ας́"))) (EApp (EVar "toLower") (ELit (LString "ΑΣ́"))))) (ETuple (ELit (LString "final sigma after a combining accent")) (EApp (EApp (EVar "expectEqual") (ELit (LString "άς"))) (EApp (EVar "toLower") (ELit (LString "ΆΣ"))))) (ETuple (ELit (LString "medial sigma, a cased letter follows through an accent")) (EApp (EApp (EVar "expectEqual") (ELit (LString "ασ́α"))) (EApp (EVar "toLower") (ELit (LString "ΑΣ́Α"))))) (ETuple (ELit (LString "sigma after a full stop, no cased letter before")) (EApp (EApp (EVar "expectEqual") (ELit (LString ".σ"))) (EApp (EVar "toLower") (ELit (LString ".Σ"))))) (ETuple (ELit (LString "sigma after a digit")) (EApp (EApp (EVar "expectEqual") (ELit (LString "1σ"))) (EApp (EVar "toLower") (ELit (LString "1Σ"))))) (ETuple (ELit (LString "final sigma before a digit")) (EApp (EApp (EVar "expectEqual") (ELit (LString "ας1"))) (EApp (EVar "toLower") (ELit (LString "ΑΣ1"))))) (ETuple (ELit (LString "final sigma before an apostrophe at the end")) (EApp (EApp (EVar "expectEqual") (ELit (LString "ας'"))) (EApp (EVar "toLower") (ELit (LString "ΑΣ'"))))) (ETuple (ELit (LString "medial sigma before an apostrophe and a capital")) (EApp (EApp (EVar "expectEqual") (ELit (LString "ασ'α"))) (EApp (EVar "toLower") (ELit (LString "ΑΣ'Α"))))) (ETuple (ELit (LString "lone sigma before a full stop")) (EApp (EApp (EVar "expectEqual") (ELit (LString "σ."))) (EApp (EVar "toLower") (ELit (LString "Σ."))))) (ETuple (ELit (LString "medial sigma before a capital alpha, nothing before")) (EApp (EApp (EVar "expectEqual") (ELit (LString "σα"))) (EApp (EVar "toLower") (ELit (LString "ΣΑ"))))) (ETuple (ELit (LString "final sigma before a soft hyphen")) (EApp (EApp (EVar "expectEqual") (ELit (LString "ας­"))) (EApp (EVar "toLower") (ELit (LString "ΑΣ­"))))) (ETuple (ELit (LString "final sigma after an ASCII letter")) (EApp (EApp (EVar "expectEqual") (ELit (LString "aς"))) (EApp (EVar "toLower") (ELit (LString "aΣ"))))) (ETuple (ELit (LString "final sigma before an emoji")) (EApp (EApp (EVar "expectEqual") (ELit (LString "ας😀"))) (EApp (EVar "toLower") (ELit (LString "ΑΣ😀"))))) (ETuple (ELit (LString "capital sharp s lowers to sharp s")) (EApp (EApp (EVar "expectEqual") (ELit (LString "ß"))) (EApp (EVar "toLower") (ELit (LString "ẞ"))))) (ETuple (ELit (LString "ASCII capital K, the look-alike of the Kelvin sign")) (EApp (EApp (EVar "expectEqual") (ELit (LString "k"))) (EApp (EVar "toLower") (ELit (LString "K"))))) (ETuple (ELit (LString "capital A with ring, the look-alike of the Angstrom sign")) (EApp (EApp (EVar "expectEqual") (ELit (LString "å"))) (EApp (EVar "toLower") (ELit (LString "Å"))))) (ETuple (ELit (LString "two capital sigmas in a row")) (EApp (EApp (EVar "expectEqual") (ELit (LString "σς"))) (EApp (EVar "toLower") (ELit (LString "ΣΣ"))))) (ETuple (ELit (LString "three capital sigmas in a row")) (EApp (EApp (EVar "expectEqual") (ELit (LString "σσς"))) (EApp (EVar "toLower") (ELit (LString "ΣΣΣ"))))) (ETuple (ELit (LString "Cherokee capital letter lowers to small")) (EApp (EApp (EVar "expectEqual") (ELit (LString "ꮿ"))) (EApp (EVar "toLower") (ELit (LString "Ꮿ"))))) (ETuple (ELit (LString "Cherokee small letter is unchanged")) (EApp (EApp (EVar "expectEqual") (ELit (LString "ꭰ"))) (EApp (EVar "toLower") (ELit (LString "ꭰ"))))) (ETuple (ELit (LString "lowercase sentence is unchanged")) (EApp (EApp (EVar "expectEqual") (ELit (LString "the quick brown fox jumps over the lazy dog the fox"))) (EApp (EVar "toLower") (ELit (LString "the quick brown fox jumps over the lazy dog the fox"))))) (ETuple (ELit (LString "final sigma before a combining ypogegrammeni")) (EApp (EApp (EVar "expectEqual") (ELit (LString "αςͅ"))) (EApp (EVar "toLower") (ELit (LString "ΑΣͅ"))))) (ETuple (ELit (LString "final sigma after a combining ypogegrammeni")) (EApp (EApp (EVar "expectEqual") (ELit (LString "ᾳς"))) (EApp (EVar "toLower") (ELit (LString "ᾼΣ"))))) (ETuple (ELit (LString "Kelvin sign lowers to k")) (EApp (EApp (EVar "expectEqual") (ELit (LString "k"))) (EApp (EVar "toLower") (ELit (LString "K"))))) (ETuple (ELit (LString "Angstrom sign lowers to a with ring")) (EApp (EApp (EVar "expectEqual") (ELit (LString "å"))) (EApp (EVar "toLower") (ELit (LString "Å"))))))))
(DTest false "capitalize titlecases only the first code point" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "first letter only, sharp s later in the word")) (EApp (EApp (EVar "expectEqual") (ELit (LString "Straße"))) (EApp (EVar "capitalize") (ELit (LString "straße"))))) (ETuple (ELit (LString "sharp s first gives the title form Ss")) (EApp (EApp (EVar "expectEqual") (ELit (LString "Ssa"))) (EApp (EVar "capitalize") (ELit (LString "ßa"))))) (ETuple (ELit (LString "digraph with caron first gives titlecase")) (EApp (EApp (EVar "expectEqual") (ELit (LString "ǅungla"))) (EApp (EVar "capitalize") (ELit (LString "ǆungla"))))) (ETuple (ELit (LString "titlecase digraph is already titlecase")) (EApp (EApp (EVar "expectEqual") (ELit (LString "ǅungla"))) (EApp (EVar "capitalize") (ELit (LString "ǅungla"))))) (ETuple (ELit (LString "capital digraph first gives titlecase")) (EApp (EApp (EVar "expectEqual") (ELit (LString "ǅungla"))) (EApp (EVar "capitalize") (ELit (LString "Ǆungla"))))) (ETuple (ELit (LString "accented letter first gives the capital")) (EApp (EApp (EVar "expectEqual") (ELit (LString "Élan"))) (EApp (EVar "capitalize") (ELit (LString "élan"))))) (ETuple (ELit (LString "ASCII word, first letter capitalized")) (EApp (EApp (EVar "expectEqual") (ELit (LString "Hello"))) (EApp (EVar "capitalize") (ELit (LString "hello"))))) (ETuple (ELit (LString "empty string")) (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EVar "capitalize") (ELit (LString ""))))) (ETuple (ELit (LString "ligature fi first gives titlecase Fi")) (EApp (EApp (EVar "expectEqual") (ELit (LString "Fire"))) (EApp (EVar "capitalize") (ELit (LString "ﬁre"))))) (ETuple (ELit (LString "n with apostrophe first, two-code-point title form")) (EApp (EApp (EVar "expectEqual") (ELit (LString "ʼNa"))) (EApp (EVar "capitalize") (ELit (LString "ŉa"))))) (ETuple (ELit (LString "dotless i first gives capital I")) (EApp (EApp (EVar "expectEqual") (ELit (LString "Ia"))) (EApp (EVar "capitalize") (ELit (LString "ıa"))))) (ETuple (ELit (LString "lj digraph first gives titlecase Lj")) (EApp (EApp (EVar "expectEqual") (ELit (LString "ǈa"))) (EApp (EVar "capitalize") (ELit (LString "ǉa"))))) (ETuple (ELit (LString "nj digraph first gives titlecase Nj")) (EApp (EApp (EVar "expectEqual") (ELit (LString "ǋa"))) (EApp (EVar "capitalize") (ELit (LString "ǌa"))))) (ETuple (ELit (LString "dz digraph first gives titlecase Dz")) (EApp (EApp (EVar "expectEqual") (ELit (LString "ǲa"))) (EApp (EVar "capitalize") (ELit (LString "ǳa"))))) (ETuple (ELit (LString "iota subscript first gives its titlecase form")) (EApp (EApp (EVar "expectEqual") (ELit (LString "ᾼa"))) (EApp (EVar "capitalize") (ELit (LString "ᾳa"))))) (ETuple (ELit (LString "astral letter first gives its capital")) (EApp (EApp (EVar "expectEqual") (ELit (LString "𐐀a"))) (EApp (EVar "capitalize") (ELit (LString "𐐨a"))))) (ETuple (ELit (LString "rest of the word is kept as it is")) (EApp (EApp (EVar "expectEqual") (ELit (LString "HELLO"))) (EApp (EVar "capitalize") (ELit (LString "hELLO"))))) (ETuple (ELit (LString "digit first, the letter after it is not capitalized")) (EApp (EApp (EVar "expectEqual") (ELit (LString "1a"))) (EApp (EVar "capitalize") (ELit (LString "1a"))))) (ETuple (ELit (LString "combining accent after the first letter")) (EApp (EApp (EVar "expectEqual") (ELit (LString "Éa"))) (EApp (EVar "capitalize") (ELit (LString "éa"))))) (ETuple (ELit (LString "Georgian Mkhedruli letter keeps its title form")) (EApp (EApp (EVar "expectEqual") (ELit (LString "ა"))) (EApp (EVar "capitalize") (ELit (LString "ა"))))) (ETuple (ELit (LString "sigma first gives capital sigma, rest kept")) (EApp (EApp (EVar "expectEqual") (ELit (LString "Σς"))) (EApp (EVar "capitalize") (ELit (LString "σς"))))))))
(DTest false "toUpper of toLower is not toUpper: the dotted capital I case" (EBlock (DoLet false false (PVar "s") (ELit (LString "İϝl)Ὺ"))) (DoExpr (EApp (EApp (EVar "expectNotEqual") (EApp (EVar "toUpper") (EApp (EVar "toLower") (EVar "s")))) (EApp (EVar "toUpper") (EVar "s"))))))
(DTest false "toLower of toUpper is not toLower: the Cyrillic and Greek counterexample" (EBlock (DoLet false false (PVar "s") (ELit (LString "ҐέЬΑƅᾴᾲṢ"))) (DoExpr (EApp (EApp (EVar "expectNotEqual") (EApp (EVar "toLower") (EApp (EVar "toUpper") (EVar "s")))) (EApp (EVar "toLower") (EVar "s"))))))
(DTest false "toLower does not distribute over concatenation, because final sigma reads what follows" (EBlock (DoLet false false (PVar "a") (ELit (LString "ΑΣ"))) (DoLet false false (PVar "b") (ELit (LString "Α"))) (DoExpr (EApp (EApp (EVar "expectNotEqual") (EApp (EVar "toLower") (EBinOp "++" (EVar "a") (EVar "b")))) (EBinOp "++" (EApp (EVar "toLower") (EVar "a")) (EApp (EVar "toLower") (EVar "b")))))))
(DTest false "toUpper does not keep the code point length: sharp s becomes two code points" (EApp (EApp (EVar "expectNotEqual") (EApp (EVar "stringLength") (EApp (EVar "toUpper") (ELit (LString "ß"))))) (EApp (EVar "stringLength") (ELit (LString "ß")))))
(DTest false "toUpper does not keep the byte length: ligature fi is three bytes and becomes two" (EApp (EApp (EVar "expectNotEqual") (EApp (EVar "byteLength") (EApp (EVar "toUpper") (ELit (LString "ﬁ"))))) (EApp (EVar "byteLength") (ELit (LString "ﬁ")))))
(DProp false "toUpper is idempotent" ((pp "s" (TyCon "String"))) (EBinOp "==" (EApp (EVar "toUpper") (EApp (EVar "toUpper") (EVar "s"))) (EApp (EVar "toUpper") (EVar "s"))))
(DProp false "toLower is idempotent" ((pp "s" (TyCon "String"))) (EBinOp "==" (EApp (EVar "toLower") (EApp (EVar "toLower") (EVar "s"))) (EApp (EVar "toLower") (EVar "s"))))
(DProp false "capitalize is idempotent" ((pp "s" (TyCon "String"))) (EBinOp "==" (EApp (EVar "capitalize") (EApp (EVar "capitalize") (EVar "s"))) (EApp (EVar "capitalize") (EVar "s"))))
(DProp false "toUpper distributes over concatenation" ((pp "a" (TyCon "String")) (pp "b" (TyCon "String"))) (EBinOp "==" (EApp (EVar "toUpper") (EBinOp "++" (EVar "a") (EVar "b"))) (EBinOp "++" (EApp (EVar "toUpper") (EVar "a")) (EApp (EVar "toUpper") (EVar "b")))))
(DProp false "toUpper does not shorten a string in code points" ((pp "s" (TyCon "String"))) (EBinOp ">=" (EApp (EVar "stringLength") (EApp (EVar "toUpper") (EVar "s"))) (EApp (EVar "stringLength") (EVar "s"))))
(DProp false "toLower does not shorten a string in code points" ((pp "s" (TyCon "String"))) (EBinOp ">=" (EApp (EVar "stringLength") (EApp (EVar "toLower") (EVar "s"))) (EApp (EVar "stringLength") (EVar "s"))))
(DProp false "capitalize is the first code point capitalized and the rest unchanged" ((pp "s" (TyCon "String"))) (EBinOp "==" (EApp (EVar "capitalize") (EVar "s")) (EBinOp "++" (EApp (EVar "capitalize") (EApp (EApp (EVar "take") (ELit (LInt 1))) (EVar "s"))) (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EVar "s")))))
(DTest false "charToStr of an ASCII char" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "a")) (ELit (LInt 1)))) (EApp (EVar "strAndLen") (EApp (EVar "charToStr") (ELit (LChar "a"))))))
(DTest false "charToStr of a two-byte char" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "é")) (ELit (LInt 1)))) (EApp (EVar "strAndLen") (EApp (EVar "charToStr") (ELit (LChar "é"))))))
(DTest false "charToStr of a three-byte char" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "日")) (ELit (LInt 1)))) (EApp (EVar "strAndLen") (EApp (EVar "charToStr") (ELit (LChar "日"))))))
(DTest false "charToStr of a four-byte char" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "😀")) (ELit (LInt 1)))) (EApp (EVar "strAndLen") (EApp (EVar "charToStr") (ELit (LChar "😀"))))))
(DTypeSig false "cursorCodes" (TyFun (TyCon "StrCursor") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "cursorCodes" ((PVar "c")) (EMatch (EApp (EVar "nextChar") (EVar "c")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PTuple (PVar "ch") (PVar "rest"))) () (EBinOp "::" (EApp (EVar "charCode") (EVar "ch")) (EApp (EVar "cursorCodes") (EVar "rest"))))))
(DTypeSig false "advance" (TyFun (TyCon "Int") (TyFun (TyCon "StrCursor") (TyCon "StrCursor"))))
(DFunDef false "advance" ((PLit (LInt 0)) (PVar "c")) (EVar "c"))
(DFunDef false "advance" ((PVar "n") (PVar "c")) (EMatch (EApp (EVar "nextChar") (EVar "c")) (arm (PCon "None") () (EVar "c")) (arm (PCon "Some" (PTuple PWild (PVar "rest"))) () (EApp (EApp (EVar "advance") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "rest")))))
(DTypeSig false "cursorRebuild" (TyFun (TyCon "StrCursor") (TyCon "String")))
(DFunDef false "cursorRebuild" ((PVar "c")) (EMatch (EApp (EVar "nextChar") (EVar "c")) (arm (PCon "None") () (ELit (LString ""))) (arm (PCon "Some" (PTuple (PVar "ch") (PVar "rest"))) () (EBinOp "++" (EApp (EVar "charToStr") (EVar "ch")) (EApp (EVar "cursorRebuild") (EVar "rest"))))))
(DTest false "nextChar walks ASCII" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 97)) (ELit (LInt 98)) (ELit (LInt 99)))) (EApp (EVar "cursorCodes") (EApp (EVar "startCursor") (ELit (LString "abc"))))))
(DTest false "nextChar walks 1-, 2-, 3- and 4-byte codepoints" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 97)) (ELit (LInt 233)) (ELit (LInt 26085)) (ELit (LInt 128512)))) (EApp (EVar "cursorCodes") (EApp (EVar "startCursor") (ELit (LString "aé日😀"))))))
(DTest false "nextChar on the empty string is None" (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EVar "cursorCodes") (EApp (EVar "startCursor") (ELit (LString ""))))))
(DTest false "nextChar at the end of the string is None" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EVar "startCursor") (ELit (LString "aé日😀"))) (EApp (EVar "advance") (ELit (LInt 4)))) (EVar "nextChar")) (EVar "isNone")) (EVar "expectTrue")))
(DTest false "walking with nextChar rebuilds the string" (EApp (EApp (EVar "expectEqual") (ELit (LString "aé日😀 end"))) (EApp (EVar "cursorRebuild") (EApp (EVar "startCursor") (ELit (LString "aé日😀 end"))))))
(DTest false "sliceBetween across multibyte characters" (EBlock (DoLet false false (PVar "c") (EApp (EVar "startCursor") (ELit (LString "aé日😀z")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ELit (LString "é日😀"))) (EApp (EApp (EVar "sliceBetween") (EApp (EApp (EVar "advance") (ELit (LInt 1))) (EVar "c"))) (EApp (EApp (EVar "advance") (ELit (LInt 4))) (EVar "c")))))))
(DTest false "sliceBetween of a cursor with itself is empty" (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "advance") (ELit (LInt 2))) (EApp (EVar "startCursor") (ELit (LString "aé日"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "")) (ELit (LInt 0)))) (EApp (EVar "strAndLen") (EApp (EApp (EVar "sliceBetween") (EVar "c")) (EVar "c")))))))
(DTest false "sliceBetween from the start to the end is the whole string" (EBlock (DoLet false false (PVar "c") (EApp (EVar "startCursor") (ELit (LString "aé日😀")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "aé日😀")) (ELit (LInt 4)))) (EApp (EVar "strAndLen") (EApp (EApp (EVar "sliceBetween") (EVar "c")) (EApp (EApp (EVar "advance") (ELit (LInt 4))) (EVar "c"))))))))
(DTest false "sliceBetween keeps the codepoint count of the slice" (EBlock (DoLet false false (PVar "c") (EApp (EVar "startCursor") (ELit (LString "aé日😀z")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "é日")) (ELit (LInt 2)))) (EApp (EVar "strAndLen") (EApp (EApp (EVar "sliceBetween") (EApp (EApp (EVar "advance") (ELit (LInt 1))) (EVar "c"))) (EApp (EApp (EVar "advance") (ELit (LInt 3))) (EVar "c"))))))))
(DTest false "a cursor from another string that bounds a valid range slices" (EBlock (DoLet false false (PVar "other") (EApp (EApp (EVar "advance") (ELit (LInt 1))) (EApp (EVar "startCursor") (ELit (LString "xy"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ELit (LString "h"))) (EApp (EApp (EVar "sliceBetween") (EApp (EVar "startCursor") (ELit (LString "héllo")))) (EVar "other"))))))
(DTest false "replaceOnce names only the first line of a long multi-line old text" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "expected 1 occurrence of `")) (EApp (EVar "$core.display") (EApp (EApp (EVar "take") (ELit (LInt 60))) (EApp (EApp (EVar "repeat") (ELit (LInt 70))) (ELit (LString "a")))))) (ELit (LString "…`, found 0"))))) (EApp (EApp (EApp (EVar "replaceOnce") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "repeat") (ELit (LInt 70))) (ELit (LString "a"))))) (ELit (LString "\nsecond")))) (ELit (LString "x"))) (ELit (LString "nothing")))))
(DTest false "replaceOnce quotes an uncut needle with no ellipsis" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "expected 1 occurrence of `z`, found 0")))) (EApp (EApp (EApp (EVar "replaceOnce") (ELit (LString "z"))) (ELit (LString "Z"))) (ELit (LString "hello")))))
(DTest false "replaceOnce quotes a needle of exactly 60 characters with no ellipsis" (EBlock (DoLet false false (PVar "needle") (EApp (EApp (EVar "repeat") (ELit (LInt 60))) (ELit (LString "a")))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "expected 1 occurrence of `")) (EApp (EVar "$core.display") (EVar "needle"))) (ELit (LString "`, found 0"))))) (EApp (EApp (EApp (EVar "replaceOnce") (EVar "needle")) (ELit (LString "x"))) (ELit (LString "nothing")))))))
(DTest false "replaceOnce cuts a 61-character needle to 60 with an ellipsis" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "expected 1 occurrence of `")) (EApp (EVar "$core.display") (EApp (EApp (EVar "repeat") (ELit (LInt 60))) (ELit (LString "a"))))) (ELit (LString "…`, found 0"))))) (EApp (EApp (EApp (EVar "replaceOnce") (EApp (EApp (EVar "repeat") (ELit (LInt 61))) (ELit (LString "a")))) (ELit (LString "x"))) (ELit (LString "nothing")))))
(DTest false "replaceOnce quotes the first line of a multi-line needle with an ellipsis" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "expected 1 occurrence of `first…`, found 0")))) (EApp (EApp (EApp (EVar "replaceOnce") (ELit (LString "first\nsecond"))) (ELit (LString "x"))) (ELit (LString "nothing")))))
(DTest false "replaceOnce quotes an empty needle with no ellipsis" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "expected 1 occurrence of ``, found 0")))) (EApp (EApp (EApp (EVar "replaceOnce") (ELit (LString ""))) (ELit (LString "x"))) (ELit (LString "hello")))))
(DTest false "replaceOnce counts non-overlapping occurrences" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "baa")))) (EApp (EApp (EApp (EVar "replaceOnce") (ELit (LString "aaa"))) (ELit (LString "b"))) (ELit (LString "aaaaa")))))
(DTest false "cutBetween counts codepoints, not bytes" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ETuple (ELit (LString "é")) (ELit (LString "ü")) (ELit (LString "ö"))))) (EApp (EApp (EApp (EVar "cutBetween") (ELit (LString "<"))) (ELit (LString ">"))) (ELit (LString "é<ü>ö")))))
(DTest false "toFixed rounds the exact binary value, so 2.675 gives 2.67" (EApp (EApp (EVar "expectEqual") (ELit (LString "2.67"))) (EApp (EApp (EVar "toFixed") (ELit (LInt 2))) (ELit (LFloat 2.675)))))
(DTest false "toFixed sends exact ties to the even digit" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "0.12")) (ELit (LString "0.38")) (ELit (LString "0.62")))) (EListLit (EApp (EApp (EVar "toFixed") (ELit (LInt 2))) (ELit (LFloat 0.125))) (EApp (EApp (EVar "toFixed") (ELit (LInt 2))) (ELit (LFloat 0.375))) (EApp (EApp (EVar "toFixed") (ELit (LInt 2))) (ELit (LFloat 0.625))))))
(DTest false "toFixed keeps the sign of negative zero and of a value that rounds to zero" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "-0.00")) (ELit (LString "-0")))) (EListLit (EApp (EApp (EVar "toFixed") (ELit (LInt 2))) (EUnOp "-" (ELit (LFloat 0.0)))) (EApp (EApp (EVar "toFixed") (ELit (LInt 0))) (EUnOp "-" (ELit (LFloat 0.4)))))))
(DTest false "toFixed treats a negative digit count as 0" (EApp (EApp (EVar "expectEqual") (ELit (LString "2"))) (EApp (EApp (EVar "toFixed") (EUnOp "-" (ELit (LInt 1)))) (ELit (LFloat 1.5)))))
(DTest false "toFixed clamps the digit count to 100" (EApp (EApp (EVar "expectEqual") (EBinOp "++" (ELit (LString "1.5")) (EApp (EApp (EVar "repeat") (ELit (LInt 99))) (ELit (LString "0"))))) (EApp (EApp (EVar "toFixed") (ELit (LInt 120))) (ELit (LFloat 1.5)))))
(DTest false "toFixed prints NaN and the infinities as floatToString does" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "nan")) (ELit (LString "inf")) (ELit (LString "-inf")))) (EListLit (EApp (EApp (EVar "toFixed") (ELit (LInt 2))) (EBinOp "/" (ELit (LFloat 0.0)) (ELit (LFloat 0.0)))) (EApp (EApp (EVar "toFixed") (ELit (LInt 2))) (EBinOp "/" (ELit (LFloat 1.0)) (ELit (LFloat 0.0)))) (EApp (EApp (EVar "toFixed") (ELit (LInt 2))) (EBinOp "/" (EUnOp "-" (ELit (LFloat 1.0))) (ELit (LFloat 0.0)))))))
(DTest false "toSignificant sends an exact tie to the even digit" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "2")) (ELit (LString "0.12")) (ELit (LString "489584")) (ELit (LString "1707.43")))) (EListLit (EApp (EApp (EVar "toSignificant") (ELit (LInt 1))) (ELit (LFloat 2.5))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 2))) (ELit (LFloat 0.125))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 489583.5))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 1707.435))))))
(DTest false "toSignificant rounds the exact binary value, not the shortest decimal" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "99999.9")) (ELit (LString "0.000999")) (ELit (LString "1.234e+04")) (ELit (LString "9.99999e-08")))) (EListLit (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 99999.95))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 3))) (ELit (LFloat 0.0009995))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 4))) (ELit (LFloat 12345.0))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 9.999995e-08))))))
(DTest false "toSignificant drops trailing zeros and the point with them" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "2")) (ELit (LString "0.5")) (ELit (LString "100000")) (ELit (LString "0.0001")))) (EListLit (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 2.0))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 0.5))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 100000.0))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 0.0001))))))
(DTest false "toSignificant uses fixed notation for exponents from -4 below the digit count" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "12345")) (ELit (LString "123456789012")) (ELit (LString "0.000123457")))) (EListLit (EApp (EApp (EVar "toSignificant") (ELit (LInt 5))) (ELit (LFloat 12345.0))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 12))) (ELit (LFloat 123456789012.0))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 0.000123456789))))))
(DTest false "toSignificant writes exponent notation with a sign and two digits at least" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "1e+06")) (ELit (LString "1.23e+06")) (ELit (LString "1e-05")) (ELit (LString "1.5e-05")) (ELit (LString "1e+100")) (ELit (LString "1.23457e+11")))) (EListLit (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 1000000.0))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 3))) (ELit (LFloat 1234567.0))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 1e-05))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 1.5e-05))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 1e+100))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 123456789012.0))))))
(DTest false "toSignificant carries a rounded-up digit into the next exponent" (EApp (EApp (EVar "expectEqual") (ELit (LString "1e+06"))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 999999.5)))))
(DTest false "toSignificant writes zero and negative zero" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "0")) (ELit (LString "-0")))) (EListLit (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 0.0))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (EUnOp "-" (ELit (LFloat 0.0)))))))
(DTest false "toSignificant keeps the sign of a negative value" (EApp (EApp (EVar "expectEqual") (ELit (LString "-123457"))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (EUnOp "-" (ELit (LFloat 123456.789))))))
(DTest false "toSignificant shows the exact binary value of 0.1 at 17 digits" (EApp (EApp (EVar "expectEqual") (ELit (LString "0.10000000000000001"))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 17))) (ELit (LFloat 0.1)))))
(DTest false "toSignificant handles a subnormal and the largest Float" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "9.99989e-321")) (ELit (LString "4.94066e-324")) (ELit (LString "1.79769e+308")))) (EListLit (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 1e-320))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 5e-324))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 1.7976931348623157e+308))))))
(DTest false "toSignificant counts a digit count below 1 as 1" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "4")) (ELit (LString "4")))) (EListLit (EApp (EApp (EVar "toSignificant") (ELit (LInt 0))) (ELit (LFloat 3.7))) (EApp (EApp (EVar "toSignificant") (EUnOp "-" (ELit (LInt 5)))) (ELit (LFloat 3.7))))))
(DTest false "toSignificant clamps the digit count to 100" (EApp (EApp (EVar "expectEqual") (ELit (LString "0.1000000000000000055511151231257827021181583404541015625"))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 500))) (ELit (LFloat 0.1)))))
(DTest false "toSignificant prints NaN and the infinities as floatToString does" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "nan")) (ELit (LString "inf")) (ELit (LString "-inf")))) (EListLit (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (EBinOp "/" (ELit (LFloat 0.0)) (ELit (LFloat 0.0)))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (EBinOp "/" (ELit (LFloat 1.0)) (ELit (LFloat 0.0)))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (EBinOp "/" (EUnOp "-" (ELit (LFloat 1.0))) (ELit (LFloat 0.0)))))))
(DTest false "groupThousands groups the digits in threes from the right" (EApp (EApp (EVar "expectEqual") (ELit (LString "1,234,567"))) (EApp (EVar "groupThousands") (ELit (LInt 1234567)))))
(DTest false "groupThousands leaves values under 1000 in magnitude unchanged" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "0")) (ELit (LString "999")) (ELit (LString "-999")))) (EListLit (EApp (EVar "groupThousands") (ELit (LInt 0))) (EApp (EVar "groupThousands") (ELit (LInt 999))) (EApp (EVar "groupThousands") (EUnOp "-" (ELit (LInt 999)))))))
(DTest false "groupThousands keeps the minus sign in front of the groups" (EApp (EApp (EVar "expectEqual") (ELit (LString "-1,234,567"))) (EApp (EVar "groupThousands") (EUnOp "-" (ELit (LInt 1234567))))))
(DTest false "groupThousands puts a comma at each group boundary" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "1,000,000")) (ELit (LString "10,000")))) (EListLit (EApp (EVar "groupThousands") (ELit (LInt 1000000))) (EApp (EVar "groupThousands") (ELit (LInt 10000))))))
(DTest false "groupThousands writes the most negative Int from its digits" (EApp (EApp (EVar "expectEqual") (ELit (LString "-4,611,686,018,427,387,904"))) (EApp (EVar "groupThousands") (EVar "intMinBound"))))
(DTest false "dedent reads a raw block indented under its opening quotes" (EBlock (DoLet false false (PVar "block") (ELit (LString "\n        foo = 1\n        bar = 2\n        "))) (DoExpr (EApp (EApp (EVar "expectEqual") (ELit (LString "foo = 1\nbar = 2\n"))) (EApp (EVar "dedent") (EVar "block"))))))
(DTest false "dedent drops one leading newline and no more" (EApp (EApp (EVar "expectEqual") (ELit (LString "\nx"))) (EApp (EVar "dedent") (ELit (LString "\n\nx")))))
(DTest false "dedent removes the margin every line shares and keeps the rest" (EApp (EApp (EVar "expectEqual") (ELit (LString "a\n  b\n"))) (EApp (EVar "dedent") (ELit (LString "  a\n    b\n")))))
(DTest false "dedent leaves a mixed tab-and-space margin alone" (EApp (EApp (EVar "expectEqual") (ELit (LString "    a\n\t  b\n"))) (EApp (EVar "dedent") (ELit (LString "    a\n\t  b\n")))))
(DTest false "dedent with a tab against spaces removes nothing" (EApp (EApp (EVar "expectEqual") (ELit (LString "\tx\n  y\n"))) (EApp (EVar "dedent") (ELit (LString "\tx\n  y\n")))))
(DTest false "dedent removes a tab-and-space margin shared by every line" (EApp (EApp (EVar "expectEqual") (ELit (LString "x\ny\n"))) (EApp (EVar "dedent") (ELit (LString "  \tx\n  \ty\n")))))
(DTest false "dedent empties blank and whitespace-only lines" (EApp (EApp (EVar "expectEqual") (ELit (LString "a\n\n b\n\n"))) (EApp (EVar "dedent") (ELit (LString "  a\n\n   b\n  \n")))))
(DTest false "dedent keeps a blank middle line empty" (EApp (EApp (EVar "expectEqual") (ELit (LString "a\n\nb\n"))) (EApp (EVar "dedent") (ELit (LString "  a\n\t\n  b\n")))))
(DTest false "dedent treats a CR as ordinary content, so a CRLF margin is empty" (EApp (EApp (EVar "expectEqual") (ELit (LString "\r\n  a\r\n  b\r\n"))) (EApp (EVar "dedent") (ELit (LString "\r\n  a\r\n  b\r\n")))))
(DTest false "dedent of an empty string is empty" (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EVar "dedent") (ELit (LString "")))))
(DTest false "dedent of only whitespace is empty" (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EVar "dedent") (ELit (LString "   ")))))
(DTest false "dedent keeps a last line with no newline without one" (EApp (EApp (EVar "expectEqual") (ELit (LString "a\nb"))) (EApp (EVar "dedent") (ELit (LString "  a\n  b")))))
(DTest false "dedent empties a whitespace-only last line with no newline" (EApp (EApp (EVar "expectEqual") (ELit (LString "a\n"))) (EApp (EVar "dedent") (ELit (LString "  a\n   ")))))
(DTest false "dedent leaves text with no shared margin alone" (EApp (EApp (EVar "expectEqual") (ELit (LString "a\n  b"))) (EApp (EVar "dedent") (ELit (LString "a\n  b")))))
(DTest false "indent prefixes each line that is not blank" (EApp (EApp (EVar "expectEqual") (ELit (LString "> a\n> b"))) (EApp (EApp (EVar "indent") (ELit (LString "> "))) (ELit (LString "a\nb")))))
(DTest false "indent leaves blank and whitespace-only lines exactly as they are" (EApp (EApp (EVar "expectEqual") (ELit (LString "> a\n\n  \n> b"))) (EApp (EApp (EVar "indent") (ELit (LString "> "))) (ELit (LString "a\n\n  \nb")))))
(DTest false "indent leaves a tab-only line exactly as it is" (EApp (EApp (EVar "expectEqual") (ELit (LString "> a\n\t\n> b\n"))) (EApp (EApp (EVar "indent") (ELit (LString "> "))) (ELit (LString "a\n\t\nb\n")))))
(DTest false "indent keeps the line endings and adds none to a last line" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "> a\n")) (ELit (LString "> a")))) (EListLit (EApp (EApp (EVar "indent") (ELit (LString "> "))) (ELit (LString "a\n"))) (EApp (EApp (EVar "indent") (ELit (LString "> "))) (ELit (LString "a"))))))
(DTest false "indent leaves a CRLF blank line alone" (EApp (EApp (EVar "expectEqual") (ELit (LString "> a\r\n\r\n> b\r\n"))) (EApp (EApp (EVar "indent") (ELit (LString "> "))) (ELit (LString "a\r\n\r\nb\r\n")))))
(DTest false "indent ends a line at a lone CR" (EApp (EApp (EVar "expectEqual") (ELit (LString "> a\r> b"))) (EApp (EApp (EVar "indent") (ELit (LString "> "))) (ELit (LString "a\rb")))))
(DTest false "indent treats Unicode whitespace-only lines as blank" (EApp (EApp (EVar "expectEqual") (ELit (LString "> a\n \n　\n> b"))) (EApp (EApp (EVar "indent") (ELit (LString "> "))) (ELit (LString "a\n \n　\nb")))))
(DTest false "indent ends a line at each separator Python splits on" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "vt")) (EApp (EApp (EVar "expectEqual") (ELit (LString "> a\u{0b}> b"))) (EApp (EApp (EVar "indent") (ELit (LString "> "))) (ELit (LString "a\u{0b}b"))))) (ETuple (ELit (LString "ff")) (EApp (EApp (EVar "expectEqual") (ELit (LString "> a\u{0c}> b"))) (EApp (EApp (EVar "indent") (ELit (LString "> "))) (ELit (LString "a\u{0c}b"))))) (ETuple (ELit (LString "fs")) (EApp (EApp (EVar "expectEqual") (ELit (LString "> a\u{1c}> b"))) (EApp (EApp (EVar "indent") (ELit (LString "> "))) (ELit (LString "a\u{1c}b"))))) (ETuple (ELit (LString "nel")) (EApp (EApp (EVar "expectEqual") (ELit (LString "> a> b"))) (EApp (EApp (EVar "indent") (ELit (LString "> "))) (ELit (LString "ab"))))) (ETuple (ELit (LString "ls")) (EApp (EApp (EVar "expectEqual") (ELit (LString "> a > b"))) (EApp (EApp (EVar "indent") (ELit (LString "> "))) (ELit (LString "a b"))))) (ETuple (ELit (LString "ps")) (EApp (EApp (EVar "expectEqual") (ELit (LString "> a > b"))) (EApp (EApp (EVar "indent") (ELit (LString "> "))) (ELit (LString "a b"))))))))
(DTest false "indent of an empty string is empty" (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EApp (EVar "indent") (ELit (LString "> "))) (ELit (LString "")))))
(DTest false "indent prefixes a line that starts with a tab" (EApp (EApp (EVar "expectEqual") (ELit (LString "    x\n\n    \ty\n"))) (EApp (EApp (EVar "indent") (ELit (LString "    "))) (ELit (LString "x\n\n\ty\n")))))
(DTest false "indent with an empty prefix leaves the text alone" (EApp (EApp (EVar "expectEqual") (ELit (LString "a\n b"))) (EApp (EApp (EVar "indent") (ELit (LString ""))) (ELit (LString "a\n b")))))
(DTypeSig false "isWide" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isWide" ((PVar "c")) (EBinOp ">=" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 128))))
(DTypeSig false "isNarrow" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isNarrow" ((PVar "c")) (EBinOp "<" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 128))))
(DTest false "the character predicates on the empty string" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EApp (EVar "S.takeWhile") (EVar "S.isDigit")) (ELit (LString "")))) (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EApp (EVar "S.dropWhile") (EVar "S.isDigit")) (ELit (LString "")))) (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "")) (ELit (LString "")))) (EApp (EApp (EVar "S.span") (EVar "S.isDigit")) (ELit (LString "")))) (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EApp (EVar "S.takeWhileEnd") (EVar "S.isDigit")) (ELit (LString "")))) (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EApp (EVar "S.dropWhileEnd") (EVar "S.isDigit")) (ELit (LString "")))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "S.all") (EVar "S.isDigit")) (ELit (LString "")))) (EApp (EVar "expectFalse") (EApp (EApp (EVar "S.any") (EVar "S.isDigit")) (ELit (LString "")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "S.find") (EVar "S.isDigit")) (ELit (LString "")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "S.findIndex") (EVar "S.isDigit")) (ELit (LString "")))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EApp (EVar "S.countWhere") (EVar "S.isDigit")) (ELit (LString "")))) (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EVar "S.chars") (ELit (LString "")))))))
(DTest false "the character predicates when every character satisfies it" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "123"))) (EApp (EApp (EVar "S.takeWhile") (EVar "S.isDigit")) (ELit (LString "123")))) (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EApp (EVar "S.dropWhile") (EVar "S.isDigit")) (ELit (LString "123")))) (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "123")) (ELit (LString "")))) (EApp (EApp (EVar "S.span") (EVar "S.isDigit")) (ELit (LString "123")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "123"))) (EApp (EApp (EVar "S.takeWhileEnd") (EVar "S.isDigit")) (ELit (LString "123")))) (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EApp (EVar "S.dropWhileEnd") (EVar "S.isDigit")) (ELit (LString "123")))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "S.all") (EVar "S.isDigit")) (ELit (LString "123")))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "S.any") (EVar "S.isDigit")) (ELit (LString "123")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LChar "1")))) (EApp (EApp (EVar "S.find") (EVar "S.isDigit")) (ELit (LString "123")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 0)))) (EApp (EApp (EVar "S.findIndex") (EVar "S.isDigit")) (ELit (LString "123")))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 3))) (EApp (EApp (EVar "S.countWhere") (EVar "S.isDigit")) (ELit (LString "123")))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LChar "1")) (ELit (LChar "2")) (ELit (LChar "3")))) (EApp (EVar "S.chars") (ELit (LString "123")))))))
(DTest false "the character predicates when no character satisfies it" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EApp (EVar "S.takeWhile") (EVar "S.isDigit")) (ELit (LString "abc")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "abc"))) (EApp (EApp (EVar "S.dropWhile") (EVar "S.isDigit")) (ELit (LString "abc")))) (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "")) (ELit (LString "abc")))) (EApp (EApp (EVar "S.span") (EVar "S.isDigit")) (ELit (LString "abc")))) (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EApp (EVar "S.takeWhileEnd") (EVar "S.isDigit")) (ELit (LString "abc")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "abc"))) (EApp (EApp (EVar "S.dropWhileEnd") (EVar "S.isDigit")) (ELit (LString "abc")))) (EApp (EVar "expectFalse") (EApp (EApp (EVar "S.all") (EVar "S.isDigit")) (ELit (LString "abc")))) (EApp (EVar "expectFalse") (EApp (EApp (EVar "S.any") (EVar "S.isDigit")) (ELit (LString "abc")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "S.find") (EVar "S.isDigit")) (ELit (LString "abc")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "S.findIndex") (EVar "S.isDigit")) (ELit (LString "abc")))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EApp (EVar "S.countWhere") (EVar "S.isDigit")) (ELit (LString "abc")))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LChar "a")) (ELit (LChar "b")) (ELit (LChar "c")))) (EApp (EVar "S.chars") (ELit (LString "abc")))))))
(DTest false "a prefix run ends exactly after a two-, three- or four-byte character" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "é"))) (EApp (EApp (EVar "S.takeWhile") (EVar "isWide")) (ELit (LString "éa")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "a"))) (EApp (EApp (EVar "S.dropWhile") (EVar "isWide")) (ELit (LString "éa")))) (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "é")) (ELit (LString "a")))) (EApp (EApp (EVar "S.span") (EVar "isWide")) (ELit (LString "éa")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "€"))) (EApp (EApp (EVar "S.takeWhile") (EVar "isWide")) (ELit (LString "€a")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "a"))) (EApp (EApp (EVar "S.dropWhile") (EVar "isWide")) (ELit (LString "€a")))) (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "€")) (ELit (LString "a")))) (EApp (EApp (EVar "S.span") (EVar "isWide")) (ELit (LString "€a")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "😀"))) (EApp (EApp (EVar "S.takeWhile") (EVar "isWide")) (ELit (LString "😀a")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "a"))) (EApp (EApp (EVar "S.dropWhile") (EVar "isWide")) (ELit (LString "😀a")))) (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "😀")) (ELit (LString "a")))) (EApp (EApp (EVar "S.span") (EVar "isWide")) (ELit (LString "😀a")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "é€😀"))) (EApp (EApp (EVar "S.takeWhile") (EVar "isWide")) (ELit (LString "é€😀x")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "x"))) (EApp (EApp (EVar "S.dropWhile") (EVar "isWide")) (ELit (LString "é€😀x")))))))
(DTest false "a suffix run starts exactly at a two-, three- or four-byte character" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "é"))) (EApp (EApp (EVar "S.takeWhileEnd") (EVar "isWide")) (ELit (LString "aé")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "a"))) (EApp (EApp (EVar "S.dropWhileEnd") (EVar "isWide")) (ELit (LString "aé")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "€"))) (EApp (EApp (EVar "S.takeWhileEnd") (EVar "isWide")) (ELit (LString "a€")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "a"))) (EApp (EApp (EVar "S.dropWhileEnd") (EVar "isWide")) (ELit (LString "a€")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "😀"))) (EApp (EApp (EVar "S.takeWhileEnd") (EVar "isWide")) (ELit (LString "a😀")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "a"))) (EApp (EApp (EVar "S.dropWhileEnd") (EVar "isWide")) (ELit (LString "a😀")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "é€😀"))) (EApp (EApp (EVar "S.takeWhileEnd") (EVar "isWide")) (ELit (LString "xé€😀")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "x"))) (EApp (EApp (EVar "S.dropWhileEnd") (EVar "isWide")) (ELit (LString "xé€😀")))))))
(DTest false "a run of ASCII around wide characters is cut at the wide ones" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "a"))) (EApp (EApp (EVar "S.takeWhile") (EVar "isNarrow")) (ELit (LString "aé€😀b")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "é€😀b"))) (EApp (EApp (EVar "S.dropWhile") (EVar "isNarrow")) (ELit (LString "aé€😀b")))) (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "a")) (ELit (LString "é€😀b")))) (EApp (EApp (EVar "S.span") (EVar "isNarrow")) (ELit (LString "aé€😀b")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "b"))) (EApp (EApp (EVar "S.takeWhileEnd") (EVar "isNarrow")) (ELit (LString "aé€😀b")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "aé€😀"))) (EApp (EApp (EVar "S.dropWhileEnd") (EVar "isNarrow")) (ELit (LString "aé€😀b")))) (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EApp (EVar "S.takeWhile") (EVar "isWide")) (ELit (LString "aé€😀b")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "aé€😀b"))) (EApp (EApp (EVar "S.dropWhile") (EVar "isWide")) (ELit (LString "aé€😀b")))))))
(DTest false "all, any and find see wide characters" (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectTrue") (EApp (EApp (EVar "S.all") (EVar "isWide")) (ELit (LString "é€😀")))) (EApp (EVar "expectFalse") (EApp (EApp (EVar "S.all") (EVar "isWide")) (ELit (LString "é€😀x")))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "S.any") (EVar "isWide")) (ELit (LString "ab😀")))) (EApp (EVar "expectFalse") (EApp (EApp (EVar "S.any") (EVar "isWide")) (ELit (LString "abc")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LChar "é")))) (EApp (EApp (EVar "S.find") (EVar "isWide")) (ELit (LString "abé")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LChar "€")))) (EApp (EApp (EVar "S.find") (EVar "isWide")) (ELit (LString "ab€c")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LChar "😀")))) (EApp (EApp (EVar "S.find") (EVar "isWide")) (ELit (LString "ab😀")))))))
(DTest false "findIndex counts characters, not bytes" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 3)))) (EApp (EApp (EVar "S.findIndex") (EVar "S.isDigit")) (ELit (LString "é€😀7")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 2)))) (EApp (EApp (EVar "S.findIndex") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LChar "😀"))))) (ELit (LString "é€😀7")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 4)))) (EApp (EApp (EVar "S.findIndex") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LChar "7"))))) (ELit (LString "aé€😀7")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 1)))) (EApp (EApp (EVar "S.findIndex") (EVar "isWide")) (ELit (LString "a😀")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "S.findIndex") (EVar "S.isDigit")) (ELit (LString "é€😀")))))))
(DTest false "countWhere counts wide characters once each" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 3))) (EApp (EApp (EVar "S.countWhere") (EVar "isWide")) (ELit (LString "aé€😀b")))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 4))) (EApp (EApp (EVar "S.countWhere") (EVar "isWide")) (ELit (LString "😀😀é€")))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 3))) (EApp (EApp (EVar "S.countWhere") (EVar "S.isDigit")) (ELit (LString "é1€2😀3")))))))
(DTest false "chars of a string with two-, three- and four-byte characters" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LChar "a")) (ELit (LChar "é")) (ELit (LChar "€")) (ELit (LChar "😀")))) (EApp (EVar "S.chars") (ELit (LString "aé€😀")))))
(DTypeSig false "samplePool" (TyApp (TyCon "Array") (TyCon "Char")))
(DFunDef false "samplePool" () (EApp (EVar "arrayFromList") (EListLit (ELit (LChar "a")) (ELit (LChar "b")) (ELit (LChar "1")) (ELit (LChar "2")) (ELit (LChar " ")) (ELit (LChar "é")) (ELit (LChar "€")) (ELit (LChar "😀")))))
(DTypeSig false "sample" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "String")))
(DFunDef false "sample" ((PVar "ks")) (EApp (EVar "fromChars") (EApp (EApp (EVar "map") (ELam ((PVar "k")) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "%" (EApp (EVar "abs") (EVar "k")) (EApp (EVar "arrayLength") (EVar "samplePool")))) (EVar "samplePool")))) (EVar "ks"))))
(DTypeSig false "predPool" (TyApp (TyCon "List") (TyFun (TyCon "Char") (TyCon "Bool"))))
(DFunDef false "predPool" () (EListLit (EVar "S.isDigit") (EVar "isWide") (EVar "isNarrow") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LChar "a")))) (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LChar "a")))) (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LChar "€")))) (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LChar "😀"))))))
(DTypeSig false "forEachPred" (TyFun (TyFun (TyFun (TyCon "Char") (TyCon "Bool")) (TyCon "Bool")) (TyCon "Bool")))
(DFunDef false "forEachPred" ((PVar "f")) (EApp (EApp (EVar "all") (EVar "f")) (EVar "predPool")))
(DProp false "a prefix and what follows it are the string" ((pp "ks" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "sample") (EVar "ks"))) (DoExpr (EApp (EVar "forEachPred") (ELam ((PVar "p")) (EBinOp "==" (EBinOp "++" (EApp (EApp (EVar "S.takeWhile") (EVar "p")) (EVar "s")) (EApp (EApp (EVar "S.dropWhile") (EVar "p")) (EVar "s"))) (EVar "s")))))))
(DProp false "span is takeWhile and dropWhile together" ((pp "ks" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "sample") (EVar "ks"))) (DoExpr (EApp (EVar "forEachPred") (ELam ((PVar "p")) (EBinOp "==" (EApp (EApp (EVar "S.span") (EVar "p")) (EVar "s")) (ETuple (EApp (EApp (EVar "S.takeWhile") (EVar "p")) (EVar "s")) (EApp (EApp (EVar "S.dropWhile") (EVar "p")) (EVar "s")))))))))
(DProp false "what precedes a suffix and the suffix are the string" ((pp "ks" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "sample") (EVar "ks"))) (DoExpr (EApp (EVar "forEachPred") (ELam ((PVar "p")) (EBinOp "==" (EBinOp "++" (EApp (EApp (EVar "S.dropWhileEnd") (EVar "p")) (EVar "s")) (EApp (EApp (EVar "S.takeWhileEnd") (EVar "p")) (EVar "s"))) (EVar "s")))))))
(DProp false "takeWhile agrees with the list function on the characters" ((pp "ks" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "sample") (EVar "ks"))) (DoExpr (EApp (EVar "forEachPred") (ELam ((PVar "p")) (EBinOp "==" (EApp (EApp (EVar "S.takeWhile") (EVar "p")) (EVar "s")) (EApp (EVar "fromChars") (EApp (EApp (EVar "L.takeWhile") (EVar "p")) (EApp (EVar "S.chars") (EVar "s"))))))))))
(DProp false "dropWhile agrees with the list function on the characters" ((pp "ks" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "sample") (EVar "ks"))) (DoExpr (EApp (EVar "forEachPred") (ELam ((PVar "p")) (EBinOp "==" (EApp (EApp (EVar "S.dropWhile") (EVar "p")) (EVar "s")) (EApp (EVar "fromChars") (EApp (EApp (EVar "L.dropWhile") (EVar "p")) (EApp (EVar "S.chars") (EVar "s"))))))))))
(DProp false "span agrees with the list function on the characters" ((pp "ks" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "sample") (EVar "ks"))) (DoExpr (EApp (EVar "forEachPred") (ELam ((PVar "p")) (EBlock (DoLet false false (PTuple (PVar "a") (PVar "b")) (EApp (EApp (EVar "L.span") (EVar "p")) (EApp (EVar "S.chars") (EVar "s")))) (DoExpr (EBinOp "==" (EApp (EApp (EVar "S.span") (EVar "p")) (EVar "s")) (ETuple (EApp (EVar "fromChars") (EVar "a")) (EApp (EVar "fromChars") (EVar "b")))))))))))
(DProp false "takeWhileEnd agrees with the list function on the characters" ((pp "ks" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "sample") (EVar "ks"))) (DoExpr (EApp (EVar "forEachPred") (ELam ((PVar "p")) (EBinOp "==" (EApp (EApp (EVar "S.takeWhileEnd") (EVar "p")) (EVar "s")) (EApp (EVar "fromChars") (EApp (EApp (EVar "L.takeWhileEnd") (EVar "p")) (EApp (EVar "S.chars") (EVar "s"))))))))))
(DProp false "dropWhileEnd agrees with the list function on the characters" ((pp "ks" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "sample") (EVar "ks"))) (DoExpr (EApp (EVar "forEachPred") (ELam ((PVar "p")) (EBinOp "==" (EApp (EApp (EVar "S.dropWhileEnd") (EVar "p")) (EVar "s")) (EApp (EVar "fromChars") (EApp (EApp (EVar "L.dropWhileEnd") (EVar "p")) (EApp (EVar "S.chars") (EVar "s"))))))))))
(DProp false "all, any and find agree with the list functions on the characters" ((pp "ks" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "sample") (EVar "ks"))) (DoExpr (EApp (EVar "forEachPred") (ELam ((PVar "p")) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "S.all") (EVar "p")) (EVar "s")) (EApp (EApp (EVar "all") (EVar "p")) (EApp (EVar "S.chars") (EVar "s")))) (EBinOp "==" (EApp (EApp (EVar "S.any") (EVar "p")) (EVar "s")) (EApp (EApp (EVar "any") (EVar "p")) (EApp (EVar "S.chars") (EVar "s"))))) (EBinOp "==" (EApp (EApp (EVar "S.find") (EVar "p")) (EVar "s")) (EApp (EApp (EVar "find") (EVar "p")) (EApp (EVar "S.chars") (EVar "s"))))))))))
(DProp false "findIndex agrees with the list function on the characters" ((pp "ks" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "sample") (EVar "ks"))) (DoExpr (EApp (EVar "forEachPred") (ELam ((PVar "p")) (EBinOp "==" (EApp (EApp (EVar "S.findIndex") (EVar "p")) (EVar "s")) (EApp (EApp (EVar "L.findIndex") (EVar "p")) (EApp (EVar "S.chars") (EVar "s")))))))))
(DProp false "countWhere agrees with count on the characters" ((pp "ks" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "sample") (EVar "ks"))) (DoExpr (EApp (EVar "forEachPred") (ELam ((PVar "p")) (EBinOp "==" (EApp (EApp (EVar "S.countWhere") (EVar "p")) (EVar "s")) (EApp (EApp (EVar "count") (EVar "p")) (EApp (EVar "S.chars") (EVar "s")))))))))
(DProp false "chars is the character array as a list" ((pp "ks" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "sample") (EVar "ks"))) (DoExpr (EBinOp "==" (EApp (EVar "S.chars") (EVar "s")) (EApp (EVar "toList") (EApp (EVar "toChars") (EVar "s")))))))
(DTest false "fromIntRadix writes the digits of a value in the radix" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "ff")))) (EApp (EApp (EVar "fromIntRadix") (ELit (LInt 16))) (ELit (LInt 255)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "-101")))) (EApp (EApp (EVar "fromIntRadix") (ELit (LInt 2))) (EUnOp "-" (ELit (LInt 5))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "z")))) (EApp (EApp (EVar "fromIntRadix") (ELit (LInt 36))) (ELit (LInt 35)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "0")))) (EApp (EApp (EVar "fromIntRadix") (ELit (LInt 10))) (ELit (LInt 0)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "0")))) (EApp (EApp (EVar "fromIntRadix") (ELit (LInt 2))) (ELit (LInt 0)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "-1")))) (EApp (EApp (EVar "fromIntRadix") (ELit (LInt 36))) (EUnOp "-" (ELit (LInt 1))))))))
(DTest false "fromIntRadix refuses a radix outside 2 to 36" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "fromIntRadix") (ELit (LInt 1))) (ELit (LInt 5)))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "fromIntRadix") (ELit (LInt 37))) (ELit (LInt 5)))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "fromIntRadix") (ELit (LInt 0))) (ELit (LInt 5)))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "fromIntRadix") (EUnOp "-" (ELit (LInt 2)))) (ELit (LInt 5)))))))
(DTest false "toIntRadix reads either case of a letter digit" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 255)))) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 16))) (ELit (LString "FF")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 255)))) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 16))) (ELit (LString "ff")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 255)))) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 16))) (ELit (LString "fF")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EUnOp "-" (ELit (LInt 255))))) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 16))) (ELit (LString "-Ff")))))))
(DTest false "toIntRadix allows a negative zero and leading zeros" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 0)))) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 10))) (ELit (LString "-0")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 7)))) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 10))) (ELit (LString "007")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EUnOp "-" (ELit (LInt 7))))) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 10))) (ELit (LString "-007")))))))
(DTest false "toIntRadix refuses text that is not a plain signed number" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 10))) (ELit (LString "")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 10))) (ELit (LString "-")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 10))) (ELit (LString "+1")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 16))) (ELit (LString "0x1f")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 10))) (ELit (LString "1_000")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 10))) (ELit (LString " 1")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 10))) (ELit (LString "1 ")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 10))) (ELit (LString "--1")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 36))) (ELit (LString "é")))))))
(DTest false "toIntRadix refuses a digit outside the radix" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 2))) (ELit (LString "12")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 16))) (ELit (LString "g")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 10))) (ELit (LString "1a")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 35)))) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 36))) (ELit (LString "Z")))))))
(DTest false "toIntRadix refuses a radix outside 2 to 36" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 1))) (ELit (LString "0")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 37))) (ELit (LString "0")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 0))) (ELit (LString "0")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "toIntRadix") (EUnOp "-" (ELit (LInt 10)))) (ELit (LString "0")))))))
(DTest false "the largest and smallest Int round-trip, and one past either is refused" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "intMaxBound"))) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 10))) (ELit (LString "4611686018427387903")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "intMinBound"))) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 10))) (ELit (LString "-4611686018427387904")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 10))) (ELit (LString "4611686018427387904")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 10))) (ELit (LString "-4611686018427387905")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "intMaxBound"))) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 2))) (EApp (EApp (EVar "repeat") (ELit (LInt 62))) (ELit (LString "1"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "intMinBound"))) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 2))) (EBinOp "++" (ELit (LString "-1")) (EApp (EApp (EVar "repeat") (ELit (LInt 62))) (ELit (LString "0")))))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 2))) (EBinOp "++" (ELit (LString "1")) (EApp (EApp (EVar "repeat") (ELit (LInt 62))) (ELit (LString "0")))))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 2))) (EBinOp "++" (EBinOp "++" (ELit (LString "-1")) (EApp (EApp (EVar "repeat") (ELit (LInt 61))) (ELit (LString "0")))) (ELit (LString "1"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "intMaxBound"))) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 16))) (ELit (LString "3fffffffffffffff")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "intMinBound"))) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 16))) (ELit (LString "-4000000000000000")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 16))) (ELit (LString "4000000000000000")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 16))) (ELit (LString "-4000000000000001")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "intMaxBound"))) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 36))) (ELit (LString "z1ci99jj7473")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "intMinBound"))) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 36))) (ELit (LString "-z1ci99jj7474")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 36))) (ELit (LString "z1ci99jj7474")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 36))) (ELit (LString "-z1ci99jj7475")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 10))) (ELit (LString "99999999999999999999")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 36))) (ELit (LString "zzzzzzzzzzzzzzzzzzzz")))))))
(DTest false "fromIntRadix writes the largest and smallest Int" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "4611686018427387903")))) (EApp (EApp (EVar "fromIntRadix") (ELit (LInt 10))) (EVar "intMaxBound"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "-4611686018427387904")))) (EApp (EApp (EVar "fromIntRadix") (ELit (LInt 10))) (EVar "intMinBound"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EBinOp "++" (ELit (LString "-1")) (EApp (EApp (EVar "repeat") (ELit (LInt 62))) (ELit (LString "0")))))) (EApp (EApp (EVar "fromIntRadix") (ELit (LInt 2))) (EVar "intMinBound"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "-4000000000000000")))) (EApp (EApp (EVar "fromIntRadix") (ELit (LInt 16))) (EVar "intMinBound"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "-z1ci99jj7474")))) (EApp (EApp (EVar "fromIntRadix") (ELit (LInt 36))) (EVar "intMinBound"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "z1ci99jj7473")))) (EApp (EApp (EVar "fromIntRadix") (ELit (LInt 36))) (EVar "intMaxBound"))))))
(DTypeSig false "roundTrips" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "roundTrips" ((PVar "radix") (PVar "n")) (EMatch (EApp (EApp (EVar "fromIntRadix") (EVar "radix")) (EVar "n")) (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "text")) () (EApp (EApp (EVar "eq") (EApp (EApp (EVar "toIntRadix") (EVar "radix")) (EVar "text"))) (EApp (EVar "Some") (EVar "n"))))))
(DProp false "toIntRadix reads back fromIntRadix in a radix drawn from 2 to 36" ((pp "r" (TyCon "Int")) (pp "n" (TyCon "Int"))) (EApp (EApp (EVar "roundTrips") (EBinOp "+" (EApp (EApp (EVar "floorMod") (EVar "r")) (ELit (LInt 35))) (ELit (LInt 2)))) (EVar "n")))
(DTest false "every radix round-trips the extremes and zero" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "max")) (EApp (EVar "expectTrue") (EApp (EApp (EVar "all") (ELam ((PVar "r")) (EApp (EApp (EVar "roundTrips") (EVar "r")) (EVar "intMaxBound")))) (ERangeList (ELit (LInt 2)) (ELit (LInt 36)) true)))) (ETuple (ELit (LString "min")) (EApp (EVar "expectTrue") (EApp (EApp (EVar "all") (ELam ((PVar "r")) (EApp (EApp (EVar "roundTrips") (EVar "r")) (EVar "intMinBound")))) (ERangeList (ELit (LInt 2)) (ELit (LInt 36)) true)))) (ETuple (ELit (LString "zero")) (EApp (EVar "expectTrue") (EApp (EApp (EVar "all") (ELam ((PVar "r")) (EApp (EApp (EVar "roundTrips") (EVar "r")) (ELit (LInt 0))))) (ERangeList (ELit (LInt 2)) (ELit (LInt 36)) true)))))))
(DTest false "equalsIgnoreCaseAscii ignores the case of ASCII letters" (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectTrue") (EApp (EApp (EVar "equalsIgnoreCaseAscii") (ELit (LString "Content-Length"))) (ELit (LString "content-length")))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "equalsIgnoreCaseAscii") (ELit (LString "ABC"))) (ELit (LString "abc")))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "equalsIgnoreCaseAscii") (ELit (LString "aBc-1"))) (ELit (LString "AbC-1")))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "equalsIgnoreCaseAscii") (ELit (LString ""))) (ELit (LString "")))))))
(DTest false "equalsIgnoreCaseAscii is False for different lengths and letters" (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectFalse") (EApp (EApp (EVar "equalsIgnoreCaseAscii") (ELit (LString "a"))) (ELit (LString "ab")))) (EApp (EVar "expectFalse") (EApp (EApp (EVar "equalsIgnoreCaseAscii") (ELit (LString "ab"))) (ELit (LString "a")))) (EApp (EVar "expectFalse") (EApp (EApp (EVar "equalsIgnoreCaseAscii") (ELit (LString ""))) (ELit (LString "a")))) (EApp (EVar "expectFalse") (EApp (EApp (EVar "equalsIgnoreCaseAscii") (ELit (LString "abc"))) (ELit (LString "abd")))))))
(DTest false "equalsIgnoreCaseAscii folds only the letters, not the bytes beside them" (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectFalse") (EApp (EApp (EVar "equalsIgnoreCaseAscii") (ELit (LString "@"))) (ELit (LString "`")))) (EApp (EVar "expectFalse") (EApp (EApp (EVar "equalsIgnoreCaseAscii") (ELit (LString "["))) (ELit (LString "{")))) (EApp (EVar "expectFalse") (EApp (EApp (EVar "equalsIgnoreCaseAscii") (ELit (LString "A"))) (ELit (LString "`")))) (EApp (EVar "expectFalse") (EApp (EApp (EVar "equalsIgnoreCaseAscii") (ELit (LString "Z"))) (ELit (LString "{")))))))
(DTest false "equalsIgnoreCaseAscii gives a non-ASCII character only itself" (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectFalse") (EApp (EApp (EVar "equalsIgnoreCaseAscii") (ELit (LString "É"))) (ELit (LString "é")))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "equalsIgnoreCaseAscii") (ELit (LString "É"))) (ELit (LString "É")))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "equalsIgnoreCaseAscii") (ELit (LString "aÉ→😀B"))) (ELit (LString "AÉ→😀b")))) (EApp (EVar "expectFalse") (EApp (EApp (EVar "equalsIgnoreCaseAscii") (ELit (LString "aÉ→😀B"))) (ELit (LString "AÉ→😀é")))) (EApp (EVar "expectFalse") (EApp (EApp (EVar "equalsIgnoreCaseAscii") (ELit (LString "é"))) (ELit (LString "e")))))))
(DProp false "equalsIgnoreCaseAscii agrees with comparing the lowered strings" ((pp "a" (TyCon "String")) (pp "b" (TyCon "String"))) (EApp (EApp (EVar "eq") (EApp (EApp (EVar "equalsIgnoreCaseAscii") (EVar "a")) (EVar "b"))) (EApp (EApp (EVar "eq") (EApp (EVar "toLowerAscii") (EVar "a"))) (EApp (EVar "toLowerAscii") (EVar "b")))))
(DTypeSig false "asciiOnly" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "asciiOnly" ((PVar "s")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EVar "toChars") (EVar "s")) (EVar "toList")) (EApp (EVar "map") (ELam ((PVar "c")) (EApp (EApp (EVar "optionOrPanic") (ELit (LString "an ASCII code point"))) (EApp (EVar "charFromCode") (EBinOp "%" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 128)))))))) (EVar "fromChars")))
(DProp false "toUpperAscii agrees with toUpper on ASCII input" ((pp "s" (TyCon "String"))) (EBinOp "==" (EApp (EVar "toUpperAscii") (EApp (EVar "asciiOnly") (EVar "s"))) (EApp (EVar "toUpper") (EApp (EVar "asciiOnly") (EVar "s")))))
(DProp false "toLowerAscii agrees with toLower on ASCII input" ((pp "s" (TyCon "String"))) (EBinOp "==" (EApp (EVar "toLowerAscii") (EApp (EVar "asciiOnly") (EVar "s"))) (EApp (EVar "toLower") (EApp (EVar "asciiOnly") (EVar "s")))))
(DProp false "toUpperAscii is idempotent" ((pp "s" (TyCon "String"))) (EBinOp "==" (EApp (EVar "toUpperAscii") (EApp (EVar "toUpperAscii") (EVar "s"))) (EApp (EVar "toUpperAscii") (EVar "s"))))
(DProp false "toLowerAscii is idempotent" ((pp "s" (TyCon "String"))) (EBinOp "==" (EApp (EVar "toLowerAscii") (EApp (EVar "toLowerAscii") (EVar "s"))) (EApp (EVar "toLowerAscii") (EVar "s"))))
(DProp false "toUpperAscii and toLowerAscii keep the code point length" ((pp "s" (TyCon "String"))) (EBinOp "&&" (EApp (EApp (EVar "eq") (EApp (EVar "stringLength") (EApp (EVar "toUpperAscii") (EVar "s")))) (EApp (EVar "stringLength") (EVar "s"))) (EApp (EApp (EVar "eq") (EApp (EVar "stringLength") (EApp (EVar "toLowerAscii") (EVar "s")))) (EApp (EVar "stringLength") (EVar "s")))))
(DProp false "toLowerAscii of toUpperAscii is toLowerAscii" ((pp "s" (TyCon "String"))) (EBinOp "==" (EApp (EVar "toLowerAscii") (EApp (EVar "toUpperAscii") (EVar "s"))) (EApp (EVar "toLowerAscii") (EVar "s"))))
(DTest false "toUpperAscii and toLowerAscii map the ASCII letters" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "HELLO, WORLD 123"))) (EApp (EVar "toUpperAscii") (ELit (LString "hello, World 123")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "hello, world 123"))) (EApp (EVar "toLowerAscii") (ELit (LString "HELLO, World 123")))))))
(DTest false "toUpperAscii and toLowerAscii never change a non-ASCII code point" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "ß"))) (EApp (EVar "toUpperAscii") (ELit (LString "ß")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "ß"))) (EApp (EVar "toLowerAscii") (ELit (LString "ß")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "É"))) (EApp (EVar "toUpperAscii") (ELit (LString "É")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "É"))) (EApp (EVar "toLowerAscii") (ELit (LString "É")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "é"))) (EApp (EVar "toUpperAscii") (ELit (LString "é")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "😀"))) (EApp (EVar "toUpperAscii") (ELit (LString "😀")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "😀"))) (EApp (EVar "toLowerAscii") (ELit (LString "😀")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "STRAßE"))) (EApp (EVar "toUpperAscii") (ELit (LString "straße")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "hÉllo"))) (EApp (EVar "toLowerAscii") (ELit (LString "HÉllo")))))))
(DTest false "string toSeq yields the code points in order" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LChar "h")) (ELit (LChar "é")) (ELit (LChar "l")) (ELit (LChar "l")) (ELit (LChar "o")))) (EApp (EVar "toList") (EApp (EVar "toSeq") (ELit (LString "héllo"))))) (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EVar "toList") (EApp (EVar "toSeq") (ELit (LString ""))))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LChar "a")) (ELit (LChar "😀")) (ELit (LChar "b")))) (EApp (EVar "toList") (EApp (EVar "toSeq") (ELit (LString "a😀b"))))))))
(DTypeSig false "big" (TyCon "Int"))
(DFunDef false "big" () (ELit (LInt 100000)))
(DTest false "string toSeq over a string of 100000 code points" (EBlock (DoLet false false (PVar "s") (EApp (EApp (EVar "repeat") (EVar "big")) (ELit (LString "é")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "big")) (EApp (EVar "length") (EApp (EVar "toSeq") (EVar "s")))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LChar "é")) (ELit (LChar "é")))) (EApp (EVar "toList") (EApp (EApp (EVar "Q.take") (ELit (LInt 2))) (EApp (EVar "toSeq") (EVar "s"))))))))))
(DProp false "string toSeq yields the code points that toChars does" ((pp "s" (TyCon "String"))) (EBinOp "==" (EApp (EVar "toList") (EApp (EVar "toSeq") (EVar "s"))) (EApp (EVar "toList") (EApp (EVar "toChars") (EVar "s")))))
(DTest false "indexOfFrom walks the occurrences of a needle one by one" (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Some") (ELit (LInt 2))) (EApp (EVar "Some") (ELit (LInt 2))) (EApp (EVar "Some") (ELit (LInt 3))) (EVar "None"))) (EApp (EApp (EVar "map") (ELam ((PVar "k")) (EApp (EApp (EApp (EVar "indexOfFrom") (EVar "k")) (ELit (LString "l"))) (ELit (LString "hello"))))) (EListLit (ELit (LInt 0)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4))))))
(DTest false "indexOfFrom reports a position in the whole string, not from the offset" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 6)))) (EApp (EApp (EApp (EVar "indexOfFrom") (ELit (LInt 5))) (ELit (LString "ab"))) (ELit (LString "ab xx ab")))))
(DTest false "indexOfFrom treats a negative offset as 0" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 0)))) (EApp (EApp (EApp (EVar "indexOfFrom") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 5)))) (ELit (LString "h"))) (ELit (LString "hello")))))
(DTest false "indexOfFrom past the end finds nothing" (EApp (EApp (EVar "expectEqual") (EListLit (EVar "None") (EVar "None") (EVar "None"))) (EListLit (EApp (EApp (EApp (EVar "indexOfFrom") (ELit (LInt 5))) (ELit (LString "o"))) (ELit (LString "hello"))) (EApp (EApp (EApp (EVar "indexOfFrom") (ELit (LInt 6))) (ELit (LString "o"))) (ELit (LString "hello"))) (EApp (EApp (EApp (EVar "indexOfFrom") (ELit (LInt 99))) (ELit (LString ""))) (ELit (LString "hello"))))))
(DTest false "indexOfFrom of an empty needle is the offset, clamped below, none past the end" (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Some") (ELit (LInt 0))) (EApp (EVar "Some") (ELit (LInt 0))) (EApp (EVar "Some") (ELit (LInt 2))) (EApp (EVar "Some") (ELit (LInt 5))) (EVar "None"))) (EListLit (EApp (EApp (EApp (EVar "indexOfFrom") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 3)))) (ELit (LString ""))) (ELit (LString "hello"))) (EApp (EApp (EApp (EVar "indexOfFrom") (ELit (LInt 0))) (ELit (LString ""))) (ELit (LString "hello"))) (EApp (EApp (EApp (EVar "indexOfFrom") (ELit (LInt 2))) (ELit (LString ""))) (ELit (LString "hello"))) (EApp (EApp (EApp (EVar "indexOfFrom") (ELit (LInt 5))) (ELit (LString ""))) (ELit (LString "hello"))) (EApp (EApp (EApp (EVar "indexOfFrom") (ELit (LInt 6))) (ELit (LString ""))) (ELit (LString "hello"))))))
(DTest false "indexOfFrom of an empty needle in an empty string" (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Some") (ELit (LInt 0))) (EVar "None"))) (EListLit (EApp (EApp (EApp (EVar "indexOfFrom") (ELit (LInt 0))) (ELit (LString ""))) (ELit (LString ""))) (EApp (EApp (EApp (EVar "indexOfFrom") (ELit (LInt 1))) (ELit (LString ""))) (ELit (LString ""))))))
(DTest false "indexOfFrom of a needle longer than the rest of the string is None" (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EApp (EVar "indexOfFrom") (ELit (LInt 3))) (ELit (LString "lo!"))) (ELit (LString "hello")))))
(DTest false "indexOfFrom agrees with indexOf from offset 0" (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EApp (EApp (EVar "indexOf") (EVar "n")) (ELit (LString "abcabc"))))) (EListLit (ELit (LString "a")) (ELit (LString "ca")) (ELit (LString "c!")) (ELit (LString ""))))) (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EApp (EApp (EApp (EVar "indexOfFrom") (ELit (LInt 0))) (EVar "n")) (ELit (LString "abcabc"))))) (EListLit (ELit (LString "a")) (ELit (LString "ca")) (ELit (LString "c!")) (ELit (LString ""))))))
(DTest false "indexOfFrom counts codepoints past two-, three- and four-byte characters" (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Some") (ELit (LInt 1))) (EApp (EVar "Some") (ELit (LInt 2))) (EApp (EVar "Some") (ELit (LInt 3))) (EApp (EVar "Some") (ELit (LInt 4))) (EVar "None") (EVar "None"))) (EListLit (EApp (EApp (EApp (EVar "indexOfFrom") (ELit (LInt 0))) (ELit (LString "é"))) (ELit (LString "aé€😀b"))) (EApp (EApp (EApp (EVar "indexOfFrom") (ELit (LInt 2))) (ELit (LString "€"))) (ELit (LString "aé€😀b"))) (EApp (EApp (EApp (EVar "indexOfFrom") (ELit (LInt 3))) (ELit (LString "😀"))) (ELit (LString "aé€😀b"))) (EApp (EApp (EApp (EVar "indexOfFrom") (ELit (LInt 1))) (ELit (LString "b"))) (ELit (LString "aé€😀b"))) (EApp (EApp (EApp (EVar "indexOfFrom") (ELit (LInt 2))) (ELit (LString "é"))) (ELit (LString "aé€😀b"))) (EApp (EApp (EApp (EVar "indexOfFrom") (ELit (LInt 1))) (ELit (LString "a"))) (ELit (LString "aé€😀b"))))))
(DTest false "indexOfFrom skips earlier multibyte occurrences" (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Some") (ELit (LInt 1))) (EApp (EVar "Some") (ELit (LInt 3))) (EApp (EVar "Some") (ELit (LInt 5))) (EApp (EVar "Some") (ELit (LInt 4))))) (EListLit (EApp (EApp (EApp (EVar "indexOfFrom") (ELit (LInt 1))) (ELit (LString "é"))) (ELit (LString "ééé€€😀😀"))) (EApp (EApp (EApp (EVar "indexOfFrom") (ELit (LInt 3))) (ELit (LString "€"))) (ELit (LString "ééé€€😀😀"))) (EApp (EApp (EApp (EVar "indexOfFrom") (ELit (LInt 5))) (ELit (LString "😀"))) (ELit (LString "ééé€€😀😀"))) (EApp (EApp (EApp (EVar "indexOfFrom") (ELit (LInt 2))) (ELit (LString "€😀"))) (ELit (LString "ééé€€😀😀"))))))
(DTest false "indexOfFrom finds a needle that straddles the end of the first window" (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Some") (ELit (LInt 65))) (EApp (EVar "Some") (ELit (LInt 65))))) (EListLit (EApp (EApp (EApp (EVar "indexOfFrom") (ELit (LInt 0))) (ELit (LString "abc"))) (EBinOp "++" (EApp (EApp (EVar "repeat") (ELit (LInt 65))) (ELit (LString "."))) (ELit (LString "abc")))) (EApp (EApp (EApp (EVar "indexOfFrom") (ELit (LInt 0))) (ELit (LString "abc"))) (EBinOp "++" (EApp (EApp (EVar "repeat") (ELit (LInt 65))) (ELit (LString "é"))) (ELit (LString "abc")))))))
(DTest false "indexOfFrom finds a hit far past the first window" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 5000)))) (EApp (EApp (EApp (EVar "indexOfFrom") (ELit (LInt 3))) (ELit (LString "xy"))) (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "repeat") (ELit (LInt 5000))) (ELit (LString "."))) (ELit (LString "xy"))) (ELit (LString ".."))))))
(DTest false "indexOfFrom finds a multibyte hit far past the first window" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 3001)))) (EApp (EApp (EApp (EVar "indexOfFrom") (ELit (LInt 7))) (ELit (LString "日本"))) (EBinOp "++" (EApp (EApp (EVar "repeat") (ELit (LInt 3000))) (ELit (LString "é"))) (ELit (LString "a日本é"))))))
(DTest false "indexOfFrom misses an absent needle in a long string" (EApp (EApp (EVar "expectEqual") (EListLit (EVar "None") (EVar "None"))) (EListLit (EApp (EApp (EApp (EVar "indexOfFrom") (ELit (LInt 10))) (ELit (LString "xy"))) (EApp (EApp (EVar "repeat") (ELit (LInt 5000))) (ELit (LString "x")))) (EApp (EApp (EApp (EVar "indexOfFrom") (ELit (LInt 10))) (ELit (LString "xy"))) (EApp (EApp (EVar "repeat") (ELit (LInt 5000))) (ELit (LString "é")))))))
(DTest false "indicesOf finds each occurrence" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 0)) (ELit (LInt 3)) (ELit (LInt 5)))) (EApp (EApp (EVar "indicesOf") (ELit (LString "ab"))) (ELit (LString "abxabab")))))
(DTest false "indicesOf does not report overlapping matches" (EApp (EApp (EVar "expectEqual") (EListLit (EListLit (ELit (LInt 0)) (ELit (LInt 2))) (EListLit (ELit (LInt 0)) (ELit (LInt 2))) (EListLit (ELit (LInt 0))))) (EApp (EApp (EVar "map") (ELam ((PVar "h")) (EApp (EApp (EVar "indicesOf") (ELit (LString "aa"))) (EVar "h")))) (EListLit (ELit (LString "aaaa")) (ELit (LString "aaaaa")) (ELit (LString "aaa"))))))
(DTest false "indicesOf of an empty needle is empty" (EApp (EApp (EVar "expectEqual") (EListLit (EListLit) (EListLit))) (EListLit (EApp (EApp (EVar "indicesOf") (ELit (LString ""))) (ELit (LString "hello"))) (EApp (EApp (EVar "indicesOf") (ELit (LString ""))) (ELit (LString ""))))))
(DTest false "indicesOf of an absent or too long needle is empty" (EApp (EApp (EVar "expectEqual") (EListLit (EListLit) (EListLit) (EListLit))) (EListLit (EApp (EApp (EVar "indicesOf") (ELit (LString "z"))) (ELit (LString "hello"))) (EApp (EApp (EVar "indicesOf") (ELit (LString "hello!"))) (ELit (LString "hello"))) (EApp (EApp (EVar "indicesOf") (ELit (LString "a"))) (ELit (LString ""))))))
(DTest false "indicesOf counts codepoints past multibyte characters" (EApp (EApp (EVar "expectEqual") (EListLit (EListLit (ELit (LInt 0)) (ELit (LInt 2)) (ELit (LInt 3))) (EListLit (ELit (LInt 0)) (ELit (LInt 3)) (ELit (LInt 5))) (EListLit (ELit (LInt 1)) (ELit (LInt 3))) (EListLit (ELit (LInt 4)) (ELit (LInt 5))))) (EListLit (EApp (EApp (EVar "indicesOf") (ELit (LString "é"))) (ELit (LString "éaéé"))) (EApp (EApp (EVar "indicesOf") (ELit (LString "日本"))) (ELit (LString "日本語日本日本"))) (EApp (EApp (EVar "indicesOf") (ELit (LString "😀"))) (ELit (LString "a😀b😀"))) (EApp (EApp (EVar "indicesOf") (ELit (LString "b"))) (ELit (LString "aé€😀bb"))))))
(DTest false "indicesOf finds every match of a dense long string" (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "*" (EVar "$sec$s") (ELit (LInt 100))))) (ERangeList (ELit (LInt 0)) (ELit (LInt 199)) true))) (EApp (EApp (EVar "indicesOf") (ELit (LString "x"))) (EApp (EApp (EVar "repeat") (ELit (LInt 200))) (EBinOp "++" (ELit (LString "x")) (EApp (EApp (EVar "repeat") (ELit (LInt 99))) (ELit (LString "é"))))))))
(DTest false "indicesOf finds a match that straddles a window end" (EApp (EApp (EVar "expectEqual") (EListLit (EListLit (ELit (LInt 65)) (ELit (LInt 200))) (EListLit (ELit (LInt 65)) (ELit (LInt 200))))) (EApp (EApp (EVar "map") (ELam ((PVar "c")) (EApp (EApp (EVar "indicesOf") (ELit (LString "abc"))) (EApp (EApp (EVar "join") (ELit (LString "abc"))) (EListLit (EApp (EApp (EVar "repeat") (ELit (LInt 65))) (EVar "c")) (EApp (EApp (EVar "repeat") (ELit (LInt 132))) (EVar "c")) (ELit (LString ""))))))) (EListLit (ELit (LString ".")) (ELit (LString "é"))))))
(DTypeSig false "searchSample" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "String")))
(DFunDef false "searchSample" ((PVar "ks")) (EApp (EApp (EVar "join") (ELit (LString ""))) (EApp (EApp (EVar "map") (ELam ((PVar "k")) (EApp (EVar "pieceAt") (EBinOp "%" (EApp (EVar "abs") (EVar "k")) (ELit (LInt 5)))))) (EVar "ks"))))
(DTypeSig false "pieceAt" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "pieceAt" ((PLit (LInt 0))) (ELit (LString "a")))
(DFunDef false "pieceAt" ((PLit (LInt 1))) (ELit (LString "b")))
(DFunDef false "pieceAt" ((PLit (LInt 2))) (ELit (LString "é")))
(DFunDef false "pieceAt" ((PLit (LInt 3))) (ELit (LString "日")))
(DFunDef false "pieceAt" (PWild) (ELit (LString "😀")))
(DTypeSig false "searchNeedles" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "searchNeedles" () (EListLit (ELit (LString "a")) (ELit (LString "aa")) (ELit (LString "ab")) (ELit (LString "ba")) (ELit (LString "é")) (ELit (LString "éé")) (ELit (LString "日a")) (ELit (LString "😀")) (ELit (LString "b😀a")) (ELit (LString "abab"))))
(DProp false "indicesOf has as many positions as countOccurrences counts" ((pp "ks" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "h") (EApp (EVar "searchSample") (EVar "ks"))) (DoExpr (EApp (EApp (EVar "all") (ELam ((PVar "n")) (EBinOp "==" (EApp (EVar "length") (EApp (EApp (EVar "indicesOf") (EVar "n")) (EVar "h"))) (EApp (EApp (EVar "countOccurrences") (EVar "n")) (EVar "h"))))) (EVar "searchNeedles")))))
(DProp false "every position indicesOf returns holds the needle, and they do not overlap" ((pp "ks" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "h") (EApp (EVar "searchSample") (EVar "ks"))) (DoExpr (EApp (EApp (EVar "all") (ELam ((PVar "n")) (EApp (EApp (EApp (EVar "matchesAt") (EVar "n")) (EVar "h")) (EApp (EApp (EVar "indicesOf") (EVar "n")) (EVar "h"))))) (EVar "searchNeedles")))))
(DTypeSig false "matchesAt" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Bool")))))
(DFunDef false "matchesAt" ((PVar "n") (PVar "h") (PVar "ps")) (EBlock (DoLet false false (PVar "m") (EApp (EVar "stringLength") (EVar "n"))) (DoExpr (EBinOp "&&" (EApp (EApp (EVar "all") (ELam ((PVar "p")) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EVar "p")) (EBinOp "+" (EVar "p") (EVar "m"))) (EVar "h")) (EVar "n")))) (EVar "ps")) (EApp (EApp (EVar "all") (ELam ((PVar "p")) (EApp (EApp (EVar "all") (ELam ((PVar "q")) (EBinOp "||" (EBinOp "<=" (EVar "q") (EVar "p")) (EBinOp ">=" (EVar "q") (EBinOp "+" (EVar "p") (EVar "m")))))) (EVar "ps")))) (EVar "ps"))))))
(DTypeSig false "askedBy" (TyFun (TyFun (TyFun (TyCon "Char") (TyEffect ("Clock") None (TyCon "Bool"))) (TyEffect ("Clock") None (TyVar "a"))) (TyEffect ("Clock") None (TyTuple (TyVar "a") (TyApp (TyCon "List") (TyCon "Char"))))))
(DFunDef false "askedBy" ((PVar "walk")) (EBlock (DoLet false false (PVar "asked") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Char"))))) (DoLet false true (PVar "isA") (ELam ((PVar "c")) (EBlock (DoExpr (EApp (EVar "sleepMs") (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "asked")) (EBinOp "::" (EVar "c") (EUnOp "!" (EVar "asked"))))) (DoExpr (EBinOp "==" (EVar "c") (ELit (LChar "a"))))))) (DoLet false false (PVar "answer") (EApp (EVar "walk") (EVar "isA"))) (DoExpr (ETuple (EVar "answer") (EApp (EVar "L.reverse") (EUnOp "!" (EVar "asked")))))))
(DTest false "a prefix walk stops asking at the first character that fails" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "takeWhile")) (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "aa")) (EListLit (ELit (LChar "a")) (ELit (LChar "a")) (ELit (LChar "b"))))) (EApp (EVar "askedBy") (ELam ((PVar "p")) (EApp (EApp (EVar "S.takeWhile") (EVar "p")) (ELit (LString "aabab"))))))) (ETuple (ELit (LString "dropWhile")) (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "bab")) (EListLit (ELit (LChar "a")) (ELit (LChar "a")) (ELit (LChar "b"))))) (EApp (EVar "askedBy") (ELam ((PVar "p")) (EApp (EApp (EVar "S.dropWhile") (EVar "p")) (ELit (LString "aabab"))))))) (ETuple (ELit (LString "span")) (EApp (EApp (EVar "expectEqual") (ETuple (ETuple (ELit (LString "aa")) (ELit (LString "bab"))) (EListLit (ELit (LChar "a")) (ELit (LChar "a")) (ELit (LChar "b"))))) (EApp (EVar "askedBy") (ELam ((PVar "p")) (EApp (EApp (EVar "S.span") (EVar "p")) (ELit (LString "aabab"))))))) (ETuple (ELit (LString "all")) (EApp (EApp (EVar "expectEqual") (ETuple (EVar "False") (EListLit (ELit (LChar "a")) (ELit (LChar "a")) (ELit (LChar "b"))))) (EApp (EVar "askedBy") (ELam ((PVar "p")) (EApp (EApp (EVar "S.all") (EVar "p")) (ELit (LString "aabab"))))))))))
(DTest false "a search stops asking at the first character that satisfies" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "any")) (EApp (EApp (EVar "expectEqual") (ETuple (EVar "True") (EListLit (ELit (LChar "b")) (ELit (LChar "a"))))) (EApp (EVar "askedBy") (ELam ((PVar "p")) (EApp (EApp (EVar "S.any") (EVar "p")) (ELit (LString "bab"))))))) (ETuple (ELit (LString "find")) (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LChar "a"))) (EListLit (ELit (LChar "b")) (ELit (LChar "a"))))) (EApp (EVar "askedBy") (ELam ((PVar "p")) (EApp (EApp (EVar "S.find") (EVar "p")) (ELit (LString "bab"))))))) (ETuple (ELit (LString "findIndex")) (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 1))) (EListLit (ELit (LChar "b")) (ELit (LChar "a"))))) (EApp (EVar "askedBy") (ELam ((PVar "p")) (EApp (EApp (EVar "S.findIndex") (EVar "p")) (ELit (LString "bab"))))))))))
(DTest false "a suffix walk and a count ask every character once, from the first" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "takeWhileEnd")) (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "a")) (EListLit (ELit (LChar "a")) (ELit (LChar "b")) (ELit (LChar "a"))))) (EApp (EVar "askedBy") (ELam ((PVar "p")) (EApp (EApp (EVar "S.takeWhileEnd") (EVar "p")) (ELit (LString "aba"))))))) (ETuple (ELit (LString "dropWhileEnd")) (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "ab")) (EListLit (ELit (LChar "a")) (ELit (LChar "b")) (ELit (LChar "a"))))) (EApp (EVar "askedBy") (ELam ((PVar "p")) (EApp (EApp (EVar "S.dropWhileEnd") (EVar "p")) (ELit (LString "aba"))))))) (ETuple (ELit (LString "countWhere")) (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 2)) (EListLit (ELit (LChar "a")) (ELit (LChar "b")) (ELit (LChar "a"))))) (EApp (EVar "askedBy") (ELam ((PVar "p")) (EApp (EApp (EVar "S.countWhere") (EVar "p")) (ELit (LString "aba"))))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("string") ((mem "StrCursor" false) (mem "caseChunk" false) (mem "isSpace" false) (mem "isAlphaAscii" false) (mem "isAlphaNumAscii" false) (mem "isUpperAscii" false) (mem "isLowerAscii" false) (mem "isPunctAscii" false) (mem "toChars" false) (mem "byteLength" false) (mem "center" false) (mem "countOccurrences" false) (mem "cutBetween" false) (mem "dedent" false) (mem "drop" false) (mem "endsWith" false) (mem "fromChars" false) (mem "groupThousands" false) (mem "indent" false) (mem "repeat" false) (mem "replaceOnce" false) (mem "indexOf" false) (mem "indexOfFrom" false) (mem "indicesOf" false) (mem "join" false) (mem "lastIndexOf" false) (mem "lines" false) (mem "padLeft" false) (mem "padRight" false) (mem "replaceFirst" false) (mem "replaceAll" false) (mem "reverse" false) (mem "nextChar" false) (mem "sliceBetween" false) (mem "startCursor" false) (mem "split" false) (mem "splitAt" false) (mem "splitOnce" false) (mem "toSeq" false) (mem "startsWith" false) (mem "stripCR" false) (mem "stripPrefix" false) (mem "stripSuffix" false) (mem "take" false) (mem "toInt" false) (mem "toLower" false) (mem "toUpper" false) (mem "toFixed" false) (mem "toSignificant" false) (mem "toLowerAscii" false) (mem "toUpperAscii" false) (mem "trim" false) (mem "trimAscii" false) (mem "trimLeft" false) (mem "trimRight" false) (mem "unlines" false) (mem "unwords" false) (mem "words" false) (mem "equalsIgnoreCaseAscii" false) (mem "fromIntRadix" false) (mem "toIntRadix" false) (mem "capitalize" false))))
(DUse false (UseAlias ("string") "S"))
(DUse false (UseAlias ("list") "L"))
(DUse false (UseGroup ("math") ((mem "floorMod" false))))
(DUse false (UseAlias ("seq") "Q"))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEach" false) (mem "expectEqual" false) (mem "expectFalse" false) (mem "expectNotEqual" false) (mem "expectTrue" false))))
(DTest false "lastIndexOf finds overlapping occurrences" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 1)))) (EApp (EApp (EVar "lastIndexOf") (ELit (LString "aa"))) (ELit (LString "aaa")))))
(DTest false "lastIndexOf counts codepoints, not bytes" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 2)))) (EApp (EApp (EVar "lastIndexOf") (ELit (LString "é"))) (ELit (LString "éaé")))))
(DTest false "lastIndexOf of an empty needle is the end of the string" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 5)))) (EApp (EApp (EVar "lastIndexOf") (ELit (LString ""))) (ELit (LString "héllo")))))
(DTest false "lastIndexOf of an absent needle is None" (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "lastIndexOf") (ELit (LString "z"))) (ELit (LString "hello")))))
(DTest false "countOccurrences does not count overlaps" (EApp (EApp (EVar "expectEqual") (ELit (LInt 2))) (EApp (EApp (EVar "countOccurrences") (ELit (LString "aa"))) (ELit (LString "aaaaa")))))
(DTest false "countOccurrences of an absent needle is 0" (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EApp (EVar "countOccurrences") (ELit (LString "z"))) (ELit (LString "hello")))))
(DTest false "replaceAll replaces non-overlapping occurrences left to right" (EApp (EApp (EVar "expectEqual") (ELit (LString "bba"))) (EApp (EApp (EApp (EVar "replaceAll") (ELit (LString "aa"))) (ELit (LString "b"))) (ELit (LString "aaaaa")))))
(DTest false "replaceAll handles multibyte needles" (EApp (EApp (EVar "expectEqual") (ELit (LString "-a-"))) (EApp (EApp (EApp (EVar "replaceAll") (ELit (LString "日"))) (ELit (LString "-"))) (ELit (LString "日a日")))))
(DTest false "replaceAll with an absent needle leaves the string alone" (EApp (EApp (EVar "expectEqual") (ELit (LString "hello"))) (EApp (EApp (EApp (EVar "replaceAll") (ELit (LString "z"))) (ELit (LString "y"))) (ELit (LString "hello")))))
(DTest false "replaceAll can delete" (EApp (EApp (EVar "expectEqual") (ELit (LString "hllo"))) (EApp (EApp (EApp (EVar "replaceAll") (ELit (LString "e"))) (ELit (LString ""))) (ELit (LString "hello")))))
(DTest false "stringSlice takes the codepoints in a half-open range" (EApp (EApp (EVar "expectEqual") (ELit (LString "cd"))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 2))) (ELit (LInt 4))) (ELit (LString "abcdef")))))
(DTest false "stringSlice counts codepoints, not bytes" (EApp (EApp (EVar "expectEqual") (ELit (LString "él"))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (ELit (LInt 3))) (ELit (LString "héllo")))))
(DTest false "stringSlice of a wide-character tail" (EApp (EApp (EVar "expectEqual") (ELit (LString "本語"))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (ELit (LInt 3))) (ELit (LString "日本語")))))
(DTest false "stringSlice clamps both ends to the string" (EApp (EApp (EVar "expectEqual") (ELit (LString "ab"))) (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 2)))) (ELit (LInt 2))) (ELit (LString "abc")))))
(DTest false "stringSlice past the end is empty" (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 4))) (ELit (LInt 99))) (ELit (LString "abc")))))
(DTest false "stringSlice with the end before the start is empty" (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 2))) (ELit (LInt 1))) (ELit (LString "abc")))))
(DTest false "stringSlice of a multibyte string is right in either walk direction" (EBlock (DoLet false false (PVar "s") (ELit (LString "aé日😀z"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "a")) (ELit (LString "é")) (ELit (LString "日")) (ELit (LString "😀")) (ELit (LString "z")) (ELit (LString "😀")) (ELit (LString "日")) (ELit (LString "é")) (ELit (LString "a")))) (EListLit (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "s")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (ELit (LInt 2))) (EVar "s")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 2))) (ELit (LInt 3))) (EVar "s")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 3))) (ELit (LInt 4))) (EVar "s")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 4))) (ELit (LInt 5))) (EVar "s")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 3))) (ELit (LInt 4))) (EVar "s")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 2))) (ELit (LInt 3))) (EVar "s")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (ELit (LInt 2))) (EVar "s")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "s")))))))
(DTest false "stringSlice stays right when two multibyte strings alternate" (EBlock (DoLet false false (PVar "s") (ELit (LString "éaé日"))) (DoLet false false (PVar "t") (ELit (LString "日éa😀"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "日")) (ELit (LString "é")) (ELit (LString "é")) (ELit (LString "a")) (ELit (LString "日")) (ELit (LString "😀")))) (EListLit (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 3))) (ELit (LInt 4))) (EVar "s")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (ELit (LInt 2))) (EVar "t")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 2))) (ELit (LInt 3))) (EVar "s")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 2))) (ELit (LInt 3))) (EVar "t")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "t")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 3))) (ELit (LInt 4))) (EVar "t")))))))
(DTest false "stringSlice jumps far in both directions on a multibyte string" (EBlock (DoLet false false (PVar "s") (ELit (LString "日本語日本語日本語"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "語")) (ELit (LString "日")) (ELit (LString "語")) (ELit (LString "日本語")))) (EListLit (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 8))) (ELit (LInt 9))) (EVar "s")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "s")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 5))) (ELit (LInt 6))) (EVar "s")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 6))) (ELit (LInt 9))) (EVar "s")))))))
(DTest false "stringSlice of the whole cell and of its ends" (EBlock (DoLet false false (PVar "s") (ELit (LString "aé日😀"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (EVar "s") (ELit (LString "")) (ELit (LString "")) (EVar "s") (ELit (LString "😀")) (ELit (LString "a")))) (EListLit (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 4))) (EVar "s")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 4))) (ELit (LInt 4))) (EVar "s")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 0))) (EVar "s")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 99))) (EVar "s")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 3))) (ELit (LInt 4))) (EVar "s")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "s")))))))
(DTest false "byteLength of the empty string is 0" (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "byteLength") (ELit (LString "")))))
(DTest false "byteLength counts UTF-8 bytes, not codepoints" (EApp (EApp (EVar "expectEqual") (ELit (LInt 6))) (EApp (EVar "byteLength") (ELit (LString "héllo")))))
(DTest false "byteLength of a four-byte codepoint is 4" (EApp (EApp (EVar "expectEqual") (ELit (LInt 4))) (EApp (EVar "byteLength") (ELit (LString "😀")))))
(DTest false "byteLength of ASCII equals its codepoint count" (EApp (EApp (EVar "expectEqual") (ELit (LInt 5))) (EApp (EVar "byteLength") (ELit (LString "hello")))))
(DTest false "byteLength of a string that is a slice of a multibyte cell" (EApp (EApp (EVar "expectEqual") (ELit (LInt 3))) (EApp (EVar "byteLength") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (ELit (LInt 2))) (ELit (LString "é日本"))))))
(DTest false "take 0 is empty" (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EApp (EVar "take") (ELit (LInt 0))) (ELit (LString "héllo")))))
(DTest false "take a negative count is empty" (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EApp (EVar "take") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 2)))) (ELit (LString "abc")))))
(DTest false "take past the end is the whole string" (EApp (EApp (EVar "expectEqual") (ELit (LString "é日"))) (EApp (EApp (EVar "take") (ELit (LInt 99))) (ELit (LString "é日")))))
(DTest false "take counts codepoints across multibyte text" (EApp (EApp (EVar "expectEqual") (ELit (LString "aé日"))) (EApp (EApp (EVar "take") (ELit (LInt 3))) (ELit (LString "aé日😀")))))
(DTest false "take of an empty string is empty" (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EApp (EVar "take") (ELit (LInt 3))) (ELit (LString "")))))
(DTest false "drop 0 is the whole string" (EApp (EApp (EVar "expectEqual") (ELit (LString "héllo"))) (EApp (EApp (EVar "drop") (ELit (LInt 0))) (ELit (LString "héllo")))))
(DTest false "drop a negative count is the whole string" (EApp (EApp (EVar "expectEqual") (ELit (LString "abc"))) (EApp (EApp (EVar "drop") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 2)))) (ELit (LString "abc")))))
(DTest false "drop past the end is empty" (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EApp (EVar "drop") (ELit (LInt 99))) (ELit (LString "abc")))))
(DTest false "drop counts codepoints across multibyte text" (EApp (EApp (EVar "expectEqual") (ELit (LString "日"))) (EApp (EApp (EVar "drop") (ELit (LInt 1))) (ELit (LString "é日")))))
(DTest false "drop of an empty string is empty" (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EApp (EVar "drop") (ELit (LInt 3))) (ELit (LString "")))))
(DTest false "split starts at the first matching codepoint and resumes after the whole separator" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "前🐟")) (ELit (LString "尾")) (ELit (LString "")))) (EApp (EApp (EVar "split") (ELit (LString "βα"))) (ELit (LString "前🐟βα尾βα")))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "")) (ELit (LString "")) (ELit (LString "a")))) (EApp (EApp (EVar "split") (ELit (LString "aa"))) (ELit (LString "aaaaa")))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "前")) (ELit (LString "後")))) (EApp (EApp (EVar "split") (ELit (LString "\0"))) (ELit (LString "前\0後")))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "前🐟")))) (EApp (EApp (EVar "split") (ELit (LString ""))) (ELit (LString "前🐟")))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "前🐟")))) (EApp (EApp (EVar "split") (ELit (LString "β"))) (ELit (LString "前🐟")))))))
(DTest false "split tells a separator from text that begins like it" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "è")) (ELit (LString "")))) (EApp (EApp (EVar "split") (ELit (LString "é"))) (ELit (LString "èé")))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "a")) (ELit (LString "")))) (EApp (EApp (EVar "split") (ELit (LString "ab"))) (ELit (LString "aab")))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "xa")))) (EApp (EApp (EVar "split") (ELit (LString "ab"))) (ELit (LString "xa")))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "a")) (ELit (LString "b")))) (EApp (EApp (EVar "split") (ELit (LString "日"))) (ELit (LString "a日b")))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "")) (ELit (LString "é")) (ELit (LString "")))) (EApp (EApp (EVar "split") (ELit (LString "日本"))) (ELit (LString "日本é日本")))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "日")) (ELit (LString "本")))) (EApp (EApp (EVar "split") (ELit (LString "é"))) (ELit (LString "日é本")))))))
(DTypeSig false "sepPool" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "sepPool" () (EListLit (ELit (LString "a")) (ELit (LString "\n")) (ELit (LString "é")) (ELit (LString "日")) (ELit (LString "aa")) (ELit (LString "a\n")) (ELit (LString "éa")) (ELit (LString "日é")) (ELit (LString "\r日"))))
(DProp false "the pieces of a split, joined with the separator, are the string" ((pp "ks" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "lineSample") (EVar "ks"))) (DoExpr (EApp (EApp (EDictApp "all") (ELam ((PVar "sep")) (EBinOp "==" (EApp (EApp (EVar "join") (EVar "sep")) (EApp (EApp (EVar "split") (EVar "sep")) (EVar "s"))) (EVar "s")))) (EVar "sepPool")))))
(DProp false "split yields one more piece than there are separators" ((pp "ks" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "lineSample") (EVar "ks"))) (DoExpr (EApp (EApp (EDictApp "all") (ELam ((PVar "sep")) (EBinOp "==" (EApp (EMethodRef "length") (EApp (EApp (EVar "split") (EVar "sep")) (EVar "s"))) (EBinOp "+" (EApp (EApp (EVar "countOccurrences") (EVar "sep")) (EVar "s")) (ELit (LInt 1)))))) (EVar "sepPool")))))
(DProp false "splitOnce gives the first piece of a split and the rest joined back" ((pp "ks" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "lineSample") (EVar "ks"))) (DoExpr (EApp (EApp (EDictApp "all") (ELam ((PVar "sep")) (EMatch (EApp (EApp (EVar "split") (EVar "sep")) (EVar "s")) (arm (PList PWild) () (EBinOp "==" (EApp (EApp (EVar "splitOnce") (EVar "sep")) (EVar "s")) (EVar "None"))) (arm (PCons (PVar "first") (PVar "rest")) () (EBinOp "==" (EApp (EApp (EVar "splitOnce") (EVar "sep")) (EVar "s")) (EApp (EVar "Some") (ETuple (EVar "first") (EApp (EApp (EVar "join") (EVar "sep")) (EVar "rest")))))) (arm (PList) () (EVar "False"))))) (EVar "sepPool")))))
(DTest false "splitOnce of an empty separator splits at the start" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (ELit (LString "")) (ELit (LString "abc"))))) (EApp (EApp (EVar "splitOnce") (ELit (LString ""))) (ELit (LString "abc")))))
(DProp false "replaceAll is a split joined with the replacement" ((pp "ks" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "lineSample") (EVar "ks"))) (DoExpr (EApp (EApp (EDictApp "all") (ELam ((PVar "sep")) (EBinOp "==" (EApp (EApp (EApp (EVar "replaceAll") (EVar "sep")) (ELit (LString "<>"))) (EVar "s")) (EApp (EApp (EVar "join") (ELit (LString "<>"))) (EApp (EApp (EVar "split") (EVar "sep")) (EVar "s")))))) (EVar "sepPool")))))
(DTest false "replaceAll keeps the text around a needle that begins twice" (EApp (EApp (EVar "expectEqual") (ELit (LString "aXX a"))) (EApp (EApp (EApp (EVar "replaceAll") (ELit (LString "ab"))) (ELit (LString "X"))) (ELit (LString "aabab a")))))
(DTest false "splitAt 0 gives an empty head" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "")) (ELit (LString "日本")))) (EApp (EApp (EVar "splitAt") (ELit (LInt 0))) (ELit (LString "日本")))))
(DTest false "splitAt a negative count gives an empty head" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "")) (ELit (LString "ab")))) (EApp (EApp (EVar "splitAt") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (ELit (LString "ab")))))
(DTest false "splitAt past the end gives an empty tail" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "é日")) (ELit (LString "")))) (EApp (EApp (EVar "splitAt") (ELit (LInt 9))) (ELit (LString "é日")))))
(DTest false "splitAt splits between codepoints of multibyte text" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "aé")) (ELit (LString "日")))) (EApp (EApp (EVar "splitAt") (ELit (LInt 2))) (ELit (LString "aé日")))))
(DTest false "splitAt of an empty string is two empty strings" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "")) (ELit (LString "")))) (EApp (EApp (EVar "splitAt") (ELit (LInt 0))) (ELit (LString "")))))
(DTest false "splitAt pieces rejoin to the original" (EBlock (DoLet false false (PVar "s") (ELit (LString "aé日😀z"))) (DoLet false false (PTuple (PVar "h") (PVar "t")) (EApp (EApp (EVar "splitAt") (ELit (LInt 3))) (EVar "s"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EVar "s")) (EBinOp "++" (EVar "h") (EVar "t"))))))
(DTest false "fromChars of no characters is empty" (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EVar "fromChars") (EListLit))))
(DTest false "fromChars encodes each codepoint once" (EApp (EApp (EVar "expectEqual") (ELit (LString "aé日😀"))) (EApp (EVar "fromChars") (EListLit (ELit (LChar "a")) (ELit (LChar "é")) (ELit (LChar "日")) (ELit (LChar "😀"))))))
(DTest false "fromChars counts codepoints, not bytes" (EApp (EApp (EVar "expectEqual") (ELit (LInt 4))) (EApp (EVar "stringLength") (EApp (EVar "fromChars") (EListLit (ELit (LChar "a")) (ELit (LChar "é")) (ELit (LChar "日")) (ELit (LChar "😀")))))))
(DTest false "fromChars result slices by codepoint" (EApp (EApp (EVar "expectEqual") (ELit (LString "é日"))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (ELit (LInt 3))) (EApp (EVar "fromChars") (EListLit (ELit (LChar "a")) (ELit (LChar "é")) (ELit (LChar "日")) (ELit (LChar "😀")))))))
(DTest false "fromChars of only multibyte characters" (EApp (EApp (EVar "expectEqual") (ELit (LInt 2))) (EApp (EVar "stringLength") (EApp (EVar "fromChars") (EListLit (ELit (LChar "😀")) (ELit (LChar "😀")))))))
(DTest false "padLeft fills on the left and leaves a long string alone" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "...ab")) (ELit (LString "abc")))) (ETuple (EApp (EApp (EApp (EVar "padLeft") (ELit (LInt 5))) (ELit (LChar "."))) (ELit (LString "ab"))) (EApp (EApp (EApp (EVar "padLeft") (ELit (LInt 2))) (ELit (LChar "."))) (ELit (LString "abc"))))))
(DTest false "padLeft with a width at or below zero is unchanged" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "ab")) (ELit (LString "ab")))) (ETuple (EApp (EApp (EApp (EVar "padLeft") (ELit (LInt 0))) (ELit (LChar "."))) (ELit (LString "ab"))) (EApp (EApp (EApp (EVar "padLeft") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 3)))) (ELit (LChar "."))) (ELit (LString "ab"))))))
(DTest false "padLeft of the empty string" (EApp (EApp (EVar "expectEqual") (ELit (LString "..."))) (EApp (EApp (EApp (EVar "padLeft") (ELit (LInt 3))) (ELit (LChar "."))) (ELit (LString "")))))
(DTest false "padLeft counts codepoints for a multibyte pad character" (EApp (EApp (EVar "expectEqual") (ELit (LString "日日ab"))) (EApp (EApp (EApp (EVar "padLeft") (ELit (LInt 4))) (ELit (LChar "日"))) (ELit (LString "ab")))))
(DTest false "padRight fills on the right and leaves a long string alone" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "ab...")) (ELit (LString "abc")))) (ETuple (EApp (EApp (EApp (EVar "padRight") (ELit (LInt 5))) (ELit (LChar "."))) (ELit (LString "ab"))) (EApp (EApp (EApp (EVar "padRight") (ELit (LInt 2))) (ELit (LChar "."))) (ELit (LString "abc"))))))
(DTest false "padRight with a width at or below zero is unchanged" (EApp (EApp (EVar "expectEqual") (ELit (LString "ab"))) (EApp (EApp (EApp (EVar "padRight") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 3)))) (ELit (LChar "."))) (ELit (LString "ab")))))
(DTest false "padRight counts codepoints for a multibyte pad character" (EApp (EApp (EVar "expectEqual") (ELit (LString "é→→→"))) (EApp (EApp (EApp (EVar "padRight") (ELit (LInt 4))) (ELit (LChar "→"))) (ELit (LString "é")))))
(DTest false "center puts the odd pad character on the right" (EApp (EApp (EVar "expectEqual") (ELit (LString ".ab.."))) (EApp (EApp (EApp (EVar "center") (ELit (LInt 5))) (ELit (LChar "."))) (ELit (LString "ab")))))
(DTest false "center splits an even pad evenly" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "..ab..")) (ELit (LString ".ab.")))) (ETuple (EApp (EApp (EApp (EVar "center") (ELit (LInt 6))) (ELit (LChar "."))) (ELit (LString "ab"))) (EApp (EApp (EApp (EVar "center") (ELit (LInt 4))) (ELit (LChar "."))) (ELit (LString "ab"))))))
(DTest false "center of the empty string" (EApp (EApp (EVar "expectEqual") (ELit (LString "..."))) (EApp (EApp (EApp (EVar "center") (ELit (LInt 3))) (ELit (LChar "."))) (ELit (LString "")))))
(DTest false "center with a width at or below the length is unchanged" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "abc")) (ELit (LString "abc")))) (ETuple (EApp (EApp (EApp (EVar "center") (ELit (LInt 2))) (ELit (LChar "."))) (ELit (LString "abc"))) (EApp (EApp (EApp (EVar "center") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (ELit (LChar "."))) (ELit (LString "abc"))))))
(DTest false "replace of an empty needle is unchanged" (EApp (EApp (EVar "expectEqual") (ELit (LString "hi"))) (EApp (EApp (EApp (EVar "replaceFirst") (ELit (LString ""))) (ELit (LString "x"))) (ELit (LString "hi")))))
(DTest false "replace of an absent needle is unchanged" (EApp (EApp (EVar "expectEqual") (ELit (LString "hello"))) (EApp (EApp (EApp (EVar "replaceFirst") (ELit (LString "z"))) (ELit (LString "y"))) (ELit (LString "hello")))))
(DTest false "replace touches only the first occurrence" (EApp (EApp (EVar "expectEqual") (ELit (LString "ba"))) (EApp (EApp (EApp (EVar "replaceFirst") (ELit (LString "aa"))) (ELit (LString "b"))) (ELit (LString "aaa")))))
(DTest false "replace counts codepoints around a multibyte hit" (EApp (EApp (EVar "expectEqual") (ELit (LString "a-b日"))) (EApp (EApp (EApp (EVar "replaceFirst") (ELit (LString "日"))) (ELit (LString "-"))) (ELit (LString "a日b日")))))
(DTest false "replace can delete the first occurrence" (EApp (EApp (EVar "expectEqual") (ELit (LString "xy"))) (EApp (EApp (EApp (EVar "replaceFirst") (ELit (LString "ab"))) (ELit (LString ""))) (ELit (LString "xaby")))))
(DTest false "lines of the empty string is one empty line" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "")))) (EApp (EVar "lines") (ELit (LString "")))))
(DTest false "lines removes one trailing carriage return per line" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "a")) (ELit (LString "b")) (ELit (LString "")))) (EApp (EVar "lines") (ELit (LString "a\r\nb\r\n")))))
(DTest false "lines keeps a second carriage return" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "a\r")) (ELit (LString "b")))) (EApp (EVar "lines") (ELit (LString "a\r\r\nb")))))
(DTest false "lines of a lone carriage return is one empty line" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "")))) (EApp (EVar "lines") (ELit (LString "\r")))))
(DTest false "lines does not split on a bare carriage return" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "a\rb")))) (EApp (EVar "lines") (ELit (LString "a\rb")))))
(DTest false "lines of multibyte text with carriage returns" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "é")) (ELit (LString "日")))) (EApp (EVar "lines") (ELit (LString "é\r\n日\r")))))
(DTypeSig false "linePool" (TyApp (TyCon "Array") (TyCon "Char")))
(DFunDef false "linePool" () (EApp (EVar "toChars") (ELit (LString "a\n\ré日"))))
(DTypeSig false "lineSample" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "String")))
(DFunDef false "lineSample" ((PVar "ks")) (EApp (EVar "fromChars") (EApp (EApp (EMethodRef "map") (ELam ((PVar "k")) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "%" (EApp (EMethodRef "abs") (EVar "k")) (EApp (EVar "arrayLength") (EVar "linePool")))) (EVar "linePool")))) (EVar "ks"))))
(DProp false "lines is the newline split, one trailing carriage return off each piece" ((pp "ks" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "lineSample") (EVar "ks"))) (DoExpr (EBinOp "==" (EApp (EVar "lines") (EVar "s")) (EApp (EApp (EMethodRef "map") (EVar "stripCR")) (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EVar "s")))))))
(DTest false "unlines of no lines is empty" (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EVar "unlines") (EListLit))))
(DTest false "unlines ends every line, including empty ones" (EApp (EApp (EVar "expectEqual") (ELit (LString "\n\n"))) (EApp (EVar "unlines") (EListLit (ELit (LString "")) (ELit (LString ""))))))
(DTest false "unlines keeps a carriage return inside a line" (EApp (EApp (EVar "expectEqual") (ELit (LString "a\r\n"))) (EApp (EVar "unlines") (EListLit (ELit (LString "a\r"))))))
(DTest false "trim removes both ends" (EApp (EApp (EVar "expectEqual") (ELit (LString "hi"))) (EApp (EVar "trim") (ELit (LString "  hi  ")))))
(DTest false "trimLeft keeps the trailing whitespace" (EApp (EApp (EVar "expectEqual") (ELit (LString "hi  "))) (EApp (EVar "trimLeft") (ELit (LString "  hi  ")))))
(DTest false "trimRight keeps the leading whitespace" (EApp (EApp (EVar "expectEqual") (ELit (LString "  hi"))) (EApp (EVar "trimRight") (ELit (LString "  hi  ")))))
(DTest false "trim of the empty string is empty" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "")) (ELit (LString "")) (ELit (LString "")))) (ETuple (EApp (EVar "trim") (ELit (LString ""))) (EApp (EVar "trimLeft") (ELit (LString ""))) (EApp (EVar "trimRight") (ELit (LString ""))))))
(DTest false "trim of all-space is empty" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "")) (ELit (LString "")) (ELit (LString "")))) (ETuple (EApp (EVar "trim") (ELit (LString "   \t"))) (EApp (EVar "trimLeft") (ELit (LString "   \t"))) (EApp (EVar "trimRight") (ELit (LString "   \t"))))))
(DTest false "trim of no whitespace is the string" (EApp (EApp (EVar "expectEqual") (ELit (LString "hi"))) (EApp (EVar "trim") (ELit (LString "hi")))))
(DTest false "trim with only leading space" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "a")) (ELit (LString "a")) (ELit (LString " a")))) (ETuple (EApp (EVar "trim") (ELit (LString " a"))) (EApp (EVar "trimLeft") (ELit (LString " a"))) (EApp (EVar "trimRight") (ELit (LString " a"))))))
(DTest false "trim with only trailing space" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "a")) (ELit (LString "a \t")) (ELit (LString "a")))) (ETuple (EApp (EVar "trim") (ELit (LString "a \t"))) (EApp (EVar "trimLeft") (ELit (LString "a \t"))) (EApp (EVar "trimRight") (ELit (LString "a \t"))))))
(DTest false "trim of a multibyte body keeps its codepoints" (EApp (EApp (EVar "expectEqual") (ELit (LString "héllo→"))) (EApp (EVar "trim") (ELit (LString "  héllo→ ")))))
(DTest false "trimRight of a multibyte tail with spaces" (EApp (EApp (EVar "expectEqual") (ELit (LString "日本語"))) (EApp (EVar "trimRight") (ELit (LString "日本語 \n")))))
(DTest false "trimLeft of a multibyte head with spaces" (EApp (EApp (EVar "expectEqual") (ELit (LString "→ x"))) (EApp (EVar "trimLeft") (ELit (LString "\t→ x")))))
(DTest false "trim treats tab, newline, carriage return and vertical tab as space" (EApp (EApp (EVar "expectEqual") (ELit (LString "x"))) (EApp (EVar "trim") (ELit (LString "\r\n\t\u{0b}\u{0c} x \r\n")))))
(DTest false "trim removes a no-break space" (EApp (EApp (EVar "expectEqual") (ELit (LString "x"))) (EApp (EVar "trim") (ELit (LString " x")))))
(DTypeSig false "edged" (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "edged" ((PVar "k")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (EApp (EVar "fromChars") (EListLit (EVar "c") (ELit (LChar "x")) (EVar "c"))))) (EApp (EVar "charFromCode") (EVar "k"))))
(DTest false "trimAscii removes code points 9 to 13 and 32 from both ends" (EApp (EVar "expectEach") (EApp (EApp (EMethodRef "map") (ELam ((PVar "k")) (ETuple (EApp (EVar "intToString") (EVar "k")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "x")))) (EApp (EApp (EMethodRef "map") (EVar "trimAscii")) (EApp (EVar "edged") (EVar "k"))))))) (EListLit (ELit (LInt 9)) (ELit (LInt 10)) (ELit (LInt 11)) (ELit (LInt 12)) (ELit (LInt 13)) (ELit (LInt 32))))))
(DTest false "trimAscii keeps the separators 28 to 31 and the non-ASCII spaces" (EApp (EVar "expectEach") (EApp (EApp (EMethodRef "map") (ELam ((PVar "k")) (ETuple (EApp (EVar "intToString") (EVar "k")) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectNotEqual") (EVar "None")) (EApp (EVar "edged") (EVar "k"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "edged") (EVar "k"))) (EApp (EApp (EMethodRef "map") (EVar "trimAscii")) (EApp (EVar "edged") (EVar "k"))))))))) (EListLit (ELit (LInt 28)) (ELit (LInt 29)) (ELit (LInt 30)) (ELit (LInt 31)) (ELit (LInt 133)) (ELit (LInt 160)) (ELit (LInt 12288))))))
(DTest false "trimAscii keeps an interior space and gives empty for blank input" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "interior")) (EApp (EApp (EVar "expectEqual") (ELit (LString "a b"))) (EApp (EVar "trimAscii") (ELit (LString "a b"))))) (ETuple (ELit (LString "empty")) (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EVar "trimAscii") (ELit (LString ""))))) (ETuple (ELit (LString "all space")) (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EVar "trimAscii") (ELit (LString " \t\r\n"))))))))
(DTest false "words splits on a no-break space and an ideographic space" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "a")) (ELit (LString "b")) (ELit (LString "c")))) (EApp (EVar "words") (ELit (LString "a b　c")))))
(DTest false "isSpace accepts exactly the 29 whitespace code points" (EApp (EApp (EVar "expectEqual") (EVar "spaceCodePoints")) (EApp (EVar "acceptedCodePoints") (EVar "isSpace"))))
(DTest false "the Ascii predicates accept exactly their ASCII code points" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "asciiAlphaCodes")) (EApp (EVar "acceptedCodePoints") (EVar "isAlphaAscii"))) (EApp (EApp (EVar "expectEqual") (EVar "asciiAlphaNumCodes")) (EApp (EVar "acceptedCodePoints") (EVar "isAlphaNumAscii"))) (EApp (EApp (EVar "expectEqual") (EVar "asciiUpperCodes")) (EApp (EVar "acceptedCodePoints") (EVar "isUpperAscii"))) (EApp (EApp (EVar "expectEqual") (EVar "asciiLowerCodes")) (EApp (EVar "acceptedCodePoints") (EVar "isLowerAscii"))) (EApp (EApp (EVar "expectEqual") (EVar "asciiPunctCodes")) (EApp (EVar "acceptedCodePoints") (EVar "isPunctAscii"))))))
(DTypeSig false "asciiAlphaCodes" (TyApp (TyCon "List") (TyCon "Int")))
(DFunDef false "asciiAlphaCodes" () (EBinOp "++" (EVar "asciiUpperCodes") (EVar "asciiLowerCodes")))
(DTypeSig false "asciiAlphaNumCodes" (TyApp (TyCon "List") (TyCon "Int")))
(DFunDef false "asciiAlphaNumCodes" () (EBinOp "++" (ERangeList (ELit (LInt 48)) (ELit (LInt 57)) true) (EVar "asciiAlphaCodes")))
(DTypeSig false "asciiUpperCodes" (TyApp (TyCon "List") (TyCon "Int")))
(DFunDef false "asciiUpperCodes" () (ERangeList (ELit (LInt 65)) (ELit (LInt 90)) true))
(DTypeSig false "asciiLowerCodes" (TyApp (TyCon "List") (TyCon "Int")))
(DFunDef false "asciiLowerCodes" () (ERangeList (ELit (LInt 97)) (ELit (LInt 122)) true))
(DTypeSig false "asciiPunctCodes" (TyApp (TyCon "List") (TyCon "Int")))
(DFunDef false "asciiPunctCodes" () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ERangeList (ELit (LInt 33)) (ELit (LInt 47)) true) (ERangeList (ELit (LInt 58)) (ELit (LInt 64)) true)) (ERangeList (ELit (LInt 91)) (ELit (LInt 96)) true)) (ERangeList (ELit (LInt 123)) (ELit (LInt 126)) true)))
(DTypeSig false "spaceCodePoints" (TyApp (TyCon "List") (TyCon "Int")))
(DFunDef false "spaceCodePoints" () (EBinOp "++" (EBinOp "++" (EListLit (ELit (LInt 9)) (ELit (LInt 10)) (ELit (LInt 11)) (ELit (LInt 12)) (ELit (LInt 13)) (ELit (LInt 28)) (ELit (LInt 29)) (ELit (LInt 30)) (ELit (LInt 31)) (ELit (LInt 32)) (ELit (LInt 133)) (ELit (LInt 160)) (ELit (LInt 5760))) (ERangeList (ELit (LInt 8192)) (ELit (LInt 8202)) true)) (EListLit (ELit (LInt 8232)) (ELit (LInt 8233)) (ELit (LInt 8239)) (ELit (LInt 8287)) (ELit (LInt 12288)))))
(DTypeSig false "maxCodePoint" (TyCon "Int"))
(DFunDef false "maxCodePoint" () (ELit (LInt 1114111)))
(DTypeSig false "sweepBlockSize" (TyCon "Int"))
(DFunDef false "sweepBlockSize" () (ELit (LInt 4096)))
(DTypeSig false "acceptedCodePoints" (TyFun (TyFun (TyCon "Char") (TyCon "Bool")) (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "acceptedCodePoints" ((PVar "p")) (EApp (EApp (EApp (EVar "acceptedBlocks") (EVar "p")) (EBinOp "/" (EVar "maxCodePoint") (EVar "sweepBlockSize"))) (EListLit)))
(DTypeSig false "acceptedBlocks" (TyFun (TyFun (TyCon "Char") (TyCon "Bool")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "acceptedBlocks" ((PVar "p") (PVar "b") (PVar "acc")) (EIf (EBinOp "<" (EVar "b") (ELit (LInt 0))) (EVar "acc") (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "acceptedBlocks") (EVar "p")) (EBinOp "-" (EVar "b") (ELit (LInt 1)))) (EApp (EApp (EApp (EApp (EVar "acceptedIn") (EVar "p")) (EBinOp "*" (EVar "b") (EVar "sweepBlockSize"))) (EApp (EApp (EMethodRef "min") (EBinOp "+" (EBinOp "*" (EVar "b") (EVar "sweepBlockSize")) (EBinOp "-" (EVar "sweepBlockSize") (ELit (LInt 1))))) (EVar "maxCodePoint"))) (EVar "acc"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "acceptedIn" (TyFun (TyFun (TyCon "Char") (TyCon "Bool")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")))))))
(DFunDef false "acceptedIn" ((PVar "p") (PVar "lo") (PVar "hi") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "h") (PVar "acc")) (EIf (EBinOp "<" (EVar "h") (EVar "lo")) (EVar "acc") (EIf (EVar "otherwise") (EMatch (EApp (EVar "charFromCode") (EVar "h")) (arm (PCon "Some" (PVar "c")) () (EApp (EApp (EVar "go") (EBinOp "-" (EVar "h") (ELit (LInt 1)))) (EIf (EApp (EVar "p") (EVar "c")) (EBinOp "::" (EVar "h") (EVar "acc")) (EVar "acc")))) (arm (PCon "None") () (EApp (EApp (EVar "go") (EBinOp "-" (EVar "h") (ELit (LInt 1)))) (EVar "acc")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "hi")) (EVar "acc0"))))
(DTest false "trim of a single space character" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "")) (ELit (LString "")) (ELit (LString "")))) (ETuple (EApp (EVar "trim") (ELit (LString " "))) (EApp (EVar "trimLeft") (ELit (LString " "))) (EApp (EVar "trimRight") (ELit (LString " "))))))
(DTypeSig false "trimPool" (TyApp (TyCon "Array") (TyCon "Char")))
(DFunDef false "trimPool" () (EApp (EVar "arrayFromList") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "k")) (EMatch (EApp (EVar "charFromCode") (EVar "k")) (arm (PCon "Some" (PVar "c")) () (EListLit (EVar "c"))) (arm (PCon "None") () (EListLit))))) (EListLit (ELit (LInt 97)) (ELit (LInt 98)) (ELit (LInt 9)) (ELit (LInt 10)) (ELit (LInt 11)) (ELit (LInt 13)) (ELit (LInt 28)) (ELit (LInt 31)) (ELit (LInt 32)) (ELit (LInt 133)) (ELit (LInt 160)) (ELit (LInt 1680)) (ELit (LInt 6158)) (ELit (LInt 8192)) (ELit (LInt 8202)) (ELit (LInt 8203)) (ELit (LInt 8232)) (ELit (LInt 8239)) (ELit (LInt 8287)) (ELit (LInt 12288)) (ELit (LInt 65279)) (ELit (LInt 173))))))
(DTypeSig false "trimSample" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "String")))
(DFunDef false "trimSample" ((PVar "ks")) (EApp (EVar "fromChars") (EApp (EApp (EMethodRef "map") (ELam ((PVar "k")) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "%" (EApp (EMethodRef "abs") (EVar "k")) (EApp (EVar "arrayLength") (EVar "trimPool")))) (EVar "trimPool")))) (EVar "ks"))))
(DProp false "trim neither starts nor ends with whitespace and is a substring" ((pp "ks" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "trimSample") (EVar "ks"))) (DoLet false false (PVar "t") (EApp (EVar "trim") (EVar "s"))) (DoLet false false (PVar "ends") (EApp (EVar "toChars") (EVar "t"))) (DoExpr (EBinOp "&&" (EBinOp "||" (EBinOp "==" (EVar "t") (ELit (LString ""))) (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "isSpace") (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "ends")))) (EApp (EVar "not") (EApp (EVar "isSpace") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EApp (EVar "arrayLength") (EVar "ends")) (ELit (LInt 1)))) (EVar "ends")))))) (EApp (EVar "isSome") (EApp (EApp (EVar "indexOf") (EVar "t")) (EVar "s")))))))
(DProp false "countOccurrences agrees with replaceAll on the removed length" ((pp "s" (TyCon "String"))) (EBinOp "==" (EBinOp "-" (EApp (EVar "stringLength") (EVar "s")) (EApp (EVar "stringLength") (EApp (EApp (EApp (EVar "replaceAll") (ELit (LString "ab"))) (ELit (LString ""))) (EVar "s")))) (EBinOp "*" (ELit (LInt 2)) (EApp (EApp (EVar "countOccurrences") (ELit (LString "ab"))) (EVar "s")))))
(DProp false "lastIndexOf hit is an occurrence and no later one exists" ((pp "s" (TyCon "String"))) (EMatch (EApp (EApp (EVar "lastIndexOf") (ELit (LString "ab"))) (EVar "s")) (arm (PCon "None") () (EBinOp "==" (EApp (EApp (EVar "countOccurrences") (ELit (LString "ab"))) (EVar "s")) (ELit (LInt 0)))) (arm (PCon "Some" (PVar "i")) () (EBinOp "&&" (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EVar "i")) (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EVar "s")) (ELit (LString "ab"))) (EBinOp "==" (EApp (EApp (EVar "indexOf") (ELit (LString "ab"))) (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "stringLength") (EVar "s"))) (EVar "s"))) (EVar "None"))))))
(DTest false "startsWith the empty prefix is True" (EApp (EVar "expectTrue") (EApp (EApp (EVar "startsWith") (ELit (LString ""))) (ELit (LString "")))))
(DTest false "startsWith a prefix longer than the string is False" (EApp (EVar "expectFalse") (EApp (EApp (EVar "startsWith") (ELit (LString "hello!"))) (ELit (LString "hello")))))
(DTest false "startsWith compares whole codepoints of multibyte text" (EApp (EApp (EVar "expectEqual") (ETuple (EVar "True") (EVar "False"))) (ETuple (EApp (EApp (EVar "startsWith") (ELit (LString "日"))) (ELit (LString "日本"))) (EApp (EApp (EVar "startsWith") (ELit (LString "日本"))) (ELit (LString "日"))))))
(DTest false "endsWith the empty suffix is True" (EApp (EVar "expectTrue") (EApp (EApp (EVar "endsWith") (ELit (LString ""))) (ELit (LString "")))))
(DTest false "endsWith a suffix longer than the string is False" (EApp (EVar "expectFalse") (EApp (EApp (EVar "endsWith") (ELit (LString "xhello"))) (ELit (LString "hello")))))
(DTest false "endsWith of a multibyte suffix" (EApp (EApp (EVar "expectEqual") (ETuple (EVar "True") (EVar "False"))) (ETuple (EApp (EApp (EVar "endsWith") (ELit (LString "語"))) (ELit (LString "日本語"))) (EApp (EApp (EVar "endsWith") (ELit (LString "本"))) (ELit (LString "日本語"))))))
(DTest false "stripPrefix and stripSuffix on multibyte text" (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LString "本語"))) (EApp (EVar "Some") (ELit (LString "日本"))))) (ETuple (EApp (EApp (EVar "stripPrefix") (ELit (LString "日"))) (ELit (LString "日本語"))) (EApp (EApp (EVar "stripSuffix") (ELit (LString "語"))) (ELit (LString "日本語"))))))
(DTest false "countOccurrences of an empty needle is 0" (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EApp (EVar "countOccurrences") (ELit (LString ""))) (ELit (LString "héllo")))))
(DTest false "countOccurrences does not count overlapping matches in multibyte text" (EApp (EApp (EVar "expectEqual") (ELit (LInt 2))) (EApp (EApp (EVar "countOccurrences") (ELit (LString "éé"))) (ELit (LString "ééé é ééé")))))
(DTest false "countOccurrences finds multibyte needles" (EApp (EApp (EVar "expectEqual") (ELit (LInt 3))) (EApp (EApp (EVar "countOccurrences") (ELit (LString "日"))) (ELit (LString "日a日日")))))
(DTest false "lastIndexOf of a needle longer than the haystack is None" (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "lastIndexOf") (ELit (LString "hello!"))) (ELit (LString "hello")))))
(DTest false "lastIndexOf keeps the last overlapping match in a run" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 3)))) (EApp (EApp (EVar "lastIndexOf") (ELit (LString "aa"))) (ELit (LString "aaaaa")))))
(DTest false "lastIndexOf returns the codepoint index past a multibyte prefix" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 3)))) (EApp (EApp (EVar "lastIndexOf") (ELit (LString "日"))) (ELit (LString "日本語日")))))
(DTypeSig false "refStartsWith" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "refStartsWith" ((PVar "p") (PVar "s")) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EApp (EVar "stringLength") (EVar "p"))) (EVar "s")) (EVar "p")))
(DTypeSig false "refEndsWith" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "refEndsWith" ((PVar "p") (PVar "s")) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EApp (EVar "stringLength") (EVar "s")) (EApp (EVar "stringLength") (EVar "p")))) (EApp (EVar "stringLength") (EVar "s"))) (EVar "s")) (EVar "p")))
(DTypeSig false "refCountOccurrences" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "refCountOccurrences" ((PVar "needle") (PVar "hay")) (EIf (EBinOp "==" (EVar "needle") (ELit (LString ""))) (ELit (LInt 0)) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "refCountGo") (EVar "needle")) (EVar "hay")) (ELit (LInt 0))) (ELit (LInt 0))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "refCountGo" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "refCountGo" ((PVar "needle") (PVar "hay") (PVar "i0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "acc")) (EIf (EBinOp ">" (EBinOp "+" (EVar "i") (EApp (EVar "stringLength") (EVar "needle"))) (EApp (EVar "stringLength") (EVar "hay"))) (EVar "acc") (EIf (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EVar "i")) (EBinOp "+" (EVar "i") (EApp (EVar "stringLength") (EVar "needle")))) (EVar "hay")) (EVar "needle")) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (EApp (EVar "stringLength") (EVar "needle")))) (EBinOp "+" (EVar "acc") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "acc")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "acc0"))))
(DTypeSig false "refLastIndexOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "refLastIndexOf" ((PVar "needle") (PVar "hay")) (EIf (EBinOp "==" (EVar "needle") (ELit (LString ""))) (EApp (EVar "Some") (EApp (EVar "stringLength") (EVar "hay"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "refLastGo") (EVar "needle")) (EVar "hay")) (ELit (LInt 0))) (EVar "None")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "refLastGo" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyApp (TyCon "Option") (TyCon "Int")))))))
(DFunDef false "refLastGo" ((PVar "needle") (PVar "hay") (PVar "i0") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "acc")) (EIf (EBinOp ">" (EBinOp "+" (EVar "i") (EApp (EVar "stringLength") (EVar "needle"))) (EApp (EVar "stringLength") (EVar "hay"))) (EVar "acc") (EIf (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EVar "i")) (EBinOp "+" (EVar "i") (EApp (EVar "stringLength") (EVar "needle")))) (EVar "hay")) (EVar "needle")) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "Some") (EVar "i"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "acc")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "acc0"))))
(DTypeSig false "edgePairs" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "edgePairs" () (EListLit (ETuple (ELit (LString "")) (ELit (LString ""))) (ETuple (ELit (LString "")) (ELit (LString "abc"))) (ETuple (ELit (LString "a")) (ELit (LString ""))) (ETuple (ELit (LString "aa")) (ELit (LString "aaaa"))) (ETuple (ELit (LString "aa")) (ELit (LString "aaa"))) (ETuple (ELit (LString "aa")) (ELit (LString "a"))) (ETuple (ELit (LString "aba")) (ELit (LString "ababa"))) (ETuple (ELit (LString "ab")) (ELit (LString "xabab"))) (ETuple (ELit (LString "x")) (ELit (LString "xxxxx"))) (ETuple (ELit (LString "ll")) (ELit (LString "lllll"))) (ETuple (ELit (LString "z")) (ELit (LString "hello"))) (ETuple (ELit (LString "é")) (ELit (LString "éaé"))) (ETuple (ELit (LString "é")) (ELit (LString "ééé"))) (ETuple (ELit (LString "éé")) (ELit (LString "ééé"))) (ETuple (ELit (LString "日本")) (ELit (LString "日本語日本"))) (ETuple (ELit (LString "日")) (ELit (LString "a日日b"))) (ETuple (ELit (LString "😀")) (ELit (LString "a😀😀b"))) (ETuple (ELit (LString "ééé")) (ELit (LString "éé"))) (ETuple (ELit (LString "abc")) (ELit (LString "ab"))) (ETuple (ELit (LString "é")) (ELit (LString "")))))
(DTypeSig false "refPairs" (TyFun (TyFun (TyCon "String") (TyFun (TyCon "String") (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "refPairs" (PWild (PList)) (EListLit))
(DFunDef false "refPairs" ((PVar "f") (PCons (PTuple (PVar "n") (PVar "h")) (PVar "rest"))) (EBinOp "::" (EApp (EApp (EVar "f") (EVar "n")) (EVar "h")) (EApp (EApp (EVar "refPairs") (EVar "f")) (EVar "rest"))))
(DTest false "startsWith agrees with the codepoint reference on edge inputs" (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "refPairs") (EVar "refStartsWith")) (EVar "edgePairs"))) (EApp (EApp (EVar "refPairs") (EVar "startsWith")) (EVar "edgePairs"))))
(DTest false "endsWith agrees with the codepoint reference on edge inputs" (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "refPairs") (EVar "refEndsWith")) (EVar "edgePairs"))) (EApp (EApp (EVar "refPairs") (EVar "endsWith")) (EVar "edgePairs"))))
(DTest false "countOccurrences agrees with the codepoint reference on edge inputs" (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "refPairs") (EVar "refCountOccurrences")) (EVar "edgePairs"))) (EApp (EApp (EVar "refPairs") (EVar "countOccurrences")) (EVar "edgePairs"))))
(DTest false "lastIndexOf agrees with the codepoint reference on edge inputs" (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "refPairs") (EVar "refLastIndexOf")) (EVar "edgePairs"))) (EApp (EApp (EVar "refPairs") (EVar "lastIndexOf")) (EVar "edgePairs"))))
(DTest false "toInt reads a signed decimal" (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 42))) (EApp (EVar "Some") (EUnOp "-" (ELit (LInt 7)))) (EApp (EVar "Some") (ELit (LInt 7))))) (ETuple (EApp (EVar "toInt") (ELit (LString "42"))) (EApp (EVar "toInt") (ELit (LString "-7"))) (EApp (EVar "toInt") (ELit (LString "+7"))))))
(DTest false "toInt of an empty or sign-only string is None" (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EVar "None") (EVar "None"))) (ETuple (EApp (EVar "toInt") (ELit (LString ""))) (EApp (EVar "toInt") (ELit (LString "-"))) (EApp (EVar "toInt") (ELit (LString "+"))))))
(DTest false "toInt rejects trailing and leading junk" (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EVar "None") (EVar "None") (EVar "None"))) (ETuple (EApp (EVar "toInt") (ELit (LString "12x"))) (EApp (EVar "toInt") (ELit (LString "x12"))) (EApp (EVar "toInt") (ELit (LString "--1"))) (EApp (EVar "toInt") (ELit (LString " 1"))))))
(DTest false "toInt rejects a non-ASCII digit" (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EVar "None"))) (ETuple (EApp (EVar "toInt") (ELit (LString "1é"))) (EApp (EVar "toInt") (ELit (LString "٣"))))))
(DTest false "toInt accepts leading zeros and negative zero" (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 7))) (EApp (EVar "Some") (ELit (LInt 0))) (EApp (EVar "Some") (ELit (LInt 0))))) (ETuple (EApp (EVar "toInt") (ELit (LString "007"))) (EApp (EVar "toInt") (ELit (LString "-0"))) (EApp (EVar "toInt") (ELit (LString "+0"))))))
(DTest false "toInt holds the Int bounds" (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 4611686018427387903))) (EApp (EVar "Some") (ELit (LInt -4611686018427387904))))) (ETuple (EApp (EVar "toInt") (ELit (LString "4611686018427387903"))) (EApp (EVar "toInt") (ELit (LString "-4611686018427387904"))))))
(DTest false "toInt rejects one past either Int bound" (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EVar "None"))) (ETuple (EApp (EVar "toInt") (ELit (LString "4611686018427387904"))) (EApp (EVar "toInt") (ELit (LString "-4611686018427387905"))))))
(DTest false "toInt rejects a value far outside the Int range" (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EVar "None") (EVar "None"))) (ETuple (EApp (EVar "toInt") (ELit (LString "99999999999999999999"))) (EApp (EVar "toInt") (ELit (LString "-99999999999999999999"))) (EApp (EVar "toInt") (ELit (LString "9223372036854775807"))))))
(DTest false "reverse keeps multibyte codepoints whole" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "óH")) (ELit (LString "本日")) (ELit (LString "b😀a")))) (ETuple (EApp (EVar "reverse") (ELit (LString "Hó"))) (EApp (EVar "reverse") (ELit (LString "日本"))) (EApp (EVar "reverse") (ELit (LString "a😀b"))))))
(DTest false "reverse of the empty string is empty" (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EVar "reverse") (ELit (LString "")))))
(DTest false "join puts the separator between each adjacent pair" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "a, b, c")) (ELit (LString "")) (ELit (LString "a-b")))) (ETuple (EApp (EApp (EVar "join") (ELit (LString ", "))) (EListLit (ELit (LString "a")) (ELit (LString "b")) (ELit (LString "c")))) (EApp (EApp (EVar "join") (ELit (LString ""))) (EListLit (ELit (LString "")) (ELit (LString "")))) (EApp (EApp (EVar "join") (ELit (LString "-"))) (EListLit (ELit (LString "a")) (ELit (LString "b")))))))
(DTest false "join of nothing and of one part" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "")) (ELit (LString "x")))) (ETuple (EApp (EApp (EVar "join") (ELit (LString ", "))) (EListLit)) (EApp (EApp (EVar "join") (ELit (LString ", "))) (EListLit (ELit (LString "x")))))))
(DTest false "unwords joins with single spaces" (EApp (EApp (EVar "expectEqual") (ELit (LString "a b  c"))) (EApp (EVar "unwords") (EListLit (ELit (LString "a")) (ELit (LString "b")) (ELit (LString "")) (ELit (LString "c"))))))
(DTypeSig false "refIsDigit" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "refIsDigit" ((PVar "c")) (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LChar "0"))) (EBinOp "<=" (EVar "c") (ELit (LChar "9")))))
(DTypeSig false "refToInt" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "refToInt" ((PVar "s")) (EBlock (DoLet false false (PVar "a") (EApp (EVar "stringToChars") (EVar "s"))) (DoExpr (EApp (EApp (EVar "refParseInt") (EVar "a")) (EApp (EVar "arrayLength") (EVar "a"))))))
(DTypeSig false "refParseInt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "refParseInt" ((PVar "a") (PVar "n")) (EIf (EBinOp "==" (EVar "n") (ELit (LInt 0))) (EVar "None") (EApp (EApp (EApp (EVar "refParseSign") (EVar "a")) (EVar "n")) (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "a")))))
(DTypeSig false "refParseSign" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Char") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "refParseSign" ((PVar "a") (PVar "n") (PVar "c")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "-"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "refParseDigits") (EVar "a")) (EVar "n")) (ELit (LInt 1))) (ELit (LInt 0))) (EVar "False")) (EVar "True")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "+"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "refParseDigits") (EVar "a")) (EVar "n")) (ELit (LInt 1))) (ELit (LInt 0))) (EVar "False")) (EVar "False")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "refParseDigits") (EVar "a")) (EVar "n")) (ELit (LInt 0))) (ELit (LInt 0))) (EVar "False")) (EVar "False")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "refParseDigits" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyFun (TyCon "Bool") (TyApp (TyCon "Option") (TyCon "Int")))))))))
(DFunDef false "refParseDigits" ((PVar "a") (PVar "n") (PVar "i") (PVar "acc") (PVar "seen") (PVar "negative")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EApp (EApp (EApp (EVar "refFinishInt") (EVar "seen")) (EVar "acc")) (EVar "negative")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "refParseDigitStep") (EVar "a")) (EVar "n")) (EVar "i")) (EVar "acc")) (EVar "seen")) (EVar "negative")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "a"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "refParseDigitStep" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyFun (TyCon "Bool") (TyFun (TyCon "Char") (TyApp (TyCon "Option") (TyCon "Int"))))))))))
(DFunDef false "refParseDigitStep" ((PVar "a") (PVar "n") (PVar "i") (PVar "acc") (PVar "_seen") (PVar "negative") (PVar "c")) (EIf (EApp (EVar "refIsDigit") (EVar "c")) (EBlock (DoLet false false (PVar "d") (EBinOp "-" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 48)))) (DoLet false false (PVar "limit") (EIf (EVar "negative") (EVar "intMinBound") (EBinOp "-" (ELit (LInt 0)) (EVar "intMaxBound")))) (DoLet false false (PVar "multMin") (EBinOp "/" (EVar "limit") (ELit (LInt 10)))) (DoExpr (EIf (EBinOp "<" (EVar "acc") (EVar "multMin")) (EVar "None") (EBlock (DoLet false false (PVar "acc2") (EBinOp "*" (EVar "acc") (ELit (LInt 10)))) (DoExpr (EIf (EBinOp "<" (EVar "acc2") (EBinOp "+" (EVar "limit") (EVar "d"))) (EVar "None") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "refParseDigits") (EVar "a")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "acc2") (EVar "d"))) (EVar "True")) (EVar "negative")))))))) (EVar "None")))
(DTypeSig false "refFinishInt" (TyFun (TyCon "Bool") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "refFinishInt" ((PVar "seen") (PVar "acc") (PVar "negative")) (EIf (EApp (EVar "not") (EVar "seen")) (EVar "None") (EIf (EVar "negative") (EApp (EVar "Some") (EVar "acc")) (EApp (EVar "Some") (EBinOp "-" (ELit (LInt 0)) (EVar "acc"))))))
(DTypeSig false "refReverse" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "refReverse" ((PVar "s")) (EBlock (DoLet false false (PVar "a") (EApp (EVar "stringToChars") (EVar "s"))) (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "a"))) (DoExpr (EApp (EVar "stringFromChars") (EApp (EApp (EVar "arrayMakeWith") (EVar "n")) (ELam ((PVar "i")) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EBinOp "-" (EVar "n") (ELit (LInt 1))) (EVar "i"))) (EVar "a"))))))))
(DTypeSig false "refIntersperse" (TyFun (TyVar "a") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "refIntersperse" (PWild (PList)) (EListLit))
(DFunDef false "refIntersperse" (PWild (PCons (PVar "x") (PList))) (EListLit (EVar "x")))
(DFunDef false "refIntersperse" ((PVar "sep") (PCons (PVar "x") (PVar "xs"))) (EBinOp "::" (EVar "x") (EBinOp "::" (EVar "sep") (EApp (EApp (EVar "refIntersperse") (EVar "sep")) (EVar "xs")))))
(DTypeSig false "refJoin" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "refJoin" ((PVar "sep") (PVar "parts")) (EApp (EVar "stringConcat") (EApp (EApp (EVar "refIntersperse") (EVar "sep")) (EVar "parts"))))
(DTypeSig false "intTextEdges" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "intTextEdges" () (EListLit (ELit (LString "")) (ELit (LString "-")) (ELit (LString "+")) (ELit (LString "0")) (ELit (LString "-0")) (ELit (LString "+0")) (ELit (LString "007")) (ELit (LString "-7")) (ELit (LString "+7")) (ELit (LString "42")) (ELit (LString "12x")) (ELit (LString "x12")) (ELit (LString "--1")) (ELit (LString "+-1")) (ELit (LString "-+1")) (ELit (LString " 1")) (ELit (LString "1 ")) (ELit (LString "1é")) (ELit (LString "é1")) (ELit (LString "٣")) (ELit (LString "1\n")) (ELit (LString "00000000000000000000001")) (ELit (LString "4611686018427387903")) (ELit (LString "4611686018427387904")) (ELit (LString "-4611686018427387904")) (ELit (LString "-4611686018427387905")) (ELit (LString "461168601842738790")) (ELit (LString "-461168601842738790")) (ELit (LString "4611686018427387900")) (ELit (LString "9223372036854775807")) (ELit (LString "-9223372036854775808")) (ELit (LString "99999999999999999999")) (ELit (LString "-99999999999999999999")) (ELit (LString "1234567890"))))
(DTypeSig false "reverseEdges" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "reverseEdges" () (EListLit (ELit (LString "")) (ELit (LString "a")) (ELit (LString "ab")) (ELit (LString "abc")) (ELit (LString "héllo")) (ELit (LString "日本語")) (ELit (LString "a😀b")) (ELit (LString "é")) (ELit (LString "👍🏽x")) (ELit (LString "ééé")) (ELit (LString "a\nb")) (ELit (LString "日a本"))))
(DTypeSig false "joinEdges" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "joinEdges" () (EListLit (ETuple (ELit (LString ", ")) (EListLit)) (ETuple (ELit (LString ", ")) (EListLit (ELit (LString "a")))) (ETuple (ELit (LString "")) (EListLit (ELit (LString "a")) (ELit (LString "b")))) (ETuple (ELit (LString ", ")) (EListLit (ELit (LString "a")) (ELit (LString "b")) (ELit (LString "c")))) (ETuple (ELit (LString "é")) (EListLit (ELit (LString "日")) (ELit (LString "本")))) (ETuple (ELit (LString "日本")) (EListLit (ELit (LString "")) (ELit (LString "x")) (ELit (LString "")))) (ETuple (ELit (LString "-")) (EListLit (ELit (LString "")) (ELit (LString "")))) (ETuple (ELit (LString " ")) (EListLit (ELit (LString "a😀")) (ELit (LString "b")))) (ETuple (ELit (LString "")) (EListLit)) (ETuple (ELit (LString "")) (EListLit (ELit (LString ""))))))
(DTest false "toInt agrees with the Medaka reference on edge inputs" (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "refPairs2") (EVar "refToInt")) (EVar "intTextEdges"))) (EApp (EApp (EVar "refPairs2") (EVar "toInt")) (EVar "intTextEdges"))))
(DTest false "reverse agrees with the codepoint reference on edge inputs" (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "refPairs2") (EVar "refReverse")) (EVar "reverseEdges"))) (EApp (EApp (EVar "refPairs2") (EVar "reverse")) (EVar "reverseEdges"))))
(DTest false "join agrees with the intersperse reference on edge inputs" (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "refJoinPairs") (EVar "refJoin")) (EVar "joinEdges"))) (EApp (EApp (EVar "refJoinPairs") (EVar "join")) (EVar "joinEdges"))))
(DTypeSig false "refPairs2" (TyFun (TyFun (TyCon "String") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "refPairs2" ((PVar "f") (PVar "xs")) (EApp (EApp (EMethodRef "map") (EVar "f")) (EVar "xs")))
(DTypeSig false "refJoinPairs" (TyFun (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "refJoinPairs" (PWild (PList)) (EListLit))
(DFunDef false "refJoinPairs" ((PVar "f") (PCons (PTuple (PVar "sep") (PVar "parts")) (PVar "rest"))) (EBinOp "::" (EApp (EApp (EVar "f") (EVar "sep")) (EVar "parts")) (EApp (EApp (EVar "refJoinPairs") (EVar "f")) (EVar "rest"))))
(DProp false "toInt reads back every decimal Int" ((pp "n" (TyCon "Int"))) (EBinOp "==" (EApp (EVar "toInt") (EApp (EVar "intToString") (EVar "n"))) (EApp (EVar "Some") (EVar "n"))))
(DProp false "reverse is an involution" ((pp "s" (TyCon "String"))) (EBinOp "==" (EApp (EVar "reverse") (EApp (EVar "reverse") (EVar "s"))) (EVar "s")))
(DProp false "join with the empty separator is concat" ((pp "s" (TyCon "String"))) (EBinOp "==" (EApp (EApp (EVar "join") (ELit (LString ""))) (EListLit (EVar "s") (EVar "s"))) (EBinOp "++" (EVar "s") (EVar "s"))))
(DTest false "join keeps an exact codepoint length on multibyte text" (EApp (EApp (EVar "expectEqual") (ELit (LInt 7))) (EApp (EVar "stringLength") (EApp (EApp (EVar "join") (ELit (LString "→"))) (EListLit (ELit (LString "é")) (ELit (LString "日本")) (ELit (LString "")) (ELit (LString "x")))))))
(DTest false "join with an empty separator keeps an exact codepoint length" (EApp (EApp (EVar "expectEqual") (ELit (LInt 2))) (EApp (EVar "stringLength") (EApp (EApp (EVar "join") (ELit (LString ""))) (EListLit (ELit (LString "é")) (ELit (LString "日")))))))
(DTest false "reverse keeps an exact codepoint length on multibyte text" (EApp (EApp (EVar "expectEqual") (ELit (LInt 4))) (EApp (EVar "stringLength") (EApp (EVar "reverse") (ELit (LString "é日→😀"))))))
(DTypeSig false "charCodesFrom" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "charCodesFrom" ((PVar "a") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "a"))) (EListLit) (EIf (EVar "otherwise") (EBinOp "::" (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "a"))) (EApp (EApp (EVar "charCodesFrom") (EVar "a")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "charCodesOf" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "charCodesOf" ((PVar "s")) (EApp (EApp (EVar "charCodesFrom") (EApp (EVar "stringToChars") (EVar "s"))) (ELit (LInt 0))))
(DTest false "stringToChars of the empty string is an empty array" (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "arrayLength") (EApp (EVar "stringToChars") (ELit (LString ""))))))
(DTest false "stringToChars of the empty string round-trips" (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EVar "stringFromChars") (EApp (EVar "stringToChars") (ELit (LString ""))))))
(DTest false "stringToChars of ASCII yields one Char per byte" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 104)) (ELit (LInt 101)) (ELit (LInt 108)) (ELit (LInt 108)) (ELit (LInt 111)))) (EApp (EVar "charCodesOf") (ELit (LString "hello")))))
(DTest false "stringToChars of a long ASCII string keeps its length" (EApp (EApp (EVar "expectEqual") (ELit (LInt 40))) (EApp (EVar "arrayLength") (EApp (EVar "stringToChars") (ELit (LString "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMN"))))))
(DTest false "stringToChars of a long ASCII string round-trips" (EApp (EApp (EVar "expectEqual") (ELit (LString "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMN"))) (EApp (EVar "stringFromChars") (EApp (EVar "stringToChars") (ELit (LString "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMN"))))))
(DTest false "stringToChars of a 2-byte-only string" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 233)) (ELit (LInt 26085)))) (EApp (EVar "charCodesOf") (ELit (LString "é日")))))
(DTest false "stringToChars of a 4-byte-only string" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 128512)) (ELit (LInt 127881)))) (EApp (EVar "charCodesOf") (ELit (LString "😀🎉")))))
(DTest false "stringToChars of a mixed 1/2/3/4-byte string yields codepoints" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 97)) (ELit (LInt 233)) (ELit (LInt 8364)) (ELit (LInt 128512)) (ELit (LInt 98)))) (EApp (EVar "charCodesOf") (ELit (LString "aé€😀b")))))
(DTest false "stringToChars of a mixed string round-trips" (EApp (EApp (EVar "expectEqual") (ELit (LString "aé€😀b"))) (EApp (EVar "stringFromChars") (EApp (EVar "stringToChars") (ELit (LString "aé€😀b"))))))
(DTest false "stringToChars with a non-ASCII lead byte then ASCII" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 233)) (ELit (LInt 97)) (ELit (LInt 98)) (ELit (LInt 99)))) (EApp (EVar "charCodesOf") (ELit (LString "éabc")))))
(DTest false "stringToChars with ASCII then a 3-byte tail" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 97)) (ELit (LInt 98)) (ELit (LInt 99)) (ELit (LInt 8364)))) (EApp (EVar "charCodesOf") (ELit (LString "abc€")))))
(DTypeSig false "alphabet36" (TyCon "String"))
(DFunDef false "alphabet36" () (ELit (LString "abcdefghijklmnopqrstuvwxyz0123456789")))
(DTest false "indexOf finds a needle at the start of a long string" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 0)))) (EApp (EApp (EVar "indexOf") (ELit (LString "abc"))) (EVar "alphabet36"))))
(DTest false "indexOf finds a needle in the middle of a long string" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 12)))) (EApp (EApp (EVar "indexOf") (ELit (LString "mno"))) (EVar "alphabet36"))))
(DTest false "indexOf finds a needle at the end of a long string" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 33)))) (EApp (EApp (EVar "indexOf") (ELit (LString "789"))) (EVar "alphabet36"))))
(DTest false "indexOf misses a needle absent from a long string" (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "indexOf") (ELit (LString "9a"))) (EVar "alphabet36"))))
(DTest false "lastIndexOf and countOccurrences find one hit at the end" (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 33))) (ELit (LInt 1)))) (ETuple (EApp (EApp (EVar "lastIndexOf") (ELit (LString "789"))) (EVar "alphabet36")) (EApp (EApp (EVar "countOccurrences") (ELit (LString "789"))) (EVar "alphabet36")))))
(DTest false "an empty needle on a long string is at 0, at the end, and counts 0" (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 0))) (EApp (EVar "Some") (ELit (LInt 36))) (ELit (LInt 0)))) (ETuple (EApp (EApp (EVar "indexOf") (ELit (LString ""))) (EVar "alphabet36")) (EApp (EApp (EVar "lastIndexOf") (ELit (LString ""))) (EVar "alphabet36")) (EApp (EApp (EVar "countOccurrences") (ELit (LString ""))) (EVar "alphabet36")))))
(DTest false "a needle equal to a long haystack hits once at 0" (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 0))) (EApp (EVar "Some") (ELit (LInt 0))) (ELit (LInt 1)) (EVar "True"))) (ETuple (EApp (EApp (EVar "indexOf") (EVar "alphabet36")) (EVar "alphabet36")) (EApp (EApp (EVar "lastIndexOf") (EVar "alphabet36")) (EVar "alphabet36")) (EApp (EApp (EVar "countOccurrences") (EVar "alphabet36")) (EVar "alphabet36")) (EApp (EApp (EVar "startsWith") (EVar "alphabet36")) (EVar "alphabet36")))))
(DTest false "a needle longer than a long haystack misses everywhere" (EBlock (DoLet false false (PVar "longer") (EBinOp "++" (EVar "alphabet36") (ELit (LString "!")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EVar "None") (ELit (LInt 0)) (EVar "False") (EVar "False"))) (ETuple (EApp (EApp (EVar "indexOf") (EVar "longer")) (EVar "alphabet36")) (EApp (EApp (EVar "lastIndexOf") (EVar "longer")) (EVar "alphabet36")) (EApp (EApp (EVar "countOccurrences") (EVar "longer")) (EVar "alphabet36")) (EApp (EApp (EVar "startsWith") (EVar "longer")) (EVar "alphabet36")) (EApp (EApp (EVar "endsWith") (EVar "longer")) (EVar "alphabet36")))))))
(DTest false "countOccurrences of an overlapping run takes non-overlapping matches" (EBlock (DoLet false false (PVar "run") (ELit (LString "aaaaaaaaaaaaaaaaaaaaa"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 0))) (EApp (EVar "Some") (EBinOp "-" (EApp (EVar "stringLength") (EVar "run")) (ELit (LInt 3)))) (EBinOp "/" (EApp (EVar "stringLength") (EVar "run")) (ELit (LInt 3))))) (ETuple (EApp (EApp (EVar "indexOf") (ELit (LString "aaa"))) (EVar "run")) (EApp (EApp (EVar "lastIndexOf") (ELit (LString "aaa"))) (EVar "run")) (EApp (EApp (EVar "countOccurrences") (ELit (LString "aaa"))) (EVar "run")))))))
(DTest false "lastIndexOf finds the end hit across a block boundary" (EBlock (DoLet false false (PVar "s") (ELit (LString "abxxxxxxxxxxxxxxxxxxxxxxxxab"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 0))) (EApp (EVar "Some") (EBinOp "-" (EApp (EVar "stringLength") (EVar "s")) (ELit (LInt 2)))) (ELit (LInt 2)))) (ETuple (EApp (EApp (EVar "indexOf") (ELit (LString "ab"))) (EVar "s")) (EApp (EApp (EVar "lastIndexOf") (ELit (LString "ab"))) (EVar "s")) (EApp (EApp (EVar "countOccurrences") (ELit (LString "ab"))) (EVar "s")))))))
(DTest false "a window whose first and last bytes match but whose middle does not" (EBlock (DoLet false false (PVar "hay") (EBinOp "++" (ELit (LString "aYbaYbaXb")) (ELit (LString "qqqqqqqqqq")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 6))) (ELit (LInt 1)))) (ETuple (EApp (EApp (EVar "indexOf") (ELit (LString "aXb"))) (EVar "hay")) (EApp (EApp (EVar "countOccurrences") (ELit (LString "aXb"))) (EVar "hay")))))))
(DTest false "indexOf of a multibyte needle past a block returns a codepoint index" (EBlock (DoLet false false (PVar "s") (ELit (LString "abcdefgé日xyz"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 8))) (EApp (EVar "Some") (ELit (LInt 9))) (EApp (EVar "Some") (ELit (LInt 7))))) (ETuple (EApp (EApp (EVar "indexOf") (ELit (LString "日"))) (EVar "s")) (EApp (EApp (EVar "indexOf") (ELit (LString "xyz"))) (EVar "s")) (EApp (EApp (EVar "lastIndexOf") (ELit (LString "é"))) (EVar "s")))))))
(DTest false "multibyte needles on a long multibyte string" (EBlock (DoLet false false (PVar "t") (ELit (LString "日本語日本語日本語日本語"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 2))) (EApp (EVar "Some") (ELit (LInt 8))) (ELit (LInt 3)))) (ETuple (EApp (EApp (EVar "indexOf") (ELit (LString "語日"))) (EVar "t")) (EApp (EApp (EVar "lastIndexOf") (ELit (LString "語日"))) (EVar "t")) (EApp (EApp (EVar "countOccurrences") (ELit (LString "語日"))) (EVar "t")))))))
(DTest false "startsWith and endsWith on a long string" (EApp (EApp (EVar "expectEqual") (ETuple (EVar "True") (EVar "True") (EVar "False") (EVar "False"))) (ETuple (EApp (EApp (EVar "startsWith") (ELit (LString "abcdefghi"))) (EVar "alphabet36")) (EApp (EApp (EVar "endsWith") (ELit (LString "6789"))) (EVar "alphabet36")) (EApp (EApp (EVar "startsWith") (ELit (LString "bcd"))) (EVar "alphabet36")) (EApp (EApp (EVar "endsWith") (ELit (LString "abc"))) (EVar "alphabet36")))))
(DProp false "indexOf of a prefix is 0" ((pp "s" (TyCon "String"))) (EBinOp "==" (EApp (EApp (EVar "indexOf") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 3))) (EVar "s"))) (EVar "s")) (EApp (EVar "Some") (ELit (LInt 0)))))
(DProp false "lastIndexOf of a two-codepoint suffix ends at the end" ((pp "s" (TyCon "String"))) (EIf (EBinOp "<" (EApp (EVar "stringLength") (EVar "s")) (ELit (LInt 2))) (EVar "True") (EBinOp "==" (EApp (EApp (EVar "lastIndexOf") (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EApp (EVar "stringLength") (EVar "s")) (ELit (LInt 2)))) (EApp (EVar "stringLength") (EVar "s"))) (EVar "s"))) (EVar "s")) (EApp (EVar "Some") (EBinOp "-" (EApp (EVar "stringLength") (EVar "s")) (ELit (LInt 2)))))))
(DTypeSig false "strAndLen" (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "Int"))))
(DFunDef false "strAndLen" ((PVar "s")) (ETuple (EVar "s") (EApp (EVar "stringLength") (EVar "s"))))
(DTest false "stringConcat of no strings is empty" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "")) (ELit (LInt 0)))) (EApp (EVar "strAndLen") (EApp (EVar "stringConcat") (EListLit)))))
(DTest false "stringConcat of one empty string is empty" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "")) (ELit (LInt 0)))) (EApp (EVar "strAndLen") (EApp (EVar "stringConcat") (EListLit (ELit (LString "")))))))
(DTest false "stringConcat of ASCII strings" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "abcdef")) (ELit (LInt 6)))) (EApp (EVar "strAndLen") (EApp (EVar "stringConcat") (EListLit (ELit (LString "ab")) (ELit (LString "cd")) (ELit (LString "ef")))))))
(DTest false "stringConcat skips empty pieces" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "é日")) (ELit (LInt 2)))) (EApp (EVar "strAndLen") (EApp (EVar "stringConcat") (EListLit (ELit (LString "")) (ELit (LString "é")) (ELit (LString "")) (ELit (LString "日")))))))
(DTest false "stringConcat of mixed multibyte pieces counts codepoints" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "é日本😀x")) (ELit (LInt 5)))) (EApp (EVar "strAndLen") (EApp (EVar "stringConcat") (EListLit (ELit (LString "é")) (ELit (LString "日本")) (ELit (LString "😀")) (ELit (LString "x")))))))
(DTest false "toUpper of ASCII" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "HELLO, WORLD")) (ELit (LInt 12)))) (EApp (EVar "strAndLen") (EApp (EVar "toUpper") (ELit (LString "hello, world"))))))
(DTest false "toLower of ASCII" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "hello")) (ELit (LInt 5)))) (EApp (EVar "strAndLen") (EApp (EVar "toLower") (ELit (LString "HeLLo"))))))
(DTest false "toUpper of mixed text uppercases accented letters and keeps other scripts" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "HÉLLO 日本 😀 ABC")) (ELit (LInt 14)))) (EApp (EVar "strAndLen") (EApp (EVar "toUpper") (ELit (LString "héllo 日本 😀 abc"))))))
(DTest false "toLower of mixed text lowercases accented capitals and keeps other scripts" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "école 日本 😀 abc")) (ELit (LInt 14)))) (EApp (EVar "strAndLen") (EApp (EVar "toLower") (ELit (LString "ÉCOLE 日本 😀 ABC"))))))
(DTest false "toUpper of text with one accented letter and no other case" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "日本語 É 😀")) (ELit (LInt 7)))) (EApp (EVar "strAndLen") (EApp (EVar "toUpper") (ELit (LString "日本語 é 😀"))))))
(DTest false "toLower of accented capitals after text with no case" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "日本語éè")) (ELit (LInt 5)))) (EApp (EVar "strAndLen") (EApp (EVar "toLower") (ELit (LString "日本語ÉÈ"))))))
(DTypeSig false "codeAt" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "codeAt" ((PVar "i") (PVar "text")) (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EApp (EVar "toChars") (EVar "text")))))
(DTypeSig false "mediaSigma" (TyCon "Int"))
(DFunDef false "mediaSigma" () (EApp (EVar "charCode") (ELit (LChar "σ"))))
(DTypeSig false "wordFinalSigma" (TyCon "Int"))
(DFunDef false "wordFinalSigma" () (EApp (EVar "charCode") (ELit (LChar "ς"))))
(DTest false "toLower gives sigma when the next chunk of the walk holds a cased letter" (EBlock (DoLet false false (PVar "lowered") (EApp (EVar "toLower") (EBinOp "++" (EApp (EApp (EVar "repeat") (EBinOp "-" (EVar "caseChunk") (ELit (LInt 1)))) (ELit (LString "Α"))) (ELit (LString "ΣΑ"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EVar "mediaSigma")) (EApp (EApp (EVar "codeAt") (EBinOp "-" (EVar "caseChunk") (ELit (LInt 1)))) (EVar "lowered"))))))
(DTest false "toLower gives final sigma when the cased letter is in the previous chunk" (EBlock (DoLet false false (PVar "lowered") (EApp (EVar "toLower") (EBinOp "++" (EApp (EApp (EVar "repeat") (EVar "caseChunk")) (ELit (LString "Α"))) (ELit (LString "Σ"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EVar "wordFinalSigma")) (EApp (EApp (EVar "codeAt") (EVar "caseChunk")) (EVar "lowered"))))))
(DTest false "toUpper and toLower of a 100000-codepoint string keep the walk off the stack" (EBlock (DoLet false false (PVar "text") (EApp (EApp (EVar "repeat") (ELit (LInt 2273))) (ELit (LString "héllo wörld straße ΟΔΥΣΣΕΥΣ 日本語 ﬁx Ünïcödé! ")))) (DoExpr (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "length")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 100012))) (EApp (EVar "stringLength") (EVar "text")))) (ETuple (ELit (LString "toUpper")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 104558))) (EApp (EVar "stringLength") (EApp (EVar "toUpper") (EVar "text"))))) (ETuple (ELit (LString "toLower")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 100012))) (EApp (EVar "stringLength") (EApp (EVar "toLower") (EVar "text"))))))))))
(DTest false "toUpper maps each code point, expanding the one-to-many cases" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "word with sharp s, one-to-many")) (EApp (EApp (EVar "expectEqual") (ELit (LString "STRASSE"))) (EApp (EVar "toUpper") (ELit (LString "straße"))))) (ETuple (ELit (LString "accented letters in a word")) (EApp (EApp (EVar "expectEqual") (ELit (LString "HÉLLO"))) (EApp (EVar "toUpper") (ELit (LString "héllo"))))) (ETuple (ELit (LString "sharp s alone")) (EApp (EApp (EVar "expectEqual") (ELit (LString "SS"))) (EApp (EVar "toUpper") (ELit (LString "ß"))))) (ETuple (ELit (LString "one-to-many: n preceded by apostrophe")) (EApp (EApp (EVar "expectEqual") (ELit (LString "ʼN"))) (EApp (EVar "toUpper") (ELit (LString "ŉ"))))) (ETuple (ELit (LString "one-to-many: j with caron")) (EApp (EApp (EVar "expectEqual") (ELit (LString "J̌"))) (EApp (EVar "toUpper") (ELit (LString "ǰ"))))) (ETuple (ELit (LString "ligature fi")) (EApp (EApp (EVar "expectEqual") (ELit (LString "FI"))) (EApp (EVar "toUpper") (ELit (LString "ﬁ"))))) (ETuple (ELit (LString "ligature ffi")) (EApp (EApp (EVar "expectEqual") (ELit (LString "FFI"))) (EApp (EVar "toUpper") (ELit (LString "ﬃ"))))) (ETuple (ELit (LString "digraph with caron, lower form")) (EApp (EApp (EVar "expectEqual") (ELit (LString "Ǆ"))) (EApp (EVar "toUpper") (ELit (LString "ǆ"))))) (ETuple (ELit (LString "digraph with caron, titlecase form")) (EApp (EApp (EVar "expectEqual") (ELit (LString "Ǆ"))) (EApp (EVar "toUpper") (ELit (LString "ǅ"))))) (ETuple (ELit (LString "dotless i")) (EApp (EApp (EVar "expectEqual") (ELit (LString "I"))) (EApp (EVar "toUpper") (ELit (LString "ı"))))) (ETuple (ELit (LString "ASCII i")) (EApp (EApp (EVar "expectEqual") (ELit (LString "I"))) (EApp (EVar "toUpper") (ELit (LString "i"))))) (ETuple (ELit (LString "one code point to three")) (EApp (EApp (EVar "expectEqual") (ELit (LString "Ϊ́"))) (EApp (EVar "toUpper") (ELit (LString "ΐ"))))) (ETuple (ELit (LString "iota subscript, one to two")) (EApp (EApp (EVar "expectEqual") (ELit (LString "ΑΙ"))) (EApp (EVar "toUpper") (ELit (LString "ᾳ"))))) (ETuple (ELit (LString "Deseret astral letter")) (EApp (EApp (EVar "expectEqual") (ELit (LString "𐐀"))) (EApp (EVar "toUpper") (ELit (LString "𐐨"))))) (ETuple (ELit (LString "Adlam astral letter")) (EApp (EApp (EVar "expectEqual") (ELit (LString "𞤀"))) (EApp (EVar "toUpper") (ELit (LString "𞤢"))))) (ETuple (ELit (LString "combining acute after a letter")) (EApp (EApp (EVar "expectEqual") (ELit (LString "É"))) (EApp (EVar "toUpper") (ELit (LString "é"))))) (ETuple (ELit (LString "empty string")) (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EVar "toUpper") (ELit (LString ""))))) (ETuple (ELit (LString "CJK, emoji and digits are unchanged")) (EApp (EApp (EVar "expectEqual") (ELit (LString "日本 😀 123"))) (EApp (EVar "toUpper") (ELit (LString "日本 😀 123"))))) (ETuple (ELit (LString "mixed text with accent and other scripts")) (EApp (EApp (EVar "expectEqual") (ELit (LString "HÉLLO 👋 WÖRLD"))) (EApp (EVar "toUpper") (ELit (LString "héllo 👋 wörld"))))) (ETuple (ELit (LString "ASCII sentence with mixed case")) (EApp (EApp (EVar "expectEqual") (ELit (LString "HELLO, MEDAKA"))) (EApp (EVar "toUpper") (ELit (LString "Hello, Medaka"))))) (ETuple (ELit (LString "run of ligatures")) (EApp (EApp (EVar "expectEqual") (ELit (LString "FFFIFLFFIFFLSTST"))) (EApp (EVar "toUpper") (ELit (LString "ﬀﬁﬂﬃﬄﬅﬆ"))))) (ETuple (ELit (LString "Georgian Mkhedruli to Mtavruli")) (EApp (EApp (EVar "expectEqual") (ELit (LString "Ა"))) (EApp (EVar "toUpper") (ELit (LString "ა"))))) (ETuple (ELit (LString "Latin letter with a separate upper form")) (EApp (EApp (EVar "expectEqual") (ELit (LString "Ꞔ"))) (EApp (EVar "toUpper") (ELit (LString "ꞔ"))))) (ETuple (ELit (LString "titlecase Dz digraph")) (EApp (EApp (EVar "expectEqual") (ELit (LString "Ǳ"))) (EApp (EVar "toUpper") (ELit (LString "ǲ"))))))))
(DTest false "toLower maps each code point, and sigma takes its final form by context" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "accented capital letters in a word")) (EApp (EApp (EVar "expectEqual") (ELit (LString "héllo"))) (EApp (EVar "toLower") (ELit (LString "HÉLLO"))))) (ETuple (ELit (LString "dotted capital I lowers to i and a dot")) (EApp (EApp (EVar "expectEqual") (ELit (LString "i̇"))) (EApp (EVar "toLower") (ELit (LString "İ"))))) (ETuple (ELit (LString "ASCII capital I")) (EApp (EApp (EVar "expectEqual") (ELit (LString "i"))) (EApp (EVar "toLower") (ELit (LString "I"))))) (ETuple (ELit (LString "titlecase digraph with caron, lower form")) (EApp (EApp (EVar "expectEqual") (ELit (LString "ǆ"))) (EApp (EVar "toLower") (ELit (LString "ǅ"))))) (ETuple (ELit (LString "capital digraph with caron, lower form")) (EApp (EApp (EVar "expectEqual") (ELit (LString "ǆ"))) (EApp (EVar "toLower") (ELit (LString "Ǆ"))))) (ETuple (ELit (LString "Deseret astral capital")) (EApp (EApp (EVar "expectEqual") (ELit (LString "𐐨"))) (EApp (EVar "toLower") (ELit (LString "𐐀"))))) (ETuple (ELit (LString "Adlam astral capital")) (EApp (EApp (EVar "expectEqual") (ELit (LString "𞤢"))) (EApp (EVar "toLower") (ELit (LString "𞤀"))))) (ETuple (ELit (LString "combining acute after a capital letter")) (EApp (EApp (EVar "expectEqual") (ELit (LString "é"))) (EApp (EVar "toLower") (ELit (LString "É"))))) (ETuple (ELit (LString "empty string")) (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EVar "toLower") (ELit (LString ""))))) (ETuple (ELit (LString "Greek word with medial and final sigma")) (EApp (EApp (EVar "expectEqual") (ELit (LString "οδυσσευς"))) (EApp (EVar "toLower") (ELit (LString "ΟΔΥΣΣΕΥΣ"))))) (ETuple (ELit (LString "lone capital sigma with no letter around it")) (EApp (EApp (EVar "expectEqual") (ELit (LString "σ"))) (EApp (EVar "toLower") (ELit (LString "Σ"))))) (ETuple (ELit (LString "final sigma at the end of a word")) (EApp (EApp (EVar "expectEqual") (ELit (LString "ας"))) (EApp (EVar "toLower") (ELit (LString "ΑΣ"))))) (ETuple (ELit (LString "final sigma before a full stop")) (EApp (EApp (EVar "expectEqual") (ELit (LString "ας."))) (EApp (EVar "toLower") (ELit (LString "ΑΣ."))))) (ETuple (ELit (LString "final sigma before a space and a capital")) (EApp (EApp (EVar "expectEqual") (ELit (LString "ας ας"))) (EApp (EVar "toLower") (ELit (LString "ΑΣ ΑΣ"))))) (ETuple (ELit (LString "medial sigma before a capital alpha")) (EApp (EApp (EVar "expectEqual") (ELit (LString "ασα"))) (EApp (EVar "toLower") (ELit (LString "ΑΣΑ"))))) (ETuple (ELit (LString "final sigma before a combining accent")) (EApp (EApp (EVar "expectEqual") (ELit (LString "ας́"))) (EApp (EVar "toLower") (ELit (LString "ΑΣ́"))))) (ETuple (ELit (LString "final sigma after a combining accent")) (EApp (EApp (EVar "expectEqual") (ELit (LString "άς"))) (EApp (EVar "toLower") (ELit (LString "ΆΣ"))))) (ETuple (ELit (LString "medial sigma, a cased letter follows through an accent")) (EApp (EApp (EVar "expectEqual") (ELit (LString "ασ́α"))) (EApp (EVar "toLower") (ELit (LString "ΑΣ́Α"))))) (ETuple (ELit (LString "sigma after a full stop, no cased letter before")) (EApp (EApp (EVar "expectEqual") (ELit (LString ".σ"))) (EApp (EVar "toLower") (ELit (LString ".Σ"))))) (ETuple (ELit (LString "sigma after a digit")) (EApp (EApp (EVar "expectEqual") (ELit (LString "1σ"))) (EApp (EVar "toLower") (ELit (LString "1Σ"))))) (ETuple (ELit (LString "final sigma before a digit")) (EApp (EApp (EVar "expectEqual") (ELit (LString "ας1"))) (EApp (EVar "toLower") (ELit (LString "ΑΣ1"))))) (ETuple (ELit (LString "final sigma before an apostrophe at the end")) (EApp (EApp (EVar "expectEqual") (ELit (LString "ας'"))) (EApp (EVar "toLower") (ELit (LString "ΑΣ'"))))) (ETuple (ELit (LString "medial sigma before an apostrophe and a capital")) (EApp (EApp (EVar "expectEqual") (ELit (LString "ασ'α"))) (EApp (EVar "toLower") (ELit (LString "ΑΣ'Α"))))) (ETuple (ELit (LString "lone sigma before a full stop")) (EApp (EApp (EVar "expectEqual") (ELit (LString "σ."))) (EApp (EVar "toLower") (ELit (LString "Σ."))))) (ETuple (ELit (LString "medial sigma before a capital alpha, nothing before")) (EApp (EApp (EVar "expectEqual") (ELit (LString "σα"))) (EApp (EVar "toLower") (ELit (LString "ΣΑ"))))) (ETuple (ELit (LString "final sigma before a soft hyphen")) (EApp (EApp (EVar "expectEqual") (ELit (LString "ας­"))) (EApp (EVar "toLower") (ELit (LString "ΑΣ­"))))) (ETuple (ELit (LString "final sigma after an ASCII letter")) (EApp (EApp (EVar "expectEqual") (ELit (LString "aς"))) (EApp (EVar "toLower") (ELit (LString "aΣ"))))) (ETuple (ELit (LString "final sigma before an emoji")) (EApp (EApp (EVar "expectEqual") (ELit (LString "ας😀"))) (EApp (EVar "toLower") (ELit (LString "ΑΣ😀"))))) (ETuple (ELit (LString "capital sharp s lowers to sharp s")) (EApp (EApp (EVar "expectEqual") (ELit (LString "ß"))) (EApp (EVar "toLower") (ELit (LString "ẞ"))))) (ETuple (ELit (LString "ASCII capital K, the look-alike of the Kelvin sign")) (EApp (EApp (EVar "expectEqual") (ELit (LString "k"))) (EApp (EVar "toLower") (ELit (LString "K"))))) (ETuple (ELit (LString "capital A with ring, the look-alike of the Angstrom sign")) (EApp (EApp (EVar "expectEqual") (ELit (LString "å"))) (EApp (EVar "toLower") (ELit (LString "Å"))))) (ETuple (ELit (LString "two capital sigmas in a row")) (EApp (EApp (EVar "expectEqual") (ELit (LString "σς"))) (EApp (EVar "toLower") (ELit (LString "ΣΣ"))))) (ETuple (ELit (LString "three capital sigmas in a row")) (EApp (EApp (EVar "expectEqual") (ELit (LString "σσς"))) (EApp (EVar "toLower") (ELit (LString "ΣΣΣ"))))) (ETuple (ELit (LString "Cherokee capital letter lowers to small")) (EApp (EApp (EVar "expectEqual") (ELit (LString "ꮿ"))) (EApp (EVar "toLower") (ELit (LString "Ꮿ"))))) (ETuple (ELit (LString "Cherokee small letter is unchanged")) (EApp (EApp (EVar "expectEqual") (ELit (LString "ꭰ"))) (EApp (EVar "toLower") (ELit (LString "ꭰ"))))) (ETuple (ELit (LString "lowercase sentence is unchanged")) (EApp (EApp (EVar "expectEqual") (ELit (LString "the quick brown fox jumps over the lazy dog the fox"))) (EApp (EVar "toLower") (ELit (LString "the quick brown fox jumps over the lazy dog the fox"))))) (ETuple (ELit (LString "final sigma before a combining ypogegrammeni")) (EApp (EApp (EVar "expectEqual") (ELit (LString "αςͅ"))) (EApp (EVar "toLower") (ELit (LString "ΑΣͅ"))))) (ETuple (ELit (LString "final sigma after a combining ypogegrammeni")) (EApp (EApp (EVar "expectEqual") (ELit (LString "ᾳς"))) (EApp (EVar "toLower") (ELit (LString "ᾼΣ"))))) (ETuple (ELit (LString "Kelvin sign lowers to k")) (EApp (EApp (EVar "expectEqual") (ELit (LString "k"))) (EApp (EVar "toLower") (ELit (LString "K"))))) (ETuple (ELit (LString "Angstrom sign lowers to a with ring")) (EApp (EApp (EVar "expectEqual") (ELit (LString "å"))) (EApp (EVar "toLower") (ELit (LString "Å"))))))))
(DTest false "capitalize titlecases only the first code point" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "first letter only, sharp s later in the word")) (EApp (EApp (EVar "expectEqual") (ELit (LString "Straße"))) (EApp (EVar "capitalize") (ELit (LString "straße"))))) (ETuple (ELit (LString "sharp s first gives the title form Ss")) (EApp (EApp (EVar "expectEqual") (ELit (LString "Ssa"))) (EApp (EVar "capitalize") (ELit (LString "ßa"))))) (ETuple (ELit (LString "digraph with caron first gives titlecase")) (EApp (EApp (EVar "expectEqual") (ELit (LString "ǅungla"))) (EApp (EVar "capitalize") (ELit (LString "ǆungla"))))) (ETuple (ELit (LString "titlecase digraph is already titlecase")) (EApp (EApp (EVar "expectEqual") (ELit (LString "ǅungla"))) (EApp (EVar "capitalize") (ELit (LString "ǅungla"))))) (ETuple (ELit (LString "capital digraph first gives titlecase")) (EApp (EApp (EVar "expectEqual") (ELit (LString "ǅungla"))) (EApp (EVar "capitalize") (ELit (LString "Ǆungla"))))) (ETuple (ELit (LString "accented letter first gives the capital")) (EApp (EApp (EVar "expectEqual") (ELit (LString "Élan"))) (EApp (EVar "capitalize") (ELit (LString "élan"))))) (ETuple (ELit (LString "ASCII word, first letter capitalized")) (EApp (EApp (EVar "expectEqual") (ELit (LString "Hello"))) (EApp (EVar "capitalize") (ELit (LString "hello"))))) (ETuple (ELit (LString "empty string")) (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EVar "capitalize") (ELit (LString ""))))) (ETuple (ELit (LString "ligature fi first gives titlecase Fi")) (EApp (EApp (EVar "expectEqual") (ELit (LString "Fire"))) (EApp (EVar "capitalize") (ELit (LString "ﬁre"))))) (ETuple (ELit (LString "n with apostrophe first, two-code-point title form")) (EApp (EApp (EVar "expectEqual") (ELit (LString "ʼNa"))) (EApp (EVar "capitalize") (ELit (LString "ŉa"))))) (ETuple (ELit (LString "dotless i first gives capital I")) (EApp (EApp (EVar "expectEqual") (ELit (LString "Ia"))) (EApp (EVar "capitalize") (ELit (LString "ıa"))))) (ETuple (ELit (LString "lj digraph first gives titlecase Lj")) (EApp (EApp (EVar "expectEqual") (ELit (LString "ǈa"))) (EApp (EVar "capitalize") (ELit (LString "ǉa"))))) (ETuple (ELit (LString "nj digraph first gives titlecase Nj")) (EApp (EApp (EVar "expectEqual") (ELit (LString "ǋa"))) (EApp (EVar "capitalize") (ELit (LString "ǌa"))))) (ETuple (ELit (LString "dz digraph first gives titlecase Dz")) (EApp (EApp (EVar "expectEqual") (ELit (LString "ǲa"))) (EApp (EVar "capitalize") (ELit (LString "ǳa"))))) (ETuple (ELit (LString "iota subscript first gives its titlecase form")) (EApp (EApp (EVar "expectEqual") (ELit (LString "ᾼa"))) (EApp (EVar "capitalize") (ELit (LString "ᾳa"))))) (ETuple (ELit (LString "astral letter first gives its capital")) (EApp (EApp (EVar "expectEqual") (ELit (LString "𐐀a"))) (EApp (EVar "capitalize") (ELit (LString "𐐨a"))))) (ETuple (ELit (LString "rest of the word is kept as it is")) (EApp (EApp (EVar "expectEqual") (ELit (LString "HELLO"))) (EApp (EVar "capitalize") (ELit (LString "hELLO"))))) (ETuple (ELit (LString "digit first, the letter after it is not capitalized")) (EApp (EApp (EVar "expectEqual") (ELit (LString "1a"))) (EApp (EVar "capitalize") (ELit (LString "1a"))))) (ETuple (ELit (LString "combining accent after the first letter")) (EApp (EApp (EVar "expectEqual") (ELit (LString "Éa"))) (EApp (EVar "capitalize") (ELit (LString "éa"))))) (ETuple (ELit (LString "Georgian Mkhedruli letter keeps its title form")) (EApp (EApp (EVar "expectEqual") (ELit (LString "ა"))) (EApp (EVar "capitalize") (ELit (LString "ა"))))) (ETuple (ELit (LString "sigma first gives capital sigma, rest kept")) (EApp (EApp (EVar "expectEqual") (ELit (LString "Σς"))) (EApp (EVar "capitalize") (ELit (LString "σς"))))))))
(DTest false "toUpper of toLower is not toUpper: the dotted capital I case" (EBlock (DoLet false false (PVar "s") (ELit (LString "İϝl)Ὺ"))) (DoExpr (EApp (EApp (EVar "expectNotEqual") (EApp (EVar "toUpper") (EApp (EVar "toLower") (EVar "s")))) (EApp (EVar "toUpper") (EVar "s"))))))
(DTest false "toLower of toUpper is not toLower: the Cyrillic and Greek counterexample" (EBlock (DoLet false false (PVar "s") (ELit (LString "ҐέЬΑƅᾴᾲṢ"))) (DoExpr (EApp (EApp (EVar "expectNotEqual") (EApp (EVar "toLower") (EApp (EVar "toUpper") (EVar "s")))) (EApp (EVar "toLower") (EVar "s"))))))
(DTest false "toLower does not distribute over concatenation, because final sigma reads what follows" (EBlock (DoLet false false (PVar "a") (ELit (LString "ΑΣ"))) (DoLet false false (PVar "b") (ELit (LString "Α"))) (DoExpr (EApp (EApp (EVar "expectNotEqual") (EApp (EVar "toLower") (EBinOp "++" (EVar "a") (EVar "b")))) (EBinOp "++" (EApp (EVar "toLower") (EVar "a")) (EApp (EVar "toLower") (EVar "b")))))))
(DTest false "toUpper does not keep the code point length: sharp s becomes two code points" (EApp (EApp (EVar "expectNotEqual") (EApp (EVar "stringLength") (EApp (EVar "toUpper") (ELit (LString "ß"))))) (EApp (EVar "stringLength") (ELit (LString "ß")))))
(DTest false "toUpper does not keep the byte length: ligature fi is three bytes and becomes two" (EApp (EApp (EVar "expectNotEqual") (EApp (EVar "byteLength") (EApp (EVar "toUpper") (ELit (LString "ﬁ"))))) (EApp (EVar "byteLength") (ELit (LString "ﬁ")))))
(DProp false "toUpper is idempotent" ((pp "s" (TyCon "String"))) (EBinOp "==" (EApp (EVar "toUpper") (EApp (EVar "toUpper") (EVar "s"))) (EApp (EVar "toUpper") (EVar "s"))))
(DProp false "toLower is idempotent" ((pp "s" (TyCon "String"))) (EBinOp "==" (EApp (EVar "toLower") (EApp (EVar "toLower") (EVar "s"))) (EApp (EVar "toLower") (EVar "s"))))
(DProp false "capitalize is idempotent" ((pp "s" (TyCon "String"))) (EBinOp "==" (EApp (EVar "capitalize") (EApp (EVar "capitalize") (EVar "s"))) (EApp (EVar "capitalize") (EVar "s"))))
(DProp false "toUpper distributes over concatenation" ((pp "a" (TyCon "String")) (pp "b" (TyCon "String"))) (EBinOp "==" (EApp (EVar "toUpper") (EBinOp "++" (EVar "a") (EVar "b"))) (EBinOp "++" (EApp (EVar "toUpper") (EVar "a")) (EApp (EVar "toUpper") (EVar "b")))))
(DProp false "toUpper does not shorten a string in code points" ((pp "s" (TyCon "String"))) (EBinOp ">=" (EApp (EVar "stringLength") (EApp (EVar "toUpper") (EVar "s"))) (EApp (EVar "stringLength") (EVar "s"))))
(DProp false "toLower does not shorten a string in code points" ((pp "s" (TyCon "String"))) (EBinOp ">=" (EApp (EVar "stringLength") (EApp (EVar "toLower") (EVar "s"))) (EApp (EVar "stringLength") (EVar "s"))))
(DProp false "capitalize is the first code point capitalized and the rest unchanged" ((pp "s" (TyCon "String"))) (EBinOp "==" (EApp (EVar "capitalize") (EVar "s")) (EBinOp "++" (EApp (EVar "capitalize") (EApp (EApp (EVar "take") (ELit (LInt 1))) (EVar "s"))) (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EVar "s")))))
(DTest false "charToStr of an ASCII char" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "a")) (ELit (LInt 1)))) (EApp (EVar "strAndLen") (EApp (EVar "charToStr") (ELit (LChar "a"))))))
(DTest false "charToStr of a two-byte char" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "é")) (ELit (LInt 1)))) (EApp (EVar "strAndLen") (EApp (EVar "charToStr") (ELit (LChar "é"))))))
(DTest false "charToStr of a three-byte char" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "日")) (ELit (LInt 1)))) (EApp (EVar "strAndLen") (EApp (EVar "charToStr") (ELit (LChar "日"))))))
(DTest false "charToStr of a four-byte char" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "😀")) (ELit (LInt 1)))) (EApp (EVar "strAndLen") (EApp (EVar "charToStr") (ELit (LChar "😀"))))))
(DTypeSig false "cursorCodes" (TyFun (TyCon "StrCursor") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "cursorCodes" ((PVar "c")) (EMatch (EApp (EVar "nextChar") (EVar "c")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PTuple (PVar "ch") (PVar "rest"))) () (EBinOp "::" (EApp (EVar "charCode") (EVar "ch")) (EApp (EVar "cursorCodes") (EVar "rest"))))))
(DTypeSig false "advance" (TyFun (TyCon "Int") (TyFun (TyCon "StrCursor") (TyCon "StrCursor"))))
(DFunDef false "advance" ((PLit (LInt 0)) (PVar "c")) (EVar "c"))
(DFunDef false "advance" ((PVar "n") (PVar "c")) (EMatch (EApp (EVar "nextChar") (EVar "c")) (arm (PCon "None") () (EVar "c")) (arm (PCon "Some" (PTuple PWild (PVar "rest"))) () (EApp (EApp (EVar "advance") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "rest")))))
(DTypeSig false "cursorRebuild" (TyFun (TyCon "StrCursor") (TyCon "String")))
(DFunDef false "cursorRebuild" ((PVar "c")) (EMatch (EApp (EVar "nextChar") (EVar "c")) (arm (PCon "None") () (ELit (LString ""))) (arm (PCon "Some" (PTuple (PVar "ch") (PVar "rest"))) () (EBinOp "++" (EApp (EVar "charToStr") (EVar "ch")) (EApp (EVar "cursorRebuild") (EVar "rest"))))))
(DTest false "nextChar walks ASCII" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 97)) (ELit (LInt 98)) (ELit (LInt 99)))) (EApp (EVar "cursorCodes") (EApp (EVar "startCursor") (ELit (LString "abc"))))))
(DTest false "nextChar walks 1-, 2-, 3- and 4-byte codepoints" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 97)) (ELit (LInt 233)) (ELit (LInt 26085)) (ELit (LInt 128512)))) (EApp (EVar "cursorCodes") (EApp (EVar "startCursor") (ELit (LString "aé日😀"))))))
(DTest false "nextChar on the empty string is None" (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EVar "cursorCodes") (EApp (EVar "startCursor") (ELit (LString ""))))))
(DTest false "nextChar at the end of the string is None" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EVar "startCursor") (ELit (LString "aé日😀"))) (EApp (EVar "advance") (ELit (LInt 4)))) (EVar "nextChar")) (EVar "isNone")) (EVar "expectTrue")))
(DTest false "walking with nextChar rebuilds the string" (EApp (EApp (EVar "expectEqual") (ELit (LString "aé日😀 end"))) (EApp (EVar "cursorRebuild") (EApp (EVar "startCursor") (ELit (LString "aé日😀 end"))))))
(DTest false "sliceBetween across multibyte characters" (EBlock (DoLet false false (PVar "c") (EApp (EVar "startCursor") (ELit (LString "aé日😀z")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ELit (LString "é日😀"))) (EApp (EApp (EVar "sliceBetween") (EApp (EApp (EVar "advance") (ELit (LInt 1))) (EVar "c"))) (EApp (EApp (EVar "advance") (ELit (LInt 4))) (EVar "c")))))))
(DTest false "sliceBetween of a cursor with itself is empty" (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "advance") (ELit (LInt 2))) (EApp (EVar "startCursor") (ELit (LString "aé日"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "")) (ELit (LInt 0)))) (EApp (EVar "strAndLen") (EApp (EApp (EVar "sliceBetween") (EVar "c")) (EVar "c")))))))
(DTest false "sliceBetween from the start to the end is the whole string" (EBlock (DoLet false false (PVar "c") (EApp (EVar "startCursor") (ELit (LString "aé日😀")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "aé日😀")) (ELit (LInt 4)))) (EApp (EVar "strAndLen") (EApp (EApp (EVar "sliceBetween") (EVar "c")) (EApp (EApp (EVar "advance") (ELit (LInt 4))) (EVar "c"))))))))
(DTest false "sliceBetween keeps the codepoint count of the slice" (EBlock (DoLet false false (PVar "c") (EApp (EVar "startCursor") (ELit (LString "aé日😀z")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "é日")) (ELit (LInt 2)))) (EApp (EVar "strAndLen") (EApp (EApp (EVar "sliceBetween") (EApp (EApp (EVar "advance") (ELit (LInt 1))) (EVar "c"))) (EApp (EApp (EVar "advance") (ELit (LInt 3))) (EVar "c"))))))))
(DTest false "a cursor from another string that bounds a valid range slices" (EBlock (DoLet false false (PVar "other") (EApp (EApp (EVar "advance") (ELit (LInt 1))) (EApp (EVar "startCursor") (ELit (LString "xy"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ELit (LString "h"))) (EApp (EApp (EVar "sliceBetween") (EApp (EVar "startCursor") (ELit (LString "héllo")))) (EVar "other"))))))
(DTest false "replaceOnce names only the first line of a long multi-line old text" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "expected 1 occurrence of `")) (EApp (EVar "$core.display") (EApp (EApp (EVar "take") (ELit (LInt 60))) (EApp (EApp (EVar "repeat") (ELit (LInt 70))) (ELit (LString "a")))))) (ELit (LString "…`, found 0"))))) (EApp (EApp (EApp (EVar "replaceOnce") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "repeat") (ELit (LInt 70))) (ELit (LString "a"))))) (ELit (LString "\nsecond")))) (ELit (LString "x"))) (ELit (LString "nothing")))))
(DTest false "replaceOnce quotes an uncut needle with no ellipsis" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "expected 1 occurrence of `z`, found 0")))) (EApp (EApp (EApp (EVar "replaceOnce") (ELit (LString "z"))) (ELit (LString "Z"))) (ELit (LString "hello")))))
(DTest false "replaceOnce quotes a needle of exactly 60 characters with no ellipsis" (EBlock (DoLet false false (PVar "needle") (EApp (EApp (EVar "repeat") (ELit (LInt 60))) (ELit (LString "a")))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "expected 1 occurrence of `")) (EApp (EVar "$core.display") (EVar "needle"))) (ELit (LString "`, found 0"))))) (EApp (EApp (EApp (EVar "replaceOnce") (EVar "needle")) (ELit (LString "x"))) (ELit (LString "nothing")))))))
(DTest false "replaceOnce cuts a 61-character needle to 60 with an ellipsis" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "expected 1 occurrence of `")) (EApp (EVar "$core.display") (EApp (EApp (EVar "repeat") (ELit (LInt 60))) (ELit (LString "a"))))) (ELit (LString "…`, found 0"))))) (EApp (EApp (EApp (EVar "replaceOnce") (EApp (EApp (EVar "repeat") (ELit (LInt 61))) (ELit (LString "a")))) (ELit (LString "x"))) (ELit (LString "nothing")))))
(DTest false "replaceOnce quotes the first line of a multi-line needle with an ellipsis" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "expected 1 occurrence of `first…`, found 0")))) (EApp (EApp (EApp (EVar "replaceOnce") (ELit (LString "first\nsecond"))) (ELit (LString "x"))) (ELit (LString "nothing")))))
(DTest false "replaceOnce quotes an empty needle with no ellipsis" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "expected 1 occurrence of ``, found 0")))) (EApp (EApp (EApp (EVar "replaceOnce") (ELit (LString ""))) (ELit (LString "x"))) (ELit (LString "hello")))))
(DTest false "replaceOnce counts non-overlapping occurrences" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "baa")))) (EApp (EApp (EApp (EVar "replaceOnce") (ELit (LString "aaa"))) (ELit (LString "b"))) (ELit (LString "aaaaa")))))
(DTest false "cutBetween counts codepoints, not bytes" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ETuple (ELit (LString "é")) (ELit (LString "ü")) (ELit (LString "ö"))))) (EApp (EApp (EApp (EVar "cutBetween") (ELit (LString "<"))) (ELit (LString ">"))) (ELit (LString "é<ü>ö")))))
(DTest false "toFixed rounds the exact binary value, so 2.675 gives 2.67" (EApp (EApp (EVar "expectEqual") (ELit (LString "2.67"))) (EApp (EApp (EVar "toFixed") (ELit (LInt 2))) (ELit (LFloat 2.675)))))
(DTest false "toFixed sends exact ties to the even digit" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "0.12")) (ELit (LString "0.38")) (ELit (LString "0.62")))) (EListLit (EApp (EApp (EVar "toFixed") (ELit (LInt 2))) (ELit (LFloat 0.125))) (EApp (EApp (EVar "toFixed") (ELit (LInt 2))) (ELit (LFloat 0.375))) (EApp (EApp (EVar "toFixed") (ELit (LInt 2))) (ELit (LFloat 0.625))))))
(DTest false "toFixed keeps the sign of negative zero and of a value that rounds to zero" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "-0.00")) (ELit (LString "-0")))) (EListLit (EApp (EApp (EVar "toFixed") (ELit (LInt 2))) (EUnOp "-" (ELit (LFloat 0.0)))) (EApp (EApp (EVar "toFixed") (ELit (LInt 0))) (EUnOp "-" (ELit (LFloat 0.4)))))))
(DTest false "toFixed treats a negative digit count as 0" (EApp (EApp (EVar "expectEqual") (ELit (LString "2"))) (EApp (EApp (EVar "toFixed") (EUnOp "-" (ELit (LInt 1)))) (ELit (LFloat 1.5)))))
(DTest false "toFixed clamps the digit count to 100" (EApp (EApp (EVar "expectEqual") (EBinOp "++" (ELit (LString "1.5")) (EApp (EApp (EVar "repeat") (ELit (LInt 99))) (ELit (LString "0"))))) (EApp (EApp (EVar "toFixed") (ELit (LInt 120))) (ELit (LFloat 1.5)))))
(DTest false "toFixed prints NaN and the infinities as floatToString does" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "nan")) (ELit (LString "inf")) (ELit (LString "-inf")))) (EListLit (EApp (EApp (EVar "toFixed") (ELit (LInt 2))) (EBinOp "/" (ELit (LFloat 0.0)) (ELit (LFloat 0.0)))) (EApp (EApp (EVar "toFixed") (ELit (LInt 2))) (EBinOp "/" (ELit (LFloat 1.0)) (ELit (LFloat 0.0)))) (EApp (EApp (EVar "toFixed") (ELit (LInt 2))) (EBinOp "/" (EUnOp "-" (ELit (LFloat 1.0))) (ELit (LFloat 0.0)))))))
(DTest false "toSignificant sends an exact tie to the even digit" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "2")) (ELit (LString "0.12")) (ELit (LString "489584")) (ELit (LString "1707.43")))) (EListLit (EApp (EApp (EVar "toSignificant") (ELit (LInt 1))) (ELit (LFloat 2.5))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 2))) (ELit (LFloat 0.125))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 489583.5))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 1707.435))))))
(DTest false "toSignificant rounds the exact binary value, not the shortest decimal" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "99999.9")) (ELit (LString "0.000999")) (ELit (LString "1.234e+04")) (ELit (LString "9.99999e-08")))) (EListLit (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 99999.95))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 3))) (ELit (LFloat 0.0009995))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 4))) (ELit (LFloat 12345.0))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 9.999995e-08))))))
(DTest false "toSignificant drops trailing zeros and the point with them" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "2")) (ELit (LString "0.5")) (ELit (LString "100000")) (ELit (LString "0.0001")))) (EListLit (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 2.0))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 0.5))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 100000.0))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 0.0001))))))
(DTest false "toSignificant uses fixed notation for exponents from -4 below the digit count" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "12345")) (ELit (LString "123456789012")) (ELit (LString "0.000123457")))) (EListLit (EApp (EApp (EVar "toSignificant") (ELit (LInt 5))) (ELit (LFloat 12345.0))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 12))) (ELit (LFloat 123456789012.0))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 0.000123456789))))))
(DTest false "toSignificant writes exponent notation with a sign and two digits at least" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "1e+06")) (ELit (LString "1.23e+06")) (ELit (LString "1e-05")) (ELit (LString "1.5e-05")) (ELit (LString "1e+100")) (ELit (LString "1.23457e+11")))) (EListLit (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 1000000.0))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 3))) (ELit (LFloat 1234567.0))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 1e-05))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 1.5e-05))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 1e+100))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 123456789012.0))))))
(DTest false "toSignificant carries a rounded-up digit into the next exponent" (EApp (EApp (EVar "expectEqual") (ELit (LString "1e+06"))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 999999.5)))))
(DTest false "toSignificant writes zero and negative zero" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "0")) (ELit (LString "-0")))) (EListLit (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 0.0))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (EUnOp "-" (ELit (LFloat 0.0)))))))
(DTest false "toSignificant keeps the sign of a negative value" (EApp (EApp (EVar "expectEqual") (ELit (LString "-123457"))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (EUnOp "-" (ELit (LFloat 123456.789))))))
(DTest false "toSignificant shows the exact binary value of 0.1 at 17 digits" (EApp (EApp (EVar "expectEqual") (ELit (LString "0.10000000000000001"))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 17))) (ELit (LFloat 0.1)))))
(DTest false "toSignificant handles a subnormal and the largest Float" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "9.99989e-321")) (ELit (LString "4.94066e-324")) (ELit (LString "1.79769e+308")))) (EListLit (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 1e-320))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 5e-324))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 1.7976931348623157e+308))))))
(DTest false "toSignificant counts a digit count below 1 as 1" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "4")) (ELit (LString "4")))) (EListLit (EApp (EApp (EVar "toSignificant") (ELit (LInt 0))) (ELit (LFloat 3.7))) (EApp (EApp (EVar "toSignificant") (EUnOp "-" (ELit (LInt 5)))) (ELit (LFloat 3.7))))))
(DTest false "toSignificant clamps the digit count to 100" (EApp (EApp (EVar "expectEqual") (ELit (LString "0.1000000000000000055511151231257827021181583404541015625"))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 500))) (ELit (LFloat 0.1)))))
(DTest false "toSignificant prints NaN and the infinities as floatToString does" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "nan")) (ELit (LString "inf")) (ELit (LString "-inf")))) (EListLit (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (EBinOp "/" (ELit (LFloat 0.0)) (ELit (LFloat 0.0)))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (EBinOp "/" (ELit (LFloat 1.0)) (ELit (LFloat 0.0)))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (EBinOp "/" (EUnOp "-" (ELit (LFloat 1.0))) (ELit (LFloat 0.0)))))))
(DTest false "groupThousands groups the digits in threes from the right" (EApp (EApp (EVar "expectEqual") (ELit (LString "1,234,567"))) (EApp (EVar "groupThousands") (ELit (LInt 1234567)))))
(DTest false "groupThousands leaves values under 1000 in magnitude unchanged" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "0")) (ELit (LString "999")) (ELit (LString "-999")))) (EListLit (EApp (EVar "groupThousands") (ELit (LInt 0))) (EApp (EVar "groupThousands") (ELit (LInt 999))) (EApp (EVar "groupThousands") (EUnOp "-" (ELit (LInt 999)))))))
(DTest false "groupThousands keeps the minus sign in front of the groups" (EApp (EApp (EVar "expectEqual") (ELit (LString "-1,234,567"))) (EApp (EVar "groupThousands") (EUnOp "-" (ELit (LInt 1234567))))))
(DTest false "groupThousands puts a comma at each group boundary" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "1,000,000")) (ELit (LString "10,000")))) (EListLit (EApp (EVar "groupThousands") (ELit (LInt 1000000))) (EApp (EVar "groupThousands") (ELit (LInt 10000))))))
(DTest false "groupThousands writes the most negative Int from its digits" (EApp (EApp (EVar "expectEqual") (ELit (LString "-4,611,686,018,427,387,904"))) (EApp (EVar "groupThousands") (EVar "intMinBound"))))
(DTest false "dedent reads a raw block indented under its opening quotes" (EBlock (DoLet false false (PVar "block") (ELit (LString "\n        foo = 1\n        bar = 2\n        "))) (DoExpr (EApp (EApp (EVar "expectEqual") (ELit (LString "foo = 1\nbar = 2\n"))) (EApp (EVar "dedent") (EVar "block"))))))
(DTest false "dedent drops one leading newline and no more" (EApp (EApp (EVar "expectEqual") (ELit (LString "\nx"))) (EApp (EVar "dedent") (ELit (LString "\n\nx")))))
(DTest false "dedent removes the margin every line shares and keeps the rest" (EApp (EApp (EVar "expectEqual") (ELit (LString "a\n  b\n"))) (EApp (EVar "dedent") (ELit (LString "  a\n    b\n")))))
(DTest false "dedent leaves a mixed tab-and-space margin alone" (EApp (EApp (EVar "expectEqual") (ELit (LString "    a\n\t  b\n"))) (EApp (EVar "dedent") (ELit (LString "    a\n\t  b\n")))))
(DTest false "dedent with a tab against spaces removes nothing" (EApp (EApp (EVar "expectEqual") (ELit (LString "\tx\n  y\n"))) (EApp (EVar "dedent") (ELit (LString "\tx\n  y\n")))))
(DTest false "dedent removes a tab-and-space margin shared by every line" (EApp (EApp (EVar "expectEqual") (ELit (LString "x\ny\n"))) (EApp (EVar "dedent") (ELit (LString "  \tx\n  \ty\n")))))
(DTest false "dedent empties blank and whitespace-only lines" (EApp (EApp (EVar "expectEqual") (ELit (LString "a\n\n b\n\n"))) (EApp (EVar "dedent") (ELit (LString "  a\n\n   b\n  \n")))))
(DTest false "dedent keeps a blank middle line empty" (EApp (EApp (EVar "expectEqual") (ELit (LString "a\n\nb\n"))) (EApp (EVar "dedent") (ELit (LString "  a\n\t\n  b\n")))))
(DTest false "dedent treats a CR as ordinary content, so a CRLF margin is empty" (EApp (EApp (EVar "expectEqual") (ELit (LString "\r\n  a\r\n  b\r\n"))) (EApp (EVar "dedent") (ELit (LString "\r\n  a\r\n  b\r\n")))))
(DTest false "dedent of an empty string is empty" (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EVar "dedent") (ELit (LString "")))))
(DTest false "dedent of only whitespace is empty" (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EVar "dedent") (ELit (LString "   ")))))
(DTest false "dedent keeps a last line with no newline without one" (EApp (EApp (EVar "expectEqual") (ELit (LString "a\nb"))) (EApp (EVar "dedent") (ELit (LString "  a\n  b")))))
(DTest false "dedent empties a whitespace-only last line with no newline" (EApp (EApp (EVar "expectEqual") (ELit (LString "a\n"))) (EApp (EVar "dedent") (ELit (LString "  a\n   ")))))
(DTest false "dedent leaves text with no shared margin alone" (EApp (EApp (EVar "expectEqual") (ELit (LString "a\n  b"))) (EApp (EVar "dedent") (ELit (LString "a\n  b")))))
(DTest false "indent prefixes each line that is not blank" (EApp (EApp (EVar "expectEqual") (ELit (LString "> a\n> b"))) (EApp (EApp (EVar "indent") (ELit (LString "> "))) (ELit (LString "a\nb")))))
(DTest false "indent leaves blank and whitespace-only lines exactly as they are" (EApp (EApp (EVar "expectEqual") (ELit (LString "> a\n\n  \n> b"))) (EApp (EApp (EVar "indent") (ELit (LString "> "))) (ELit (LString "a\n\n  \nb")))))
(DTest false "indent leaves a tab-only line exactly as it is" (EApp (EApp (EVar "expectEqual") (ELit (LString "> a\n\t\n> b\n"))) (EApp (EApp (EVar "indent") (ELit (LString "> "))) (ELit (LString "a\n\t\nb\n")))))
(DTest false "indent keeps the line endings and adds none to a last line" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "> a\n")) (ELit (LString "> a")))) (EListLit (EApp (EApp (EVar "indent") (ELit (LString "> "))) (ELit (LString "a\n"))) (EApp (EApp (EVar "indent") (ELit (LString "> "))) (ELit (LString "a"))))))
(DTest false "indent leaves a CRLF blank line alone" (EApp (EApp (EVar "expectEqual") (ELit (LString "> a\r\n\r\n> b\r\n"))) (EApp (EApp (EVar "indent") (ELit (LString "> "))) (ELit (LString "a\r\n\r\nb\r\n")))))
(DTest false "indent ends a line at a lone CR" (EApp (EApp (EVar "expectEqual") (ELit (LString "> a\r> b"))) (EApp (EApp (EVar "indent") (ELit (LString "> "))) (ELit (LString "a\rb")))))
(DTest false "indent treats Unicode whitespace-only lines as blank" (EApp (EApp (EVar "expectEqual") (ELit (LString "> a\n \n　\n> b"))) (EApp (EApp (EVar "indent") (ELit (LString "> "))) (ELit (LString "a\n \n　\nb")))))
(DTest false "indent ends a line at each separator Python splits on" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "vt")) (EApp (EApp (EVar "expectEqual") (ELit (LString "> a\u{0b}> b"))) (EApp (EApp (EVar "indent") (ELit (LString "> "))) (ELit (LString "a\u{0b}b"))))) (ETuple (ELit (LString "ff")) (EApp (EApp (EVar "expectEqual") (ELit (LString "> a\u{0c}> b"))) (EApp (EApp (EVar "indent") (ELit (LString "> "))) (ELit (LString "a\u{0c}b"))))) (ETuple (ELit (LString "fs")) (EApp (EApp (EVar "expectEqual") (ELit (LString "> a\u{1c}> b"))) (EApp (EApp (EVar "indent") (ELit (LString "> "))) (ELit (LString "a\u{1c}b"))))) (ETuple (ELit (LString "nel")) (EApp (EApp (EVar "expectEqual") (ELit (LString "> a> b"))) (EApp (EApp (EVar "indent") (ELit (LString "> "))) (ELit (LString "ab"))))) (ETuple (ELit (LString "ls")) (EApp (EApp (EVar "expectEqual") (ELit (LString "> a > b"))) (EApp (EApp (EVar "indent") (ELit (LString "> "))) (ELit (LString "a b"))))) (ETuple (ELit (LString "ps")) (EApp (EApp (EVar "expectEqual") (ELit (LString "> a > b"))) (EApp (EApp (EVar "indent") (ELit (LString "> "))) (ELit (LString "a b"))))))))
(DTest false "indent of an empty string is empty" (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EApp (EVar "indent") (ELit (LString "> "))) (ELit (LString "")))))
(DTest false "indent prefixes a line that starts with a tab" (EApp (EApp (EVar "expectEqual") (ELit (LString "    x\n\n    \ty\n"))) (EApp (EApp (EVar "indent") (ELit (LString "    "))) (ELit (LString "x\n\n\ty\n")))))
(DTest false "indent with an empty prefix leaves the text alone" (EApp (EApp (EVar "expectEqual") (ELit (LString "a\n b"))) (EApp (EApp (EVar "indent") (ELit (LString ""))) (ELit (LString "a\n b")))))
(DTypeSig false "isWide" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isWide" ((PVar "c")) (EBinOp ">=" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 128))))
(DTypeSig false "isNarrow" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isNarrow" ((PVar "c")) (EBinOp "<" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 128))))
(DTest false "the character predicates on the empty string" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EApp (EVar "S.takeWhile") (EVar "S.isDigit")) (ELit (LString "")))) (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EApp (EVar "S.dropWhile") (EVar "S.isDigit")) (ELit (LString "")))) (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "")) (ELit (LString "")))) (EApp (EApp (EVar "S.span") (EVar "S.isDigit")) (ELit (LString "")))) (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EApp (EVar "S.takeWhileEnd") (EVar "S.isDigit")) (ELit (LString "")))) (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EApp (EVar "S.dropWhileEnd") (EVar "S.isDigit")) (ELit (LString "")))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "S.all") (EVar "S.isDigit")) (ELit (LString "")))) (EApp (EVar "expectFalse") (EApp (EApp (EVar "S.any") (EVar "S.isDigit")) (ELit (LString "")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "S.find") (EVar "S.isDigit")) (ELit (LString "")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "S.findIndex") (EVar "S.isDigit")) (ELit (LString "")))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EApp (EVar "S.countWhere") (EVar "S.isDigit")) (ELit (LString "")))) (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EVar "S.chars") (ELit (LString "")))))))
(DTest false "the character predicates when every character satisfies it" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "123"))) (EApp (EApp (EVar "S.takeWhile") (EVar "S.isDigit")) (ELit (LString "123")))) (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EApp (EVar "S.dropWhile") (EVar "S.isDigit")) (ELit (LString "123")))) (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "123")) (ELit (LString "")))) (EApp (EApp (EVar "S.span") (EVar "S.isDigit")) (ELit (LString "123")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "123"))) (EApp (EApp (EVar "S.takeWhileEnd") (EVar "S.isDigit")) (ELit (LString "123")))) (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EApp (EVar "S.dropWhileEnd") (EVar "S.isDigit")) (ELit (LString "123")))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "S.all") (EVar "S.isDigit")) (ELit (LString "123")))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "S.any") (EVar "S.isDigit")) (ELit (LString "123")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LChar "1")))) (EApp (EApp (EVar "S.find") (EVar "S.isDigit")) (ELit (LString "123")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 0)))) (EApp (EApp (EVar "S.findIndex") (EVar "S.isDigit")) (ELit (LString "123")))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 3))) (EApp (EApp (EVar "S.countWhere") (EVar "S.isDigit")) (ELit (LString "123")))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LChar "1")) (ELit (LChar "2")) (ELit (LChar "3")))) (EApp (EVar "S.chars") (ELit (LString "123")))))))
(DTest false "the character predicates when no character satisfies it" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EApp (EVar "S.takeWhile") (EVar "S.isDigit")) (ELit (LString "abc")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "abc"))) (EApp (EApp (EVar "S.dropWhile") (EVar "S.isDigit")) (ELit (LString "abc")))) (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "")) (ELit (LString "abc")))) (EApp (EApp (EVar "S.span") (EVar "S.isDigit")) (ELit (LString "abc")))) (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EApp (EVar "S.takeWhileEnd") (EVar "S.isDigit")) (ELit (LString "abc")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "abc"))) (EApp (EApp (EVar "S.dropWhileEnd") (EVar "S.isDigit")) (ELit (LString "abc")))) (EApp (EVar "expectFalse") (EApp (EApp (EVar "S.all") (EVar "S.isDigit")) (ELit (LString "abc")))) (EApp (EVar "expectFalse") (EApp (EApp (EVar "S.any") (EVar "S.isDigit")) (ELit (LString "abc")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "S.find") (EVar "S.isDigit")) (ELit (LString "abc")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "S.findIndex") (EVar "S.isDigit")) (ELit (LString "abc")))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EApp (EVar "S.countWhere") (EVar "S.isDigit")) (ELit (LString "abc")))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LChar "a")) (ELit (LChar "b")) (ELit (LChar "c")))) (EApp (EVar "S.chars") (ELit (LString "abc")))))))
(DTest false "a prefix run ends exactly after a two-, three- or four-byte character" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "é"))) (EApp (EApp (EVar "S.takeWhile") (EVar "isWide")) (ELit (LString "éa")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "a"))) (EApp (EApp (EVar "S.dropWhile") (EVar "isWide")) (ELit (LString "éa")))) (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "é")) (ELit (LString "a")))) (EApp (EApp (EVar "S.span") (EVar "isWide")) (ELit (LString "éa")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "€"))) (EApp (EApp (EVar "S.takeWhile") (EVar "isWide")) (ELit (LString "€a")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "a"))) (EApp (EApp (EVar "S.dropWhile") (EVar "isWide")) (ELit (LString "€a")))) (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "€")) (ELit (LString "a")))) (EApp (EApp (EVar "S.span") (EVar "isWide")) (ELit (LString "€a")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "😀"))) (EApp (EApp (EVar "S.takeWhile") (EVar "isWide")) (ELit (LString "😀a")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "a"))) (EApp (EApp (EVar "S.dropWhile") (EVar "isWide")) (ELit (LString "😀a")))) (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "😀")) (ELit (LString "a")))) (EApp (EApp (EVar "S.span") (EVar "isWide")) (ELit (LString "😀a")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "é€😀"))) (EApp (EApp (EVar "S.takeWhile") (EVar "isWide")) (ELit (LString "é€😀x")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "x"))) (EApp (EApp (EVar "S.dropWhile") (EVar "isWide")) (ELit (LString "é€😀x")))))))
(DTest false "a suffix run starts exactly at a two-, three- or four-byte character" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "é"))) (EApp (EApp (EVar "S.takeWhileEnd") (EVar "isWide")) (ELit (LString "aé")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "a"))) (EApp (EApp (EVar "S.dropWhileEnd") (EVar "isWide")) (ELit (LString "aé")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "€"))) (EApp (EApp (EVar "S.takeWhileEnd") (EVar "isWide")) (ELit (LString "a€")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "a"))) (EApp (EApp (EVar "S.dropWhileEnd") (EVar "isWide")) (ELit (LString "a€")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "😀"))) (EApp (EApp (EVar "S.takeWhileEnd") (EVar "isWide")) (ELit (LString "a😀")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "a"))) (EApp (EApp (EVar "S.dropWhileEnd") (EVar "isWide")) (ELit (LString "a😀")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "é€😀"))) (EApp (EApp (EVar "S.takeWhileEnd") (EVar "isWide")) (ELit (LString "xé€😀")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "x"))) (EApp (EApp (EVar "S.dropWhileEnd") (EVar "isWide")) (ELit (LString "xé€😀")))))))
(DTest false "a run of ASCII around wide characters is cut at the wide ones" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "a"))) (EApp (EApp (EVar "S.takeWhile") (EVar "isNarrow")) (ELit (LString "aé€😀b")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "é€😀b"))) (EApp (EApp (EVar "S.dropWhile") (EVar "isNarrow")) (ELit (LString "aé€😀b")))) (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "a")) (ELit (LString "é€😀b")))) (EApp (EApp (EVar "S.span") (EVar "isNarrow")) (ELit (LString "aé€😀b")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "b"))) (EApp (EApp (EVar "S.takeWhileEnd") (EVar "isNarrow")) (ELit (LString "aé€😀b")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "aé€😀"))) (EApp (EApp (EVar "S.dropWhileEnd") (EVar "isNarrow")) (ELit (LString "aé€😀b")))) (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EApp (EVar "S.takeWhile") (EVar "isWide")) (ELit (LString "aé€😀b")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "aé€😀b"))) (EApp (EApp (EVar "S.dropWhile") (EVar "isWide")) (ELit (LString "aé€😀b")))))))
(DTest false "all, any and find see wide characters" (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectTrue") (EApp (EApp (EVar "S.all") (EVar "isWide")) (ELit (LString "é€😀")))) (EApp (EVar "expectFalse") (EApp (EApp (EVar "S.all") (EVar "isWide")) (ELit (LString "é€😀x")))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "S.any") (EVar "isWide")) (ELit (LString "ab😀")))) (EApp (EVar "expectFalse") (EApp (EApp (EVar "S.any") (EVar "isWide")) (ELit (LString "abc")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LChar "é")))) (EApp (EApp (EVar "S.find") (EVar "isWide")) (ELit (LString "abé")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LChar "€")))) (EApp (EApp (EVar "S.find") (EVar "isWide")) (ELit (LString "ab€c")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LChar "😀")))) (EApp (EApp (EVar "S.find") (EVar "isWide")) (ELit (LString "ab😀")))))))
(DTest false "findIndex counts characters, not bytes" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 3)))) (EApp (EApp (EVar "S.findIndex") (EVar "S.isDigit")) (ELit (LString "é€😀7")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 2)))) (EApp (EApp (EVar "S.findIndex") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LChar "😀"))))) (ELit (LString "é€😀7")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 4)))) (EApp (EApp (EVar "S.findIndex") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LChar "7"))))) (ELit (LString "aé€😀7")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 1)))) (EApp (EApp (EVar "S.findIndex") (EVar "isWide")) (ELit (LString "a😀")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "S.findIndex") (EVar "S.isDigit")) (ELit (LString "é€😀")))))))
(DTest false "countWhere counts wide characters once each" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 3))) (EApp (EApp (EVar "S.countWhere") (EVar "isWide")) (ELit (LString "aé€😀b")))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 4))) (EApp (EApp (EVar "S.countWhere") (EVar "isWide")) (ELit (LString "😀😀é€")))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 3))) (EApp (EApp (EVar "S.countWhere") (EVar "S.isDigit")) (ELit (LString "é1€2😀3")))))))
(DTest false "chars of a string with two-, three- and four-byte characters" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LChar "a")) (ELit (LChar "é")) (ELit (LChar "€")) (ELit (LChar "😀")))) (EApp (EVar "S.chars") (ELit (LString "aé€😀")))))
(DTypeSig false "samplePool" (TyApp (TyCon "Array") (TyCon "Char")))
(DFunDef false "samplePool" () (EApp (EVar "arrayFromList") (EListLit (ELit (LChar "a")) (ELit (LChar "b")) (ELit (LChar "1")) (ELit (LChar "2")) (ELit (LChar " ")) (ELit (LChar "é")) (ELit (LChar "€")) (ELit (LChar "😀")))))
(DTypeSig false "sample" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "String")))
(DFunDef false "sample" ((PVar "ks")) (EApp (EVar "fromChars") (EApp (EApp (EMethodRef "map") (ELam ((PVar "k")) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "%" (EApp (EMethodRef "abs") (EVar "k")) (EApp (EVar "arrayLength") (EVar "samplePool")))) (EVar "samplePool")))) (EVar "ks"))))
(DTypeSig false "predPool" (TyApp (TyCon "List") (TyFun (TyCon "Char") (TyCon "Bool"))))
(DFunDef false "predPool" () (EListLit (EVar "S.isDigit") (EVar "isWide") (EVar "isNarrow") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LChar "a")))) (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LChar "a")))) (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LChar "€")))) (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LChar "😀"))))))
(DTypeSig false "forEachPred" (TyFun (TyFun (TyFun (TyCon "Char") (TyCon "Bool")) (TyCon "Bool")) (TyCon "Bool")))
(DFunDef false "forEachPred" ((PVar "f")) (EApp (EApp (EDictApp "all") (EVar "f")) (EVar "predPool")))
(DProp false "a prefix and what follows it are the string" ((pp "ks" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "sample") (EVar "ks"))) (DoExpr (EApp (EVar "forEachPred") (ELam ((PVar "p")) (EBinOp "==" (EBinOp "++" (EApp (EApp (EVar "S.takeWhile") (EVar "p")) (EVar "s")) (EApp (EApp (EVar "S.dropWhile") (EVar "p")) (EVar "s"))) (EVar "s")))))))
(DProp false "span is takeWhile and dropWhile together" ((pp "ks" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "sample") (EVar "ks"))) (DoExpr (EApp (EVar "forEachPred") (ELam ((PVar "p")) (EBinOp "==" (EApp (EApp (EVar "S.span") (EVar "p")) (EVar "s")) (ETuple (EApp (EApp (EVar "S.takeWhile") (EVar "p")) (EVar "s")) (EApp (EApp (EVar "S.dropWhile") (EVar "p")) (EVar "s")))))))))
(DProp false "what precedes a suffix and the suffix are the string" ((pp "ks" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "sample") (EVar "ks"))) (DoExpr (EApp (EVar "forEachPred") (ELam ((PVar "p")) (EBinOp "==" (EBinOp "++" (EApp (EApp (EVar "S.dropWhileEnd") (EVar "p")) (EVar "s")) (EApp (EApp (EVar "S.takeWhileEnd") (EVar "p")) (EVar "s"))) (EVar "s")))))))
(DProp false "takeWhile agrees with the list function on the characters" ((pp "ks" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "sample") (EVar "ks"))) (DoExpr (EApp (EVar "forEachPred") (ELam ((PVar "p")) (EBinOp "==" (EApp (EApp (EVar "S.takeWhile") (EVar "p")) (EVar "s")) (EApp (EVar "fromChars") (EApp (EApp (EVar "L.takeWhile") (EVar "p")) (EApp (EVar "S.chars") (EVar "s"))))))))))
(DProp false "dropWhile agrees with the list function on the characters" ((pp "ks" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "sample") (EVar "ks"))) (DoExpr (EApp (EVar "forEachPred") (ELam ((PVar "p")) (EBinOp "==" (EApp (EApp (EVar "S.dropWhile") (EVar "p")) (EVar "s")) (EApp (EVar "fromChars") (EApp (EApp (EVar "L.dropWhile") (EVar "p")) (EApp (EVar "S.chars") (EVar "s"))))))))))
(DProp false "span agrees with the list function on the characters" ((pp "ks" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "sample") (EVar "ks"))) (DoExpr (EApp (EVar "forEachPred") (ELam ((PVar "p")) (EBlock (DoLet false false (PTuple (PVar "a") (PVar "b")) (EApp (EApp (EVar "L.span") (EVar "p")) (EApp (EVar "S.chars") (EVar "s")))) (DoExpr (EBinOp "==" (EApp (EApp (EVar "S.span") (EVar "p")) (EVar "s")) (ETuple (EApp (EVar "fromChars") (EVar "a")) (EApp (EVar "fromChars") (EVar "b")))))))))))
(DProp false "takeWhileEnd agrees with the list function on the characters" ((pp "ks" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "sample") (EVar "ks"))) (DoExpr (EApp (EVar "forEachPred") (ELam ((PVar "p")) (EBinOp "==" (EApp (EApp (EVar "S.takeWhileEnd") (EVar "p")) (EVar "s")) (EApp (EVar "fromChars") (EApp (EApp (EVar "L.takeWhileEnd") (EVar "p")) (EApp (EVar "S.chars") (EVar "s"))))))))))
(DProp false "dropWhileEnd agrees with the list function on the characters" ((pp "ks" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "sample") (EVar "ks"))) (DoExpr (EApp (EVar "forEachPred") (ELam ((PVar "p")) (EBinOp "==" (EApp (EApp (EVar "S.dropWhileEnd") (EVar "p")) (EVar "s")) (EApp (EVar "fromChars") (EApp (EApp (EVar "L.dropWhileEnd") (EVar "p")) (EApp (EVar "S.chars") (EVar "s"))))))))))
(DProp false "all, any and find agree with the list functions on the characters" ((pp "ks" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "sample") (EVar "ks"))) (DoExpr (EApp (EVar "forEachPred") (ELam ((PVar "p")) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "S.all") (EVar "p")) (EVar "s")) (EApp (EApp (EDictApp "all") (EVar "p")) (EApp (EVar "S.chars") (EVar "s")))) (EBinOp "==" (EApp (EApp (EVar "S.any") (EVar "p")) (EVar "s")) (EApp (EApp (EDictApp "any") (EVar "p")) (EApp (EVar "S.chars") (EVar "s"))))) (EBinOp "==" (EApp (EApp (EVar "S.find") (EVar "p")) (EVar "s")) (EApp (EApp (EDictApp "find") (EVar "p")) (EApp (EVar "S.chars") (EVar "s"))))))))))
(DProp false "findIndex agrees with the list function on the characters" ((pp "ks" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "sample") (EVar "ks"))) (DoExpr (EApp (EVar "forEachPred") (ELam ((PVar "p")) (EBinOp "==" (EApp (EApp (EVar "S.findIndex") (EVar "p")) (EVar "s")) (EApp (EApp (EVar "L.findIndex") (EVar "p")) (EApp (EVar "S.chars") (EVar "s")))))))))
(DProp false "countWhere agrees with count on the characters" ((pp "ks" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "sample") (EVar "ks"))) (DoExpr (EApp (EVar "forEachPred") (ELam ((PVar "p")) (EBinOp "==" (EApp (EApp (EVar "S.countWhere") (EVar "p")) (EVar "s")) (EApp (EApp (EDictApp "count") (EVar "p")) (EApp (EVar "S.chars") (EVar "s")))))))))
(DProp false "chars is the character array as a list" ((pp "ks" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "sample") (EVar "ks"))) (DoExpr (EBinOp "==" (EApp (EVar "S.chars") (EVar "s")) (EApp (EMethodRef "toList") (EApp (EVar "toChars") (EVar "s")))))))
(DTest false "fromIntRadix writes the digits of a value in the radix" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "ff")))) (EApp (EApp (EVar "fromIntRadix") (ELit (LInt 16))) (ELit (LInt 255)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "-101")))) (EApp (EApp (EVar "fromIntRadix") (ELit (LInt 2))) (EUnOp "-" (ELit (LInt 5))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "z")))) (EApp (EApp (EVar "fromIntRadix") (ELit (LInt 36))) (ELit (LInt 35)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "0")))) (EApp (EApp (EVar "fromIntRadix") (ELit (LInt 10))) (ELit (LInt 0)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "0")))) (EApp (EApp (EVar "fromIntRadix") (ELit (LInt 2))) (ELit (LInt 0)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "-1")))) (EApp (EApp (EVar "fromIntRadix") (ELit (LInt 36))) (EUnOp "-" (ELit (LInt 1))))))))
(DTest false "fromIntRadix refuses a radix outside 2 to 36" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "fromIntRadix") (ELit (LInt 1))) (ELit (LInt 5)))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "fromIntRadix") (ELit (LInt 37))) (ELit (LInt 5)))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "fromIntRadix") (ELit (LInt 0))) (ELit (LInt 5)))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "fromIntRadix") (EUnOp "-" (ELit (LInt 2)))) (ELit (LInt 5)))))))
(DTest false "toIntRadix reads either case of a letter digit" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 255)))) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 16))) (ELit (LString "FF")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 255)))) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 16))) (ELit (LString "ff")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 255)))) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 16))) (ELit (LString "fF")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EUnOp "-" (ELit (LInt 255))))) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 16))) (ELit (LString "-Ff")))))))
(DTest false "toIntRadix allows a negative zero and leading zeros" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 0)))) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 10))) (ELit (LString "-0")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 7)))) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 10))) (ELit (LString "007")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EUnOp "-" (ELit (LInt 7))))) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 10))) (ELit (LString "-007")))))))
(DTest false "toIntRadix refuses text that is not a plain signed number" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 10))) (ELit (LString "")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 10))) (ELit (LString "-")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 10))) (ELit (LString "+1")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 16))) (ELit (LString "0x1f")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 10))) (ELit (LString "1_000")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 10))) (ELit (LString " 1")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 10))) (ELit (LString "1 ")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 10))) (ELit (LString "--1")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 36))) (ELit (LString "é")))))))
(DTest false "toIntRadix refuses a digit outside the radix" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 2))) (ELit (LString "12")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 16))) (ELit (LString "g")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 10))) (ELit (LString "1a")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 35)))) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 36))) (ELit (LString "Z")))))))
(DTest false "toIntRadix refuses a radix outside 2 to 36" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 1))) (ELit (LString "0")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 37))) (ELit (LString "0")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 0))) (ELit (LString "0")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "toIntRadix") (EUnOp "-" (ELit (LInt 10)))) (ELit (LString "0")))))))
(DTest false "the largest and smallest Int round-trip, and one past either is refused" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "intMaxBound"))) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 10))) (ELit (LString "4611686018427387903")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "intMinBound"))) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 10))) (ELit (LString "-4611686018427387904")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 10))) (ELit (LString "4611686018427387904")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 10))) (ELit (LString "-4611686018427387905")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "intMaxBound"))) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 2))) (EApp (EApp (EVar "repeat") (ELit (LInt 62))) (ELit (LString "1"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "intMinBound"))) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 2))) (EBinOp "++" (ELit (LString "-1")) (EApp (EApp (EVar "repeat") (ELit (LInt 62))) (ELit (LString "0")))))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 2))) (EBinOp "++" (ELit (LString "1")) (EApp (EApp (EVar "repeat") (ELit (LInt 62))) (ELit (LString "0")))))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 2))) (EBinOp "++" (EBinOp "++" (ELit (LString "-1")) (EApp (EApp (EVar "repeat") (ELit (LInt 61))) (ELit (LString "0")))) (ELit (LString "1"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "intMaxBound"))) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 16))) (ELit (LString "3fffffffffffffff")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "intMinBound"))) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 16))) (ELit (LString "-4000000000000000")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 16))) (ELit (LString "4000000000000000")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 16))) (ELit (LString "-4000000000000001")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "intMaxBound"))) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 36))) (ELit (LString "z1ci99jj7473")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "intMinBound"))) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 36))) (ELit (LString "-z1ci99jj7474")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 36))) (ELit (LString "z1ci99jj7474")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 36))) (ELit (LString "-z1ci99jj7475")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 10))) (ELit (LString "99999999999999999999")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "toIntRadix") (ELit (LInt 36))) (ELit (LString "zzzzzzzzzzzzzzzzzzzz")))))))
(DTest false "fromIntRadix writes the largest and smallest Int" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "4611686018427387903")))) (EApp (EApp (EVar "fromIntRadix") (ELit (LInt 10))) (EVar "intMaxBound"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "-4611686018427387904")))) (EApp (EApp (EVar "fromIntRadix") (ELit (LInt 10))) (EVar "intMinBound"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EBinOp "++" (ELit (LString "-1")) (EApp (EApp (EVar "repeat") (ELit (LInt 62))) (ELit (LString "0")))))) (EApp (EApp (EVar "fromIntRadix") (ELit (LInt 2))) (EVar "intMinBound"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "-4000000000000000")))) (EApp (EApp (EVar "fromIntRadix") (ELit (LInt 16))) (EVar "intMinBound"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "-z1ci99jj7474")))) (EApp (EApp (EVar "fromIntRadix") (ELit (LInt 36))) (EVar "intMinBound"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "z1ci99jj7473")))) (EApp (EApp (EVar "fromIntRadix") (ELit (LInt 36))) (EVar "intMaxBound"))))))
(DTypeSig false "roundTrips" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "roundTrips" ((PVar "radix") (PVar "n")) (EMatch (EApp (EApp (EVar "fromIntRadix") (EVar "radix")) (EVar "n")) (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "text")) () (EApp (EApp (EMethodRef "eq") (EApp (EApp (EVar "toIntRadix") (EVar "radix")) (EVar "text"))) (EApp (EVar "Some") (EVar "n"))))))
(DProp false "toIntRadix reads back fromIntRadix in a radix drawn from 2 to 36" ((pp "r" (TyCon "Int")) (pp "n" (TyCon "Int"))) (EApp (EApp (EVar "roundTrips") (EBinOp "+" (EApp (EApp (EVar "floorMod") (EVar "r")) (ELit (LInt 35))) (ELit (LInt 2)))) (EVar "n")))
(DTest false "every radix round-trips the extremes and zero" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "max")) (EApp (EVar "expectTrue") (EApp (EApp (EDictApp "all") (ELam ((PVar "r")) (EApp (EApp (EVar "roundTrips") (EVar "r")) (EVar "intMaxBound")))) (ERangeList (ELit (LInt 2)) (ELit (LInt 36)) true)))) (ETuple (ELit (LString "min")) (EApp (EVar "expectTrue") (EApp (EApp (EDictApp "all") (ELam ((PVar "r")) (EApp (EApp (EVar "roundTrips") (EVar "r")) (EVar "intMinBound")))) (ERangeList (ELit (LInt 2)) (ELit (LInt 36)) true)))) (ETuple (ELit (LString "zero")) (EApp (EVar "expectTrue") (EApp (EApp (EDictApp "all") (ELam ((PVar "r")) (EApp (EApp (EVar "roundTrips") (EVar "r")) (ELit (LInt 0))))) (ERangeList (ELit (LInt 2)) (ELit (LInt 36)) true)))))))
(DTest false "equalsIgnoreCaseAscii ignores the case of ASCII letters" (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectTrue") (EApp (EApp (EVar "equalsIgnoreCaseAscii") (ELit (LString "Content-Length"))) (ELit (LString "content-length")))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "equalsIgnoreCaseAscii") (ELit (LString "ABC"))) (ELit (LString "abc")))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "equalsIgnoreCaseAscii") (ELit (LString "aBc-1"))) (ELit (LString "AbC-1")))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "equalsIgnoreCaseAscii") (ELit (LString ""))) (ELit (LString "")))))))
(DTest false "equalsIgnoreCaseAscii is False for different lengths and letters" (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectFalse") (EApp (EApp (EVar "equalsIgnoreCaseAscii") (ELit (LString "a"))) (ELit (LString "ab")))) (EApp (EVar "expectFalse") (EApp (EApp (EVar "equalsIgnoreCaseAscii") (ELit (LString "ab"))) (ELit (LString "a")))) (EApp (EVar "expectFalse") (EApp (EApp (EVar "equalsIgnoreCaseAscii") (ELit (LString ""))) (ELit (LString "a")))) (EApp (EVar "expectFalse") (EApp (EApp (EVar "equalsIgnoreCaseAscii") (ELit (LString "abc"))) (ELit (LString "abd")))))))
(DTest false "equalsIgnoreCaseAscii folds only the letters, not the bytes beside them" (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectFalse") (EApp (EApp (EVar "equalsIgnoreCaseAscii") (ELit (LString "@"))) (ELit (LString "`")))) (EApp (EVar "expectFalse") (EApp (EApp (EVar "equalsIgnoreCaseAscii") (ELit (LString "["))) (ELit (LString "{")))) (EApp (EVar "expectFalse") (EApp (EApp (EVar "equalsIgnoreCaseAscii") (ELit (LString "A"))) (ELit (LString "`")))) (EApp (EVar "expectFalse") (EApp (EApp (EVar "equalsIgnoreCaseAscii") (ELit (LString "Z"))) (ELit (LString "{")))))))
(DTest false "equalsIgnoreCaseAscii gives a non-ASCII character only itself" (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectFalse") (EApp (EApp (EVar "equalsIgnoreCaseAscii") (ELit (LString "É"))) (ELit (LString "é")))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "equalsIgnoreCaseAscii") (ELit (LString "É"))) (ELit (LString "É")))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "equalsIgnoreCaseAscii") (ELit (LString "aÉ→😀B"))) (ELit (LString "AÉ→😀b")))) (EApp (EVar "expectFalse") (EApp (EApp (EVar "equalsIgnoreCaseAscii") (ELit (LString "aÉ→😀B"))) (ELit (LString "AÉ→😀é")))) (EApp (EVar "expectFalse") (EApp (EApp (EVar "equalsIgnoreCaseAscii") (ELit (LString "é"))) (ELit (LString "e")))))))
(DProp false "equalsIgnoreCaseAscii agrees with comparing the lowered strings" ((pp "a" (TyCon "String")) (pp "b" (TyCon "String"))) (EApp (EApp (EMethodRef "eq") (EApp (EApp (EVar "equalsIgnoreCaseAscii") (EVar "a")) (EVar "b"))) (EApp (EApp (EMethodRef "eq") (EApp (EVar "toLowerAscii") (EVar "a"))) (EApp (EVar "toLowerAscii") (EVar "b")))))
(DTypeSig false "asciiOnly" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "asciiOnly" ((PVar "s")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EApp (EVar "toChars") (EVar "s")) (EMethodRef "toList")) (EApp (EMethodRef "map") (ELam ((PVar "c")) (EApp (EApp (EVar "optionOrPanic") (ELit (LString "an ASCII code point"))) (EApp (EVar "charFromCode") (EBinOp "%" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 128)))))))) (EVar "fromChars")))
(DProp false "toUpperAscii agrees with toUpper on ASCII input" ((pp "s" (TyCon "String"))) (EBinOp "==" (EApp (EVar "toUpperAscii") (EApp (EVar "asciiOnly") (EVar "s"))) (EApp (EVar "toUpper") (EApp (EVar "asciiOnly") (EVar "s")))))
(DProp false "toLowerAscii agrees with toLower on ASCII input" ((pp "s" (TyCon "String"))) (EBinOp "==" (EApp (EVar "toLowerAscii") (EApp (EVar "asciiOnly") (EVar "s"))) (EApp (EVar "toLower") (EApp (EVar "asciiOnly") (EVar "s")))))
(DProp false "toUpperAscii is idempotent" ((pp "s" (TyCon "String"))) (EBinOp "==" (EApp (EVar "toUpperAscii") (EApp (EVar "toUpperAscii") (EVar "s"))) (EApp (EVar "toUpperAscii") (EVar "s"))))
(DProp false "toLowerAscii is idempotent" ((pp "s" (TyCon "String"))) (EBinOp "==" (EApp (EVar "toLowerAscii") (EApp (EVar "toLowerAscii") (EVar "s"))) (EApp (EVar "toLowerAscii") (EVar "s"))))
(DProp false "toUpperAscii and toLowerAscii keep the code point length" ((pp "s" (TyCon "String"))) (EBinOp "&&" (EApp (EApp (EMethodRef "eq") (EApp (EVar "stringLength") (EApp (EVar "toUpperAscii") (EVar "s")))) (EApp (EVar "stringLength") (EVar "s"))) (EApp (EApp (EMethodRef "eq") (EApp (EVar "stringLength") (EApp (EVar "toLowerAscii") (EVar "s")))) (EApp (EVar "stringLength") (EVar "s")))))
(DProp false "toLowerAscii of toUpperAscii is toLowerAscii" ((pp "s" (TyCon "String"))) (EBinOp "==" (EApp (EVar "toLowerAscii") (EApp (EVar "toUpperAscii") (EVar "s"))) (EApp (EVar "toLowerAscii") (EVar "s"))))
(DTest false "toUpperAscii and toLowerAscii map the ASCII letters" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "HELLO, WORLD 123"))) (EApp (EVar "toUpperAscii") (ELit (LString "hello, World 123")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "hello, world 123"))) (EApp (EVar "toLowerAscii") (ELit (LString "HELLO, World 123")))))))
(DTest false "toUpperAscii and toLowerAscii never change a non-ASCII code point" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "ß"))) (EApp (EVar "toUpperAscii") (ELit (LString "ß")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "ß"))) (EApp (EVar "toLowerAscii") (ELit (LString "ß")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "É"))) (EApp (EVar "toUpperAscii") (ELit (LString "É")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "É"))) (EApp (EVar "toLowerAscii") (ELit (LString "É")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "é"))) (EApp (EVar "toUpperAscii") (ELit (LString "é")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "😀"))) (EApp (EVar "toUpperAscii") (ELit (LString "😀")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "😀"))) (EApp (EVar "toLowerAscii") (ELit (LString "😀")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "STRAßE"))) (EApp (EVar "toUpperAscii") (ELit (LString "straße")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "hÉllo"))) (EApp (EVar "toLowerAscii") (ELit (LString "HÉllo")))))))
(DTest false "string toSeq yields the code points in order" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LChar "h")) (ELit (LChar "é")) (ELit (LChar "l")) (ELit (LChar "l")) (ELit (LChar "o")))) (EApp (EMethodRef "toList") (EApp (EVar "toSeq") (ELit (LString "héllo"))))) (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EMethodRef "toList") (EApp (EVar "toSeq") (ELit (LString ""))))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LChar "a")) (ELit (LChar "😀")) (ELit (LChar "b")))) (EApp (EMethodRef "toList") (EApp (EVar "toSeq") (ELit (LString "a😀b"))))))))
(DTypeSig false "big" (TyCon "Int"))
(DFunDef false "big" () (ELit (LInt 100000)))
(DTest false "string toSeq over a string of 100000 code points" (EBlock (DoLet false false (PVar "s") (EApp (EApp (EVar "repeat") (EVar "big")) (ELit (LString "é")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "big")) (EApp (EMethodRef "length") (EApp (EVar "toSeq") (EVar "s")))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LChar "é")) (ELit (LChar "é")))) (EApp (EMethodRef "toList") (EApp (EApp (EVar "Q.take") (ELit (LInt 2))) (EApp (EVar "toSeq") (EVar "s"))))))))))
(DProp false "string toSeq yields the code points that toChars does" ((pp "s" (TyCon "String"))) (EBinOp "==" (EApp (EMethodRef "toList") (EApp (EVar "toSeq") (EVar "s"))) (EApp (EMethodRef "toList") (EApp (EVar "toChars") (EVar "s")))))
(DTest false "indexOfFrom walks the occurrences of a needle one by one" (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Some") (ELit (LInt 2))) (EApp (EVar "Some") (ELit (LInt 2))) (EApp (EVar "Some") (ELit (LInt 3))) (EVar "None"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "k")) (EApp (EApp (EApp (EVar "indexOfFrom") (EVar "k")) (ELit (LString "l"))) (ELit (LString "hello"))))) (EListLit (ELit (LInt 0)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4))))))
(DTest false "indexOfFrom reports a position in the whole string, not from the offset" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 6)))) (EApp (EApp (EApp (EVar "indexOfFrom") (ELit (LInt 5))) (ELit (LString "ab"))) (ELit (LString "ab xx ab")))))
(DTest false "indexOfFrom treats a negative offset as 0" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 0)))) (EApp (EApp (EApp (EVar "indexOfFrom") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 5)))) (ELit (LString "h"))) (ELit (LString "hello")))))
(DTest false "indexOfFrom past the end finds nothing" (EApp (EApp (EVar "expectEqual") (EListLit (EVar "None") (EVar "None") (EVar "None"))) (EListLit (EApp (EApp (EApp (EVar "indexOfFrom") (ELit (LInt 5))) (ELit (LString "o"))) (ELit (LString "hello"))) (EApp (EApp (EApp (EVar "indexOfFrom") (ELit (LInt 6))) (ELit (LString "o"))) (ELit (LString "hello"))) (EApp (EApp (EApp (EVar "indexOfFrom") (ELit (LInt 99))) (ELit (LString ""))) (ELit (LString "hello"))))))
(DTest false "indexOfFrom of an empty needle is the offset, clamped below, none past the end" (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Some") (ELit (LInt 0))) (EApp (EVar "Some") (ELit (LInt 0))) (EApp (EVar "Some") (ELit (LInt 2))) (EApp (EVar "Some") (ELit (LInt 5))) (EVar "None"))) (EListLit (EApp (EApp (EApp (EVar "indexOfFrom") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 3)))) (ELit (LString ""))) (ELit (LString "hello"))) (EApp (EApp (EApp (EVar "indexOfFrom") (ELit (LInt 0))) (ELit (LString ""))) (ELit (LString "hello"))) (EApp (EApp (EApp (EVar "indexOfFrom") (ELit (LInt 2))) (ELit (LString ""))) (ELit (LString "hello"))) (EApp (EApp (EApp (EVar "indexOfFrom") (ELit (LInt 5))) (ELit (LString ""))) (ELit (LString "hello"))) (EApp (EApp (EApp (EVar "indexOfFrom") (ELit (LInt 6))) (ELit (LString ""))) (ELit (LString "hello"))))))
(DTest false "indexOfFrom of an empty needle in an empty string" (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Some") (ELit (LInt 0))) (EVar "None"))) (EListLit (EApp (EApp (EApp (EVar "indexOfFrom") (ELit (LInt 0))) (ELit (LString ""))) (ELit (LString ""))) (EApp (EApp (EApp (EVar "indexOfFrom") (ELit (LInt 1))) (ELit (LString ""))) (ELit (LString ""))))))
(DTest false "indexOfFrom of a needle longer than the rest of the string is None" (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EApp (EVar "indexOfFrom") (ELit (LInt 3))) (ELit (LString "lo!"))) (ELit (LString "hello")))))
(DTest false "indexOfFrom agrees with indexOf from offset 0" (EApp (EApp (EVar "expectEqual") (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EApp (EApp (EVar "indexOf") (EVar "n")) (ELit (LString "abcabc"))))) (EListLit (ELit (LString "a")) (ELit (LString "ca")) (ELit (LString "c!")) (ELit (LString ""))))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EApp (EApp (EApp (EVar "indexOfFrom") (ELit (LInt 0))) (EVar "n")) (ELit (LString "abcabc"))))) (EListLit (ELit (LString "a")) (ELit (LString "ca")) (ELit (LString "c!")) (ELit (LString ""))))))
(DTest false "indexOfFrom counts codepoints past two-, three- and four-byte characters" (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Some") (ELit (LInt 1))) (EApp (EVar "Some") (ELit (LInt 2))) (EApp (EVar "Some") (ELit (LInt 3))) (EApp (EVar "Some") (ELit (LInt 4))) (EVar "None") (EVar "None"))) (EListLit (EApp (EApp (EApp (EVar "indexOfFrom") (ELit (LInt 0))) (ELit (LString "é"))) (ELit (LString "aé€😀b"))) (EApp (EApp (EApp (EVar "indexOfFrom") (ELit (LInt 2))) (ELit (LString "€"))) (ELit (LString "aé€😀b"))) (EApp (EApp (EApp (EVar "indexOfFrom") (ELit (LInt 3))) (ELit (LString "😀"))) (ELit (LString "aé€😀b"))) (EApp (EApp (EApp (EVar "indexOfFrom") (ELit (LInt 1))) (ELit (LString "b"))) (ELit (LString "aé€😀b"))) (EApp (EApp (EApp (EVar "indexOfFrom") (ELit (LInt 2))) (ELit (LString "é"))) (ELit (LString "aé€😀b"))) (EApp (EApp (EApp (EVar "indexOfFrom") (ELit (LInt 1))) (ELit (LString "a"))) (ELit (LString "aé€😀b"))))))
(DTest false "indexOfFrom skips earlier multibyte occurrences" (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Some") (ELit (LInt 1))) (EApp (EVar "Some") (ELit (LInt 3))) (EApp (EVar "Some") (ELit (LInt 5))) (EApp (EVar "Some") (ELit (LInt 4))))) (EListLit (EApp (EApp (EApp (EVar "indexOfFrom") (ELit (LInt 1))) (ELit (LString "é"))) (ELit (LString "ééé€€😀😀"))) (EApp (EApp (EApp (EVar "indexOfFrom") (ELit (LInt 3))) (ELit (LString "€"))) (ELit (LString "ééé€€😀😀"))) (EApp (EApp (EApp (EVar "indexOfFrom") (ELit (LInt 5))) (ELit (LString "😀"))) (ELit (LString "ééé€€😀😀"))) (EApp (EApp (EApp (EVar "indexOfFrom") (ELit (LInt 2))) (ELit (LString "€😀"))) (ELit (LString "ééé€€😀😀"))))))
(DTest false "indexOfFrom finds a needle that straddles the end of the first window" (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Some") (ELit (LInt 65))) (EApp (EVar "Some") (ELit (LInt 65))))) (EListLit (EApp (EApp (EApp (EVar "indexOfFrom") (ELit (LInt 0))) (ELit (LString "abc"))) (EBinOp "++" (EApp (EApp (EVar "repeat") (ELit (LInt 65))) (ELit (LString "."))) (ELit (LString "abc")))) (EApp (EApp (EApp (EVar "indexOfFrom") (ELit (LInt 0))) (ELit (LString "abc"))) (EBinOp "++" (EApp (EApp (EVar "repeat") (ELit (LInt 65))) (ELit (LString "é"))) (ELit (LString "abc")))))))
(DTest false "indexOfFrom finds a hit far past the first window" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 5000)))) (EApp (EApp (EApp (EVar "indexOfFrom") (ELit (LInt 3))) (ELit (LString "xy"))) (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "repeat") (ELit (LInt 5000))) (ELit (LString "."))) (ELit (LString "xy"))) (ELit (LString ".."))))))
(DTest false "indexOfFrom finds a multibyte hit far past the first window" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 3001)))) (EApp (EApp (EApp (EVar "indexOfFrom") (ELit (LInt 7))) (ELit (LString "日本"))) (EBinOp "++" (EApp (EApp (EVar "repeat") (ELit (LInt 3000))) (ELit (LString "é"))) (ELit (LString "a日本é"))))))
(DTest false "indexOfFrom misses an absent needle in a long string" (EApp (EApp (EVar "expectEqual") (EListLit (EVar "None") (EVar "None"))) (EListLit (EApp (EApp (EApp (EVar "indexOfFrom") (ELit (LInt 10))) (ELit (LString "xy"))) (EApp (EApp (EVar "repeat") (ELit (LInt 5000))) (ELit (LString "x")))) (EApp (EApp (EApp (EVar "indexOfFrom") (ELit (LInt 10))) (ELit (LString "xy"))) (EApp (EApp (EVar "repeat") (ELit (LInt 5000))) (ELit (LString "é")))))))
(DTest false "indicesOf finds each occurrence" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 0)) (ELit (LInt 3)) (ELit (LInt 5)))) (EApp (EApp (EVar "indicesOf") (ELit (LString "ab"))) (ELit (LString "abxabab")))))
(DTest false "indicesOf does not report overlapping matches" (EApp (EApp (EVar "expectEqual") (EListLit (EListLit (ELit (LInt 0)) (ELit (LInt 2))) (EListLit (ELit (LInt 0)) (ELit (LInt 2))) (EListLit (ELit (LInt 0))))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "h")) (EApp (EApp (EVar "indicesOf") (ELit (LString "aa"))) (EVar "h")))) (EListLit (ELit (LString "aaaa")) (ELit (LString "aaaaa")) (ELit (LString "aaa"))))))
(DTest false "indicesOf of an empty needle is empty" (EApp (EApp (EVar "expectEqual") (EListLit (EListLit) (EListLit))) (EListLit (EApp (EApp (EVar "indicesOf") (ELit (LString ""))) (ELit (LString "hello"))) (EApp (EApp (EVar "indicesOf") (ELit (LString ""))) (ELit (LString ""))))))
(DTest false "indicesOf of an absent or too long needle is empty" (EApp (EApp (EVar "expectEqual") (EListLit (EListLit) (EListLit) (EListLit))) (EListLit (EApp (EApp (EVar "indicesOf") (ELit (LString "z"))) (ELit (LString "hello"))) (EApp (EApp (EVar "indicesOf") (ELit (LString "hello!"))) (ELit (LString "hello"))) (EApp (EApp (EVar "indicesOf") (ELit (LString "a"))) (ELit (LString ""))))))
(DTest false "indicesOf counts codepoints past multibyte characters" (EApp (EApp (EVar "expectEqual") (EListLit (EListLit (ELit (LInt 0)) (ELit (LInt 2)) (ELit (LInt 3))) (EListLit (ELit (LInt 0)) (ELit (LInt 3)) (ELit (LInt 5))) (EListLit (ELit (LInt 1)) (ELit (LInt 3))) (EListLit (ELit (LInt 4)) (ELit (LInt 5))))) (EListLit (EApp (EApp (EVar "indicesOf") (ELit (LString "é"))) (ELit (LString "éaéé"))) (EApp (EApp (EVar "indicesOf") (ELit (LString "日本"))) (ELit (LString "日本語日本日本"))) (EApp (EApp (EVar "indicesOf") (ELit (LString "😀"))) (ELit (LString "a😀b😀"))) (EApp (EApp (EVar "indicesOf") (ELit (LString "b"))) (ELit (LString "aé€😀bb"))))))
(DTest false "indicesOf finds every match of a dense long string" (EApp (EApp (EVar "expectEqual") (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "*" (EVar "$sec$s") (ELit (LInt 100))))) (ERangeList (ELit (LInt 0)) (ELit (LInt 199)) true))) (EApp (EApp (EVar "indicesOf") (ELit (LString "x"))) (EApp (EApp (EVar "repeat") (ELit (LInt 200))) (EBinOp "++" (ELit (LString "x")) (EApp (EApp (EVar "repeat") (ELit (LInt 99))) (ELit (LString "é"))))))))
(DTest false "indicesOf finds a match that straddles a window end" (EApp (EApp (EVar "expectEqual") (EListLit (EListLit (ELit (LInt 65)) (ELit (LInt 200))) (EListLit (ELit (LInt 65)) (ELit (LInt 200))))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (EApp (EApp (EVar "indicesOf") (ELit (LString "abc"))) (EApp (EApp (EVar "join") (ELit (LString "abc"))) (EListLit (EApp (EApp (EVar "repeat") (ELit (LInt 65))) (EVar "c")) (EApp (EApp (EVar "repeat") (ELit (LInt 132))) (EVar "c")) (ELit (LString ""))))))) (EListLit (ELit (LString ".")) (ELit (LString "é"))))))
(DTypeSig false "searchSample" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "String")))
(DFunDef false "searchSample" ((PVar "ks")) (EApp (EApp (EVar "join") (ELit (LString ""))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "k")) (EApp (EVar "pieceAt") (EBinOp "%" (EApp (EMethodRef "abs") (EVar "k")) (ELit (LInt 5)))))) (EVar "ks"))))
(DTypeSig false "pieceAt" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "pieceAt" ((PLit (LInt 0))) (ELit (LString "a")))
(DFunDef false "pieceAt" ((PLit (LInt 1))) (ELit (LString "b")))
(DFunDef false "pieceAt" ((PLit (LInt 2))) (ELit (LString "é")))
(DFunDef false "pieceAt" ((PLit (LInt 3))) (ELit (LString "日")))
(DFunDef false "pieceAt" (PWild) (ELit (LString "😀")))
(DTypeSig false "searchNeedles" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "searchNeedles" () (EListLit (ELit (LString "a")) (ELit (LString "aa")) (ELit (LString "ab")) (ELit (LString "ba")) (ELit (LString "é")) (ELit (LString "éé")) (ELit (LString "日a")) (ELit (LString "😀")) (ELit (LString "b😀a")) (ELit (LString "abab"))))
(DProp false "indicesOf has as many positions as countOccurrences counts" ((pp "ks" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "h") (EApp (EVar "searchSample") (EVar "ks"))) (DoExpr (EApp (EApp (EDictApp "all") (ELam ((PVar "n")) (EBinOp "==" (EApp (EMethodRef "length") (EApp (EApp (EVar "indicesOf") (EVar "n")) (EVar "h"))) (EApp (EApp (EVar "countOccurrences") (EVar "n")) (EVar "h"))))) (EVar "searchNeedles")))))
(DProp false "every position indicesOf returns holds the needle, and they do not overlap" ((pp "ks" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "h") (EApp (EVar "searchSample") (EVar "ks"))) (DoExpr (EApp (EApp (EDictApp "all") (ELam ((PVar "n")) (EApp (EApp (EApp (EVar "matchesAt") (EVar "n")) (EVar "h")) (EApp (EApp (EVar "indicesOf") (EVar "n")) (EVar "h"))))) (EVar "searchNeedles")))))
(DTypeSig false "matchesAt" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Bool")))))
(DFunDef false "matchesAt" ((PVar "n") (PVar "h") (PVar "ps")) (EBlock (DoLet false false (PVar "m") (EApp (EVar "stringLength") (EVar "n"))) (DoExpr (EBinOp "&&" (EApp (EApp (EDictApp "all") (ELam ((PVar "p")) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EVar "p")) (EBinOp "+" (EVar "p") (EVar "m"))) (EVar "h")) (EVar "n")))) (EVar "ps")) (EApp (EApp (EDictApp "all") (ELam ((PVar "p")) (EApp (EApp (EDictApp "all") (ELam ((PVar "q")) (EBinOp "||" (EBinOp "<=" (EVar "q") (EVar "p")) (EBinOp ">=" (EVar "q") (EBinOp "+" (EVar "p") (EVar "m")))))) (EVar "ps")))) (EVar "ps"))))))
(DTypeSig false "askedBy" (TyFun (TyFun (TyFun (TyCon "Char") (TyEffect ("Clock") None (TyCon "Bool"))) (TyEffect ("Clock") None (TyVar "a"))) (TyEffect ("Clock") None (TyTuple (TyVar "a") (TyApp (TyCon "List") (TyCon "Char"))))))
(DFunDef false "askedBy" ((PVar "walk")) (EBlock (DoLet false false (PVar "asked") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Char"))))) (DoLet false true (PVar "isA") (ELam ((PVar "c")) (EBlock (DoExpr (EApp (EVar "sleepMs") (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "asked")) (EBinOp "::" (EVar "c") (EUnOp "!" (EVar "asked"))))) (DoExpr (EBinOp "==" (EVar "c") (ELit (LChar "a"))))))) (DoLet false false (PVar "answer") (EApp (EVar "walk") (EVar "isA"))) (DoExpr (ETuple (EVar "answer") (EApp (EVar "L.reverse") (EUnOp "!" (EVar "asked")))))))
(DTest false "a prefix walk stops asking at the first character that fails" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "takeWhile")) (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "aa")) (EListLit (ELit (LChar "a")) (ELit (LChar "a")) (ELit (LChar "b"))))) (EApp (EVar "askedBy") (ELam ((PVar "p")) (EApp (EApp (EVar "S.takeWhile") (EVar "p")) (ELit (LString "aabab"))))))) (ETuple (ELit (LString "dropWhile")) (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "bab")) (EListLit (ELit (LChar "a")) (ELit (LChar "a")) (ELit (LChar "b"))))) (EApp (EVar "askedBy") (ELam ((PVar "p")) (EApp (EApp (EVar "S.dropWhile") (EVar "p")) (ELit (LString "aabab"))))))) (ETuple (ELit (LString "span")) (EApp (EApp (EVar "expectEqual") (ETuple (ETuple (ELit (LString "aa")) (ELit (LString "bab"))) (EListLit (ELit (LChar "a")) (ELit (LChar "a")) (ELit (LChar "b"))))) (EApp (EVar "askedBy") (ELam ((PVar "p")) (EApp (EApp (EVar "S.span") (EVar "p")) (ELit (LString "aabab"))))))) (ETuple (ELit (LString "all")) (EApp (EApp (EVar "expectEqual") (ETuple (EVar "False") (EListLit (ELit (LChar "a")) (ELit (LChar "a")) (ELit (LChar "b"))))) (EApp (EVar "askedBy") (ELam ((PVar "p")) (EApp (EApp (EVar "S.all") (EVar "p")) (ELit (LString "aabab"))))))))))
(DTest false "a search stops asking at the first character that satisfies" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "any")) (EApp (EApp (EVar "expectEqual") (ETuple (EVar "True") (EListLit (ELit (LChar "b")) (ELit (LChar "a"))))) (EApp (EVar "askedBy") (ELam ((PVar "p")) (EApp (EApp (EVar "S.any") (EVar "p")) (ELit (LString "bab"))))))) (ETuple (ELit (LString "find")) (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LChar "a"))) (EListLit (ELit (LChar "b")) (ELit (LChar "a"))))) (EApp (EVar "askedBy") (ELam ((PVar "p")) (EApp (EApp (EVar "S.find") (EVar "p")) (ELit (LString "bab"))))))) (ETuple (ELit (LString "findIndex")) (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 1))) (EListLit (ELit (LChar "b")) (ELit (LChar "a"))))) (EApp (EVar "askedBy") (ELam ((PVar "p")) (EApp (EApp (EVar "S.findIndex") (EVar "p")) (ELit (LString "bab"))))))))))
(DTest false "a suffix walk and a count ask every character once, from the first" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "takeWhileEnd")) (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "a")) (EListLit (ELit (LChar "a")) (ELit (LChar "b")) (ELit (LChar "a"))))) (EApp (EVar "askedBy") (ELam ((PVar "p")) (EApp (EApp (EVar "S.takeWhileEnd") (EVar "p")) (ELit (LString "aba"))))))) (ETuple (ELit (LString "dropWhileEnd")) (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "ab")) (EListLit (ELit (LChar "a")) (ELit (LChar "b")) (ELit (LChar "a"))))) (EApp (EVar "askedBy") (ELam ((PVar "p")) (EApp (EApp (EVar "S.dropWhileEnd") (EVar "p")) (ELit (LString "aba"))))))) (ETuple (ELit (LString "countWhere")) (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 2)) (EListLit (ELit (LChar "a")) (ELit (LChar "b")) (ELit (LChar "a"))))) (EApp (EVar "askedBy") (ELam ((PVar "p")) (EApp (EApp (EVar "S.countWhere") (EVar "p")) (ELit (LString "aba"))))))))))
