# set

An immutable set of distinct elements, ordered by `Ord`.

Import it in either form:

```
import set                -- Set.insert
import set.{Set, insert}  -- insert
```

`Set a` is a balanced binary search tree. Membership, insertion, and
deletion cost `O(log n)`, and `size` is `O(1)`. Every operation returns a
new set and leaves the original unchanged; the two share whatever
structure they have in common.

`toList` and the `Foldable` methods visit elements in ascending order,
except `foldRight`, which combines from the largest down.
The literal `Set { x, ... }` builds a set in a file that imports the type, as
`import set.{Set}` does; the empty set is `Set.empty`. For elements that are
`Hashable` but not `Ord`, or whose order does not matter, see `hash_set`.

## `Set`

```
data Set a  -- abstract: the constructors are not exported
```

An immutable set of distinct elements, ordered by `Ord`.

The type is abstract: a set is made by `empty`, `singleton`, `fromList` or
a `Set { x, ... }` literal, and read and changed through this module's
functions, which keep the tree balanced.

Instances: [`Foldable`](#foldable-set), [`Eq`](#eq-set-a), [`Ord`](#ord-set-a), [`Hashable`](#hashable-set-a), [`Debug`](#debug-set-a), [`Display`](#display-set-a), [`Semigroup`](#semigroup-set-a), [`FromEntries`](#fromentries-set-a-a), [`Monoid`](#monoid-set-a)

[Source of `Set`](../../stdlib/set.mdk#L52)

## Construction

### `empty`

```
empty : Set a
```

The set with no elements.

It needs no `Ord a`, where the prelude's `empty` at this type does.

```medaka
> toList (insert 1 empty)
[1]
```

[Source of `empty`](../../stdlib/set.mdk#L123)

### `singleton`

```
singleton : a -> Set a
singleton x
```

A set with one element.

```medaka
> size (singleton 5)
1
```

[Source of `singleton`](../../stdlib/set.mdk#L131)

### `fromList`

```
fromList : Ord a => List a -> Set a
fromList xs
```

Types: [`Ord`](core.md#ord)

A set holding the elements of a list, without duplicates.

The `Set { x, ... }` literal is the same operation.

```medaka
> toList (fromList [3, 1, 2, 3, 1])
[1, 2, 3]
> size (fromList [0.0 / 0.0, 1.0, 0.0 / 0.0])
2
```

[Source of `fromList`](../../stdlib/set.mdk#L143)

## Query

### `size`

```
size : Set a -> Int
```

The number of elements, in `O(1)`.

```medaka
> size (fromList [1, 2, 3, 2])
3
```

[Source of `size`](../../stdlib/set.mdk#L203)

### `has`

```
has : Ord a => a -> Set a -> Bool
has _x _
```

Types: [`Ord`](core.md#ord)

Whether `x` is a member.

```medaka
> has 2 (fromList [1, 2, 3])
True
> has 9 (fromList [1, 2, 3])
False
```

[Source of `has`](../../stdlib/set.mdk#L214)

## Insertion and deletion

### `insert`

```
insert : Ord a => a -> Set a -> Set a
insert x _
```

Types: [`Ord`](core.md#ord)

The set with `x` added.

Unchanged when `x` is already a member.

```medaka
> size (insert 9 (fromList [1, 2, 3]))
4
```

[Source of `insert`](../../stdlib/set.mdk#L230)

### `delete`

```
delete : Ord a => a -> Set a -> Set a
delete _x _
```

Types: [`Ord`](core.md#ord)

The set without `x`.

Unchanged when `x` is not a member.

```medaka
> has 2 (delete 2 (fromList [1, 2, 3]))
False
```

[Source of `delete`](../../stdlib/set.mdk#L247)

## Minimum and maximum

### `minView`

```
minView : Set a -> Option (a, Set a)
```

Types: [`Option`](core.md#option)

The smallest element and the set without it, or `None` when the set is
empty.

```medaka
> minView (fromList [2, 1, 3])
Some (1, fromList [2, 3])
```

[Source of `minView`](../../stdlib/set.mdk#L287)

### `maxView`

```
maxView : Set a -> Option (a, Set a)
```

Types: [`Option`](core.md#option)

The largest element and the set without it, or `None` when the set is
empty.

```medaka
> maxView (fromList [2, 1, 3])
Some (3, fromList [1, 2])
```

[Source of `maxView`](../../stdlib/set.mdk#L302)

### `getMin`

```
getMin : Set a -> Option a
```

Types: [`Option`](core.md#option)

The smallest element, or `None` when the set is empty.

```medaka
> getMin (fromList [3, 1, 2])
Some 1
```

[Source of `getMin`](../../stdlib/set.mdk#L316)

### `getMax`

```
getMax : Set a -> Option a
```

Types: [`Option`](core.md#option)

The largest element, or `None` when the set is empty.

```medaka
> getMax (fromList [3, 1, 2])
Some 3
```

[Source of `getMax`](../../stdlib/set.mdk#L326)

### `deleteMin`

```
deleteMin : Set a -> Set a
deleteMin s
```

The set without its smallest element.

Unchanged when the set is empty.

```medaka
> toList (deleteMin (fromList [3, 1, 2]))
[2, 3]
```

[Source of `deleteMin`](../../stdlib/set.mdk#L338)

### `deleteMax`

```
deleteMax : Set a -> Set a
deleteMax s
```

The set without its largest element.

Unchanged when the set is empty.

```medaka
> toList (deleteMax (fromList [3, 1, 2]))
[1, 2]
```

[Source of `deleteMax`](../../stdlib/set.mdk#L350)

### `toSeq`

```
toSeq : Set a -> Seq a
toSeq s
```

Types: [`Seq`](seq.md#seq-1)

The elements in ascending order, produced on demand.

```medaka
> toList (toSeq (fromList [3, 1, 2]))
[1, 2, 3]
```

[Source of `toSeq`](../../stdlib/set.mdk#L396)

### `toSeqFrom`

```
toSeqFrom : Ord a => a -> Set a -> Seq a
toSeqFrom from s
```

Types: [`Ord`](core.md#ord), [`Seq`](seq.md#seq-1)

The elements that are at least `from`, in ascending order.

```medaka
> toList (toSeqFrom 2 (fromList [3, 1, 2]))
[2, 3]
```

[Source of `toSeqFrom`](../../stdlib/set.mdk#L404)

### `split`

```
split : Ord a => a -> Set a -> (Set a, Bool, Set a)
split _x _
```

Types: [`Ord`](core.md#ord)

The elements below `x`, whether `x` is a member, and the elements above `x`.

```medaka
> split 2 (fromList [1, 2, 3])
(fromList [1], True, fromList [3])
> split 5 (fromList [1, 3])
(fromList [1, 3], False, fromList [])
```

[Source of `split`](../../stdlib/set.mdk#L470)

## Neighbours

### `getBelow`

```
getBelow : Ord a => a -> Set a -> Option a
getBelow x s
```

Types: [`Ord`](core.md#ord), [`Option`](core.md#option)

The greatest element below `x`, or `None` when there is none.

`x` itself does not count.

```medaka
> getBelow 3 (fromList [1, 3, 5])
Some 1
> getBelow 1 (fromList [1, 3, 5])
None
```

[Source of `getBelow`](../../stdlib/set.mdk#L492)

### `getAtMost`

```
getAtMost : Ord a => a -> Set a -> Option a
getAtMost x s
```

Types: [`Ord`](core.md#ord), [`Option`](core.md#option)

The greatest element at or below `x`, or `None` when there is none.

```medaka
> getAtMost 3 (fromList [1, 3, 5])
Some 3
> getAtMost 4 (fromList [1, 3, 5])
Some 3
```

[Source of `getAtMost`](../../stdlib/set.mdk#L507)

### `getAtLeast`

```
getAtLeast : Ord a => a -> Set a -> Option a
getAtLeast x s
```

Types: [`Ord`](core.md#ord), [`Option`](core.md#option)

The least element at or above `x`, or `None` when there is none.

```medaka
> getAtLeast 3 (fromList [1, 3, 5])
Some 3
> getAtLeast 4 (fromList [1, 3, 5])
Some 5
```

[Source of `getAtLeast`](../../stdlib/set.mdk#L523)

### `getAbove`

```
getAbove : Ord a => a -> Set a -> Option a
getAbove x s
```

Types: [`Ord`](core.md#ord), [`Option`](core.md#option)

The least element above `x`, or `None` when there is none.

`x` itself does not count.

```medaka
> getAbove 3 (fromList [1, 3, 5])
Some 5
> getAbove 5 (fromList [1, 3, 5])
None
```

[Source of `getAbove`](../../stdlib/set.mdk#L541)

## Filtering

### `filter`

```
filter : (a -> <e> Bool) -> Set a -> <e> Set a
filter _p _
```

The elements that satisfy the predicate. The predicate is called once per
element, in ascending order.

`Set` has no `Filterable` instance, so the prelude `filter` does not take a
set.

This `filter` shadows the prelude's `filter` under `import set.*` and
`import set.{filter}`.

```medaka
> toList (filter (n => n % 2 == 0) (fromList [1, 2, 3, 4]))
[2, 4]
```

[Source of `filter`](../../stdlib/set.mdk#L566)

### `map`

```
map : Ord b => (a -> <e> b) -> Set a -> <e> Set b
map f s
```

Types: [`Ord`](core.md#ord)

The set with the function applied to every element.

Elements that map to the same result become one. The function is called
once per element, in ascending order.

A `Set` is not `Mappable`, because the result needs `Ord`. After
`import set.{map}` the bare name is this function, not the prelude's.

```medaka
> map (n => n * 10) (fromList [1, 2, 3])
fromList [10, 20, 30]
> map (n => n % 2) (fromList [1, 2, 3, 4])
fromList [0, 1]
```

[Source of `map`](../../stdlib/set.mdk#L587)

### `partition`

```
partition : Ord a => (a -> <e> Bool) -> Set a -> <e> (Set a, Set a)
partition _p _
```

Types: [`Ord`](core.md#ord)

The elements that satisfy the predicate, and the elements that do not, as
`(accepted, rejected)`. The predicate is called once per element, in
ascending order.

```medaka
> partition (n => n % 2 == 0) (fromList [1, 2, 3, 4])
(fromList [2, 4], fromList [1, 3])
```

[Source of `partition`](../../stdlib/set.mdk#L597)

## Set algebra

### `union`

```
union : Ord a => Set a -> Set a -> Set a
union a b
```

Types: [`Ord`](core.md#ord)

The elements in either set.

`++` on sets is `union`.

```medaka
> toList (union (fromList [1, 2]) (fromList [2, 3]))
[1, 2, 3]
```

[Source of `union`](../../stdlib/set.mdk#L621)

### `intersection`

```
intersection : Ord a => Set a -> Set a -> Set a
intersection _a _b
```

Types: [`Ord`](core.md#ord)

The elements in both sets.

```medaka
> toList (intersection (fromList [1, 2, 3]) (fromList [2, 3, 4]))
[2, 3]
```

[Source of `intersection`](../../stdlib/set.mdk#L639)

### `unions`

```
unions : Ord a => List (Set a) -> Set a
unions ss
```

Types: [`Ord`](core.md#ord)

The elements of every set in the list.

```medaka
> toList (unions [fromList [1, 2], fromList [2, 3], fromList [5]])
[1, 2, 3, 5]
```

[Source of `unions`](../../stdlib/set.mdk#L658)

### `difference`

```
difference : Ord a => Set a -> Set a -> Set a
difference a _b
```

Types: [`Ord`](core.md#ord)

The elements of the first set that are not in the second.

```medaka
> toList (difference (fromList [1, 2, 3]) (fromList [2]))
[1, 3]
```

[Source of `difference`](../../stdlib/set.mdk#L678)

### `symmetricDifference`

```
symmetricDifference : Ord a => Set a -> Set a -> Set a
symmetricDifference a b
```

Types: [`Ord`](core.md#ord)

The elements that are in exactly one of the two sets.

```medaka
> toList (symmetricDifference (fromList [1, 2, 3]) (fromList [2, 3, 4]))
[1, 4]
```

[Source of `symmetricDifference`](../../stdlib/set.mdk#L696)

### `isDisjoint`

```
isDisjoint : Ord a => Set a -> Set a -> Bool
isDisjoint _a _b
```

Types: [`Ord`](core.md#ord)

Whether the two sets have no element in common.

```medaka
> isDisjoint (fromList [1, 2]) (fromList [3, 4])
True
> isDisjoint (fromList [1, 2]) (fromList [2, 3])
False
```

[Source of `isDisjoint`](../../stdlib/set.mdk#L712)

### `isSubsetOf`

```
isSubsetOf : Ord a => Set a -> Set a -> Bool
isSubsetOf a b
```

Types: [`Ord`](core.md#ord)

Whether every element of the first set is in the second.

```medaka
> isSubsetOf (fromList [1, 2]) (fromList [1, 2, 3])
True
> isSubsetOf (fromList [1, 4]) (fromList [1, 2, 3])
False
```

[Source of `isSubsetOf`](../../stdlib/set.mdk#L726)

## Invariants

### `wellFormed`

```
wellFormed : Ord a => Set a -> Bool
```

Types: [`Ord`](core.md#ord)

Whether the set's internal tree satisfies its invariants: elements in
search order, correct cached sizes, and balanced subtrees.

Every set built with this module's functions is well formed. This is a
debugging aid and the basis of the module's property tests.

```medaka
> wellFormed (fromList [5, 3, 8, 1, 4, 7, 9, 2, 6])
True
```

[Source of `wellFormed`](../../stdlib/set.mdk#L856)

## Instances

### `Foldable Set`

```
impl Foldable Set
```

Types: [`Foldable`](core.md#foldable)

The `Foldable` methods visit elements in ascending order, so `toList`,
`length`, `elem`, `sum`, `maximum`, `any`, and `all` work on a set.
`foldRight` combines from the largest down.

```medaka
> toList (fromList [3, 1, 2, 1])
[1, 2, 3]
> length (fromList [3, 1, 2, 1])
3
```

[Source of `Foldable Set`](../../stdlib/set.mdk#L776)

### `Eq (Set a)`

```
impl Eq (Set a) requires Eq a
```

Types: [`Eq`](core.md#eq)

Two sets are equal when they hold the same elements, regardless of how
they were built.

```medaka
> eq (fromList [1, 2, 3]) (fromList [3, 2, 1, 2])
True
```

[Source of `Eq (Set a)`](../../stdlib/set.mdk#L792)

### `Ord (Set a)`

```
impl Ord (Set a) requires Ord a
```

Types: [`Ord`](core.md#ord)

Sets compare lexicographically by their ascending element lists.

```medaka
> compare (fromList [1, 2]) (fromList [1, 3])
Lt
```

[Source of `Ord (Set a)`](../../stdlib/set.mdk#L799)

### `Hashable (Set a)`

```
impl Hashable (Set a) requires Hashable a
```

Types: [`Hashable`](core.md#hashable)

Sets hash by their ascending element list, so equal sets hash equally.

[Source of `Hashable (Set a)`](../../stdlib/set.mdk#L803)

### `Debug (Set a)`

```
impl Debug (Set a) requires Debug a
```

Types: [`Debug`](core.md#debug)

`debug` renders a set as `fromList [x, ...]`.

```medaka
> debug (fromList [1, 2, 3])
"fromList [1, 2, 3]"
```

[Source of `Debug (Set a)`](../../stdlib/set.mdk#L810)

### `Display (Set a)`

```
impl Display (Set a) requires Display a
```

Types: [`Display`](core.md#display)

`display` renders a set in its literal syntax, `Set { x, ... }`.

```medaka
> display (fromList [1, 2, 3])
"Set { 1, 2, 3 }"
> display (empty : Set Int)
"Set {}"
```

[Source of `Display (Set a)`](../../stdlib/set.mdk#L824)

### `Semigroup (Set a)`

```
impl Semigroup (Set a) requires Ord a
```

Types: [`Semigroup`](core.md#semigroup), [`Ord`](core.md#ord)

`++` on sets is `union`.

[Source of `Semigroup (Set a)`](../../stdlib/set.mdk#L830)

### `FromEntries (Set a) a`

```
impl FromEntries (Set a) a requires Ord a
```

Types: [`FromEntries`](core.md#fromentries), [`Ord`](core.md#ord)

The `Set { x, ... }` literal builds its set through this instance.

[Source of `FromEntries (Set a) a`](../../stdlib/set.mdk#L834)

### `Monoid (Set a)`

```
impl Monoid (Set a) requires Ord a
```

Types: [`Monoid`](core.md#monoid), [`Ord`](core.md#ord)

The set with no elements.

```medaka
> isEmpty (empty : Set Int)
True
```

[Source of `Monoid (Set a)`](../../stdlib/set.mdk#L843)

