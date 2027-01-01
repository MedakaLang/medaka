# regex

Regular expressions, matched in linear time.

Import it in either form:

```
import regex                     -- Regex.isMatch
import regex.{compile, isMatch}  -- isMatch
```

Patterns use the RE2 dialect: Perl syntax without backreferences or
lookaround. A match costs `O(n * m)` in subject length and pattern size,
whatever the subject. When more than one match is possible the leftmost
one wins, and among the matches starting there the pattern's preference
decides: alternation order first, greedy before lazy. So `a|ab` matches
`"a"` in `"ab"`, not the longest alternative.

Positions are codepoint offsets, as in `string.indexOf`. `.` matches any
codepoint but `\n`, and `\d`, `\w`, `\s`, `\b` and `(?i)` folding are
ASCII only, matching `char.isDigit` and `string.toUpperAscii`.

A subject may also be a UTF-8 byte buffer rather than a `String`:
`isFullMatchBytes`, `findBytes`, `findBytesFrom` and `findAllBytes` match
a window of a `Bytes` read as UTF-8, so a pattern means the same on the
bytes as on their decoded text.
Bytes that are not valid UTF-8 read as U+FFFD, one for each maximal
invalid run as `string.fromUtf8` decodes them: a stray byte is one, and so
is a sequence cut off after its first bytes.

`compile` reports a bad pattern as an `Err`; `compileOrPanic` panics, which
suits a pattern written as a literal. A top-level binding is evaluated
once, so `wordRe = compileOrPanic "\\w+"` compiles one time however often
it is used.

Every escape in a pattern needs its backslash doubled in Medaka source,
because a plain string literal accepts only `\n`, `\t`, `\r`, `\0`, `\\`,
`\"` and `\u{...}`. Write `\d` as `"\\d"` and a literal brace as `"\\{"`.

The syntax accepted is:

- `x`, `\.`, `\\`, `\n`, `\t`, `\r`, `\f`, `\v`, `\a`, `\xHH`,
`\x{HEX}`, `\u{HEX}`: one literal codepoint.
- `.`: any codepoint but `\n`, or any at all under `(?s)`.
- `[abc]`, `[a-z0-9]`, `[^...]`, with `\d`, `\w`, `\s` and their
complements usable inside. A `]` first in a class, as in `[]a]` or
`[^]a]`, is a member.
- `\d`, `\D`, `\w`, `\W`, `\s`, `\S`: ASCII digit, word
(`[A-Za-z0-9_]`), space (`[ \t\n\r]`), and complements.
- `^`, `$`: start and end of the subject, or of a line under `(?m)`.
- `\b`, `\B`: ASCII word boundary and its complement.
- `ab`, `a|b`, `(...)`, `(?:...)`: concatenation, alternation, capturing
and non-capturing group.
- `*`, `+`, `?`, `{n}`, `{n,}`, `{n,m}`: greedy repetition, and `*?`,
`+?`, `??`, `{n,m}?` for the lazy forms.
- `(?i)`, `(?m)`, `(?s)` and combinations, at the start of the pattern
only.

A `{` that does not open a valid bound is a literal `{`. Named groups,
POSIX classes, Unicode classes and inline flag scoping are rejected with
a message naming the unsupported feature.

## Types

### `Regex`

```
data Regex  -- abstract: the constructors are not exported
```

A compiled pattern.

Values are immutable and safe to share. `Debug` renders the source
pattern. There is no `Eq` or `Ord` instance.

Instances: `Debug`

[Source of `Regex`](../../stdlib/regex.mdk#L86)

### `RegexError`

```
data RegexError
  = RegexError { message : String, position : Int }
```

Why a pattern would not compile, and where.

`position` is the codepoint offset in the pattern at which the parser
gave up.

Instances: `Eq`, `Debug`, [`Display`](#display-regexerror)

[Source of `RegexError`](../../stdlib/regex.mdk#L100)

### `Group`

```
data Group
  = Group { start : Int, end : Int, text : String }
```

One capture group's span and text.

`start` and `end` are codepoint offsets into the subject, `end`
exclusive.

Instances: `Eq`, `Debug`

[Source of `Group`](../../stdlib/regex.mdk#L117)

### `Match`

```
data Match
  = Match { start : Int, end : Int, text : String, groups : List (Option Group) }
```

Types: [`Option`](core.md#option), [`Group`](#group)

One match: its span, its text, and its capture groups.

`groups` holds group 1 onwards in pattern order, with `None` for a group
that did not take part in the match.

Instances: `Eq`, `Debug`

[Source of `Match`](../../stdlib/regex.mdk#L127)

## Compiling a pattern

### `compile`

```
compile : String -> Result RegexError Regex
compile pattern
```

Types: [`Result`](core.md#result), [`RegexError`](#regexerror)

The pattern compiled, or an `Err` naming what is wrong and where.

```medaka
> map source (compile "a+b")
Ok "a+b"
> compile "a("
Err (RegexError { message = "pattern is missing a closing )", position = 2 })
```

[Source of `compile`](../../stdlib/regex.mdk#L1482)

### `compileOrPanic`

```
compileOrPanic : String -> Regex
compileOrPanic pattern
```

The pattern compiled, panicking when it does not compile.

Use it for a pattern written as a literal in the program, and `compile`
for a pattern that comes from input. A top-level binding is evaluated
once, so the pattern compiles one time.

```medaka
> source (compileOrPanic "[0-9]+")
"[0-9]+"
```

[Source of `compileOrPanic`](../../stdlib/regex.mdk#L1571)

### `source`

```
source : Regex -> String
source re
```

The pattern the regex was compiled from.

```medaka
> source (compileOrPanic "^\\d+$")
"^\\d+$"
```

[Source of `source`](../../stdlib/regex.mdk#L1583)

### `escape`

```
escape : String -> String
escape s
```

The text as a pattern matching exactly itself, with every
metacharacter quoted.

Use it to embed input, such as a search string or the literal parts of a
glob, in a larger pattern.

```medaka
> escape "a.b*c"
"a\\.b\\*c"
> isFullMatch (compileOrPanic (escape "1+1=2")) "1+1=2"
True
```

[Source of `escape`](../../stdlib/regex.mdk#L1597)

## Matching

### `isMatch`

```
isMatch : Regex -> String -> Bool
isMatch re s
```

Whether the pattern matches anywhere in the subject.

```medaka
> isMatch (compileOrPanic "\\d") "abc7"
True
> isMatch (compileOrPanic "\\d") "abc"
False
```

[Source of `isMatch`](../../stdlib/regex.mdk#L1637)

### `isFullMatch`

```
isFullMatch : Regex -> String -> Bool
isFullMatch re s
```

Whether the pattern matches the whole subject.

The pattern is anchored at both ends, so a pattern that matches only a
prefix or a suffix does not pass.

```medaka
> isFullMatch (compileOrPanic "[a-z]+") "abc"
True
> isFullMatch (compileOrPanic "[a-z]+") "abc1"
False
```

[Source of `isFullMatch`](../../stdlib/regex.mdk#L1652)

### `find`

```
find : Regex -> String -> Option Match
find re s
```

Types: [`Option`](core.md#option), [`Match`](#match)

The leftmost match, or `None` when the pattern does not match.

```medaka
> find (compileOrPanic "\\d+") "ab123cd"
Some (Match { start = 2, end = 5, text = "123", groups = [] })
> find (compileOrPanic "z") "ab"
None
```

[Source of `find`](../../stdlib/regex.mdk#L1663)

### `findFrom`

```
findFrom : Int -> Regex -> String -> Option Match
findFrom from re s
```

Types: [`Option`](core.md#option), [`Match`](#match)

The leftmost match that starts at or after `from`.

`from` is clamped to the subject. `^` and `$` still mean the ends of the
whole subject, not of the searched tail.

```medaka
> map (m => (m : Match).start) (findFrom 3 (compileOrPanic "a") "aaaaa")
Some 3
> findFrom 3 (compileOrPanic "^a") "aaaaa"
None
```

[Source of `findFrom`](../../stdlib/regex.mdk#L1690)

### `fullMatch`

```
fullMatch : Regex -> String -> Option Match
fullMatch re s
```

Types: [`Option`](core.md#option), [`Match`](#match)

The match covering the whole subject, or `None`.

```medaka
> map (m => (m : Match).text) (fullMatch (compileOrPanic "a|ab") "ab")
Some "ab"
> fullMatch (compileOrPanic "a") "ab"
None
```

[Source of `fullMatch`](../../stdlib/regex.mdk#L1730)

### `findAll`

```
findAll : Regex -> String -> List Match
findAll re s
```

Types: [`Match`](#match)

Every match, left to right, none of them overlapping.

An empty match is kept, except directly at the end of the previous match:
`\d*` over `"a1b"` reports the empty match before `"a"`, `"1"`, and the
empty match at the end.

```medaka
> map (m => (m : Match).text) (findAll (compileOrPanic "\\d+") "a1b22c")
["1", "22"]
> map (m => (m : Match).text) (findAll (compileOrPanic "\\d*") "a1b")
["", "1", ""]
```

[Source of `findAll`](../../stdlib/regex.mdk#L1744)

## Byte subjects

### `isFullMatchBytes`

```
isFullMatchBytes : Int -> Int -> Regex -> Bytes -> Bool
isFullMatchBytes start end re bytes
```

Types: [`Bytes`](bytes.md#bytes-1)

Whether the pattern matches the whole of `bytes[start..end)`, read as
UTF-8.

Only the window is read; the rest of `bytes` is not. The window is read
as the module's introduction says, so a pattern means on the bytes what
it means on their decoded text, and a bound counts codepoints. `start`
and `end` are clamped to the buffer, and `^`, `$` and `\b` refer to the
ends of the window.

```medaka
> isFullMatchBytes 0 3 (compileOrPanic "[a-z]+") (B.encodeUtf8 "abc")
True
> isFullMatchBytes 0 3 (compileOrPanic "[a-z]+") (B.encodeUtf8 "abc.")
True
> isFullMatchBytes 0 4 (compileOrPanic "[a-z]+") (B.encodeUtf8 "abc.")
False
```

[Source of `isFullMatchBytes`](../../stdlib/regex.mdk#L1807)

### `findBytes`

```
findBytes : Int -> Int -> Regex -> Bytes -> Option Match
findBytes start end re bytes
```

Types: [`Bytes`](bytes.md#bytes-1), [`Option`](core.md#option), [`Match`](#match)

The leftmost match in `bytes[start..end)`, or `None`.

`find` over a byte buffer. `start`, `end` and the reported offsets are
byte offsets into the whole buffer, and a match starts and ends on a
codepoint's first byte. The match's text and each group's text are the
matched bytes decoded as UTF-8.

```medaka
> map (m => (m : Match).text) (findBytes 0 4 (compileOrPanic "[0-9]+") (B.encodeUtf8 "a12b"))
Some "12"
> map (m => (m : Match).start) (findBytes 0 4 (compileOrPanic "[0-9]+") (B.encodeUtf8 "a12b"))
Some 1
> findBytes 0 1 (compileOrPanic "[0-9]+") (B.encodeUtf8 "a12b")
None
```

[Source of `findBytes`](../../stdlib/regex.mdk#L1859)

### `findBytesFrom`

```
findBytesFrom : Int -> Int -> Int -> Regex -> Bytes -> Option Match
findBytesFrom from start end re bytes
```

Types: [`Bytes`](bytes.md#bytes-1), [`Option`](core.md#option), [`Match`](#match)

The leftmost match in `bytes[start..end)` that starts at or after
`from`.

`findFrom` over a byte buffer. `^`, `$` and `\b` still mean the ends of
the window, not of the searched tail, so a loop that searches again at
the end of each match finds the matches `findAllBytes` finds, in time
proportional to how far it reads. `from` is clamped to the window and is
expected to be a codepoint's first byte, such as the end of a match.

```medaka
> map (m => (m : Match).start) (findBytesFrom 2 0 6 (compileOrPanic "ab") (B.encodeUtf8 "ababab"))
Some 2
> findBytesFrom 2 0 6 (compileOrPanic "^ab") (B.encodeUtf8 "ababab")
None
> map (m => (m : Match).start) (findBytesFrom 1 0 4 (compileOrPanic "\\bb") (B.encodeUtf8 "ab b"))
Some 3
```

[Source of `findBytesFrom`](../../stdlib/regex.mdk#L1910)

### `findAllBytes`

```
findAllBytes : Int -> Int -> Regex -> Bytes -> List Match
findAllBytes start end re bytes
```

Types: [`Bytes`](bytes.md#bytes-1), [`Match`](#match)

Every match in `bytes[start..end)`, left to right, none of them
overlapping.

`findAll` over a byte buffer: the window is decoded once, and an empty
match is kept as `findAll` keeps it. Offsets are byte offsets into the
whole buffer, and `^`, `$` and `\b` mean the ends of the window.

```medaka
> map (m => (m : Match).start) (findAllBytes 0 4 (compileOrPanic "^ab|b") (B.encodeUtf8 "abab"))
[0, 3]
> map (m => (m : Match).text) (findAllBytes 0 7 (compileOrPanic "é+") (B.encodeUtf8 "éaéé"))
["é", "éé"]
```

[Source of `findAllBytes`](../../stdlib/regex.mdk#L1933)

## Replacing and splitting

### `replaceFirst`

```
replaceFirst : Regex -> String -> String -> String
replaceFirst re repl s
```

The subject with the first match replaced by `repl`.

In `repl`, `$0` is the whole match, `$1` to `$9` are the capture groups,
and `$$` is a literal `$`. A group that did not take part expands to the
empty string, and a `$` before anything else is itself. A backslash
followed by a digit, such as `\1`, is not a backreference: it stays
literal text, and the group is spelled `$1`.

```medaka
> replaceFirst (compileOrPanic "\\d+") "N" "a1b2"
"aNb2"
> replaceFirst (compileOrPanic "(\\w+)@(\\w+)") "$2/$1" "user@host"
"host/user"
```

[Source of `replaceFirst`](../../stdlib/regex.mdk#L2000)

### `replaceAll`

```
replaceAll : Regex -> String -> String -> String
replaceAll re repl s
```

The subject with every match replaced by `repl`.

`repl` expands as in `replaceFirst`, so a backslash followed by a digit, such
as `\1`, stays literal text and the group is spelled `$1`.

```medaka
> replaceAll (compileOrPanic "\\s+") " " "a  b\tc"
"a b c"
> replaceAll (compileOrPanic "a*") "-" "abc"
"-b-c-"
> replaceAll (compileOrPanic "(a)(b)") "\\2\\1" "xaby"
"x\\2\\1y"
> replaceAll (compileOrPanic "(a)(b)") "$2$1" "xaby"
"xbay"
```

[Source of `replaceAll`](../../stdlib/regex.mdk#L2022)

### `replaceAllWith`

```
replaceAllWith : Regex -> (Match -> <e> String) -> String -> <e> String
replaceAllWith re f s
```

Types: [`Match`](#match)

The subject with every match replaced by `f` applied to it.

Nothing in the result is rescanned, so a replacement that looks like the
pattern is left alone.

```medaka
> replaceAllWith (compileOrPanic "\\d") (m => "[" ++ (m : Match).text ++ "]") "a1b2"
"a[1]b[2]"
```

[Source of `replaceAllWith`](../../stdlib/regex.mdk#L2037)

### `split`

```
split : Regex -> String -> List String
split re s
```

The subject cut at every match, with the matches dropped.

A leading or trailing separator leaves an empty piece, as `string.split`
does, so joining the pieces back with a literal separator recovers the
subject. A subject with no match is returned whole. The empty pattern cuts
between every two characters, so it gives no piece for an empty subject.

```medaka
> split (compileOrPanic ",\\s*") "a, b,c"
["a", "b", "c"]
> split (compileOrPanic ",") ",a,"
["", "a", ""]
```

[Source of `split`](../../stdlib/regex.mdk#L2096)

## Instances

### `Display RegexError`

```
impl Display RegexError
```

Types: [`Display`](core.md#display), [`RegexError`](#regexerror)

`display` renders the message and the position, as `compileOrPanic` words
them.

[Source of `Display RegexError`](../../stdlib/regex.mdk#L107)

