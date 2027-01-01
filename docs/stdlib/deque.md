# deque

An immutable queue that adds and removes at both ends.

Import it in either form:

```
import deque                    -- Deque.pushBack
import deque.{Deque, pushBack}  -- pushBack
```

`Deque a` holds its elements in order from front to back. Pushing and
popping at either end take amortized `O(1)` time, `peekFront` and
`peekBack` take `O(1)`, and `size` is `O(1)`. The `Foldable` instance
folds front to back, except `foldRight`, which combines from the back, so
`toList`, `sum` and `elem` work on a deque, and `isEmpty` and `empty` come
from `Foldable` and `Monoid`.

A deque is a value: every operation returns a new deque and leaves its
argument alone. The amortized bound holds when each version is used once,
as a queue or a stack is. Popping an old version again can repeat a
rebalance, so a program that keeps several versions and pops them all
pays that cost each time.

## `Deque`

```
data Deque a  -- abstract: the constructors are not exported
```

The deque type. Build one with `fromList`, `empty` or the push
operations.

Instances: [`Foldable`](#foldable-deque), [`Mappable`](#mappable-deque), [`Eq`](#eq-deque-a), [`Debug`](#debug-deque-a), [`Display`](#display-deque-a), [`Semigroup`](#semigroup-deque-a), [`Monoid`](#monoid-deque-a)

[Source of `Deque`](../../stdlib/deque.mdk#L30)

## `fromList`

```
fromList : List a -> Deque a
fromList xs
```

A deque holding the elements of a list, in order.

```medaka
> toList (fromList [1, 2, 3])
[1, 2, 3]
```

[Source of `fromList`](../../stdlib/deque.mdk#L141)

## `pushBack`

```
pushBack : a -> Deque a -> Deque a
pushBack x _
```

Add an element at the back.

```medaka
> toList (pushBack 3 (fromList [1, 2]))
[1, 2, 3]
```

[Source of `pushBack`](../../stdlib/deque.mdk#L152)

## `pushFront`

```
pushFront : a -> Deque a -> Deque a
pushFront x _
```

Add an element at the front.

```medaka
> toList (pushFront 0 (fromList [1, 2]))
[0, 1, 2]
```

[Source of `pushFront`](../../stdlib/deque.mdk#L161)

## `popFront`

```
popFront : Deque a -> Option (a, Deque a)
```

Types: [`Option`](core.md#option)

The front element and the deque without it, or `None` when empty.

```medaka
> map fst (popFront (fromList [1, 2, 3]))
Some 1
> map (toList << snd) (popFront (fromList [1, 2, 3]))
Some [2, 3]
```

[Source of `popFront`](../../stdlib/deque.mdk#L172)

## `popBack`

```
popBack : Deque a -> Option (a, Deque a)
```

Types: [`Option`](core.md#option)

The back element and the deque without it, or `None` when empty.

```medaka
> map fst (popBack (fromList [1, 2, 3]))
Some 3
> map (toList << snd) (popBack (fromList [1, 2, 3]))
Some [1, 2]
```

[Source of `popBack`](../../stdlib/deque.mdk#L186)

## `peekFront`

```
peekFront : Deque a -> Option a
```

Types: [`Option`](core.md#option)

The front element, or `None` when empty.

```medaka
> peekFront (fromList [1, 2, 3])
Some 1
```

[Source of `peekFront`](../../stdlib/deque.mdk#L198)

## `peekBack`

```
peekBack : Deque a -> Option a
```

Types: [`Option`](core.md#option)

The back element, or `None` when empty.

```medaka
> peekBack (fromList [1, 2, 3])
Some 3
```

[Source of `peekBack`](../../stdlib/deque.mdk#L210)

## `size`

```
size : Deque a -> Int
```

The number of elements, in `O(1)`.

```medaka
> size (pushBack 4 (fromList [1, 2, 3]))
4
```

[Source of `size`](../../stdlib/deque.mdk#L222)

## Instances

### `Foldable Deque`

```
impl Foldable Deque
```

Types: [`Foldable`](core.md#foldable)

`fold` and `toList` visit the elements from front to back, and
`foldRight` combines from the back to the front. `length` is `size`.

```medaka
> fold (acc x => acc * 10 + x) 0 (fromList [1, 2, 3])
123
> foldRight (x acc => acc * 10 + x) 0 (fromList [1, 2, 3])
321
```

[Source of `Foldable Deque`](../../stdlib/deque.mdk#L233)

### `Mappable Deque`

```
impl Mappable Deque
```

Types: [`Mappable`](core.md#mappable)

`map` applies the function front to back.

```medaka
> toList (map (+ 1) (fromList [1, 2, 3]))
[2, 3, 4]
```

[Source of `Mappable Deque`](../../stdlib/deque.mdk#L254)

### `Eq (Deque a)`

```
impl Eq (Deque a) requires Eq a
```

Types: [`Eq`](core.md#eq)

Two deques are equal when they hold equal elements in the same order,
however the elements are split between the two ends.

```medaka
> eq (pushFront 1 (fromList [2, 3])) (pushBack 3 (fromList [1, 2]))
True
```

[Source of `Eq (Deque a)`](../../stdlib/deque.mdk#L264)

### `Debug (Deque a)`

```
impl Debug (Deque a) requires Debug a
```

Types: [`Debug`](core.md#debug)

`debug` renders a deque as `fromList [x, ...]`.

```medaka
> debug (fromList [1, 2, 3])
"fromList [1, 2, 3]"
```

[Source of `Debug (Deque a)`](../../stdlib/deque.mdk#L272)

### `Display (Deque a)`

```
impl Display (Deque a) requires Display a
```

Types: [`Display`](core.md#display)

`display` renders a deque as `fromList [x, ...]`, with the elements in
their own `display` form.

```medaka
> display (fromList ["a", "b"])
"fromList [a, b]"
```

[Source of `Display (Deque a)`](../../stdlib/deque.mdk#L280)

### `Semigroup (Deque a)`

```
impl Semigroup (Deque a)
```

Types: [`Semigroup`](core.md#semigroup)

`append` puts the elements of the second deque after those of the first.

```medaka
> toList (append (fromList [1, 2]) (fromList [3]))
[1, 2, 3]
```

[Source of `Semigroup (Deque a)`](../../stdlib/deque.mdk#L287)

### `Monoid (Deque a)`

```
impl Monoid (Deque a)
```

Types: [`Monoid`](core.md#monoid)

The empty deque is the identity for `append`.

```medaka
> size (empty : Deque Int)
0
```

[Source of `Monoid (Deque a)`](../../stdlib/deque.mdk#L296)

