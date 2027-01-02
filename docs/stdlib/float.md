# float

Operations on `Float`: its text forms, rounding to an integer, and the
tests for NaN and infinity.

Import it in either form:

```
import float            -- Float.toFixed
import float.{toFixed}  -- toFixed
```

A `Float` is an IEEE 754 double. Arithmetic, comparison, `abs`, `min`,
`max`, and the libm functions (`sqrt`, `pow`, `floor`, `round` and the
rest, each from `Float` to `Float`) are in scope without an import; the
`math` module adds angles, interpolation and statistics. This module holds
what is specific to `Float` beyond those.

```medaka
import float as Float

main = match Float.parse "2.675"
  Some x => println (Float.toFixed 2 x)
  None => println "not a number"
```

## Text

### `toString`

```
toString : Float -> String
toString x
```

`x` written in decimal, in the shortest form that reads back as `x`.

```medaka
> toString 3.5
"3.5"
> toString 1.0e21
"1e+21"
```

[Source of `toString`](../../stdlib/float.mdk#L26)

### `parse`

```
parse : String -> Option Float
parse s
```

Types: [`Option`](core.md#option)

The floating-point number written in `s`, or `None` when `s` is not
one.

The whole of `s` must be the number. Decimal notation with an optional
exponent is accepted, and so is everything else the C library reads as a
number: a hexadecimal float such as "0x10", the words "inf", "infinity"
and "nan" in any letter case, and white space before the number (none
after it). A caller that wants decimal notation alone checks the
characters first.

```medaka
> parse "3.5"
Some 3.5
> parse "1e3"
Some 1000.0
> parse "0x10"
Some 16.0
> parse "3.5 "
None
> parse "nope"
None
```

[Source of `parse`](../../stdlib/float.mdk#L50)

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

[Source of `toFixed`](../../stdlib/float.mdk#L71)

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

[Source of `toSignificant`](../../stdlib/float.mdk#L99)

## Rounding to integers

### `truncInt`

```
truncInt : Float -> Int
truncInt x
```

`x` with its fraction dropped, as an integer: rounding towards zero.

Values outside the `Int` range saturate to the nearest bound, and `NaN`
gives `0`.

```medaka
> truncInt 3.7
3
> truncInt (-3.7)
-3
```

[Source of `truncInt`](../../stdlib/float.mdk#L114)

### `roundInt`

```
roundInt : Float -> Int
roundInt x
```

The integer nearest to `x`, with a half rounded away from zero.

Values outside the `Int` range saturate to the nearest bound, and `NaN`
gives `0`.

```medaka
> roundInt 2.5
3
> roundInt (-2.5)
-3
```

[Source of `roundInt`](../../stdlib/float.mdk#L132)

### `floorInt`

```
floorInt : Float -> Int
floorInt x
```

The greatest integer not above `x`.

Values outside the `Int` range saturate to the nearest bound, and `NaN`
gives `0`.

```medaka
> floorInt 3.7
3
> floorInt (-0.5)
-1
```

[Source of `floorInt`](../../stdlib/float.mdk#L154)

### `ceilInt`

```
ceilInt : Float -> Int
ceilInt x
```

The least integer not below `x`.

Values outside the `Int` range saturate to the nearest bound, and `NaN`
gives `0`.

```medaka
> ceilInt 3.2
4
> ceilInt (-0.5)
0
```

[Source of `ceilInt`](../../stdlib/float.mdk#L172)

## Predicates

### `isNaN`

```
isNaN : Float -> Bool
isNaN x
```

Whether `x` is NaN, the one value not equal to itself.

```medaka
> isNaN 1.0
False
```

[Source of `isNaN`](../../stdlib/float.mdk#L187)

### `isInfinite`

```
isInfinite : Float -> Bool
isInfinite x
```

Whether `x` is positive or negative infinity.

```medaka
> isInfinite 1.0
False
```

[Source of `isInfinite`](../../stdlib/float.mdk#L196)

### `isFinite`

```
isFinite : Float -> Bool
isFinite x
```

Whether `x` is an ordinary number: neither NaN nor infinite.

```medaka
> isFinite 1.0
True
```

[Source of `isFinite`](../../stdlib/float.mdk#L204)

## Instances

- `Float`: `Eq`, [`Ord`](#ord-float), `Debug`, `Display`, `Hashable`, `Num`, `Arbitrary`, `Generic`

### `Ord Float`

```
impl Ord Float
```

Types: [`Ord`](core.md#ord)

Floats are totally ordered, NaN included:

```
-NaN < -inf < ... < -0.0 = +0.0 < ... < +inf < +NaN
```

`compare` agrees with `==` on every non-NaN value, so `-0.0` and `0.0`
compare `Eq`. Two NaNs of the same sign also compare `Eq`, even though
`nan == nan` is `False`. This makes `list.sort`, `min`, and `max` deterministic
on data that contains NaN.

`lt`, `gt`, `lte`, and `gte` are the IEEE comparisons, and are all `False`
when either operand is NaN.

[Source of `Ord Float`](../../stdlib/core.mdk#L251)

