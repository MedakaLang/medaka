# hash_set

A mutable set of distinct elements, keyed by hash.

Import it in either form:

```
import hash_set                           -- HashSet.insertInPlace
import hash_set.{HashSet, insertInPlace}  -- insertInPlace
```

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

[Source of `HashSet`](../../stdlib/hash_set.mdk#L39)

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

[Source of `new`](../../stdlib/hash_set.mdk#L60)

### `fromList`

```
fromList : (Eq a, Hashable a) => List a -> HashSet a
fromList xs
```

Types: [`Eq`](core.md#eq), [`Hashable`](core.md#hashable)

A set holding the elements of a list, without duplicates.

```medaka
> size (fromList [1, 2, 3, 2, 1])
3
```

[Source of `fromList`](../../stdlib/hash_set.mdk#L68)

### `singleton`

```
singleton : (Eq a, Hashable a) => a -> HashSet a
singleton x
```

Types: [`Eq`](core.md#eq), [`Hashable`](core.md#hashable)

A set holding the one element `x`.

```medaka
> size (singleton 5)
1
```

[Source of `singleton`](../../stdlib/hash_set.mdk#L90)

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

[Source of `size`](../../stdlib/hash_set.mdk#L100)

### `has`

```
has : (Eq a, Hashable a) => a -> HashSet a -> Bool
has x _
```

Types: [`Eq`](core.md#eq), [`Hashable`](core.md#hashable)

Whether `x` is a member.

```medaka
> has 2 (fromList [1, 2, 3])
True
> has 9 (fromList [1, 2, 3])
False
```

[Source of `has`](../../stdlib/hash_set.mdk#L118)

## Insertion and deletion

### `insertInPlace`

```
insertInPlace : (Eq a, Hashable a) => a -> HashSet a -> Unit
insertInPlace x _
```

Types: [`Eq`](core.md#eq), [`Hashable`](core.md#hashable)

Adds `x` to the set, in place.

Nothing happens when `x` is already a member. The set grows as needed.

```medaka
import hash_set as HashSet

-- The first value that occurs twice.
firstRepeat : List String -> Option String
firstRepeat words =
  let seen = HashSet.new ()
  let isRepeat =
    word =>
      let known = HashSet.has word seen
      HashSet.insertInPlace word seen
      known
  find isRepeat words
```

[Source of `insertInPlace`](../../stdlib/hash_set.mdk#L153)

### `deleteInPlace`

```
deleteInPlace : (Eq a, Hashable a) => a -> HashSet a -> Unit
deleteInPlace x _
```

Types: [`Eq`](core.md#eq), [`Hashable`](core.md#hashable)

Removes `x` from the set, in place.

Nothing happens when `x` is not a member.

```medaka
> let s = fromList [1, 2] in let _ = deleteInPlace 1 s in toList s
[2]
```

[Source of `deleteInPlace`](../../stdlib/hash_set.mdk#L202)

### `clearInPlace`

```
clearInPlace : HashSet a -> Unit
```

Removes every element from the set, in place.

The set keeps working afterwards: a later `insertInPlace` adds to an empty
set.

[Source of `clearInPlace`](../../stdlib/hash_set.mdk#L217)

## Combining

### `union`

```
union : (Eq a, Hashable a) => HashSet a -> HashSet a -> HashSet a
union a b
```

Types: [`Eq`](core.md#eq), [`Hashable`](core.md#hashable)

A new set holding the elements of both.

The result shares nothing mutable with either argument.

```medaka
> display (union (fromList [1, 2]) (fromList [2, 3]))
"HashSet { 1, 2, 3 }"
```

[Source of `union`](../../stdlib/hash_set.mdk#L231)

### `intersection`

```
intersection : (Eq a, Hashable a) => HashSet a -> HashSet a -> HashSet a
intersection a b
```

Types: [`Eq`](core.md#eq), [`Hashable`](core.md#hashable)

A new set holding the elements that are in both.

The result shares nothing mutable with either argument.

```medaka
> toList (intersection (fromList [1, 2]) (fromList [2, 3]))
[2]
```

[Source of `intersection`](../../stdlib/hash_set.mdk#L244)

### `difference`

```
difference : (Eq a, Hashable a) => HashSet a -> HashSet a -> HashSet a
difference a b
```

Types: [`Eq`](core.md#eq), [`Hashable`](core.md#hashable)

A new set holding the elements of `a` that are not in `b`.

The result shares nothing mutable with either argument.

```medaka
> toList (difference (fromList [1, 2]) (fromList [2, 3]))
[1]
```

[Source of `difference`](../../stdlib/hash_set.mdk#L254)

### `filter`

```
filter : (Eq a, Hashable a) => (a -> <e> Bool) -> HashSet a -> <e> HashSet a
filter p s
```

Types: [`Eq`](core.md#eq), [`Hashable`](core.md#hashable)

A new set holding the elements the predicate accepts.

The predicate is called once per element, in no particular order. The
argument is unchanged, and the result shares nothing mutable with it.

After `import hash_set.{filter}` the bare name is this function, not the
prelude's.

```medaka
> toList (filter (n => n > 1) (fromList [1, 2]))
[2]
```

[Source of `filter`](../../stdlib/hash_set.mdk#L268)

### `symmetricDifference`

```
symmetricDifference : (Eq a, Hashable a) => HashSet a -> HashSet a -> HashSet a
symmetricDifference a b
```

Types: [`Eq`](core.md#eq), [`Hashable`](core.md#hashable)

A new set holding the elements of `a` or `b` that are not in both.

The result shares nothing mutable with either argument.

```medaka
> display (symmetricDifference (fromList [1, 2, 3]) (fromList [3, 4]))
"HashSet { 1, 2, 4 }"
```

[Source of `symmetricDifference`](../../stdlib/hash_set.mdk#L279)

### `isDisjoint`

```
isDisjoint : (Eq a, Hashable a) => HashSet a -> HashSet a -> Bool
isDisjoint a b
```

Types: [`Eq`](core.md#eq), [`Hashable`](core.md#hashable)

Whether `a` and `b` have no element in common.

```medaka
> isDisjoint (fromList [1, 2]) (fromList [3, 4])
True
> isDisjoint (fromList [1, 2]) (fromList [2, 3])
False
```

[Source of `isDisjoint`](../../stdlib/hash_set.mdk#L292)

### `isSubsetOf`

```
isSubsetOf : (Eq a, Hashable a) => HashSet a -> HashSet a -> Bool
isSubsetOf a b
```

Types: [`Eq`](core.md#eq), [`Hashable`](core.md#hashable)

Whether every element of `a` is in `b`.

```medaka
> isSubsetOf (fromList [1, 2]) (fromList [1, 2, 3])
True
> isSubsetOf (fromList [1, 4]) (fromList [1, 2, 3])
False
```

[Source of `isSubsetOf`](../../stdlib/hash_set.mdk#L303)

## Instances

### `Foldable HashSet`

```
impl Foldable HashSet
```

Types: [`Foldable`](core.md#foldable)

The `Foldable` methods visit the elements in unspecified order, so
`toList`, `length`, `elem`, `any`, and `sum` work on a set. A step that
changes the set while `foldUntil` runs may see the change; `fold` sees the
set as it was when it started.

```medaka
> length (fromList [3, 1, 2, 1])
3
```

[Source of `Foldable HashSet`](../../stdlib/hash_set.mdk#L369)

### `Eq (HashSet a)`

```
impl Eq (HashSet a) requires Eq a, Hashable a
```

Types: [`Eq`](core.md#eq), [`Hashable`](core.md#hashable)

Two sets are equal when they hold the same elements, whatever their
internal layout.

```medaka
> eq (fromList [1, 2, 3]) (fromList [3, 2, 1, 2])
True
```

[Source of `Eq (HashSet a)`](../../stdlib/hash_set.mdk#L401)

### `Debug (HashSet a)`

```
impl Debug (HashSet a) requires Debug a
```

Types: [`Debug`](core.md#debug)

`debug` renders a set as `fromList [x, ...]` in internal order, so the
text depends on the set's layout. Compare sets with `eq`, not by their
rendering.

[Source of `Debug (HashSet a)`](../../stdlib/hash_set.mdk#L407)

### `Display (HashSet a)`

```
impl Display (HashSet a) requires Display a, Ord a
```

Types: [`Display`](core.md#display), [`Ord`](core.md#ord)

`display` renders a set as `HashSet { x, ... }` with the elements in
ascending order, so the text depends only on the elements.

```medaka
> display (fromList [3, 1, 2])
"HashSet { 1, 2, 3 }"
> display (new () : HashSet Int)
"HashSet {}"
```

[Source of `Display (HashSet a)`](../../stdlib/hash_set.mdk#L427)

