# math

Floating-point math: angles, interpolation, logarithms and statistics.

Import it in either form:

```
import math           -- Math.median
import math.{median}  -- median
```

The libm functions (`sqrt`, `exp`, `log`, `sin`, `pow`, `floor`, and the
rest) and the constants `pi` and `e` are primitives, in scope everywhere
without an import; see the `runtime` page. This module adds the
functions built on them.

`abs`, `signum`, `min`, `max`, and `clamp` come from the prelude and
work on floats already. Rounding to an integer and the tests for NaN and
infinity are in `float`; exact integer division, the greatest common
divisor and integer powers are in `int`.

## Angles

### `toRadians`

```
toRadians : Float -> Float
toRadians deg
```

An angle in degrees converted to radians.

```medaka
> toRadians 0.0
0.0
```

[Source of `toRadians`](../../stdlib/math.mdk#L22)

### `toDegrees`

```
toDegrees : Float -> Float
toDegrees rad
```

An angle in radians converted to degrees.

```medaka
> toDegrees 0.0
0.0
```

[Source of `toDegrees`](../../stdlib/math.mdk#L30)

## Interpolation

### `lerp`

```
lerp : Float -> Float -> Float -> Float
lerp a b t
```

The point a fraction `t` of the way from `a` to `b`: `a + (b - a) * t`.

`t` is not clamped, so a value outside `[0.0, 1.0]` extrapolates.
`lerp a b (clamp 0.0 1.0 t)` is the clamped form.

```medaka
> lerp 0.0 10.0 0.5
5.0
> lerp 0.0 10.0 2.0
20.0
```

[Source of `lerp`](../../stdlib/math.mdk#L45)

### `approxEq`

```
approxEq : Float -> Float -> Float -> Bool
approxEq a b eps
```

Whether `a` and `b` differ by at most `eps`.

The tolerance is absolute, so choose `eps` to suit the magnitude of the
values. `False` whenever either value is NaN, and also for two equal
infinities, since their difference is NaN.

```medaka
> approxEq 1.0 1.0000001 0.001
True
> approxEq 1.0 2.0 0.001
False
```

[Source of `approxEq`](../../stdlib/math.mdk#L66)

## Statistics

### `mean`

```
mean : List Float -> Option Float
mean xs
```

Types: [`Option`](core.md#option)

The arithmetic mean of a list, or `None` for an empty list.

The elements are added in floating point, so the last digits can differ
from Python's statistics module, which sums exactly.

```medaka
> mean [1.0, 2.0, 3.0, 6.0]
Some 3.0
> mean []
None
```

[Source of `mean`](../../stdlib/math.mdk#L84)

### `median`

```
median : List Float -> Option Float
median xs
```

Types: [`Option`](core.md#option)

The median of a list, or `None` for an empty list.

For an odd length it is the middle value, and for an even length the mean
of the two middle values. A NaN in the list gives an unspecified result.

For an even length the result can differ in the last digit from
`percentile 50.0`, which interpolates instead of averaging.

```medaka
> median [3.0, 1.0, 2.0]
Some 2.0
> median [4.0, 1.0, 3.0, 2.0]
Some 2.5
> median [1.0, 2.0, 1.0 / 0.0]
Some 2.0
```

[Source of `median`](../../stdlib/math.mdk#L107)

### `stdev`

```
stdev : List Float -> Option Float
stdev xs
```

Types: [`Option`](core.md#option)

The sample standard deviation, dividing by `n - 1` as Python's
statistics module does, or `None` for fewer than two values.

The sums are taken in floating point, so the last digits can differ from
Python's statistics module, which sums exactly. A NaN in the list gives an
unspecified result.

```medaka
> stdev [1.0, 3.0]
Some 1.4142135623730951
> stdev [1.0]
None
```

[Source of `stdev`](../../stdlib/math.mdk#L131)

### `percentile`

```
percentile : Float -> List Float -> Option Float
percentile p xs
```

Types: [`Option`](core.md#option)

The `p`th percentile of a list, for `p` from 0 to 100, or `None` for an
empty list or a `p` outside that range.

It interpolates linearly between the closest ranks of the sorted list, as
numpy's default and Excel's inclusive percentile do, and an exact rank gives
that element itself. A NaN in the list gives an unspecified result.

For an odd length `percentile 50.0 xs` equals `median xs`; for an even
length the two can differ in the last digit.

```medaka
> percentile 0.0 [4.0, 1.0, 3.0, 2.0]
Some 1.0
> percentile 50.0 [4.0, 1.0, 3.0, 2.0]
Some 2.5
> percentile 100.0 [4.0, 1.0, 3.0, 2.0]
Some 4.0
> percentile 100.0 [1.0, 1.0 / 0.0]
Some inf
> percentile 101.0 [1.0]
None
```

[Source of `percentile`](../../stdlib/math.mdk#L160)

## Logarithms

### `logBase`

```
logBase : Float -> Float -> Float
logBase base x
```

The logarithm of `x` in base `base`, computed as `log x / log base`.

Subject to floating-point rounding, so `logBase 10.0 1000.0` is not
exactly `3.0`.

```medaka
> logBase 2.0 8.0
3.0
```

[Source of `logBase`](../../stdlib/math.mdk#L195)

