# string

Operations on `String` and `Char`.

A string is an immutable sequence of Unicode codepoints, and a `Char` is
one codepoint. Positions and lengths count codepoints, not bytes and not
grapheme clusters. Letter and digit classification is ASCII only: a
non-ASCII character is never a letter or digit, while `isSpace` also
accepts the Unicode spaces. Case mapping (`toUpper`, `toLower`,
`capitalize`) follows Unicode and does not depend on locale;
`toUpperAscii` and `toLowerAscii` change ASCII letters only.

`length s` counts codepoints; `byteLength` counts UTF-8 bytes.
Use `s == ""` to test whether a string is empty.
`intToString` renders an integer.

## Characters

### `isDigit`

```
isDigit : Char -> Bool
isDigit c
```

Whether `c` is an ASCII decimal digit, `'0'` to `'9'`.

```medaka
> isDigit '7'
True
> isDigit 'x'
False
```

### `isAlphaAscii`

```
isAlphaAscii : Char -> Bool
isAlphaAscii c
```

Whether `c` is an ASCII letter.

### `isAlphaNumAscii`

```
isAlphaNumAscii : Char -> Bool
isAlphaNumAscii c
```

Whether `c` is an ASCII letter or digit.

### `isSpace`

```
isSpace : Char -> Bool
isSpace c
```

Whether `c` is whitespace, as Python counts it.

The set has 29 members: the ASCII spaces (tab through carriage return and
the space itself), the ASCII separators 28 through 31, the next-line
control U+0085, the no-break space, the Unicode space separators and the
line and paragraph separators.

```medaka
> isSpace '\u{00A0}'
True
```

### `isUpperAscii`

```
isUpperAscii : Char -> Bool
isUpperAscii c
```

Whether `c` is an ASCII uppercase letter.

Non-ASCII letters such as `É` are not, though `toLower` maps them.

### `isLowerAscii`

```
isLowerAscii : Char -> Bool
isLowerAscii c
```

Whether `c` is an ASCII lowercase letter.

Non-ASCII letters such as `é` are not, though `toUpper` maps them.

### `isPunctAscii`

```
isPunctAscii : Char -> Bool
isPunctAscii c
```

Whether `c` is ASCII punctuation: printable, not a letter, digit or space.

### `fromDigit`

```
fromDigit : Char -> Option Int
fromDigit c
```

The value of a hexadecimal digit: `'0'` to `'9'` give `0` to `9`, and
`'a'` to `'f'` or `'A'` to `'F'` give `10` to `15`. `None` for any other
character.

```medaka
> fromDigit '7'
Some 7
> fromDigit 'f'
Some 15
```

### `toDigit`

```
toDigit : Int -> Option Char
toDigit n
```

The lowercase hexadecimal digit for a value from `0` to `15`, or `None`
outside that range. The inverse of `fromDigit`.

```medaka
> toDigit 7
Some '7'
> toDigit 12
Some 'c'
```

## Conversion

### `fromChar`

```
fromChar : Char -> String
fromChar c
```

A string holding one character.

### `toChars`

```
toChars : String -> Array Char
toChars s
```

The codepoints of a string, as an array.

The prelude's `toList` turns the result into a `List Char` when one is needed.

```medaka
> arrayLength (toChars "héllo→")
6
```

### `fromChars`

```
fromChars : List Char -> String
fromChars cs
```

A string built from a list of characters.

For an `Array Char`, such as the result of `toChars`, use
`stringFromChars`.

```medaka
> fromChars ['h', 'i']
"hi"
```

### `toUtf8`

```
toUtf8 : String -> Array Int
toUtf8 s
```

The UTF-8 encoding of a string, one byte (`0` to `255`) per element.

A codepoint outside ASCII contributes several bytes; `toChars` gives the
codepoints instead.

```medaka
> arrayLength (toUtf8 "héllo")
6
```

### `fromUtf8`

```
fromUtf8 : Array Int -> String
fromUtf8 bytes
```

The string encoded by an array of UTF-8 bytes.

Only the low eight bits of each element are used. Each ill-formed sequence
(a stray continuation byte, a truncated sequence, an overlong form, a
surrogate, anything above U+10FFFF) becomes one U+FFFD replacement
character per maximal subpart, as `bytes.decodeUtf8Lossy` does, so
`fromUtf8 (toUtf8 s)` is `s` for every string, but `toUtf8 (fromUtf8 bytes)`
is `bytes` only when `bytes` is valid UTF-8. Keep bytes that are not text in
a `bytes.Bytes`.

```medaka
> fromUtf8 (toUtf8 "héllo→")
"héllo→"
```

### `length`

```
length : String -> Int
length s
```

The number of Unicode codepoints in `s`.

```medaka
> length "héllo"
5
> length ""
0
```

### `byteLength`

```
byteLength : String -> Int
byteLength s
```

The number of bytes in the string's UTF-8 encoding, an alias of
`utf8ByteLength`.

```medaka
> byteLength "héllo"
6
```

### `utf8ByteLength`

```
utf8ByteLength : String -> Int
utf8ByteLength s
```

The number of bytes in the string's UTF-8 encoding.

At least the codepoint count, and larger when the string has non-ASCII
characters.

```medaka
> utf8ByteLength "héllo"
6
```

### `toInt`

```
toInt : String -> Option Int
toInt s
```

The integer written in decimal in `s`, with an optional leading `-` or
`+`.

`None` when `s` is empty, contains any other character, or names a value
outside the `Int` range.

```medaka
> toInt "42"
Some 42
> toInt "12x"
None
```

### `fromIntRadix`

```
fromIntRadix : Int -> Int -> Option String
fromIntRadix radix n
```

`n` written in `radix`, the radix first.

The digits are 0 to 9 then the lowercase letters a to z, with a leading `-`
for a negative `n` and no prefix. `None` when `radix` is outside 2 to 36. The
most negative `Int` renders correctly.

```medaka
> fromIntRadix 16 255
Some "ff"
> fromIntRadix 2 (-5)
Some "-101"
```

### `toIntRadix`

```
toIntRadix : Int -> String -> Option Int
toIntRadix radix s
```

The integer written in `s` in `radix`, the radix first.

Letters are read in either case, and one leading `-` is allowed. Leading
zeros are fine. `None` for a radix outside 2 to 36, an empty string, a lone
`-`, a `+`, a prefix such as `0x`, an underscore, whitespace, a digit
outside the radix, or a value outside the `Int` range; the text of the
smallest and the largest `Int` is accepted.

```medaka
> toIntRadix 16 "FF"
Some 255
> toIntRadix 2 "12"
None
```

### `toFloat`

```
toFloat : String -> Option Float
toFloat s
```

The floating-point number written in `s`, or `None` when `s` is not
one.

The whole of `s` must be the number. Decimal notation with an optional
exponent is accepted, and so is everything else the C library reads as a
number: a hexadecimal float such as "0x10", the words "inf", "infinity"
and "nan" in any letter case, and white space before the number (none
after it). A caller that wants decimal notation alone checks the
characters first.

```medaka
> toFloat "3.5"
Some 3.5
> toFloat "1e3"
Some 1000.0
> toFloat "0x10"
Some 16.0
> toFloat "3.5 "
None
> toFloat "nope"
None
```

### `toFixed`

```
toFixed : Int -> Float -> String
toFixed digits x
```

`x` written with `digits` places after the decimal point, the digit count
first.

The text is rounded from the exact binary value of `x`, not from its
shortest decimal form, and an exact tie goes to the even digit, as in C
and Python. A negative `digits` counts as `0` and one above `100` as `100`.
`NaN` and the infinities print as `floatToString` prints them, and a
negative value that rounds to zero keeps its `-`.

```medaka
> toFixed 2 12.3456
"12.35"
> toFixed 2 2.675
"2.67"
> toFixed 0 2.5
"2"
> toFixed (-3) 7.5
"8"
```

### `toSignificant`

```
toSignificant : Int -> Float -> String
toSignificant digits x
```

`x` written with at most `digits` significant digits, the digit count
first, as C and Python write `%.6g`.

The digits are rounded from the exact binary value of `x`, not from its
shortest decimal form, and an exact tie goes to the even digit. The text is
in fixed notation when the decimal exponent of the rounded value is from `-4`
up to one below `digits`, and in exponent notation otherwise, with a sign and
at least two exponent digits. Trailing zeros are dropped, and the point with
them. A `digits` below `1` counts as `1` and one above `100` as `100`. Zero
is `0` and negative zero is `-0`; `NaN` and the infinities print as
`floatToString` prints them.

```medaka
> toSignificant 6 3.14159265
"3.14159"
> toSignificant 6 2.0
"2"
> toSignificant 6 1000000.0
"1e+06"
> toSignificant 3 1234567.0
"1.23e+06"
> toSignificant 6 0.00001
"1e-05"
> toSignificant 1 2.5
"2"
```

### `groupThousands`

```
groupThousands : Int -> String
groupThousands n
```

`n` written in decimal, with a comma before each group of three digits.

The groups count from the last digit, and a leading minus sign stays in
front. An `n` of magnitude below `1000` is written unchanged. The grouping
works on the written digits, so the most negative `Int` groups correctly.

```medaka
> groupThousands 1234567
"1,234,567"
> groupThousands (-1234)
"-1,234"
```

## Searching

### `startsWith`

```
startsWith : String -> String -> Bool
startsWith prefix s
```

Whether `s` begins with `prefix`.

```medaka
> startsWith "he" "hello"
True
> startsWith "lo" "hello"
False
```

### `endsWith`

```
endsWith : String -> String -> Bool
endsWith suffix s
```

Whether `s` ends with `suffix`.

```medaka
> endsWith "lo" "hello"
True
```

### `stripPrefix`

```
stripPrefix : String -> String -> Option String
stripPrefix prefix s
```

`s` without its leading `prefix`, or `None` when `s` does not begin
with it.

Unlike `drop`, the result says whether the prefix was there.

```medaka
> stripPrefix "he" "hello"
Some "llo"
> stripPrefix "xy" "hello"
None
```

### `stripSuffix`

```
stripSuffix : String -> String -> Option String
stripSuffix suffix s
```

`s` without its trailing `suffix`, or `None` when `s` does not end with
it.

```medaka
> stripSuffix "lo" "hello"
Some "hel"
> stripSuffix "xy" "hello"
None
```

### `contains`

```
contains : String -> String -> Bool
contains needle haystack
```

Whether `needle` occurs anywhere in `haystack`.

The empty string occurs in every string.

```medaka
> contains "ell" "hello"
True
> contains "xyz" "hello"
False
```

### `indexOf`

```
indexOf : String -> String -> Option Int
indexOf needle haystack
```

The position of the first occurrence of `needle` in `haystack`, or
`None`.

```medaka
> indexOf "lo" "hello"
Some 3
> indexOf "z" "hello"
None
```

### `lastIndexOf`

```
lastIndexOf : String -> String -> Option Int
lastIndexOf needle haystack
```

The position of the last occurrence of `needle` in `haystack`, or
`None`.

Occurrences may overlap. An empty needle is found at the end of the
string.

```medaka
> lastIndexOf "l" "hello"
Some 3
> lastIndexOf "z" "hello"
None
```

### `countOccurrences`

```
countOccurrences : String -> String -> Int
countOccurrences needle haystack
```

The number of non-overlapping occurrences of `needle` in `haystack`.

`0` for an empty needle.

```medaka
> countOccurrences "l" "hello"
2
> countOccurrences "ll" "lllll"
2
```

### `indexOfFrom`

```
indexOfFrom : Int -> String -> String -> Option Int
indexOfFrom from needle haystack
```

The position of the first occurrence of `needle` in `haystack` at or
after position `from`, or `None`.

The position is counted from the start of `haystack`, as `indexOf`
counts it, not from `from`, so a loop that resumes after each hit passes
the hit's position plus one as `from`. A `from` below `0` counts as `0`.
An empty needle is found at `from`, and nowhere when `from` is past the
end of the string.

```medaka
> indexOfFrom 2 "l" "hello"
Some 2
> indexOfFrom 3 "l" "hello"
Some 3
> indexOfFrom 4 "l" "hello"
None
```

### `indicesOf`

```
indicesOf : String -> String -> List Int
indicesOf needle haystack
```

The positions of every occurrence of `needle` in `haystack`, in
increasing order.

Occurrences are counted as `countOccurrences` counts them: each search
resumes after the end of the previous match, so matches do not overlap.
An empty needle has none.

```medaka
> indicesOf "l" "hello"
[2, 3]
> indicesOf "aa" "aaaaa"
[0, 2]
> indicesOf "z" "hello"
[]
```

## Building

### `prepend`

```
prepend : String -> String -> String
prepend pre s
```

`pre` followed by `s`.

```medaka
> prepend "un" "do"
"undo"
```

### `concat`

```
concat : List String -> String
concat parts
```

The strings joined end to end.

```medaka
> concat ["a", "bc", "d"]
"abcd"
```

### `join`

```
join : String -> List String -> String
join sep parts
```

The strings joined with `sep` between each adjacent pair.

```medaka
> join ", " ["a", "b", "c"]
"a, b, c"
```

### `repeat`

```
repeat : Int -> String -> String
repeat n s
```

`s` repeated `n` times.

Empty when `n <= 0`. Safe for large `n`: the call depth grows with
`log n`, not `n`.

```medaka
> repeat 3 "ab"
"ababab"
```

## Transformation

### `reverse`

```
reverse : String -> String
reverse s
```

The string with its characters in reverse order.

```medaka
> reverse "abc"
"cba"
```

### `trimLeft`

```
trimLeft : String -> String
trimLeft s
```

The string without its leading whitespace.

```medaka
> trimLeft "  hi  "
"hi  "
```

### `trimRight`

```
trimRight : String -> String
trimRight s
```

The string without its trailing whitespace.

```medaka
> trimRight "  hi  "
"  hi"
```

### `trim`

```
trim : String -> String
trim s
```

The string without leading or trailing whitespace.

```medaka
> trim "  hi  "
"hi"
```

```medaka
> trim "\u{00A0}hi\u{3000}"
"hi"
```

### `trimAscii`

```
trimAscii : String -> String
trimAscii s
```

The string without leading or trailing ASCII whitespace: code points
9 to 13 and 32, and no others.

Use it for a machine format whose grammar defines ASCII whitespace, not
text: TOML keys and table headers, HTTP header values, SQL number text.
A no-break space and the separators 28 to 31 are data there, so `trim`,
which strips them, is wrong for those formats.

```medaka
> trimAscii "\t x \r\n"
"x"
```

```medaka
> map charCode (toList (toChars (trimAscii "\u{00A0}x")))
[160, 120]
```

### `toUpper`

```
toUpper : String -> String
toUpper s
```

The string with every letter in uppercase, by Unicode's full case mapping.

The mapping does not depend on locale, and one letter can become several:
`ß` becomes `SS`. Characters without an uppercase form are unchanged. Use
`toUpperAscii` to change only the ASCII letters.

```medaka
> toUpper "straße"
"STRASSE"
> toUpper "héllo"
"HÉLLO"
```

### `toUpperAscii`

```
toUpperAscii : String -> String
toUpperAscii s
```

The string with every lowercase ASCII letter in uppercase.

Every other code point is unchanged, so `ß` stays `ß`.

```medaka
> toUpperAscii "straße"
"STRAßE"
```

### `toLower`

```
toLower : String -> String
toLower s
```

The string with every letter in lowercase, by Unicode's full case mapping.

The mapping does not depend on locale. `Σ` becomes the final form `ς` at
the end of a word and `σ` elsewhere, so `toLower (a ++ b)` can differ from
`toLower a ++ toLower b`. Characters without a lowercase form are
unchanged. Use `toLowerAscii` to change only the ASCII letters.

```medaka
> toLower "ΟΔΥΣΣΕΥΣ"
"οδυσσευς"
> toLower "HÉLLO"
"héllo"
```

### `toLowerAscii`

```
toLowerAscii : String -> String
toLowerAscii s
```

The string with every uppercase ASCII letter in lowercase.

Every other code point is unchanged, so `É` stays `É`.

```medaka
> toLowerAscii "HÉllo"
"hÉllo"
```

### `equalsIgnoreCaseAscii`

```
equalsIgnoreCaseAscii : String -> String -> Bool
equalsIgnoreCaseAscii a b
```

Whether two strings are the same except for the case of ASCII letters.

A non-ASCII character matches only itself, so `"É"` and `"é"` differ.
Neither string is copied.

```medaka
> equalsIgnoreCaseAscii "Content-Length" "content-length"
True
> equalsIgnoreCaseAscii "É" "é"
False
```

### `asciiLowerCode`

```
asciiLowerCode : Int -> Int
asciiLowerCode c
```

Returns the code of the lower-case ASCII letter for an upper-case one
(`A` to `Z`, codes 65 to 90). Every other code, non-ASCII codes included,
is returned unchanged.

```medaka
> asciiLowerCode 65
97
> asciiLowerCode 201
201
```

### `capitalize`

```
capitalize : String -> String
capitalize s
```

The string with its first character in titlecase and the rest unchanged.

Titlecase is Unicode's mapping for the start of a word: it differs from
uppercase for digraphs such as `ǆ`, which becomes `ǅ` rather than `Ǆ`, and
one character can become several, as `ß` does.

```medaka
> capitalize "élan"
"Élan"
> capitalize "ǆungla"
"ǅungla"
```

### `replace`

```
replace : String -> String -> String -> String
replace old new s
```

The string with the first occurrence of `old` replaced by `new`.

Unchanged when `old` is absent or empty.

```medaka
> replace "l" "L" "hello"
"heLlo"
```

### `replaceOnce`

```
replaceOnce : String -> String -> String -> Result String String
replaceOnce old new s
```

The string with `old` replaced by `new`, provided `old` occurs exactly
once.

`Err` when `old` occurs no times, more than once, or is empty. The
message quotes the first line of `old`, cut at 60 characters, and puts an
ellipsis after the quote when the quote is shorter than `old`. The number
of occurrences found follows. Occurrences are counted as
`countOccurrences` counts them.

```medaka
> replaceOnce "l" "L" "help"
Ok "heLp"
> replaceOnce "z" "Z" "hello"
Err "expected 1 occurrence of `z`, found 0"
> replaceOnce "l" "L" "hello"
Err "expected 1 occurrence of `l`, found 2"
> replaceOnce "" "x" "hello"
Err "expected 1 occurrence of ``, found 0"
```

### `cutBetween`

```
cutBetween : String -> String -> String -> Result String (String, String, String)
cutBetween start end s
```

Splits `s` at the first `start` and the first `end` after it, giving
the text before `start`, the text between the two, and the text after
`end`. Neither anchor appears in the result.

`Err` names the anchor that is missing: `start` anywhere in `s`, or
`end` after `start`.

```medaka
> cutBetween "[" "]" "a[b]c"
Ok ("a", "b", "c")
> cutBetween "[" "]" "a[]c"
Ok ("a", "", "c")
> cutBetween "[" "]" "abc"
Err "start anchor `[` not found"
> cutBetween "[" "]" "a]b[c"
Err "end anchor `]` not found after start"
```

### `splitOnce`

```
splitOnce : String -> String -> Option (String, String)
splitOnce sep s
```

Splits `s` at the first `sep`, giving the text before it and the text
after it, or `None` when `sep` does not occur. An empty `sep` splits at
the start.

```medaka
> splitOnce "=" "key=a=b"
Some ("key", "a=b")
> splitOnce "=" "key"
None
```

### `replaceAll`

```
replaceAll : String -> String -> String -> String
replaceAll old new s
```

The string with every non-overlapping occurrence of `old` replaced by
`new`.

Unchanged when `old` is empty.

```medaka
> replaceAll "l" "L" "hello"
"heLLo"
```

## Slicing and splitting

### `sliceClamped`

```
sliceClamped : Int -> Int -> String -> String
sliceClamped lo hi s
```

The characters at positions `[lo, hi)`.

Positions are clamped to the string, so an out-of-range slice is shorter
rather than a panic. `s.[lo..hi]` is the panicking form.

```medaka
> sliceClamped 1 4 "hello"
"ell"
```

### `take`

```
take : Int -> String -> String
take n s
```

The first `n` characters, or the whole string when it is shorter.

```medaka
> take 3 "hello"
"hel"
```

### `drop`

```
drop : Int -> String -> String
drop n s
```

Everything after the first `n` characters.

```medaka
> drop 3 "hello"
"lo"
```

### `splitAt`

```
splitAt : Int -> String -> (String, String)
splitAt n s
```

The first `n` characters, and the rest.

```medaka
> splitAt 2 "hello"
("he", "llo")
```

### `split`

```
split : String -> String -> List String
split sep s
```

The pieces of `s` between occurrences of `sep`, with the separators
removed.

An empty separator yields the whole string as the only piece.

```medaka
> split "," "a,b,c"
["a", "b", "c"]
> split "," "abc"
["abc"]
```

### `lines`

```
lines : String -> List String
lines s
```

The lines of `s`, split on `\n`.

A `\r` before the `\n` is removed, so Windows line endings work too. A
`\r` with no `\n` after it is ordinary content, as it is to `readLine`.
Unlike `io.readLines`, this keeps the final empty line when `s` ends in
a newline; `splitLines` drops it.

```medaka
> lines "a\nb\nc"
["a", "b", "c"]
> lines "a\n"
["a", ""]
> lines "a\r\nb\r"
["a", "b\r"]
> lines ""
[""]
```

### `splitLines`

```
splitLines : String -> List String
splitLines s
```

The lines of `s`, as a file's lines are read.

Lines are split on `\n`, with a `\r` before it removed. A final `\n`
ends the last line rather than starting an empty one, and the empty
string has no lines. `lines` keeps that final empty line. A `\r` with
no `\n` after it stays, as `readLine` keeps it.

```medaka
> splitLines "a\r\nb\n"
["a", "b"]
> splitLines "a\r\nb\r"
["a", "b\r"]
> splitLines "a\n\n"
["a", ""]
> splitLines ""
[]
```

### `stripCR`

```
stripCR : String -> String
stripCR line
```

The line without one trailing `\r`.

Unchanged when there is none.

```medaka
> stripCR "ab\r"
"ab"
> stripCR "ab"
"ab"
```

### `words`

```
words : String -> List String
words s
```

The words of `s`: the runs of characters between whitespace.

Leading, trailing, and repeated whitespace produce no empty words.

```medaka
> words "  hello   world "
["hello", "world"]
```

```medaka
> words "a\u{00A0}b c"
["a", "b", "c"]
```

### `unlines`

```
unlines : List String -> String
unlines parts
```

The lines joined with `\n`, with a newline after each one.

```medaka
> unlines ["a", "b"]
"a\nb\n"
```

### `unwords`

```
unwords : List String -> String
unwords parts
```

The words joined with single spaces.

```medaka
> unwords ["a", "b", "c"]
"a b c"
```

### `dedent`

```
dedent : String -> String
dedent s
```

The text with the indentation its lines share removed.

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

```medaka
> dedent "\n    foo = 1\n    bar = 2\n"
"foo = 1\nbar = 2\n"
```

### `indent`

```
indent : String -> String -> String
indent prefix s
```

`s` with `prefix` in front of each line that is not blank.

A line ends after `\n`, `\r\n`, `\r`, a vertical tab, a form feed, the
separators U+001C to U+001E, U+0085, U+2028 or U+2029, as Python cuts
lines, and `\r\n` is one ending. A line is blank when it is empty or
holds only whitespace, as Python counts whitespace, so a line of just
`\r` or a no-break space is blank too. A blank line is left exactly as
it is, so no trailing spaces are added to it. Line endings are kept, and
a last line without one stays without one.

```medaka
> indent "> " "a\n\n  \nb"
"> a\n\n  \n> b"
> indent "> " "a\r\n\r\nb\r\n"
"> a\r\n\r\n> b\r\n"
> indent "> " "a\rb"
"> a\r> b"
```

## Padding

### `padLeft`

```
padLeft : Int -> Char -> String -> String
padLeft n c s
```

The string padded on the left with `c` to length `n`.

Unchanged when it is already at least `n` long. The length counts
codepoints; `grapheme.padLeft` pads to terminal columns instead.

```medaka
> padLeft 5 '.' "ab"
"...ab"
```

### `padRight`

```
padRight : Int -> Char -> String -> String
padRight n c s
```

The string padded on the right with `c` to length `n`.

Unchanged when it is already at least `n` long. The length counts
codepoints; `grapheme.padRight` pads to terminal columns instead.

```medaka
> padRight 5 '.' "ab"
"ab..."
```

### `center`

```
center : Int -> Char -> String -> String
center n c s
```

The string centered in a field of width `n`, padded with `c`.

When the padding is odd, the extra character goes on the right.
Unchanged when the string is already at least `n` long.

```medaka
> center 5 '.' "ab"
".ab.."
```

## Characters by predicate

### `takeWhile`

```
takeWhile : (Char -> Bool) -> String -> String
takeWhile p s
```

The longest prefix of `s` whose characters all satisfy `p`.

```medaka
> takeWhile isDigit "123abc"
"123"
> takeWhile isDigit "abc"
""
```

### `dropWhile`

```
dropWhile : (Char -> Bool) -> String -> String
dropWhile p s
```

What is left of `s` after `takeWhile p s`.

```medaka
> dropWhile isDigit "123abc"
"abc"
> dropWhile isDigit "123"
""
```

### `span`

```
span : (Char -> Bool) -> String -> (String, String)
span p s
```

`takeWhile p s` and `dropWhile p s` together, in one walk.

```medaka
> span isDigit "123abc"
("123", "abc")
```

### `takeWhileEnd`

```
takeWhileEnd : (Char -> Bool) -> String -> String
takeWhileEnd p s
```

The longest suffix of `s` whose characters all satisfy `p`.

```medaka
> takeWhileEnd isDigit "abc123"
"123"
> takeWhileEnd isDigit "abc"
""
```

### `dropWhileEnd`

```
dropWhileEnd : (Char -> Bool) -> String -> String
dropWhileEnd p s
```

What is left of `s` after `takeWhileEnd p s`.

```medaka
> dropWhileEnd isSpace "hi  \n"
"hi"
```

### `all`

```
all : (Char -> Bool) -> String -> Bool
all p s
```

Whether every character of `s` satisfies `p`.

`True` for the empty string.

```medaka
> all isDigit "2024"
True
> all isDigit "20x4"
False
```

### `any`

```
any : (Char -> Bool) -> String -> Bool
any p s
```

Whether some character of `s` satisfies `p`.

`False` for the empty string.

```medaka
> any isDigit "ab1"
True
> any isDigit "abc"
False
```

### `find`

```
find : (Char -> Bool) -> String -> Option Char
find p s
```

The first character of `s` that satisfies `p`, or `None`.

```medaka
> find isUpperAscii "abCd"
Some 'C'
> find isUpperAscii "abcd"
None
```

### `findIndex`

```
findIndex : (Char -> Bool) -> String -> Option Int
findIndex p s
```

The position of the first character of `s` that satisfies `p`, or
`None`.

Positions count characters, as `indexOf` does.

```medaka
> findIndex isDigit "ab1d2"
Some 2
> findIndex isDigit "abc"
None
```

### `countWhere`

```
countWhere : (Char -> Bool) -> String -> Int
countWhere p s
```

The number of characters of `s` that satisfy `p`.

```medaka
> countWhere isDigit "a1b22"
3
```

### `chars`

```
chars : String -> List Char
chars s
```

The characters of `s` in order.

```medaka
> chars "héy"
['h', 'é', 'y']
> chars ""
[]
```

## Cursors

### `StrCursor`

```
data StrCursor  -- abstract: the constructors are not exported
```

A position in a string, on a codepoint boundary.

Walk a string with `nextChar` and cut pieces out with `sliceBetween`.
The position is a UTF-8 byte offset, so a step costs the width of one
character however long the string is. A cursor can only come from
`startCursor` and `nextChar`, never from a number.

### `startCursor`

```
startCursor : String -> StrCursor
startCursor s
```

A cursor at the start of the string.

### `nextChar`

```
nextChar : StrCursor -> Option (Char, StrCursor)
```

The character at the cursor and the cursor after it, or `None` at the
end of the string.

```medaka
> isNone (nextChar (startCursor ""))
True
```

### `toSeq`

```
toSeq : String -> Seq Char
toSeq s
```

The code points of a string in order, produced on demand.

```medaka
> toList (toSeq "héllo")
['h', 'é', 'l', 'l', 'o']
```

### `sliceBetween`

```
sliceBetween : StrCursor -> StrCursor -> String
```

The text between two cursors, from the first up to the second.

Both cursors must come from the same string. Cursors from different
strings that happen to bound a valid range of this one give that slice;
otherwise this panics, and the result is never an invalid string.

```medaka
> sliceBetween (startCursor "héllo") (startCursor "héllo")
""
```

## Instances

- `String`: `Eq`, `Semigroup`, `Monoid`, `Ord`, `Debug`, `Display`, `Hashable`, [`Index`](#index-string-int-char), [`Slice`](#slice-string), `Arbitrary`, `Generic`

### `Index String Int Char`

```
impl Index String Int Char
```

The character at a codepoint position: `s[i]`.

Panics with an index error when the position is out of range. Positions
count codepoints, matching `string.toChars`.

### `Slice String`

```
impl Slice String
```

The substring over codepoint positions `[lo, hi)`.

Panics with a slice error when the range runs outside the string;
`string.sliceClamped` clamps instead.

```medaka
> slice "hello" 1 4
"ell"
```

