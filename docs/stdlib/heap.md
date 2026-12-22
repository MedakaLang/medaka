# heap

A persistent priority queue, smallest element first.

`Heap a` holds elements ordered by `Ord`. `peek` and `size` take `O(1)`;
`push`, `pop` and `merge` take `O(log n)` in the worst case, for every
version of a heap; `fromList` takes `O(n)`. The `Foldable` instance
visits the elements in ascending order, so `toList`, `fold` and `sum`
work on a heap and `length` is `size`. Elements that compare equal come
out in an unspecified order.

A heap is a value: every operation returns a new heap and leaves its
argument alone, so popping an old version again gives the same answer.
A largest-first queue is a `Heap (Down a)`, with `list.Down`. To order by
a comparison chosen at run time, build the heap with `fromListBy` or
`emptyBy`; `push` and `pop` keep the order the heap was built with.
`empty` and `append` come from `Monoid` and `Semigroup`: the empty heap
and `merge`. A heap cannot find an element to change or remove it: when
an entry's priority changes while it waits, use the `keyed_heap` module.

## `Heap`

```
data Heap a  -- abstract: the constructors are not exported
```

The heap type. Build one with `fromList`, `empty` or `push`.

Instances: [`Foldable`](#foldable-heap), [`Eq`](#eq-heap-a), [`Debug`](#debug-heap-a), [`Display`](#display-heap-a), [`Semigroup`](#semigroup-heap-a), [`Monoid`](#monoid-heap-a)

## `fromList`

```
fromList : Ord a => List a -> Heap a
fromList xs
```

A heap holding the elements of a list, in `O(n)`.

```medaka
> toList (fromList [3, 1, 2])
[1, 2, 3]
```

## `fromListBy`

```
fromListBy : (a -> a -> Ordering) -> List a -> Heap a
fromListBy cmp xs
```

A heap holding the elements of a list, smallest first by `cmp`, in `O(n)`.

`cmp` must be a total order. Elements it ranks equal come out in an
unspecified order.

```medaka
> toList (fromListBy (a b => compare b a) [3, 1, 2])
[3, 2, 1]
```

## `emptyBy`

```
emptyBy : (a -> a -> Ordering) -> Heap a
emptyBy cmp
```

The empty heap ordered by `cmp`, smallest first.

```medaka
> toList (push "bb" (push "a" (emptyBy (a b => compare (stringLength b) (stringLength a)))))
["bb", "a"]
```

## `push`

```
push : a -> Heap a -> Heap a
push x _
```

Add an element, in `O(log n)`.

```medaka
> toList (push 0 (fromList [3, 1, 2]))
[0, 1, 2, 3]
```

## `pop`

```
pop : Heap a -> Option (a, Heap a)
```

The smallest element and the heap without it, or `None` when empty, in
`O(log n)`.

```medaka
> map fst (pop (fromList [3, 1, 2]))
Some 1
> map (toList << snd) (pop (fromList [3, 1, 2]))
Some [2, 3]
```

## `peek`

```
peek : Heap a -> Option a
```

The smallest element, or `None` when empty, in `O(1)`.

```medaka
> peek (fromList [3, 1, 2])
Some 1
```

## `merge`

```
merge : Heap a -> Heap a -> Heap a
merge first second
```

A heap holding the elements of both, in `O(log n)`.

The result is ordered like the first heap, or like the second when the
first is empty. When either was built with `fromListBy` or `emptyBy`,
the second heap's elements are pushed one at a time, in `O(m log n)`.

```medaka
> toList (merge (fromList [1, 4]) (fromList [2, 3]))
[1, 2, 3, 4]
```

## `size`

```
size : Heap a -> Int
```

The number of elements, in `O(1)`.

```medaka
> size (fromList [3, 1, 2])
3
```

## Instances

### `Foldable Heap`

```
impl Foldable Heap
```

`fold` and `toList` visit the elements from smallest to largest, and
`foldRight` combines from the largest down. `foldUntil` walks upward and
stops at the first `Break`. `length` is `size`.

```medaka
> fold (acc x => acc * 10 + x) 0 (fromList [3, 1, 2])
123
> foldRight (x acc => acc * 10 + x) 0 (fromList [3, 1, 2])
321
```

### `Eq (Heap a)`

```
impl Eq (Heap a) requires Eq a
```

Two heaps are equal when they hold equal elements, whatever the shape of
their trees. The comparison walks the two ascending sequences, so it
assumes the element type's `compare` agrees with `==`: with a coarser
`Ord`, such as a key-only priority, two heaps of the same elements can
compare unequal.

```medaka
> eq (push 1 (fromList [2, 3])) (fromList [3, 2, 1])
True
```

### `Debug (Heap a)`

```
impl Debug (Heap a) requires Debug a
```

`debug` renders a heap as `fromList [x, ...]`, smallest first.

```medaka
> debug (fromList [3, 1, 2])
"fromList [1, 2, 3]"
```

### `Display (Heap a)`

```
impl Display (Heap a) requires Display a
```

`display` renders a heap as `fromList [x, ...]`, smallest first, with the
elements in their own `display` form.

```medaka
> display (fromList ["b", "a"])
"fromList [a, b]"
```

### `Semigroup (Heap a)`

```
impl Semigroup (Heap a) requires Ord a
```

`append` is `merge`.

```medaka
> toList (append (fromList [1, 3]) (fromList [2]))
[1, 2, 3]
```

### `Monoid (Heap a)`

```
impl Monoid (Heap a) requires Ord a
```

The empty heap is the identity for `append`.

```medaka
> size (empty : Heap Int)
0
```

