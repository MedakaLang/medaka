# non_empty

A list with at least one element.

Import it in either form:

```
import non_empty                        -- NonEmpty.singleton
import non_empty.{NonEmpty, singleton}  -- singleton
```

`NonEmpty a` is a first element and a tail, so it cannot be empty. That
makes `head`, `maximum`, and `minimum` total: they return the element
itself rather than an `Option`. Build one with `singleton`, `fromList`,
or the `NonEmpty` constructor.

Import the module by name, `import non_empty`, and call `non_empty.head`
and the rest qualified, since the names overlap with `list`'s.

## `NonEmpty`

```
data NonEmpty a
  = NonEmpty a (List a)
```

A first element and the rest of the list.

Instances: [`Mappable`](#mappable-nonempty), [`Foldable`](#foldable-nonempty), `Traversable`, [`Semigroup`](#semigroup-nonempty-a), `Eq`, `Debug`, [`Display`](#display-nonempty-a)

[Source of `NonEmpty`](../../stdlib/non_empty.mdk#L26)

## Construction

### `singleton`

```
singleton : a -> NonEmpty a
singleton x
```

A list holding one element.

```medaka
> toList (singleton 9)
[9]
```

[Source of `singleton`](../../stdlib/non_empty.mdk#L34)

### `cons`

```
cons : a -> NonEmpty a -> NonEmpty a
cons x _
```

The list with `x` added at the front.

```medaka
> toList (cons 0 (NonEmpty 1 [2]))
[0, 1, 2]
```

[Source of `cons`](../../stdlib/non_empty.mdk#L45)

### `fromList`

```
fromList : List a -> Option (NonEmpty a)
```

Types: [`Option`](core.md#option)

A non-empty list holding the elements of a list, or `None` when the
list is empty.

The inverse of `toList`.

```medaka
> fromList [1, 2, 3]
Some (NonEmpty [1, 2, 3])
> fromList ([] : List Int)
None
```

[Source of `fromList`](../../stdlib/non_empty.mdk#L61)

## Accessing elements

### `head`

```
head : NonEmpty a -> a
```

The first element.

```medaka
> head (NonEmpty 7 [8, 9])
7
```

[Source of `head`](../../stdlib/non_empty.mdk#L72)

### `last`

```
last : NonEmpty a -> a
last ne
```

The last element.

```medaka
> last (NonEmpty 7 [8, 9])
9
```

[Source of `last`](../../stdlib/non_empty.mdk#L80)

### `tail`

```
tail : NonEmpty a -> List a
```

The elements after the first.

```medaka
> tail (NonEmpty 7 [8, 9])
[8, 9]
```

[Source of `tail`](../../stdlib/non_empty.mdk#L88)

### `reduce`

```
reduce : (a -> a -> <e> a) -> NonEmpty a -> <e> a
reduce f _
```

A left fold seeded with the first element, so `reduce f (NonEmpty x1 [x2, x3])`
is `f (f x1 x2) x3`.

```medaka
> reduce (a b => a - b) (NonEmpty 10 [1, 2])
7
```

[Source of `reduce`](../../stdlib/non_empty.mdk#L97)

### `maximum`

```
maximum : Ord a => NonEmpty a -> a
```

Types: [`Ord`](core.md#ord)

The largest element.

```medaka
> maximum (NonEmpty 3 [1, 4, 1, 5])
5
```

[Source of `maximum`](../../stdlib/non_empty.mdk#L117)

### `minimum`

```
minimum : Ord a => NonEmpty a -> a
```

Types: [`Ord`](core.md#ord)

The smallest element.

```medaka
> minimum (NonEmpty 3 [1, 4, 1, 5])
1
```

[Source of `minimum`](../../stdlib/non_empty.mdk#L125)

## Transformation

### `reverse`

```
reverse : NonEmpty a -> NonEmpty a
reverse ne
```

The elements in reverse order.

```medaka
> toList (reverse (NonEmpty 1 [2, 3]))
[3, 2, 1]
```

[Source of `reverse`](../../stdlib/non_empty.mdk#L135)

### `sort`

```
sort : Ord a => NonEmpty a -> NonEmpty a
sort ne
```

Types: [`Ord`](core.md#ord)

The elements sorted in ascending order.

The sort is stable.

```medaka
> toList (sort (NonEmpty 3 [1, 2, 1]))
[1, 1, 2, 3]
```

[Source of `sort`](../../stdlib/non_empty.mdk#L155)

### `sortBy`

```
sortBy : (a -> a -> <e> Ordering) -> NonEmpty a -> <e> NonEmpty a
sortBy cmp ne
```

Types: [`Ordering`](core.md#ordering)

The elements sorted by `cmp`.

The sort is stable: elements that compare equal keep their original order.

```medaka
> toList (sortBy (x y => compare y x) (NonEmpty 3 [1, 2]))
[3, 2, 1]
```

[Source of `sortBy`](../../stdlib/non_empty.mdk#L168)

### `sortOn`

```
sortOn : Ord b => (a -> <e> b) -> NonEmpty a -> <e> NonEmpty a
sortOn key ne
```

Types: [`Ord`](core.md#ord)

The elements sorted in ascending order of `key`.

`key` is computed once per element, so it may be expensive. The sort is
stable.

```medaka
> toList (sortOn (x => 0 - x) (NonEmpty 1 [3, 2]))
[3, 2, 1]
```

[Source of `sortOn`](../../stdlib/non_empty.mdk#L179)

### `zip`

```
zip : NonEmpty a -> NonEmpty b -> NonEmpty (a, b)
```

The elements of two non-empty lists paired up by position.

The result is as long as the shorter input.

```medaka
> toList (zip (NonEmpty 1 [2, 3]) (NonEmpty "a" ["b"]))
[(1, "a"), (2, "b")]
```

[Source of `zip`](../../stdlib/non_empty.mdk#L189)

## Grouping

### `groupBy`

```
groupBy : (a -> a -> <e> Bool) -> List a -> <e> List (NonEmpty a)
groupBy same _
```

The list split into runs of adjacent elements that `same` considers
equivalent, each run known to be non-empty.

Each element is compared with the first of its run. The result is empty for
an empty list.

```medaka
> map toList (groupBy (x y => x == y) [1, 1, 2, 3, 3, 3])
[[1, 1], [2], [3, 3, 3]]
```

[Source of `groupBy`](../../stdlib/non_empty.mdk#L206)

### `group`

```
group : Eq a => List a -> List (NonEmpty a)
group xs
```

Types: [`Eq`](core.md#eq)

The list split into runs of adjacent equal elements, each run known to be
non-empty.

```medaka
> map toList (group [1, 1, 2, 3, 3])
[[1, 1], [2], [3, 3]]
```

[Source of `group`](../../stdlib/non_empty.mdk#L221)

## Instances

### `Mappable NonEmpty`

```
impl Mappable NonEmpty
```

Types: [`Mappable`](core.md#mappable)

`map` applies a function to every element.

```medaka
> toList (map (n => n * 2) (NonEmpty 1 [2, 3]))
[2, 4, 6]
```

[Source of `Mappable NonEmpty`](../../stdlib/non_empty.mdk#L231)

### `Foldable NonEmpty`

```
impl Foldable NonEmpty
```

Types: [`Foldable`](core.md#foldable)

The `Foldable` methods visit the elements in order, first element
first, except `foldRight`, which combines from the last element back.
`toList` gives back the plain list.

```medaka
> toList (NonEmpty 1 [2, 3])
[1, 2, 3]
```

[Source of `Foldable NonEmpty`](../../stdlib/non_empty.mdk#L240)

### `Semigroup (NonEmpty a)`

```
impl Semigroup (NonEmpty a)
```

Types: [`Semigroup`](core.md#semigroup)

`++` concatenates two non-empty lists.

```medaka
> toList (append (NonEmpty 1 [2]) (NonEmpty 3 [4]))
[1, 2, 3, 4]
```

[Source of `Semigroup (NonEmpty a)`](../../stdlib/non_empty.mdk#L258)

### `Display (NonEmpty a)`

```
impl Display (NonEmpty a) requires Display a
```

Types: [`Display`](core.md#display)

`display` renders a non-empty list as `NonEmpty [x, ...]`.

```medaka
> display (NonEmpty 1 [2, 3])
"NonEmpty [1, 2, 3]"
```

[Source of `Display (NonEmpty a)`](../../stdlib/non_empty.mdk#L271)

