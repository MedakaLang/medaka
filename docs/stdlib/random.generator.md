# random.generator

Random values without effects: each call takes a generator and returns a
value and the next generator.

Import it in either form:

```
import random.generator             -- Generator.fromSeed
import random.generator.{fromSeed}  -- fromSeed
```

A `Generator` is the state of a random stream. `fromSeed` makes one, and
each drawing function takes a generator and answers the value it drew
together with the generator to draw from next. Nothing here has an
effect: the same generator always gives the same value, so a program
that passes its generators along explicitly can be run again exactly.

Every function draws what the function of the same name in the module
`random` draws: a generator from `fromSeed n` gives the values that the
seeded stream gives after `setSeed n`, on every engine. Ranges and counts
that hold nothing are treated as they are there, and draw nothing.

`split` makes two generators from one, for handing a stream of its own to
each of two parts of a program.

A generator is not for secrets: its values follow from its seed.

## `Generator`

```
data Generator  -- abstract: the constructors are not exported
```

The state of a random stream.

Two generators are equal when they will draw the same values.

Instances: `Eq`, `Debug`

[Source of `Generator`](../../stdlib/random/generator.mdk#L32)

## `fromSeed`

```
fromSeed : Int -> Generator
fromSeed seed
```

The generator for a seed.

```medaka
> fst (intBetween 1 6 (fromSeed 42))
6
```

[Source of `fromSeed`](../../stdlib/random/generator.mdk#L38)

## `split`

```
split : Generator -> (Generator, Generator)
split g
```

Two generators from one.

The first starts a stream of its own, from a state that a draw chooses,
and the second carries on from the one given.

```medaka
> (pair => fst pair == snd pair) (split (fromSeed 1))
False
```

[Source of `split`](../../stdlib/random/generator.mdk#L57)

## `intBetween`

```
intBetween : Int -> Int -> Generator -> (Int, Generator)
intBetween lo hi g
```

A random integer between `lo` and `hi`, both included, exactly uniform
over the range. A range with `lo >= hi` answers `lo` and the generator it
was given.

```medaka
> fst (intBetween 5 5 (fromSeed 0))
5
> fst (intBetween 1 6 (fromSeed 42))
6
```

[Source of `intBetween`](../../stdlib/random/generator.mdk#L107)

## `float`

```
float : Generator -> (Float, Generator)
float g
```

A random `Float` in `[0, 1)`: a uniform multiple of `2^-53`.

```medaka
> fst (float (fromSeed 42))
0.7248717246943267
```

[Source of `float`](../../stdlib/random/generator.mdk#L126)

## `floatBetween`

```
floatBetween : Float -> Float -> Generator -> (Float, Generator)
floatBetween lo hi g0
```

A random `Float` in `[lo, hi)`. A range with no interior (`lo >= hi`, a
NaN bound, or a bound that is infinite) answers `lo` and the generator it
was given.

```medaka
> fst (floatBetween 2.5 2.5 (fromSeed 0))
2.5
> fst (floatBetween 1.0 2.0 (fromSeed 42))
1.7248717246943266
```

[Source of `floatBetween`](../../stdlib/random/generator.mdk#L140)

## `bool`

```
bool : Generator -> (Bool, Generator)
bool g
```

A fair coin.

```medaka
> fst (bool (fromSeed 42))
True
```

[Source of `bool`](../../stdlib/random/generator.mdk#L156)

## `choice`

```
choice : List a -> Generator -> (Option a, Generator)
choice xs g
```

Types: [`Option`](core.md#option)

A uniformly chosen element of the list, or `None` for the empty list,
which draws nothing.

```medaka
> fst (choice ([] : List Int) (fromSeed 0))
None
> fst (choice [7] (fromSeed 0))
Some 7
```

[Source of `choice`](../../stdlib/random/generator.mdk#L169)

## `shuffle`

```
shuffle : List a -> Generator -> (List a, Generator)
shuffle xs g
```

The list in a uniformly random order.

```medaka
> fst (shuffle ([] : List Int) (fromSeed 0))
[]
> fst (shuffle [7] (fromSeed 0))
[7]
```

[Source of `shuffle`](../../stdlib/random/generator.mdk#L225)

## `sample`

```
sample : Int -> List a -> Generator -> (List a, Generator)
sample k xs g
```

`k` distinct positions of the list, in a uniformly random order: the
first `k` elements that `shuffle` would give from the same generator.
`k <= 0` gives `[]` and `k` of at least the length gives the whole list
shuffled.

```medaka
> fst (sample 0 [1, 2, 3] (fromSeed 0))
[]
> fst (sample 3 [7] (fromSeed 0))
[7]
```

[Source of `sample`](../../stdlib/random/generator.mdk#L238)

## `bytes`

```
bytes : Int -> Generator -> (Bytes, Generator)
bytes n g
```

Types: [`Bytes`](bytes.md#bytes-1)

`n` bytes drawn uniformly. `n <= 0` gives empty `Bytes` and the
generator it was given.

```medaka
> fst (bytes 4 (fromSeed 7))
Bytes "d71c02cb"
```

[Source of `bytes`](../../stdlib/random/generator.mdk#L254)

