# deque

A persistent FIFO and double-ended queue.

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

## `popFront`

```
popFront : Deque a -> Option (a, Deque a)
```

The front element and the deque without it, or `None` when empty.

```medaka
> map fst (popFront (fromList [1, 2, 3]))
Some 1
> map (toList << snd) (popFront (fromList [1, 2, 3]))
Some [2, 3]
```

## `popBack`

```
popBack : Deque a -> Option (a, Deque a)
```

The back element and the deque without it, or `None` when empty.

```medaka
> map fst (popBack (fromList [1, 2, 3]))
Some 3
> map (toList << snd) (popBack (fromList [1, 2, 3]))
Some [1, 2]
```

## `peekFront`

```
peekFront : Deque a -> Option a
```

The front element, or `None` when empty.

```medaka
> peekFront (fromList [1, 2, 3])
Some 1
```

## `peekBack`

```
peekBack : Deque a -> Option a
```

The back element, or `None` when empty.

```medaka
> peekBack (fromList [1, 2, 3])
Some 3
```

## `size`

```
size : Deque a -> Int
```

The number of elements, in `O(1)`.

```medaka
> size (pushBack 4 (fromList [1, 2, 3]))
4
```

## Instances

### `Foldable Deque`

```
impl Foldable Deque
```

`fold` and `toList` visit the elements from front to back, and
`foldRight` combines from the back to the front. `length` is `size`.

```medaka
> fold (acc x => acc * 10 + x) 0 (fromList [1, 2, 3])
123
> foldRight (x acc => acc * 10 + x) 0 (fromList [1, 2, 3])
321
```

### `Mappable Deque`

```
impl Mappable Deque
```

`map` applies the function front to back.

```medaka
> toList (map (+ 1) (fromList [1, 2, 3]))
[2, 3, 4]
```

### `Eq (Deque a)`

```
impl Eq (Deque a) requires Eq a
```

Two deques are equal when they hold equal elements in the same order,
however the elements are split between the two ends.

```medaka
> eq (pushFront 1 (fromList [2, 3])) (pushBack 3 (fromList [1, 2]))
True
```

### `Debug (Deque a)`

```
impl Debug (Deque a) requires Debug a
```

`debug` renders a deque as `fromList [x, ...]`.

```medaka
> debug (fromList [1, 2, 3])
"fromList [1, 2, 3]"
```

### `Display (Deque a)`

```
impl Display (Deque a) requires Display a
```

`display` renders a deque as `fromList [x, ...]`, with the elements in
their own `display` form.

```medaka
> display (fromList ["a", "b"])
"fromList [a, b]"
```

### `Semigroup (Deque a)`

```
impl Semigroup (Deque a)
```

`append` puts the elements of the second deque after those of the first.

```medaka
> toList (append (fromList [1, 2]) (fromList [3]))
[1, 2, 3]
```

### `Monoid (Deque a)`

```
impl Monoid (Deque a)
```

The empty deque is the identity for `append`.

```medaka
> size (empty : Deque Int)
0
```

