# string

Operations on text: splitting, joining, searching, replacing and trimming.

Import it in either form:

```
import string          -- String.split
import string.{split}  -- split
```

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
covers splitting, joining, trimming and interpolation.

## Conversion

### `fromChar`

```
fromChar : Char -> String
fromChar c
```

A string holding one character.

[Source of `fromChar`](../../stdlib/string.mdk#L48)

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

[Source of `toChars`](../../stdlib/string.mdk#L58)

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

[Source of `fromChars`](../../stdlib/string.mdk#L69)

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

[Source of `toUtf8`](../../stdlib/string.mdk#L80)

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

[Source of `fromUtf8`](../../stdlib/string.mdk#L96)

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

[Source of `length`](../../stdlib/string.mdk#L106)

### `byteLength`

```
byteLength : String -> Int
byteLength s
```

The number of bytes in the string's UTF-8 encoding.

At least the codepoint count, and larger when the string has non-ASCII
characters.

```medaka
> byteLength "héllo"
6
```

[Source of `byteLength`](../../stdlib/string.mdk#L117)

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

[Source of `startsWith`](../../stdlib/string.mdk#L129)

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

[Source of `endsWith`](../../stdlib/string.mdk#L137)

### `stripPrefix`

```
stripPrefix : String -> String -> Option String
stripPrefix prefix s
```

Types: [`Option`](core.md#option)

`s` without its leading `prefix`, or `None` when `s` does not begin
with it.

Unlike `drop`, the result says whether the prefix was there.

```medaka
> stripPrefix "he" "hello"
Some "llo"
> stripPrefix "xy" "hello"
None
```

[Source of `stripPrefix`](../../stdlib/string.mdk#L150)

### `stripSuffix`

```
stripSuffix : String -> String -> Option String
stripSuffix suffix s
```

Types: [`Option`](core.md#option)

`s` without its trailing `suffix`, or `None` when `s` does not end with
it.

```medaka
> stripSuffix "lo" "hello"
Some "hel"
> stripSuffix "xy" "hello"
None
```

[Source of `stripSuffix`](../../stdlib/string.mdk#L170)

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

[Source of `contains`](../../stdlib/string.mdk#L189)

### `indexOf`

```
indexOf : String -> String -> Option Int
indexOf needle haystack
```

Types: [`Option`](core.md#option)

The position of the first occurrence of `needle` in `haystack`, or
`None`.

```medaka
> indexOf "lo" "hello"
Some 3
> indexOf "z" "hello"
None
```

[Source of `indexOf`](../../stdlib/string.mdk#L200)

### `lastIndexOf`

```
lastIndexOf : String -> String -> Option Int
lastIndexOf needle haystack
```

Types: [`Option`](core.md#option)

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

[Source of `lastIndexOf`](../../stdlib/string.mdk#L214)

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

[Source of `countOccurrences`](../../stdlib/string.mdk#L226)

### `indexOfFrom`

```
indexOfFrom : Int -> String -> String -> Option Int
indexOfFrom from needle haystack
```

Types: [`Option`](core.md#option)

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

[Source of `indexOfFrom`](../../stdlib/string.mdk#L245)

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

[Source of `indicesOf`](../../stdlib/string.mdk#L268)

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

[Source of `prepend`](../../stdlib/string.mdk#L323)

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

[Source of `concat`](../../stdlib/string.mdk#L331)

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

[Source of `join`](../../stdlib/string.mdk#L339)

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

[Source of `repeat`](../../stdlib/string.mdk#L350)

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

[Source of `reverse`](../../stdlib/string.mdk#L379)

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

[Source of `trimLeft`](../../stdlib/string.mdk#L387)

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

[Source of `trimRight`](../../stdlib/string.mdk#L397)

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

[Source of `trim`](../../stdlib/string.mdk#L409)

### `trimAscii`

```
trimAscii : String -> String
trimAscii s
```

The string without leading or trailing ASCII whitespace: code points
9 to 13 and 32, and no others.

Use it for a machine format whose grammar defines ASCII whitespace, not
text: HTTP header values, SQL number text.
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

[Source of `trimAscii`](../../stdlib/string.mdk#L429)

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

[Source of `toUpper`](../../stdlib/string.mdk#L492)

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

[Source of `toUpperAscii`](../../stdlib/string.mdk#L502)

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

[Source of `toLower`](../../stdlib/string.mdk#L517)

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

[Source of `toLowerAscii`](../../stdlib/string.mdk#L527)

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

[Source of `equalsIgnoreCaseAscii`](../../stdlib/string.mdk#L540)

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

[Source of `asciiLowerCode`](../../stdlib/string.mdk#L579)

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

[Source of `capitalize`](../../stdlib/string.mdk#L593)

### `replaceFirst`

```
replaceFirst : String -> String -> String -> String
replaceFirst old new s
```

The string with the first occurrence of `old` replaced by `new`.

Unchanged when `old` is absent or empty.

```medaka
> replaceFirst "l" "L" "hello"
"heLlo"
```

[Source of `replaceFirst`](../../stdlib/string.mdk#L607)

### `replaceOnce`

```
replaceOnce : String -> String -> String -> Result String String
replaceOnce old new s
```

Types: [`Result`](core.md#result)

The string with `old` replaced by `new`, provided `old` occurs exactly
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

```medaka
> replaceOnce "b\nx" "y" "a\nb\nc"
Err "expected 1 occurrence of `b…`, found 0; its first line is at line 2, and its line 2 differs at column 1:\n  wanted: \"x\"\n  found:  \"c\""
> replaceOnce " b" "y" "a\nb\nb"
Err "expected 1 occurrence of ` b`, found 0; the nearest is line 2: \"b\""
> replaceOnce "b" "y" "a\nb\nb"
Err "expected 1 occurrence of `b`, found 2, on lines 2 and 3"
```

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

[Source of `replaceOnce`](../../stdlib/string.mdk#L656)

### `replaceExactly`

```
replaceExactly : Int -> String -> String -> String -> Result String String
replaceExactly count old new s
```

Types: [`Result`](core.md#result)

The string with every occurrence of `old` replaced by `new`, provided
`old` occurs exactly `count` times.

`Err` when it occurs any other number of times, with the message
`replaceOnce` gives and `count` as the number expected. A `count` of `0`
asks that `old` be absent and answers the string as it is.

```medaka
> replaceExactly 2 "l" "L" "hello"
Ok "heLLo"
> replaceExactly 2 "l" "L" "help"
Err "expected 2 occurrences of `l`, found 1"
> replaceExactly 0 "z" "Z" "hello"
Ok "hello"
```

[Source of `replaceExactly`](../../stdlib/string.mdk#L673)

### `replaceWordExactly`

```
replaceWordExactly : Int -> String -> String -> String -> Result String String
replaceWordExactly count old new s
```

Types: [`Result`](core.md#result)

The string with every occurrence of the word `old` replaced by `new`,
provided there are exactly `count`.

An occurrence counts when no ASCII letter, digit or `_` runs on from it: a
longer word that holds `old` is not counted and stays. An end of `old` that
is none of these itself needs nothing beside it. `Err` when the count is
another, which also says how many occurrences are inside longer words.

```medaka
> replaceWordExactly 2 "n" "m" "n + n in"
Ok "m + m in"
> replaceWordExactly 1 "cat" "dog" "concat cats"
Err "expected 1 occurrence of the word `cat`, found 0, and 2 inside longer words"
> replaceWordExactly 1 "--old" "--new" "a --old b"
Ok "a --new b"
```

[Source of `replaceWordExactly`](../../stdlib/string.mdk#L696)

### `replaceLines`

```
replaceLines : Int -> Int -> String -> String -> String -> Result String String
replaceLines first last expected new s
```

Types: [`Result`](core.md#result)

The string with its lines `first` to `last` replaced by `new`, provided
line `first` is `expected`. Lines count from 1.

`new` is whole lines, each with its line break, and `""` deletes the
lines. `Err` when line `first` is another text, which says what it is and
which line is `expected` when one is, or when the string has no such lines.

```medaka
> replaceLines 2 3 "b" "x\n" "a\nb\nc\nd\n"
Ok "a\nx\nd\n"
> replaceLines 2 2 "b" "" "a\nb\nc\n"
Ok "a\nc\n"
> replaceLines 1 2 "b" "" "a\nb\nc\n"
Err "expected line 1 to be \"b\", found \"a\"; line 2 is"
> replaceLines 2 9 "b" "" "a\nb\nc\n"
Err "no lines 2 to 9 in a text of 3 lines"
```

[Source of `replaceLines`](../../stdlib/string.mdk#L752)

### `replaceEach`

```
replaceEach : List (String, String) -> String -> Result String String
replaceEach pairs s
```

Types: [`Result`](core.md#result)

The string after every pair's replacement, made in order: each pair is
an `old` text and the `new` text that takes its place.

Each `old` must occur exactly once in the string as the pairs before it
left it. `Err` at the first that does not, with the message `replaceOnce`
gives after the pair's position in the list, counted from 1. A line number
in the message counts lines of the string as the earlier pairs left it.

```medaka
> replaceEach [("a", "b"), ("c", "d")] "a c"
Ok "b d"
> replaceEach [("a", "c"), ("c", "d")] "a"
Ok "d"
> replaceEach [("a", "b"), ("z", "d")] "a c"
Err "replacement 2: expected 1 occurrence of `z`, found 0"
> replaceEach [] "a c"
Ok "a c"
```

[Source of `replaceEach`](../../stdlib/string.mdk#L800)

### `insertAfter`

```
insertAfter : String -> String -> String -> Result String String
insertAfter anchor new s
```

Types: [`Result`](core.md#result)

The string with `new` put straight after `anchor`, provided `anchor`
occurs exactly once.

`Err` as `replaceOnce` gives it, about `anchor`.

```medaka
> insertAfter "a\n" "b\n" "a\nc\n"
Ok "a\nb\nc\n"
> insertAfter "z" "b" "abc"
Err "expected 1 occurrence of `z`, found 0"
```

[Source of `insertAfter`](../../stdlib/string.mdk#L818)

### `insertBefore`

```
insertBefore : String -> String -> String -> Result String String
insertBefore anchor new s
```

Types: [`Result`](core.md#result)

The string with `new` put straight before `anchor`, provided `anchor`
occurs exactly once.

`Err` as `replaceOnce` gives it, about `anchor`.

```medaka
> insertBefore "c\n" "b\n" "a\nc\n"
Ok "a\nb\nc\n"
> insertBefore "a" "b" "aa"
Err "expected 1 occurrence of `a`, found 2"
```

[Source of `insertBefore`](../../stdlib/string.mdk#L831)

### `cutBetween`

```
cutBetween : String -> String -> String -> Result String (String, String, String)
cutBetween start end s
```

Types: [`Result`](core.md#result)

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

[Source of `cutBetween`](../../stdlib/string.mdk#L1061)

### `splitOnce`

```
splitOnce : String -> String -> Option (String, String)
splitOnce sep s
```

Types: [`Option`](core.md#option)

Splits `s` at the first `sep`, giving the text before it and the text
after it, or `None` when `sep` does not occur. An empty `sep` splits at
the start.

```medaka
> splitOnce "=" "key=a=b"
Some ("key", "a=b")
> splitOnce "=" "key"
None
```

[Source of `splitOnce`](../../stdlib/string.mdk#L1086)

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

[Source of `replaceAll`](../../stdlib/string.mdk#L1098)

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

[Source of `sliceClamped`](../../stdlib/string.mdk#L1153)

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

[Source of `take`](../../stdlib/string.mdk#L1167)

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

[Source of `drop`](../../stdlib/string.mdk#L1175)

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

[Source of `splitAt`](../../stdlib/string.mdk#L1183)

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

[Source of `split`](../../stdlib/string.mdk#L1196)

### `lines`

```
lines : String -> List String
lines s
```

The lines of `s`, split on `\n`.

A `\r` before the `\n` is removed, so Windows line endings work too.
Unlike `fs.readLines`, this keeps the final empty line when `s` ends in
a newline, so it counts one line too many for the text of a file;
`splitLines` drops it.

```medaka
> lines "a\nb\nc"
["a", "b", "c"]
> lines "a\n"
["a", ""]
> lines ""
[""]
```

[Source of `lines`](../../stdlib/string.mdk#L1240)

### `splitLines`

```
splitLines : String -> List String
splitLines s
```

The lines of `s`, as a file's lines are read.

Lines are split on `\n`, with a `\r` before it removed. A final `\n`
ends the last line rather than starting an empty one, and the empty
string has no lines. `lines` keeps that final empty line.

```medaka
> splitLines "a\r\nb\n"
["a", "b"]
> splitLines "a\n\n"
["a", ""]
> splitLines ""
[]
```

[Source of `splitLines`](../../stdlib/string.mdk#L1258)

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

[Source of `stripCR`](../../stdlib/string.mdk#L1297)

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

[Source of `words`](../../stdlib/string.mdk#L1314)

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

[Source of `unlines`](../../stdlib/string.mdk#L1333)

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

[Source of `unwords`](../../stdlib/string.mdk#L1350)

### `dedent`

```
dedent : String -> String
dedent s
```

The text with the indentation its lines share removed.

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

```medaka
> dedent "\n    foo = 1\n    bar = 2\n"
"foo = 1\nbar = 2\n"
```

[Source of `dedent`](../../stdlib/string.mdk#L1378)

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

[Source of `indent`](../../stdlib/string.mdk#L1401)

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

[Source of `padLeft`](../../stdlib/string.mdk#L1518)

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

[Source of `padRight`](../../stdlib/string.mdk#L1533)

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

[Source of `center`](../../stdlib/string.mdk#L1548)

## Characters by predicate

### `takeWhile`

```
takeWhile : (Char -> <e> Bool) -> String -> <e> String
takeWhile p s
```

The longest prefix of `s` whose characters all satisfy `p`.

```medaka
> takeWhile isDigit "123abc"
"123"
> takeWhile isDigit "abc"
""
```

[Source of `takeWhile`](../../stdlib/string.mdk#L1569)

### `dropWhile`

```
dropWhile : (Char -> <e> Bool) -> String -> <e> String
dropWhile p s
```

What is left of `s` after `takeWhile p s`.

```medaka
> dropWhile isDigit "123abc"
"abc"
> dropWhile isDigit "123"
""
```

[Source of `dropWhile`](../../stdlib/string.mdk#L1579)

### `span`

```
span : (Char -> <e> Bool) -> String -> <e> (String, String)
span p s
```

`takeWhile p s` and `dropWhile p s` together, in one walk.

```medaka
> span isDigit "123abc"
("123", "abc")
```

[Source of `span`](../../stdlib/string.mdk#L1587)

### `takeWhileEnd`

```
takeWhileEnd : (Char -> <e> Bool) -> String -> <e> String
takeWhileEnd p s
```

The longest suffix of `s` whose characters all satisfy `p`.

```medaka
> takeWhileEnd isDigit "abc123"
"123"
> takeWhileEnd isDigit "abc"
""
```

[Source of `takeWhileEnd`](../../stdlib/string.mdk#L1599)

### `dropWhileEnd`

```
dropWhileEnd : (Char -> <e> Bool) -> String -> <e> String
dropWhileEnd p s
```

What is left of `s` after `takeWhileEnd p s`.

```medaka
> dropWhileEnd isSpace "hi  \n"
"hi"
```

[Source of `dropWhileEnd`](../../stdlib/string.mdk#L1607)

### `all`

```
all : (Char -> <e> Bool) -> String -> <e> Bool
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

[Source of `all`](../../stdlib/string.mdk#L1619)

### `any`

```
any : (Char -> <e> Bool) -> String -> <e> Bool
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

[Source of `any`](../../stdlib/string.mdk#L1631)

### `find`

```
find : (Char -> <e> Bool) -> String -> <e> Option Char
find p s
```

Types: [`Option`](core.md#option)

The first character of `s` that satisfies `p`, or `None`.

```medaka
> find isUpperAscii "abCd"
Some 'C'
> find isUpperAscii "abcd"
None
```

[Source of `find`](../../stdlib/string.mdk#L1641)

### `findIndex`

```
findIndex : (Char -> <e> Bool) -> String -> <e> Option Int
findIndex p s
```

Types: [`Option`](core.md#option)

The position of the first character of `s` that satisfies `p`, or
`None`.

Positions count characters, as `indexOf` does.

```medaka
> findIndex isDigit "ab1d2"
Some 2
> findIndex isDigit "abc"
None
```

[Source of `findIndex`](../../stdlib/string.mdk#L1662)

### `countWhere`

```
countWhere : (Char -> <e> Bool) -> String -> <e> Int
countWhere p s
```

The number of characters of `s` that satisfy `p`.

```medaka
> countWhere isDigit "a1b22"
3
```

[Source of `countWhere`](../../stdlib/string.mdk#L1680)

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

[Source of `chars`](../../stdlib/string.mdk#L1697)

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

[Source of `StrCursor`](../../stdlib/string.mdk#L1753)

### `startCursor`

```
startCursor : String -> StrCursor
startCursor s
```

Types: [`StrCursor`](#strcursor)

A cursor at the start of the string.

[Source of `startCursor`](../../stdlib/string.mdk#L1756)

### `nextChar`

```
nextChar : StrCursor -> Option (Char, StrCursor)
```

Types: [`StrCursor`](#strcursor), [`Option`](core.md#option)

The character at the cursor and the cursor after it, or `None` at the
end of the string.

```medaka
> isNone (nextChar (startCursor ""))
True
```

[Source of `nextChar`](../../stdlib/string.mdk#L1765)

### `toSeq`

```
toSeq : String -> Seq Char
toSeq s
```

Types: [`Seq`](seq.md#seq-1)

The code points of a string in order, produced on demand.

```medaka
> toList (toSeq "héllo")
['h', 'é', 'l', 'l', 'o']
```

[Source of `toSeq`](../../stdlib/string.mdk#L1778)

### `sliceBetween`

```
sliceBetween : StrCursor -> StrCursor -> String
```

Types: [`StrCursor`](#strcursor)

The text between two cursors, from the first up to the second.

Both cursors must come from the same string. Cursors from different
strings that happen to bound a valid range of this one give that slice;
otherwise this panics, and the result is never an invalid string.

```medaka
> sliceBetween (startCursor "héllo") (startCursor "héllo")
""
```

[Source of `sliceBetween`](../../stdlib/string.mdk#L1800)

## Instances

- `String`: `Eq`, `Semigroup`, `Monoid`, `Ord`, `Debug`, `Display`, `Hashable`, [`Index`](#index-string-int-char), [`Slice`](#slice-string), `Arbitrary`, `Generic`

### `Index String Int Char`

```
impl Index String Int Char
```

Types: [`Index`](core.md#index)

The character at a codepoint position: `s[i]`.

Panics with an index error when the position is out of range. Positions
count codepoints, matching `string.toChars`.

[Source of `Index String Int Char`](../../stdlib/core.mdk#L1685)

### `Slice String`

```
impl Slice String
```

Types: [`Slice`](core.md#slice)

The substring over codepoint positions `[lo, hi)`.

Panics with a slice error when the range runs outside the string;
`string.sliceClamped` clamps instead.

```medaka
> slice "hello" 1 4
"ell"
```

[Source of `Slice String`](../../stdlib/core.mdk#L1727)

