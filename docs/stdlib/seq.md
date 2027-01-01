# seq

Lazy, reusable sequences of values.

Import it in either form:

```
import seq                -- Seq.unfold
import seq.{Seq, unfold}  -- unfold
```

A sequence computes each step when `next` requests it. Steps are not
memoized, so observing the same sequence twice recomputes its steps.
Generators and transformations are pure. Consumers such as `fold` and
`find` may use effectful callbacks.

A sequence is `Foldable`, so the prelude's `find`, `any`, `all`, `elem`,
`sum` and `length` apply to it, and `++` appends two sequences.

Import with `import seq as S` to distinguish sequence operations from
list operations.

## `Seq`

```
data Seq a  -- abstract: the constructors are not exported
```

A sequence whose elements are produced on demand.

Instances: [`Foldable`](#foldable-seq), [`Semigroup`](#semigroup-seq-a), `Monoid`

[Source of `Seq`](../../stdlib/seq.mdk#L17)

## Construction

### `unfold`

```
unfold : (s -> Option (a, s)) -> s -> Seq a
unfold step state
```

Types: [`Option`](core.md#option)

A sequence generated from an initial state.

The generator runs when an element is requested. It returns an element
and the next state, or `None` to end the sequence.

```medaka
> toList (unfold (n => if n > 3 then None else Some (n, n + 1)) 1)
[1, 2, 3]
```

[Source of `unfold`](../../stdlib/seq.mdk#L28)

### `fromList`

```
fromList : List a -> Seq a
```

A sequence containing the elements of a list in order.

```medaka
> toList (fromList [1, 2, 3])
[1, 2, 3]
```

[Source of `fromList`](../../stdlib/seq.mdk#L37)

## Generators

### `range`

```
range : Int -> Int -> Seq Int
range lo hi
```

A sequence of the integers from `lo` up to, but not including, `hi`.

It is empty when `lo` is not below `hi`.

```medaka
> toList (range 2 5)
[2, 3, 4]
```

[Source of `range`](../../stdlib/seq.mdk#L50)

### `iterate`

```
iterate : (a -> a) -> a -> Seq a
iterate f x
```

A sequence of `x`, `f x`, `f (f x)`, and so on.

The sequence is infinite, so take a prefix with `take` or stop at an
early-exit consumer such as `find`.

```medaka
> toList (take 4 (iterate (x => x * 2) 1))
[1, 2, 4, 8]
```

[Source of `iterate`](../../stdlib/seq.mdk#L61)

### `repeat`

```
repeat : a -> Seq a
repeat x
```

A sequence that repeats `x` forever.

The sequence is infinite, so take a prefix with `take` before consuming it.

```medaka
> toList (take 3 (repeat 'x'))
['x', 'x', 'x']
```

[Source of `repeat`](../../stdlib/seq.mdk#L71)

### `cycle`

```
cycle : Seq a -> Seq a
cycle xs
```

A sequence that repeats the elements of a source sequence.

The result is empty when the source is empty. Otherwise it is infinite, so
take a prefix with `take` before consuming it.

```medaka
> toList (take 5 (cycle (fromList [1, 2])))
[1, 2, 1, 2, 1]
```

[Source of `cycle`](../../stdlib/seq.mdk#L82)

## Observation

### `next`

```
next : Seq a -> Option (a, Seq a)
```

Types: [`Option`](core.md#option)

The next element and the remaining sequence, or `None` at the end.

```medaka
> Core.map fst (next (fromList [4, 5]))
Some 4
```

[Source of `next`](../../stdlib/seq.mdk#L92)

## Transformations

### `map`

```
map : (a -> b) -> Seq a -> Seq b
map f source
```

A sequence of the results of applying a function to each element.

The function runs only when the corresponding element is requested.

```medaka
> toList (map (n => n * 2) (fromList [1, 2, 3]))
[2, 4, 6]
```

[Source of `map`](../../stdlib/seq.mdk#L104)

### `filter`

```
filter : (a -> Bool) -> Seq a -> Seq a
filter predicate source
```

A sequence containing the elements that satisfy a predicate.

Elements are examined as they are requested.

```medaka
> toList (filter (n => n > 2) (fromList [1, 2, 3, 4]))
[3, 4]
```

[Source of `filter`](../../stdlib/seq.mdk#L115)

### `take`

```
take : Int -> Seq a -> Seq a
take n source
```

A sequence containing at most the first `n` elements.

A non-positive `n` produces an empty sequence without examining the source.

```medaka
> toList (take 3 (unfold (n => Some (n, n + 1)) 10))
[10, 11, 12]
```

[Source of `take`](../../stdlib/seq.mdk#L131)

### `drop`

```
drop : Int -> Seq a -> Seq a
drop n source
```

A sequence without its first `n` elements.

A non-positive `n` leaves the sequence whole, and an `n` past the end
leaves it empty. The skipped elements are examined when the first element
of the result is requested.

```medaka
> toList (drop 2 (fromList [1, 2, 3, 4, 5]))
[3, 4, 5]
```

[Source of `drop`](../../stdlib/seq.mdk#L148)

### `takeWhile`

```
takeWhile : (a -> Bool) -> Seq a -> Seq a
takeWhile predicate source
```

The longest prefix whose elements all satisfy a predicate.

The sequence ends at the first element that fails, so it ends an infinite
source.

```medaka
> toList (takeWhile (n => n < 3) (fromList [1, 2, 3, 4, 1]))
[1, 2]
```

[Source of `takeWhile`](../../stdlib/seq.mdk#L175)

### `dropWhile`

```
dropWhile : (a -> Bool) -> Seq a -> Seq a
dropWhile predicate source
```

A sequence without its longest prefix of elements that satisfy a predicate.

The prefix is examined when the first element of the result is requested.

```medaka
> toList (dropWhile (n => n < 3) (fromList [1, 2, 3, 4, 1]))
[3, 4, 1]
```

[Source of `dropWhile`](../../stdlib/seq.mdk#L187)

### `zip`

```
zip : Seq a -> Seq b -> Seq (a, b)
zip xs ys
```

A sequence of pairs of corresponding elements.

It is as long as the shorter sequence, so one side may be infinite.

```medaka
> toList (zip (fromList [1, 2, 3]) (fromList ["a", "b"]))
[(1, "a"), (2, "b")]
```

[Source of `zip`](../../stdlib/seq.mdk#L198)

### `indexed`

```
indexed : Seq a -> Seq (Int, a)
indexed source
```

A sequence of each element paired with its position, counting from `0`.

```medaka
> toList (indexed (fromList ["a", "b"]))
[(0, "a"), (1, "b")]
```

[Source of `indexed`](../../stdlib/seq.mdk#L209)

### `scan`

```
scan : (b -> a -> b) -> b -> Seq a -> Seq b
scan f seed source
```

A sequence of the running values of a left fold, starting with the seed.

It is one element longer than a finite source, and it works on an infinite
one. The function runs only when the corresponding element is requested.

```medaka
> toList (scan (acc n => acc + n) 0 (fromList [1, 2, 3]))
[0, 1, 3, 6]
```

[Source of `scan`](../../stdlib/seq.mdk#L220)

### `chunks`

```
chunks : Int -> Seq a -> Seq (List a)
chunks n source
```

A sequence of consecutive groups of `n` elements, in source order.

The last group is shorter when the source does not divide evenly. The
sequence is empty when `n` is not positive. A group is collected when it is
requested.

```medaka
> toList (chunks 2 (fromList [1, 2, 3, 4, 5]))
[[1, 2], [3, 4], [5]]
```

[Source of `chunks`](../../stdlib/seq.mdk#L240)

### `flatMap`

```
flatMap : (a -> Seq b) -> Seq a -> Seq b
flatMap f source
```

A sequence of the elements of the sequences a function returns.

The inner sequences are concatenated in order, and empty ones are skipped.
The function runs once on each element of the source that is examined, when
the elements it produces are requested.

```medaka
> toList (flatMap (n => fromList [n, n * 10]) (fromList [1, 2]))
[1, 10, 2, 20]
```

[Source of `flatMap`](../../stdlib/seq.mdk#L274)

## Consumption

### `toList`

```
toList : Seq a -> List a
toList source
```

The elements of a finite sequence as a list.

This consumes the entire sequence. It does not return for an infinite
sequence.

```medaka
> toList (take 2 (fromList [1, 2, 3]))
[1, 2]
```

[Source of `toList`](../../stdlib/seq.mdk#L292)

### `fold`

```
fold : (b -> a -> <e> b) -> b -> Seq a -> <e> b
fold f initial source
```

Reduces a finite sequence from left to right.

The callback receives the accumulator and the next element. This consumes
the entire sequence.

```medaka
> fold (acc n => acc + n) 0 (fromList [1, 2, 3])
6
```

[Source of `fold`](../../stdlib/seq.mdk#L321)

### `find`

```
find : (a -> <e> Bool) -> Seq a -> <e> Option a
find predicate source
```

Types: [`Option`](core.md#option)

The first element satisfying a predicate, or `None` at the end.

Stops as soon as the predicate succeeds.

```medaka
> find (n => n > 2) (fromList [1, 2, 3, 4])
Some 3
```

[Source of `find`](../../stdlib/seq.mdk#L423)

## Instances

### `Foldable Seq`

```
impl Foldable Seq
```

Types: [`Foldable`](core.md#foldable)

`find`, `any`, `all`, `elem`, `foldUntil` and `isEmpty` stop at the first
decisive element, so they return on an infinite sequence. `length`, `sum`,
`toList` and `fold` consume every element and do not return on one.

```medaka
> find (n => n > 10) (iterate (n => n * 2) 1)
Some 16
```

[Source of `Foldable Seq`](../../stdlib/seq.mdk#L433)

### `Semigroup (Seq a)`

```
impl Semigroup (Seq a)
```

Types: [`Semigroup`](core.md#semigroup)

Neither argument is stepped until the result is.

Each `++` adds a step for every element of its left side, so build a long
sequence by appending on the right, or with `flatMap`, and not by folding
`acc ++ next` from the left.

[Source of `Semigroup (Seq a)`](../../stdlib/seq.mdk#L495)

