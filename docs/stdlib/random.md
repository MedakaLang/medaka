# random

Random values: integers and floats in a range, choices, shuffles and
samples from the seeded stream, and bytes from the operating system's
entropy.

Import it in either form:

```
import random            -- Random.shuffle
import random.{shuffle}  -- shuffle
```

Every function but `secureBytes` and `secureToken` draws from the seeded
stream that `setSeed`, `randomState` and `restoreRandomState` control: the
same seed gives the same values on every engine, and without a seed each
run draws a different stream. The seeded stream is not for secrets.
`secureBytes` and `secureToken` read the operating system's entropy
instead, which a seed never reaches and which they never draw from the
seeded stream.

A range that holds no value (`lo >= hi`, or a `Float` bound that is not
finite) answers its lower bound without drawing, and a count of zero or
less gives an empty result, so none of these functions rejects its
arguments.

## `intBetween`

```
intBetween : Int -> Int -> <Rand> Int
intBetween lo hi
```

A random integer between `lo` and `hi`, both included, drawn from the
seeded stream and exactly uniform over the range. A range with
`lo >= hi` answers `lo` and draws nothing.

```medaka
> intBetween 5 5
5
> intBetween 9 2
9
> (_ => intBetween 1 6) (setSeed 42)
6
```

[Source of `intBetween`](../../stdlib/random.mdk#L64)

## `float`

```
float : Unit -> <Rand> Float
```

A random `Float` in `[0, 1)`: a uniform multiple of `2^-53`, drawn from
the seeded stream. This is not the prelude's `randomFloat`, whose range is
`[-1, 1)`.

```medaka
> (_ => float ()) (setSeed 42)
0.7248717246943267
```

[Source of `float`](../../stdlib/random.mdk#L83)

## `floatBetween`

```
floatBetween : Float -> Float -> <Rand> Float
floatBetween lo hi
```

A random `Float` in `[lo, hi)`, drawn from the seeded stream. A range
with no interior (`lo >= hi`, a NaN bound, or a bound that is infinite)
answers `lo` and draws nothing. A range wider than the largest finite
`Float` is handled without overflow.

```medaka
> floatBetween 2.5 2.5
2.5
> (_ => floatBetween 1.0 2.0) (setSeed 42)
1.7248717246943266
```

[Source of `floatBetween`](../../stdlib/random.mdk#L96)

## `bool`

```
bool : Unit -> <Rand> Bool
```

A fair coin, drawn from the seeded stream.

```medaka
> (_ => bool ()) (setSeed 42)
True
```

[Source of `bool`](../../stdlib/random.mdk#L111)

## `choice`

```
choice : List a -> <Rand> Option a
choice xs
```

Types: [`Option`](core.md#option)

A uniformly chosen element of the list, or `None` for the empty list.
Draws from the seeded stream, and draws nothing from an empty list.

```medaka
> choice ([] : List Int)
None
> choice [7]
Some 7
```

[Source of `choice`](../../stdlib/random.mdk#L122)

## `shuffle`

```
shuffle : List a -> <Rand> List a
shuffle xs
```

The list in a uniformly random order (a forward Fisher-Yates shuffle),
drawn from the seeded stream.

```medaka
> shuffle ([] : List Int)
[]
> shuffle [7]
[7]
```

[Source of `shuffle`](../../stdlib/random.mdk#L188)

## `sample`

```
sample : Int -> List a -> <Rand> List a
sample k xs
```

`k` distinct positions of the list, in a uniformly random order: the
first `k` elements that `shuffle` would give from the same state. `k <= 0`
gives `[]` and `k` of at least the length gives the whole list shuffled.

```medaka
> sample 0 [1, 2, 3]
[]
> sample 3 [7]
[7]
```

[Source of `sample`](../../stdlib/random.mdk#L200)

## `bytes`

```
bytes : Int -> <Rand> Bytes
bytes n
```

Types: [`Bytes`](bytes.md#bytes-1)

`n` bytes drawn uniformly from the seeded stream, so the same seed gives
the same bytes on every engine. For a secret, use `secureBytes`, which
reads the operating system's entropy instead. `n <= 0` gives empty
`Bytes`.

```medaka
> (_ => bytes 4) (setSeed 7)
Bytes "d71c02cb"
```

[Source of `bytes`](../../stdlib/random.mdk#L211)

## `secureBytes`

```
secureBytes : Int -> <Rand> Bytes
secureBytes n
```

Types: [`Bytes`](bytes.md#bytes-1)

`n` bytes from the operating system's entropy source. This reads the host
and never the seeded stream: `setSeed` does not repeat it, and a call
does not move `randomState`. Nothing branches on the bytes. `n <= 0` gives
empty `Bytes`. Panics when the host's entropy source fails.

```medaka
> secureBytes 0
Bytes ""
```

[Source of `secureBytes`](../../stdlib/random.mdk#L227)

## `secureToken`

```
secureToken : Int -> <Rand> String
secureToken n
```

A URL-safe token: `n` bytes of `secureBytes`, written as unpadded
URL-safe base64 (`4n/3` characters, rounded up). `n <= 0` gives `""`.
Panics when the host's entropy source fails.

```medaka
> secureToken 0
""
```

[Source of `secureToken`](../../stdlib/random.mdk#L241)

