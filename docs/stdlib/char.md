# char

Operations on `Char`, one Unicode codepoint.

Import it in either form:

```
import char            -- Char.isDigit
import char.{isDigit}  -- isDigit
```

Letter, digit and case functions here are ASCII only: a non-ASCII character
is never a letter or a digit and has no other case, and each such function
but `isDigit` says so in its name. `isSpace` also accepts the Unicode
spaces. Case mapping that follows Unicode works on a whole `String`, since
one character can map to several: see `string.toUpper`.

```medaka
import char as Char

main = println (Char.isDigit '7' && not (Char.isSpace '7'))
```

## Codepoints

### `code`

```
code : Char -> Int
code c
```

The codepoint of `c`, from `0` to `1114111`.

```medaka
> code 'A'
65
> code 'é'
233
```

[Source of `code`](../../stdlib/char.mdk#L23)

### `fromCode`

```
fromCode : Int -> Option Char
fromCode n
```

Types: [`Option`](core.md#option)

The character at the codepoint `n`, or `None` when `n` is not one: below
`0`, above `1114111`, or a surrogate.

```medaka
> fromCode 65
Some 'A'
> fromCode (-1)
None
```

[Source of `fromCode`](../../stdlib/char.mdk#L34)

## Classification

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

[Source of `isDigit`](../../stdlib/char.mdk#L51)

### `isAlphaAscii`

```
isAlphaAscii : Char -> Bool
isAlphaAscii c
```

Whether `c` is an ASCII letter.

```medaka
> isAlphaAscii 'q'
True
> isAlphaAscii 'é'
False
```

[Source of `isAlphaAscii`](../../stdlib/char.mdk#L61)

### `isAlphaNumAscii`

```
isAlphaNumAscii : Char -> Bool
isAlphaNumAscii c
```

Whether `c` is an ASCII letter or digit.

```medaka
> isAlphaNumAscii '7'
True
> isAlphaNumAscii '_'
False
```

[Source of `isAlphaNumAscii`](../../stdlib/char.mdk#L71)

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
> isSpace 'x'
False
```

[Source of `isSpace`](../../stdlib/char.mdk#L86)

### `isUpperAscii`

```
isUpperAscii : Char -> Bool
isUpperAscii c
```

Whether `c` is an ASCII uppercase letter.

Non-ASCII letters such as `É` are not, though `string.toLower` maps them.

```medaka
> isUpperAscii 'Q'
True
> isUpperAscii 'É'
False
```

[Source of `isUpperAscii`](../../stdlib/char.mdk#L111)

### `isLowerAscii`

```
isLowerAscii : Char -> Bool
isLowerAscii c
```

Whether `c` is an ASCII lowercase letter.

Non-ASCII letters such as `é` are not, though `string.toUpper` maps them.

```medaka
> isLowerAscii 'q'
True
> isLowerAscii 'é'
False
```

[Source of `isLowerAscii`](../../stdlib/char.mdk#L123)

### `isPunctAscii`

```
isPunctAscii : Char -> Bool
isPunctAscii c
```

Whether `c` is ASCII punctuation: printable, not a letter, digit or space.

```medaka
> isPunctAscii '+'
True
> isPunctAscii 'a'
False
```

[Source of `isPunctAscii`](../../stdlib/char.mdk#L133)

## Case

### `toUpperAscii`

```
toUpperAscii : Char -> Char
toUpperAscii c
```

`c` in uppercase when it is an ASCII letter, and `c` itself otherwise.

```medaka
> toUpperAscii 'q'
'Q'
> toUpperAscii 'é'
'é'
```

[Source of `toUpperAscii`](../../stdlib/char.mdk#L145)

### `toLowerAscii`

```
toLowerAscii : Char -> Char
toLowerAscii c
```

`c` in lowercase when it is an ASCII letter, and `c` itself otherwise.

```medaka
> toLowerAscii 'Q'
'q'
> toLowerAscii 'É'
'É'
```

[Source of `toLowerAscii`](../../stdlib/char.mdk#L155)

## Digits

### `toDigit`

```
toDigit : Char -> Option Int
toDigit c
```

Types: [`Option`](core.md#option)

The value of a hexadecimal digit: `'0'` to `'9'` give `0` to `9`, and
`'a'` to `'f'` or `'A'` to `'F'` give `10` to `15`. `None` for any other
character.

A caller reading decimal digits checks `isDigit` first.

```medaka
> toDigit '7'
Some 7
> toDigit 'f'
Some 15
```

[Source of `toDigit`](../../stdlib/char.mdk#L171)

### `fromDigit`

```
fromDigit : Int -> Option Char
fromDigit n
```

Types: [`Option`](core.md#option)

The lowercase hexadecimal digit for a value from `0` to `15`, or `None`
outside that range. The inverse of `toDigit`.

```medaka
> fromDigit 7
Some '7'
> fromDigit 12
Some 'c'
```

[Source of `fromDigit`](../../stdlib/char.mdk#L196)

## Instances

- `Char`: `Eq`, `Ord`, `Debug`, `Display`, `Hashable`, [`Bounded`](#bounded-char), `Arbitrary`, `Generic`

### `Bounded Char`

```
impl Bounded Char
```

Types: [`Bounded`](core.md#bounded)

The Unicode scalar values, U+0000 to U+10FFFF.

```medaka
> charCode (maxBound : Char)
1114111
```

[Source of `Bounded Char`](../../stdlib/core.mdk#L1151)

