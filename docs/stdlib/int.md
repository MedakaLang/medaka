# int

Operations on `Int`: its text forms, exact division, and integer powers.

Import it in either form:

```
import int        -- Int.gcd
import int.{gcd}  -- gcd
```

An `Int` is a signed 63-bit integer. Arithmetic, comparison, `abs`, `min`,
`max` and the bit operations (`bitAnd`, `shiftLeft` and the rest) are in
scope without an import, and `minBound` and `maxBound` give its range.
This module holds what is specific to `Int` beyond those.

```medaka
import int as Int

main = match Int.parse "42"
  Some n => println (Int.toStringRadix 2 n)
  None => println "not a number"
```

## Text

### `toString`

```
toString : Int -> String
toString n
```

`n` written in decimal.

```medaka
> toString 42
"42"
> toString (-7)
"-7"
```

[Source of `toString`](../../stdlib/int.mdk#L24)

### `parse`

```
parse : String -> Option Int
parse s
```

Types: [`Option`](core.md#option)

The integer written in decimal in `s`, with an optional leading `-` or
`+`.

`None` when `s` is empty, contains any other character, or names a value
outside the `Int` range.

```medaka
> parse "42"
Some 42
> parse "12x"
None
```

[Source of `parse`](../../stdlib/int.mdk#L38)

### `toStringRadix`

```
toStringRadix : Int -> Int -> Option String
toStringRadix radix n
```

Types: [`Option`](core.md#option)

`n` written in `radix`, the radix first.

The digits are 0 to 9 then the lowercase letters a to z, with a leading `-`
for a negative `n` and no prefix. `None` when `radix` is outside 2 to 36. The
most negative `Int` renders correctly.

```medaka
> toStringRadix 16 255
Some "ff"
> toStringRadix 2 (-5)
Some "-101"
```

[Source of `toStringRadix`](../../stdlib/int.mdk#L65)

### `parseRadix`

```
parseRadix : Int -> String -> Option Int
parseRadix radix s
```

Types: [`Option`](core.md#option)

The integer written in `s` in `radix`, the radix first.

Letters are read in either case, and one leading `-` is allowed. Leading
zeros are fine. `None` for a radix outside 2 to 36, an empty string, a lone
`-`, a `+`, a prefix such as `0x`, an underscore, whitespace, a digit
outside the radix, or a value outside the `Int` range; the text of the
smallest and the largest `Int` is accepted.

```medaka
> parseRadix 16 "FF"
Some 255
> parseRadix 2 "12"
None
```

[Source of `parseRadix`](../../stdlib/int.mdk#L103)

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

[Source of `groupThousands`](../../stdlib/int.mdk#L180)

## Conversion

### `toFloat`

```
toFloat : Int -> Float
toFloat n
```

`n` as a float.

An `n` of magnitude above `9007199254740992` may not have an exact float,
and gives the nearest one.

```medaka
> toFloat 3
3.0
```

[Source of `toFloat`](../../stdlib/int.mdk#L222)

## Division

### `floorDiv`

```
floorDiv : Int -> Int -> Int
floorDiv a b
```

Division rounding the quotient towards negative infinity.

The `/` operator rounds towards zero, so the two differ on negative
operands. This is the form that calendar and index arithmetic want.

```medaka
> floorDiv 7 3
2
> floorDiv (0 - 7) 3
-3
```

[Source of `floorDiv`](../../stdlib/int.mdk#L237)

### `floorMod`

```
floorMod : Int -> Int -> Int
floorMod a b
```

The remainder that goes with `floorDiv`, taking the sign of the
divisor.

`floorDiv a b * b + floorMod a b` is always `a`. The `%` operator takes
the sign of the dividend instead.

```medaka
> floorMod 7 3
1
> floorMod (0 - 7) 3
2
```

[Source of `floorMod`](../../stdlib/int.mdk#L261)

### `gcd`

```
gcd : Int -> Int -> Int
gcd a b
```

The greatest common divisor, never negative.

`gcd 0 0` is `0`.

```medaka
> gcd 12 18
6
```

[Source of `gcd`](../../stdlib/int.mdk#L280)

### `lcm`

```
lcm : Int -> Int -> Int
lcm a b
```

The least common multiple, never negative.

`0` when either argument is `0`.

```medaka
> lcm 4 6
12
```

[Source of `lcm`](../../stdlib/int.mdk#L305)

## Powers

### `pow`

```
pow : Int -> Int -> Int
pow b n
```

`b` raised to the integer power `n`.

`1` when `n <= 0`. The prelude's `pow` is the float form.

```medaka
> pow 2 10
1024
```

[Source of `pow`](../../stdlib/int.mdk#L322)

## Instances

- `Int`: `Eq`, `Ord`, `Debug`, `Display`, `Hashable`, `Num`, [`Bounded`](#bounded-int), [`Arbitrary`](#arbitrary-int), `Generic`

### `Bounded Int`

```
impl Bounded Int
```

Types: [`Bounded`](core.md#bounded)

The platform's 63-bit integer limits.

```medaka
> (minBound : Int) < (maxBound : Int)
True
```

[Source of `Bounded Int`](../../stdlib/core.mdk#L1143)

### `Arbitrary Int`

```
impl Arbitrary Int
```

Types: [`Arbitrary`](core.md#arbitrary)

Draws from `-1000` to `1000`. Shrinks towards `0`.

[Source of `Arbitrary Int`](../../stdlib/core.mdk#L2391)

