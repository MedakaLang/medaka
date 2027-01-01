# vector

A growable, mutable array.

Import it in either form:

```
import vector                        -- Vector.pushInPlace
import vector.{Vector, pushInPlace}  -- pushInPlace
```

`Vector a` holds its elements in an array with spare capacity, so `pushInPlace`
costs amortized `O(1)` and indexing is `O(1)`. The writing operations
change the vector in place and return `Unit`. Use `array` when the length
is known up front, and `Vector` when elements accumulate.

`length` is the number of elements; `capacity` is the size of the backing
store, which doubles when it fills. The `Foldable` instance makes
`toList`, `sum`, `elem`, and `any` work on a vector.

## `Vector`

```
data Vector a  -- abstract: the constructors are not exported
```

A growable array.

The type is abstract: a vector is made by `new`, `fromList` or `fromArray`
and read and changed through this module's functions.

Instances: [`Index`](#index-vector-a-int-a), [`IndexMut`](#indexmut-vector-a-int-a), [`Foldable`](#foldable-vector), [`Eq`](#eq-vector-a), [`Ord`](#ord-vector-a), [`Hashable`](#hashable-vector-a), [`Debug`](#debug-vector-a), [`Display`](#display-vector-a)

[Source of `Vector`](../../stdlib/vector.mdk#L41)

## Construction

### `new`

```
new : Unit -> Vector a
```

A new, empty vector.

Each call allocates its own vector, which is why it takes `Unit`. The
backing store is allocated on the first `pushInPlace`.

```medaka
> length (new () : Vector Int)
0
```

[Source of `new`](../../stdlib/vector.mdk#L56)

### `fromList`

```
fromList : List a -> Vector a
fromList xs
```

A vector holding the elements of a list, in order.

The capacity equals the length, so the next `pushInPlace` grows the store.

```medaka
> length (fromList [1, 2, 3])
3
```

[Source of `fromList`](../../stdlib/vector.mdk#L66)

### `fromArray`

```
fromArray : Array a -> Vector a
fromArray arr
```

A vector holding a copy of an array's elements.

Later changes to the vector do not affect the array.

```medaka
> toList (fromArray [|1, 2|])
[1, 2]
```

[Source of `fromArray`](../../stdlib/vector.mdk#L78)

### `copy`

```
copy : Vector a -> Vector a
copy v
```

A new vector with the same elements.

Later changes to either vector do not affect the other.

```medaka
> let v = fromList [1, 2, 3] in let w = copy v in let _ = pushInPlace 4 w in (toList v, toList w)
([1, 2, 3], [1, 2, 3, 4])
```

[Source of `copy`](../../stdlib/vector.mdk#L90)

## Reading

### `capacity`

```
capacity : Vector a -> Int
```

The size of the backing store, which is at least `length`.

```medaka
> capacity (fromList [1, 2, 3])
3
```

[Source of `capacity`](../../stdlib/vector.mdk#L105)

### `get`

```
get : Int -> Vector a -> Option a
get i _
```

Types: [`Option`](core.md#option)

The element at index `i`, or `None` when `i` is out of range.

```medaka
> get 1 (fromList [10, 20, 30])
Some 20
> get 5 (fromList [10, 20, 30])
None
```

[Source of `get`](../../stdlib/vector.mdk#L115)

### `first`

```
first : Vector a -> Option a
first ma
```

Types: [`Option`](core.md#option)

The first element, or `None` when the vector is empty.

```medaka
> first (fromList [10, 20, 30])
Some 10
```

[Source of `first`](../../stdlib/vector.mdk#L133)

### `last`

```
last : Vector a -> Option a
last ma
```

Types: [`Option`](core.md#option)

The last element, or `None` when the vector is empty.

```medaka
> last (fromList [10, 20, 30])
Some 30
```

[Source of `last`](../../stdlib/vector.mdk#L141)

## Conversion

### `toArray`

```
toArray : Vector a -> Array a
```

A new array holding the vector's elements.

```medaka
> arrayLength (toArray (fromList [1, 2, 3]))
3
```

[Source of `toArray`](../../stdlib/vector.mdk#L160)

## Mutation

### `pushInPlace`

```
pushInPlace : a -> Vector a -> Unit
pushInPlace x _
```

Appends `x` to the end of the vector.

Amortized `O(1)`: the backing store doubles when it is full.

```medaka
> let v = fromList [1, 2] in let _ = pushInPlace 3 v in toList v
[1, 2, 3]
```

[Source of `pushInPlace`](../../stdlib/vector.mdk#L174)

### `popInPlace`

```
popInPlace : Vector a -> Option a
```

Types: [`Option`](core.md#option)

Removes and returns the last element, or `None` when the vector is
empty.

The capacity is kept.

```medaka
> popInPlace (fromList [1, 2, 3])
Some 3
```

[Source of `popInPlace`](../../stdlib/vector.mdk#L196)

### `setInPlace`

```
setInPlace : Int -> a -> Vector a -> Unit
setInPlace i x _
```

Replaces the element at index `i` with `x`.

Panics when `i` is out of range; `pushInPlace` extends the vector.

```medaka
> let v = fromList [1, 2, 3] in let _ = setInPlace 1 9 v in toList v
[1, 9, 3]
```

[Source of `setInPlace`](../../stdlib/vector.mdk#L212)

### `swapInPlace`

```
swapInPlace : Int -> Int -> Vector a -> Unit
swapInPlace i j _
```

Exchanges the elements at indices `i` and `j`.

Panics when either is out of range.

```medaka
> let v = fromList [1, 2, 3] in let _ = swapInPlace 0 2 v in toList v
[3, 2, 1]
```

[Source of `swapInPlace`](../../stdlib/vector.mdk#L235)

### `clearInPlace`

```
clearInPlace : Vector a -> Unit
```

Removes every element.

The capacity is kept.

```medaka
> let v = fromList [1, 2, 3] in let _ = clearInPlace v in length v
0
```

[Source of `clearInPlace`](../../stdlib/vector.mdk#L252)

### `truncateInPlace`

```
truncateInPlace : Int -> Vector a -> Unit
truncateInPlace n _
```

Keeps the first `n` elements and removes the rest.

Nothing happens when `n` is at least the length, and `n <= 0` removes every
element. The capacity is kept.

```medaka
> let v = fromList [1, 2, 3, 4] in let _ = truncateInPlace 2 v in toList v
[1, 2]
```

[Source of `truncateInPlace`](../../stdlib/vector.mdk#L263)

### `mapInPlace`

```
mapInPlace : (a -> <e> a) -> Vector a -> <e> Unit
mapInPlace f v
```

Replaces every element with `f` applied to it.

A change that `f` makes to the vector itself is lost.

```medaka
> let v = fromList [1, 2, 3] in let _ = mapInPlace (x => x * 10) v in toList v
[10, 20, 30]
```

[Source of `mapInPlace`](../../stdlib/vector.mdk#L300)

### `filterInPlace`

```
filterInPlace : (a -> <e> Bool) -> Vector a -> <e> Unit
filterInPlace p v
```

Removes every element the predicate rejects, keeping the others in order.

The capacity is kept. A change that the predicate makes to the vector itself
is lost.

```medaka
> let v = fromList [1, 2, 3, 4] in let _ = filterInPlace isEven v in toList v
[2, 4]
```

[Source of `filterInPlace`](../../stdlib/vector.mdk#L327)

### `adjustInPlace`

```
adjustInPlace : (a -> <e> a) -> Int -> Vector a -> <e> Unit
adjustInPlace f i _
```

Replaces the element at index `i` with `f` applied to it.

Panics when `i` is out of range, as `setInPlace` does.

```medaka
> let v = fromList [1, 2, 3] in let _ = adjustInPlace (x => x * 10) 1 v in toList v
[1, 20, 3]
```

[Source of `adjustInPlace`](../../stdlib/vector.mdk#L342)

### `reverseInPlace`

```
reverseInPlace : Vector a -> Unit
```

Reverses the order of the elements in place.

```medaka
> let v = fromList [1, 2, 3] in let _ = reverseInPlace v in toList v
[3, 2, 1]
```

[Source of `reverseInPlace`](../../stdlib/vector.mdk#L353)

## Editing and sorting

### `insertAtInPlace`

```
insertAtInPlace : Int -> a -> Vector a -> Unit
insertAtInPlace i x _
```

Inserts `x` at index `i`, shifting the following elements right.

An index at or below `0` prepends; an index at or beyond the length
appends.

```medaka
> let v = fromList [1, 2, 3] in let _ = insertAtInPlace 1 9 v in toList v
[1, 9, 2, 3]
```

[Source of `insertAtInPlace`](../../stdlib/vector.mdk#L410)

### `removeAtInPlace`

```
removeAtInPlace : Int -> Vector a -> Unit
removeAtInPlace i _
```

Removes the element at index `i`.

Nothing happens when `i` is out of range.

```medaka
> let v = fromList [1, 2, 3] in let _ = removeAtInPlace 1 v in toList v
[1, 3]
```

[Source of `removeAtInPlace`](../../stdlib/vector.mdk#L429)

### `sortInPlaceBy`

```
sortInPlaceBy : (a -> a -> <e> Ordering) -> Vector a -> <e> Unit
sortInPlaceBy cmp v
```

Types: [`Ordering`](core.md#ordering)

Sorts the elements in place by `cmp`.

The sort is stable: elements that compare equal keep their original
order. A change that `cmp` makes to the vector itself is lost.

```medaka
> let v = fromList [3, 1, 4, 1, 5] in let _ = sortInPlaceBy compare v in toList v
[1, 1, 3, 4, 5]
```

[Source of `sortInPlaceBy`](../../stdlib/vector.mdk#L447)

### `sortInPlace`

```
sortInPlace : Ord a => Vector a -> Unit
sortInPlace ma
```

Types: [`Ord`](core.md#ord)

Sorts the elements in place in ascending order.

The sort is stable.

```medaka
> let v = fromList [3, 1, 2] in let _ = sortInPlace v in toList v
[1, 2, 3]
```

[Source of `sortInPlace`](../../stdlib/vector.mdk#L460)

## Bulk operations

### `pushArrayInPlace`

```
pushArrayInPlace : Array a -> Vector a -> Unit
pushArrayInPlace xs _
```

Appends every element of `xs`, in order, in one bulk copy.

Amortized `O(1)` per element. The backing store grows at most once, to
the smallest doubling that holds the result, so appending many elements
costs one copy of the live prefix (when it grows) and one copy of `xs`,
not one grow per element.

```medaka
> let v = fromList [1, 2] in let _ = pushArrayInPlace [|3, 4|] v in toList v
[1, 2, 3, 4]
```

[Source of `pushArrayInPlace`](../../stdlib/vector.mdk#L624)

### `partsUnsafe`

```
partsUnsafe : Vector a -> (Array a, Int)
```

The live backing array and its length, with no copy.

For a caller that scans elements in place and would rather not pay
`toArray`'s allocation. The array is the vector's own backing store: a
write through it is visible in the vector, and slots at or past the
returned length are spare capacity, not live elements.

[Source of `partsUnsafe`](../../stdlib/vector.mdk#L644)

## Instances

### `Index (Vector a) Int a`

```
impl Index (Vector a) Int a
```

Types: [`Index`](core.md#index)

`v[i]` is the element at index `i`, in `O(1)`.

Panics with an index error when `i` is out of range; `get` is the
`Option`-returning form.

[Source of `Index (Vector a) Int a`](../../stdlib/vector.mdk#L125)

### `IndexMut (Vector a) Int a`

```
impl IndexMut (Vector a) Int a
```

Types: [`IndexMut`](core.md#indexmut)

`v[i] := x` replaces the element at index `i` in place, in `O(1)`.

Panics with an index error when `i` is out of range.

[Source of `IndexMut (Vector a) Int a`](../../stdlib/vector.mdk#L221)

### `Foldable Vector`

```
impl Foldable Vector
```

Types: [`Foldable`](core.md#foldable)

The `Foldable` methods visit the elements in order, so `toList`,
`length`, `sum`, `elem`, and `any` work on a vector. `foldRight` combines
from the last element back. A step that changes the vector while
`foldUntil` runs sees the change.

```medaka
> sum (fromList [1, 2, 3, 4])
10
```

[Source of `Foldable Vector`](../../stdlib/vector.mdk#L498)

### `Eq (Vector a)`

```
impl Eq (Vector a) requires Eq a
```

Types: [`Eq`](core.md#eq)

Two vectors are equal when they hold equal elements in the same order.
Capacity does not matter.

```medaka
> eq (fromList [1, 2, 3]) (fromList [1, 2, 3])
True
```

[Source of `Eq (Vector a)`](../../stdlib/vector.mdk#L514)

### `Ord (Vector a)`

```
impl Ord (Vector a) requires Ord a
```

Types: [`Ord`](core.md#ord)

Vectors compare lexicographically over their elements, and a strict
prefix sorts first. Capacity does not matter, so this agrees with `Eq`:
`compare a b` is `Eq` exactly when `a == b`, for an element type whose
`Ord` agrees with its `Eq` (`Float` NaN does not, as for `List` and
`Array`).

A vector used as a Map key (or Set element) and then mutated in place
breaks that container's order.

```medaka
> compare (fromList [1, 2]) (fromList [1, 2, 0])
Lt
```

[Source of `Ord (Vector a)`](../../stdlib/vector.mdk#L528)

### `Hashable (Vector a)`

```
impl Hashable (Vector a) requires Hashable a
```

Types: [`Hashable`](core.md#hashable)

A vector hashes as the list of its elements does: `0`, then
`derivedHashStep acc (hash x)` for each element in index order. A vector,
an array and a list of the same elements hash equally, and capacity does
not matter, so equal vectors hash equally.

A vector used as a HashMap key (or HashSet element) and then mutated
is lost in its bucket.

```medaka
> hash (fromList [1, 2, 3]) == hash [1, 2, 3]
True
```

[Source of `Hashable (Vector a)`](../../stdlib/vector.mdk#L573)

### `Debug (Vector a)`

```
impl Debug (Vector a) requires Debug a
```

Types: [`Debug`](core.md#debug)

`debug` renders a vector as `fromList [x, ...]`.

```medaka
> debug (fromList [1, 2, 3])
"fromList [1, 2, 3]"
```

[Source of `Debug (Vector a)`](../../stdlib/vector.mdk#L589)

### `Display (Vector a)`

```
impl Display (Vector a) requires Display a
```

Types: [`Display`](core.md#display)

`display` renders a vector as `fromList [x, ...]`, with the elements
in their own `display` form.

```medaka
> display (fromList ["a", "b"])
"fromList [a, b]"
```

[Source of `Display (Vector a)`](../../stdlib/vector.mdk#L597)

