# set

An immutable set of distinct elements, ordered by `Ord`.

`Set a` is a balanced binary search tree. Membership, insertion, and
deletion cost `O(log n)`, and `size` is `O(1)`. Every operation returns a
new set and leaves the original unchanged; the two share whatever
structure they have in common.

`toList` and the `Foldable` methods visit elements in ascending order,
except `foldRight`, which combines from the largest down.
The `Set { x, ... }` literal builds a set; the empty set is `Set.empty`. For
elements that are `Hashable` but not `Ord`, or when order does not
matter, see `hash_set`.

## `Set`

```
data Set a  -- abstract: the constructors are not exported
```

An immutable set of distinct elements, ordered by `Ord`.

The type is abstract: a set is made by `empty`, `singleton`, `fromList` or
a `Set { x, ... }` literal, and read and changed through this module's
functions, which keep the tree balanced.

Instances: [`Foldable`](#foldable-set), [`Eq`](#eq-set-a), [`Ord`](#ord-set-a), [`Hashable`](#hashable-set-a), [`Debug`](#debug-set-a), [`Display`](#display-set-a), [`Semigroup`](#semigroup-set-a), [`FromEntries`](#fromentries-set-a-a), [`Monoid`](#monoid-set-a)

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

### `fromList`

```
fromList : Ord a => List a -> Set a
fromList xs
```

A set holding the elements of a list, without duplicates.

The `Set { x, ... }` literal is the same operation.

```medaka
> toList (fromList [3, 1, 2, 3, 1])
[1, 2, 3]
> size (fromList [0.0 / 0.0, 1.0, 0.0 / 0.0])
2
```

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

### `has`

```
has : Ord a => a -> Set a -> Bool
has _x _
```

Whether `x` is a member.

```medaka
> has 2 (fromList [1, 2, 3])
True
> has 9 (fromList [1, 2, 3])
False
```

## Insertion and deletion

### `insert`

```
insert : Ord a => a -> Set a -> Set a
insert x _
```

The set with `x` added.

Unchanged when `x` is already a member.

```medaka
> size (insert 9 (fromList [1, 2, 3]))
4
```

### `delete`

```
delete : Ord a => a -> Set a -> Set a
delete _x _
```

The set without `x`.

Unchanged when `x` is not a member.

```medaka
> has 2 (delete 2 (fromList [1, 2, 3]))
False
```

## Minimum and maximum

### `minView`

```
minView : Set a -> Option (a, Set a)
```

The smallest element and the set without it, or `None` when the set is
empty.

```medaka
> minView (fromList [2, 1, 3])
Some (1, fromList [2, 3])
```

### `maxView`

```
maxView : Set a -> Option (a, Set a)
```

The largest element and the set without it, or `None` when the set is
empty.

```medaka
> maxView (fromList [2, 1, 3])
Some (3, fromList [1, 2])
```

### `getMin`

```
getMin : Set a -> Option a
```

The smallest element, or `None` when the set is empty.

```medaka
> getMin (fromList [3, 1, 2])
Some 1
```

### `getMax`

```
getMax : Set a -> Option a
```

The largest element, or `None` when the set is empty.

```medaka
> getMax (fromList [3, 1, 2])
Some 3
```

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

### `toSeq`

```
toSeq : Set a -> Seq a
toSeq s
```

The elements in ascending order, produced on demand.

```medaka
> toList (toSeq (fromList [3, 1, 2]))
[1, 2, 3]
```

### `toSeqFrom`

```
toSeqFrom : Ord a => a -> Set a -> Seq a
toSeqFrom from s
```

The elements that are at least `from`, in ascending order.

```medaka
> toList (toSeqFrom 2 (fromList [3, 1, 2]))
[2, 3]
```

### `split`

```
split : Ord a => a -> Set a -> (Set a, Bool, Set a)
split _x _
```

The elements below `x`, whether `x` is a member, and the elements above `x`.

```medaka
> split 2 (fromList [1, 2, 3])
(fromList [1], True, fromList [3])
> split 5 (fromList [1, 3])
(fromList [1, 3], False, fromList [])
```

## Neighbours

### `getBelow`

```
getBelow : Ord a => a -> Set a -> Option a
getBelow x s
```

The greatest element below `x`, or `None` when there is none.

`x` itself does not count.

```medaka
> getBelow 3 (fromList [1, 3, 5])
Some 1
> getBelow 1 (fromList [1, 3, 5])
None
```

### `getAtMost`

```
getAtMost : Ord a => a -> Set a -> Option a
getAtMost x s
```

The greatest element at or below `x`, or `None` when there is none.

```medaka
> getAtMost 3 (fromList [1, 3, 5])
Some 3
> getAtMost 4 (fromList [1, 3, 5])
Some 3
```

### `getAtLeast`

```
getAtLeast : Ord a => a -> Set a -> Option a
getAtLeast x s
```

The least element at or above `x`, or `None` when there is none.

```medaka
> getAtLeast 3 (fromList [1, 3, 5])
Some 3
> getAtLeast 4 (fromList [1, 3, 5])
Some 5
```

### `getAbove`

```
getAbove : Ord a => a -> Set a -> Option a
getAbove x s
```

The least element above `x`, or `None` when there is none.

`x` itself does not count.

```medaka
> getAbove 3 (fromList [1, 3, 5])
Some 5
> getAbove 5 (fromList [1, 3, 5])
None
```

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

### `map`

```
map : Ord b => (a -> <e> b) -> Set a -> <e> Set b
map f s
```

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

### `partition`

```
partition : Ord a => (a -> <e> Bool) -> Set a -> <e> (Set a, Set a)
partition _p _
```

The elements that satisfy the predicate, and the elements that do not, as
`(accepted, rejected)`. The predicate is called once per element, in
ascending order.

```medaka
> partition (n => n % 2 == 0) (fromList [1, 2, 3, 4])
(fromList [2, 4], fromList [1, 3])
```

## Set algebra

### `union`

```
union : Ord a => Set a -> Set a -> Set a
union a b
```

The elements in either set.

`++` on sets is `union`.

```medaka
> toList (union (fromList [1, 2]) (fromList [2, 3]))
[1, 2, 3]
```

### `intersection`

```
intersection : Ord a => Set a -> Set a -> Set a
intersection _a _b
```

The elements in both sets.

```medaka
> toList (intersection (fromList [1, 2, 3]) (fromList [2, 3, 4]))
[2, 3]
```

### `unions`

```
unions : Ord a => List (Set a) -> Set a
unions ss
```

The elements of every set in the list.

```medaka
> toList (unions [fromList [1, 2], fromList [2, 3], fromList [5]])
[1, 2, 3, 5]
```

### `difference`

```
difference : Ord a => Set a -> Set a -> Set a
difference a _b
```

The elements of the first set that are not in the second.

```medaka
> toList (difference (fromList [1, 2, 3]) (fromList [2]))
[1, 3]
```

### `symmetricDifference`

```
symmetricDifference : Ord a => Set a -> Set a -> Set a
symmetricDifference a b
```

The elements that are in exactly one of the two sets.

```medaka
> toList (symmetricDifference (fromList [1, 2, 3]) (fromList [2, 3, 4]))
[1, 4]
```

### `isDisjoint`

```
isDisjoint : Ord a => Set a -> Set a -> Bool
isDisjoint _a _b
```

Whether the two sets have no element in common.

```medaka
> isDisjoint (fromList [1, 2]) (fromList [3, 4])
True
> isDisjoint (fromList [1, 2]) (fromList [2, 3])
False
```

### `isSubsetOf`

```
isSubsetOf : Ord a => Set a -> Set a -> Bool
isSubsetOf a b
```

Whether every element of the first set is in the second.

```medaka
> isSubsetOf (fromList [1, 2]) (fromList [1, 2, 3])
True
> isSubsetOf (fromList [1, 4]) (fromList [1, 2, 3])
False
```

## Invariants

### `wellFormed`

```
wellFormed : Ord a => Set a -> Bool
```

Whether the set's internal tree satisfies its invariants: elements in
search order, correct cached sizes, and balanced subtrees.

Every set built with this module's functions is well formed. This is a
debugging aid and the basis of the module's property tests.

```medaka
> wellFormed (fromList [5, 3, 8, 1, 4, 7, 9, 2, 6])
True
```

## Instances

### `Foldable Set`

```
impl Foldable Set
```

The `Foldable` methods visit elements in ascending order, so `toList`,
`length`, `elem`, `sum`, `maximum`, `any`, and `all` work on a set.
`foldRight` combines from the largest down.

```medaka
> toList (fromList [3, 1, 2, 1])
[1, 2, 3]
> length (fromList [3, 1, 2, 1])
3
```

### `Eq (Set a)`

```
impl Eq (Set a) requires Eq a
```

Two sets are equal when they hold the same elements, regardless of how
they were built.

```medaka
> eq (fromList [1, 2, 3]) (fromList [3, 2, 1, 2])
True
```

### `Ord (Set a)`

```
impl Ord (Set a) requires Ord a
```

Sets compare lexicographically by their ascending element lists.

```medaka
> compare (fromList [1, 2]) (fromList [1, 3])
Lt
```

### `Hashable (Set a)`

```
impl Hashable (Set a) requires Hashable a
```

Sets hash by their ascending element list, so equal sets hash equally.

### `Debug (Set a)`

```
impl Debug (Set a) requires Debug a
```

`debug` renders a set as `fromList [x, ...]`.

```medaka
> debug (fromList [1, 2, 3])
"fromList [1, 2, 3]"
```

### `Display (Set a)`

```
impl Display (Set a) requires Display a
```

`display` renders a set in its literal syntax, `Set { x, ... }`.

```medaka
> display (fromList [1, 2, 3])
"Set { 1, 2, 3 }"
> display (empty : Set Int)
"Set {}"
```

### `Semigroup (Set a)`

```
impl Semigroup (Set a) requires Ord a
```

`++` on sets is `union`.

### `FromEntries (Set a) a`

```
impl FromEntries (Set a) a requires Ord a
```

The `Set { x, ... }` literal builds its set through this instance.

### `Monoid (Set a)`

```
impl Monoid (Set a) requires Ord a
```

The set with no elements.

```medaka
> isEmpty (empty : Set Int)
True
```

