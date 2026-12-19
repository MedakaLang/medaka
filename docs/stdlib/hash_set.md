# hash_set

A mutable set of distinct elements, keyed by hash.

`HashSet a` gives `O(1)` average membership, insertion, and deletion.
The writing operations, `insertInPlace` and `deleteInPlace`, change the
set in place and return `Unit`; every other operation reads it. Iteration
order is unspecified. Use `set` instead when you want an immutable value
or ordered elements.

Elements need `Eq` and `Hashable`, and the two must agree: equal elements
must hash equally. `deriving (Hashable)` gives an element type an
instance that agrees with its derived `Eq`. The `Foldable` instance
makes `toList`, `elem`, `length`, and `any` work on a set.

## `HashSet`

```
data HashSet a  -- abstract: the constructors are not exported
```

A mutable hash set.

The type is abstract: a set is made by `new` or `fromList` and read and
changed through this module's functions.

Instances: [`Foldable`](#foldable-hashset), [`Eq`](#eq-hashset-a), [`Debug`](#debug-hashset-a), [`Display`](#display-hashset-a)

## Construction

### `new`

```
new : Unit -> HashSet a
```

A new, empty set.

Each call allocates its own set, which is why it takes `Unit`.

```medaka
> size (new () : HashSet Int)
0
```

### `fromList`

```
fromList : (Eq a, Hashable a) => List a -> HashSet a
fromList xs
```

A set holding the elements of a list, without duplicates.

```medaka
> size (fromList [1, 2, 3, 2, 1])
3
```

### `singleton`

```
singleton : (Eq a, Hashable a) => a -> HashSet a
singleton x
```

A set holding the one element `x`.

```medaka
> size (singleton 5)
1
```

## Query

### `size`

```
size : HashSet a -> Int
```

The number of elements, in `O(1)`.

```medaka
> size (fromList [1, 2, 3])
3
```

### `has`

```
has : (Eq a, Hashable a) => a -> HashSet a -> Bool
has x _
```

Whether `x` is a member.

```medaka
> has 2 (fromList [1, 2, 3])
True
> has 9 (fromList [1, 2, 3])
False
```

## Insertion and deletion

### `insertInPlace`

```
insertInPlace : (Eq a, Hashable a) => a -> HashSet a -> Unit
insertInPlace x _
```

Adds `x` to the set, in place.

Nothing happens when `x` is already a member. The set grows as needed.

### `deleteInPlace`

```
deleteInPlace : (Eq a, Hashable a) => a -> HashSet a -> Unit
deleteInPlace x _
```

Removes `x` from the set, in place.

Nothing happens when `x` is not a member.

### `clearInPlace`

```
clearInPlace : HashSet a -> Unit
```

Removes every element from the set, in place.

The set keeps working afterwards: a later `insertInPlace` adds to an empty
set.

## Combining

### `union`

```
union : (Eq a, Hashable a) => HashSet a -> HashSet a -> HashSet a
union a b
```

A new set holding the elements of both.

The result shares nothing mutable with either argument.

```medaka
> display (union (fromList [1, 2]) (fromList [2, 3]))
"HashSet { 1, 2, 3 }"
```

### `intersection`

```
intersection : (Eq a, Hashable a) => HashSet a -> HashSet a -> HashSet a
intersection a b
```

A new set holding the elements that are in both.

The result shares nothing mutable with either argument.

```medaka
> toList (intersection (fromList [1, 2]) (fromList [2, 3]))
[2]
```

### `difference`

```
difference : (Eq a, Hashable a) => HashSet a -> HashSet a -> HashSet a
difference a b
```

A new set holding the elements of `a` that are not in `b`.

The result shares nothing mutable with either argument.

```medaka
> toList (difference (fromList [1, 2]) (fromList [2, 3]))
[1]
```

### `filter`

```
filter : (Eq a, Hashable a) => (a -> <e> Bool) -> HashSet a -> <e> HashSet a
filter p s
```

A new set holding the elements the predicate accepts.

The predicate is called once per element, in no particular order. The
argument is unchanged, and the result shares nothing mutable with it.

After `import hash_set.{filter}` the bare name is this function, not the
prelude's.

```medaka
> toList (filter (n => n > 1) (fromList [1, 2]))
[2]
```

### `symmetricDifference`

```
symmetricDifference : (Eq a, Hashable a) => HashSet a -> HashSet a -> HashSet a
symmetricDifference a b
```

A new set holding the elements of `a` or `b` that are not in both.

The result shares nothing mutable with either argument.

```medaka
> display (symmetricDifference (fromList [1, 2, 3]) (fromList [3, 4]))
"HashSet { 1, 2, 4 }"
```

### `isDisjoint`

```
isDisjoint : (Eq a, Hashable a) => HashSet a -> HashSet a -> Bool
isDisjoint a b
```

Whether `a` and `b` have no element in common.

```medaka
> isDisjoint (fromList [1, 2]) (fromList [3, 4])
True
> isDisjoint (fromList [1, 2]) (fromList [2, 3])
False
```

### `isSubsetOf`

```
isSubsetOf : (Eq a, Hashable a) => HashSet a -> HashSet a -> Bool
isSubsetOf a b
```

Whether every element of `a` is in `b`.

```medaka
> isSubsetOf (fromList [1, 2]) (fromList [1, 2, 3])
True
> isSubsetOf (fromList [1, 4]) (fromList [1, 2, 3])
False
```

## Instances

### `Foldable HashSet`

```
impl Foldable HashSet
```

The `Foldable` methods visit the elements in unspecified order, so
`toList`, `length`, `elem`, `any`, and `sum` work on a set. A step that
changes the set while `foldUntil` runs may see the change; `fold` sees the
set as it was when it started.

```medaka
> length (fromList [3, 1, 2, 1])
3
```

### `Eq (HashSet a)`

```
impl Eq (HashSet a) requires Eq a, Hashable a
```

Two sets are equal when they hold the same elements, whatever their
internal layout.

```medaka
> eq (fromList [1, 2, 3]) (fromList [3, 2, 1, 2])
True
```

### `Debug (HashSet a)`

```
impl Debug (HashSet a) requires Debug a
```

`debug` renders a set as `fromList [x, ...]` in internal order, so the
text depends on the set's layout. Compare sets with `eq`, not by their
rendering.

### `Display (HashSet a)`

```
impl Display (HashSet a) requires Display a, Ord a
```

`display` renders a set as `HashSet { x, ... }` with the elements in
ascending order, so the text depends only on the elements.

```medaka
> display (fromList [3, 1, 2])
"HashSet { 1, 2, 3 }"
> display (new () : HashSet Int)
"HashSet {}"
```

