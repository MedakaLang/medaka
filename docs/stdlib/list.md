# list

Operations on lists: sorting, searching, splitting, grouping and zipping.

Import it in either form:

```
import list           -- List.unique
import list.{unique}  -- unique
```

A list is an immutable singly linked sequence. Every operation here returns
a new list and leaves its argument unchanged. Functions that could fail on
an empty list or an out-of-range index return an `Option` instead of
panicking.

The generic container operations (`map`, `filter`, `fold`, `length`, `elem`,
`sum`, `maximum`, `any`, `all`, and the rest of the `Foldable` and
`Traversable` interfaces) are defined in the prelude and work on lists
without an import. This module holds what is specific to lists.

To choose between a list and an array, see the guide's section on
[lists, arrays and vectors](../guide/06-working-with-data.md#list-array-and-vector).

## Construction

### `singleton`

```
singleton : a -> List a
singleton a
```

A list holding one element.

```medaka
> singleton 5
[5]
```

[Source of `singleton`](../../stdlib/list.mdk#L33)

### `range`

```
range : Int -> Int -> List Int
range lo hi
```

The integers from `lo` up to, but not including, `hi`.

Empty when `lo >= hi`. `[lo..hi]` is the literal form.

```medaka
> range 2 5
[2, 3, 4]
```

[Source of `range`](../../stdlib/list.mdk#L43)

### `rangeStep`

```
rangeStep : Int -> Int -> Int -> List Int
rangeStep lo hi step
```

The integers from `lo` towards `hi` in steps of `step`, stopping before
`hi`.

A negative `step` counts down. Empty when `step` is `0` or points away
from `hi`.

```medaka
> rangeStep 0 10 3
[0, 3, 6, 9]
> rangeStep 5 0 (-2)
[5, 3, 1]
```

[Source of `rangeStep`](../../stdlib/list.mdk#L64)

### `replicate`

```
replicate : Int -> a -> List a
replicate n x
```

A list of `n` copies of `x`.

Empty when `n <= 0`. Safe for large `n`: the call depth grows with
`log n`, not `n`.

```medaka
> replicate 3 0
[0, 0, 0]
```

[Source of `replicate`](../../stdlib/list.mdk#L88)

### `iterate`

```
iterate : Int -> (a -> <e> a) -> a -> <e> List a
iterate n f x
```

The first `n` results of applying `f` repeatedly, starting from `x`:
`[x, f x, f (f x), ...]`.

Empty when `n <= 0`.

```medaka
> iterate 4 (n => n * 2) 1
[1, 2, 4, 8]
```

[Source of `iterate`](../../stdlib/list.mdk#L115)

### `unfold`

```
unfold : (b -> <e> Option (a, b)) -> b -> <e> List a
unfold gen seed
```

Types: [`Option`](core.md#option)

Builds a list from a seed.

`gen` is called with the current seed. It returns `Some` of the element to
emit and the seed to continue from, or `None` to stop.

```medaka
> unfold (n => if n > 5 then None else Some (n, n + 1)) 1
[1, 2, 3, 4, 5]
```

[Source of `unfold`](../../stdlib/list.mdk#L133)

## Accessing elements

### `head`

```
head : List a -> Option a
```

Types: [`Option`](core.md#option)

The first element, or `None` when the list is empty.

```medaka
> head [1, 2, 3]
Some 1
> head ([] : List Int)
None
```

[Source of `head`](../../stdlib/list.mdk#L152)

### `tail`

```
tail : List a -> Option (List a)
```

Types: [`Option`](core.md#option)

Everything after the first element, or `None` when the list is empty.

```medaka
> tail [1, 2, 3]
Some [2, 3]
> tail [1]
Some []
```

[Source of `tail`](../../stdlib/list.mdk#L163)

### `uncons`

```
uncons : List a -> Option (a, List a)
```

Types: [`Option`](core.md#option)

The first element and the rest, or `None` when the list is empty.

```medaka
> uncons [1, 2, 3]
Some (1, [2, 3])
```

[Source of `uncons`](../../stdlib/list.mdk#L175)

### `last`

```
last : List a -> Option a
```

Types: [`Option`](core.md#option)

The last element, or `None` when the list is empty.

```medaka
> last [1, 2, 3]
Some 3
```

[Source of `last`](../../stdlib/list.mdk#L189)

### `init`

```
init : List a -> Option (List a)
```

Types: [`Option`](core.md#option)

Everything except the last element, or `None` when the list is empty.

```medaka
> init [1, 2, 3]
Some [1, 2]
> init [1]
Some []
```

[Source of `init`](../../stdlib/list.mdk#L204)

### `unsnoc`

```
unsnoc : List a -> Option (List a, a)
```

Types: [`Option`](core.md#option)

Everything except the last element, then the last element, or `None`
when the list is empty. The mirror of `uncons`.

```medaka
> unsnoc [1, 2, 3]
Some ([1, 2], 3)
> unsnoc [1]
Some ([], 1)
```

[Source of `unsnoc`](../../stdlib/list.mdk#L220)

### `get`

```
get : Int -> List a -> Option a
get i _
```

Types: [`Option`](core.md#option)

The element at index `i`, counting from `0`, or `None` when `i` is out
of range.

Walks the list from the front, so the cost grows with `i`.

```medaka
> get 1 ["a", "b", "c"]
Some "b"
> get 5 ["a", "b", "c"]
None
```

[Source of `get`](../../stdlib/list.mdk#L265)

## Transformation

### `reverse`

```
reverse : List a -> List a
reverse xs
```

The list in reverse order.

Safe on long lists.

```medaka
> reverse [1, 2, 3]
[3, 2, 1]
```

[Source of `reverse`](../../stdlib/list.mdk#L282)

### `intersperse`

```
intersperse : a -> List a -> List a
intersperse sep _
```

The list with `sep` placed between each pair of adjacent elements.

```medaka
> intersperse 0 [1, 2, 3]
[1, 0, 2, 0, 3]
```

[Source of `intersperse`](../../stdlib/list.mdk#L290)

### `intercalate`

```
intercalate : List a -> List (List a) -> List a
intercalate sep xss
```

The inner lists joined into one, with `sep` between each pair.

```medaka
> intercalate [0] [[1], [2, 3], [4]]
[1, 0, 2, 3, 0, 4]
```

[Source of `intercalate`](../../stdlib/list.mdk#L300)

### `transpose`

```
transpose : List (List a) -> List (List a)
```

The rows of a list of lists turned into columns.

Rows may have different lengths. A short row contributes nothing to the
columns beyond its end.

```medaka
> transpose [[1, 2, 3], [4, 5, 6]]
[[1, 4], [2, 5], [3, 6]]
> transpose [[1, 2], [3], [4, 5, 6]]
[[1, 3, 4], [2, 5], [6]]
```

[Source of `transpose`](../../stdlib/list.mdk#L313)

### `subsequences`

```
subsequences : List a -> List (List a)
```

Every subsequence of the list: each subset of its elements, in their
original order.

A list of `n` elements has `2^n` subsequences.

```medaka
> subsequences [1, 2, 3]
[[], [1], [2], [1, 2], [3], [1, 3], [2, 3], [1, 2, 3]]
```

[Source of `subsequences`](../../stdlib/list.mdk#L327)

### `permutations`

```
permutations : List a -> List (List a)
permutations xs
```

Every ordering of the list's elements.

A list of `n` elements has `n!` permutations. They are produced in
lexicographic order of the original positions.

```medaka
> permutations [1, 2, 3]
[[1, 2, 3], [1, 3, 2], [2, 1, 3], [2, 3, 1], [3, 1, 2], [3, 2, 1]]
```

[Source of `permutations`](../../stdlib/list.mdk#L339)

### `combinations`

```
combinations : Int -> List a -> List (List a)
combinations k xs
```

Every way to choose `k` elements of the list, each keeping the order the
elements have in the list.

`[[]]` when `k` is `0`. Empty when `k` is negative or exceeds the length.
A list of `n` elements has `n` choose `k` combinations.

```medaka
> combinations 2 [1, 2, 3]
[[1, 2], [1, 3], [2, 3]]
> combinations 0 [1, 2, 3]
[[]]
```

[Source of `combinations`](../../stdlib/list.mdk#L360)

## Folds and scans

### `scan`

```
scan : (b -> a -> <e> b) -> b -> List a -> <e> List b
scan f z _
```

Every intermediate value of a left fold, starting with the seed.

The result is one element longer than the input.

```medaka
> scan (acc x => acc + x) 0 [1, 2, 3]
[0, 1, 3, 6]
```

[Source of `scan`](../../stdlib/list.mdk#L392)

### `scanRight`

```
scanRight : (a -> b -> <e> b) -> b -> List a -> <e> List b
scanRight f z xs
```

Every intermediate value of a right fold, ending with the seed.

```medaka
> scanRight (x acc => x + acc) 0 [1, 2, 3]
[6, 5, 3, 0]
```

[Source of `scanRight`](../../stdlib/list.mdk#L401)

### `reduce`

```
reduce : (a -> a -> <e> a) -> List a -> <e> Option a
reduce f _
```

Types: [`Option`](core.md#option)

A left fold that uses the first element as the seed.

`None` when the list is empty. `fold` is the form that takes a seed.

```medaka
> reduce (x y => x + y) [1, 2, 3, 4]
Some 10
```

[Source of `reduce`](../../stdlib/list.mdk#L416)

### `maximumBy`

```
maximumBy : (a -> a -> <e> Ordering) -> List a -> <e> Option a
maximumBy cmp xs
```

Types: [`Ordering`](core.md#ordering), [`Option`](core.md#option)

The largest element according to `cmp`, or `None` when the list is
empty.

When several elements compare equal, the first one wins. `maximum` is the
form that uses the `Ord` instance.

```medaka
> maximumBy (x y => compare (x % 10) (y % 10)) [23, 47, 15]
Some 47
```

[Source of `maximumBy`](../../stdlib/list.mdk#L437)

### `minimumBy`

```
minimumBy : (a -> a -> <e> Ordering) -> List a -> <e> Option a
minimumBy cmp xs
```

Types: [`Ordering`](core.md#ordering), [`Option`](core.md#option)

The smallest element according to `cmp`, or `None` when the list is
empty.

When several elements compare equal, the first one wins. `minimum` is the
form that uses the `Ord` instance.

```medaka
> minimumBy (x y => compare (x % 10) (y % 10)) [23, 47, 15]
Some 23
```

[Source of `minimumBy`](../../stdlib/list.mdk#L456)

### `maximumOn`

```
maximumOn : Ord k => (a -> <e> k) -> List a -> <e> Option a
maximumOn key xs
```

Types: [`Ord`](core.md#ord), [`Option`](core.md#option)

The element with the largest `key`, or `None` when the list is empty.

When several elements have the same largest key, the first one wins, as in
`maximumBy`. `key` is computed once per element.

```medaka
> maximumOn (w => stringLength w) ["a", "ccc", "bb", "ddd"]
Some "ccc"
```

[Source of `maximumOn`](../../stdlib/list.mdk#L474)

### `minimumOn`

```
minimumOn : Ord k => (a -> <e> k) -> List a -> <e> Option a
minimumOn key xs
```

Types: [`Ord`](core.md#ord), [`Option`](core.md#option)

The element with the smallest `key`, or `None` when the list is empty.

When several elements have the same smallest key, the first one wins, as in
`minimumBy`. `key` is computed once per element.

```medaka
> minimumOn (w => stringLength w) ["ccc", "a", "bb", "d"]
Some "a"
```

[Source of `minimumOn`](../../stdlib/list.mdk#L490)

## Search

### `findIndex`

```
findIndex : (a -> <e> Bool) -> List a -> <e> Option Int
findIndex p xs
```

Types: [`Option`](core.md#option)

The index of the first element satisfying `p`, or `None`.

```medaka
> findIndex (x => x > 2) [1, 2, 3, 4]
Some 2
```

[Source of `findIndex`](../../stdlib/list.mdk#L505)

### `findIndices`

```
findIndices : (a -> <e> Bool) -> List a -> <e> List Int
findIndices p xs
```

The indices of every element satisfying `p`.

```medaka
> findIndices (x => x > 2) [1, 3, 2, 4]
[1, 3]
```

[Source of `findIndices`](../../stdlib/list.mdk#L518)

### `findLast`

```
findLast : (a -> <e> Bool) -> List a -> <e> Option a
findLast p xs
```

Types: [`Option`](core.md#option)

The last element satisfying `p`, or `None`.

`p` is tried from the last element backwards and not again after a match.

```medaka
> findLast (x => x < 3) [1, 2, 3, 4]
Some 2
> findLast (x => x > 9) [1, 2, 3, 4]
None
```

[Source of `findLast`](../../stdlib/list.mdk#L535)

### `elemIndex`

```
elemIndex : Eq a => a -> List a -> Option Int
elemIndex x xs
```

Types: [`Eq`](core.md#eq), [`Option`](core.md#option)

The index of the first element equal to `x`, or `None`.

```medaka
> elemIndex 3 [1, 2, 3, 2]
Some 2
```

[Source of `elemIndex`](../../stdlib/list.mdk#L543)

### `elemIndices`

```
elemIndices : Eq a => a -> List a -> List Int
elemIndices x xs
```

Types: [`Eq`](core.md#eq)

The indices of every element equal to `x`.

```medaka
> elemIndices 2 [1, 2, 3, 2]
[1, 3]
```

[Source of `elemIndices`](../../stdlib/list.mdk#L551)

### `lookup`

```
lookup : Eq k => k -> List (k, v) -> Option v
lookup key _
```

Types: [`Eq`](core.md#eq), [`Option`](core.md#option)

The value paired with `key` in an association list, or `None`.

The first matching pair wins. Each lookup scans the list, so for a large or
long-lived table use `map.Map` or `hash_map.HashMap`.

```medaka
> lookup 2 [(1, "a"), (2, "b")]
Some "b"
> lookup 9 [(1, "a"), (2, "b")]
None
```

[Source of `lookup`](../../stdlib/list.mdk#L567)

### `findMap`

```
findMap : (a -> <e> Option b) -> List a -> <e> Option b
findMap f _
```

Types: [`Option`](core.md#option)

The first `Some` produced by applying `f` to the elements in order, or
`None`.

Stops at the first hit, so `f` is not applied to the remaining elements.

```medaka
> findMap (x => if x > 2 then Some (x * 10) else None) [1, 2, 3, 4]
Some 30
```

[Source of `findMap`](../../stdlib/list.mdk#L581)

## Indexed

### `mapWithIndex`

```
mapWithIndex : (Int -> a -> <e> b) -> List a -> <e> List b
mapWithIndex f xs
```

Like `map`, with `f` also receiving each element's index, counting
from `0`.

```medaka
> mapWithIndex (i x => i * x) [1, 2, 3]
[0, 2, 6]
```

[Source of `mapWithIndex`](../../stdlib/list.mdk#L598)

### `indexed`

```
indexed : List a -> List (Int, a)
indexed xs
```

Each element paired with its index, counting from `0`.

```medaka
> indexed ["a", "b", "c"]
[(0, "a"), (1, "b"), (2, "c")]
```

[Source of `indexed`](../../stdlib/list.mdk#L612)

### `mapAccum`

```
mapAccum : (s -> a -> <e> (s, b)) -> s -> List a -> <e> (s, List b)
mapAccum f s xs
```

A `map` that threads a state value from left to right.

`f` receives the state and an element, and returns the new state and the
mapped element. The result is the final state and the mapped list.

```medaka
> mapAccum (s x => (s + x, s)) 0 [1, 2, 3]
(6, [0, 1, 3])
```

[Source of `mapAccum`](../../stdlib/list.mdk#L623)

### `mapAccumRight`

```
mapAccumRight : (s -> a -> <e> (s, b)) -> s -> List a -> <e> (s, List b)
mapAccumRight f s xs
```

Like `mapAccum`, but threads the state from right to left.

The mapped list keeps the input's order.

```medaka
> mapAccumRight (s x => (s + x, s)) 0 [1, 2, 3]
(6, [5, 3, 0])
```

[Source of `mapAccumRight`](../../stdlib/list.mdk#L643)

## Positional edits

### `insertAt`

```
insertAt : Int -> a -> List a -> List a
insertAt i x _
```

The list with `x` inserted at index `i`, shifting the following elements
right.

An index at or below `0` prepends; an index at or beyond the length
appends.

```medaka
> insertAt 1 9 [1, 2, 3]
[1, 9, 2, 3]
```

[Source of `insertAt`](../../stdlib/list.mdk#L666)

### `updateAt`

```
updateAt : Int -> a -> List a -> List a
updateAt i x _
```

The list with the element at index `i` replaced by `x`.

Unchanged when `i` is out of range.

```medaka
> updateAt 1 9 [1, 2, 3]
[1, 9, 3]
```

[Source of `updateAt`](../../stdlib/list.mdk#L684)

### `adjustAt`

```
adjustAt : (a -> <e> a) -> Int -> List a -> <e> List a
adjustAt f i _
```

The list with the element at index `i` replaced by `f` applied to it.

Unchanged when `i` is out of range, and then `f` is not called.

```medaka
> adjustAt (x => x * 10) 1 [1, 2, 3]
[1, 20, 3]
```

[Source of `adjustAt`](../../stdlib/list.mdk#L701)

### `removeAt`

```
removeAt : Int -> List a -> List a
removeAt i _
```

The list without the element at index `i`.

Unchanged when `i` is out of range.

```medaka
> removeAt 1 [1, 2, 3]
[1, 3]
```

[Source of `removeAt`](../../stdlib/list.mdk#L720)

## Sublists

### `take`

```
take : Int -> List a -> List a
take n _
```

The first `n` elements, or the whole list when it has fewer.

```medaka
> take 2 [1, 2, 3, 4]
[1, 2]
```

[Source of `take`](../../stdlib/list.mdk#L737)

### `drop`

```
drop : Int -> List a -> List a
drop n xs
```

Everything after the first `n` elements.

```medaka
> drop 2 [1, 2, 3, 4]
[3, 4]
```

[Source of `drop`](../../stdlib/list.mdk#L748)

### `takeWhile`

```
takeWhile : (a -> <e> Bool) -> List a -> <e> List a
takeWhile p _
```

The longest prefix whose elements all satisfy `p`.

```medaka
> takeWhile (x => x < 3) [1, 2, 3, 1]
[1, 2]
```

[Source of `takeWhile`](../../stdlib/list.mdk#L759)

### `dropWhile`

```
dropWhile : (a -> <e> Bool) -> List a -> <e> List a
dropWhile p xs
```

The list without its longest prefix of elements satisfying `p`.

```medaka
> dropWhile (x => x < 3) [1, 2, 3, 1]
[3, 1]
```

[Source of `dropWhile`](../../stdlib/list.mdk#L777)

### `span`

```
span : (a -> <e> Bool) -> List a -> <e> (List a, List a)
span p xs
```

The longest prefix satisfying `p`, and the rest of the list.

Equivalent to `(takeWhile p xs, dropWhile p xs)` in one pass.

```medaka
> span (x => x < 3) [1, 2, 3, 1]
([1, 2], [3, 1])
```

[Source of `span`](../../stdlib/list.mdk#L797)

### `break`

```
break : (a -> <e> Bool) -> List a -> <e> (List a, List a)
break p xs
```

The prefix before the first element satisfying `p`, and the rest of the
list.

The same as `span` with the predicate negated.

```medaka
> break (x => x > 2) [1, 2, 3, 1]
([1, 2], [3, 1])
```

[Source of `break`](../../stdlib/list.mdk#L820)

### `splitAt`

```
splitAt : Int -> List a -> (List a, List a)
splitAt n xs
```

The first `n` elements, and the rest of the list.

Equivalent to `(take n xs, drop n xs)` in one pass.

```medaka
> splitAt 2 [1, 2, 3, 4]
([1, 2], [3, 4])
```

[Source of `splitAt`](../../stdlib/list.mdk#L837)

### `sliceClamped`

```
sliceClamped : Int -> Int -> List a -> List a
sliceClamped lo hi xs
```

The elements at indices `[lo, hi)`.

Indices are clamped to the list, so an out-of-range slice is shorter
rather than a panic. `xs.[lo..hi]` is the panicking form.

```medaka
> sliceClamped 1 3 [10, 20, 30, 40]
[20, 30]
```

[Source of `sliceClamped`](../../stdlib/list.mdk#L851)

### `chunks`

```
chunks : Int -> List a -> List (List a)
chunks n xs
```

The list split into consecutive groups of `n` elements.

The last group holds whatever remains, so it may be shorter. Empty when
`n <= 0`.

```medaka
> chunks 2 [1, 2, 3, 4, 5]
[[1, 2], [3, 4], [5]]
```

[Source of `chunks`](../../stdlib/list.mdk#L865)

### `takeEnd`

```
takeEnd : Int -> List a -> List a
takeEnd n xs
```

The last `n` elements, or the whole list when it has fewer.

Empty when `n <= 0`.

```medaka
> takeEnd 2 [1, 2, 3, 4]
[3, 4]
```

[Source of `takeEnd`](../../stdlib/list.mdk#L881)

### `dropEnd`

```
dropEnd : Int -> List a -> List a
dropEnd n xs
```

Everything except the last `n` elements.

Empty when `n` is at least the length, and the whole list when `n <= 0`.

```medaka
> dropEnd 2 [1, 2, 3, 4]
[1, 2]
```

[Source of `dropEnd`](../../stdlib/list.mdk#L898)

### `windows`

```
windows : Int -> List a -> List (List a)
windows n xs
```

Every run of `n` neighbouring elements, in order.

Empty when the list has fewer than `n` elements or when `n <= 0`.

```medaka
> windows 2 [1, 2, 3, 4]
[[1, 2], [2, 3], [3, 4]]
> windows 5 [1, 2, 3]
[]
```

[Source of `windows`](../../stdlib/list.mdk#L917)

### `dropWhileEnd`

```
dropWhileEnd : (a -> <e> Bool) -> List a -> <e> List a
dropWhileEnd p xs
```

The list without its longest suffix of elements satisfying `p`.

```medaka
> dropWhileEnd (x => x == 0) [1, 2, 0, 0]
[1, 2]
```

[Source of `dropWhileEnd`](../../stdlib/list.mdk#L939)

### `takeWhileEnd`

```
takeWhileEnd : (a -> <e> Bool) -> List a -> <e> List a
takeWhileEnd p xs
```

The longest suffix whose elements all satisfy `p`.

```medaka
> takeWhileEnd (x => x > 1) [1, 2, 3]
[2, 3]
```

[Source of `takeWhileEnd`](../../stdlib/list.mdk#L952)

### `split`

```
split : Eq a => List a -> List a -> List (List a)
split sep xs
```

Types: [`Eq`](core.md#eq)

The list split at every occurrence of the separator `sep`, with the
separators removed.

An empty separator yields the whole list as the only piece. This is the
list form of `string.split`; `splitAt` is the positional split.

```medaka
> split [0] [1, 0, 2, 0, 3]
[[1], [2], [3]]
> split [0] [0, 1]
[[], [1]]
```

[Source of `split`](../../stdlib/list.mdk#L971)

## Sublist predicates

### `startsWith`

```
startsWith : Eq a => List a -> List a -> Bool
startsWith _prefix _
```

Types: [`Eq`](core.md#eq)

Whether the second list begins with the first.

Every list begins with the empty list. `elem` is the test for a single
element.

```medaka
> startsWith [1, 2] [1, 2, 3]
True
> startsWith [2, 3] [1, 2, 3]
False
```

[Source of `startsWith`](../../stdlib/list.mdk#L1008)

### `endsWith`

```
endsWith : Eq a => List a -> List a -> Bool
endsWith suffix xs
```

Types: [`Eq`](core.md#eq)

Whether the list ends with `suffix`.

```medaka
> endsWith [2, 3] [1, 2, 3]
True
> endsWith [1, 2] [1, 2, 3]
False
```

[Source of `endsWith`](../../stdlib/list.mdk#L1023)

### `stripPrefix`

```
stripPrefix : Eq a => List a -> List a -> Option (List a)
stripPrefix _prefix xs
```

Types: [`Eq`](core.md#eq), [`Option`](core.md#option)

The second list after the first is removed from its front, or `None` when
it does not begin with the first.

Every list begins with the empty list, so an empty prefix returns the list
unchanged. `string.stripPrefix` is the string form.

```medaka
> stripPrefix [1, 2] [1, 2, 3]
Some [3]
> stripPrefix [2] [1, 2, 3]
None
```

[Source of `stripPrefix`](../../stdlib/list.mdk#L1037)

### `stripSuffix`

```
stripSuffix : Eq a => List a -> List a -> Option (List a)
stripSuffix suffix xs
```

Types: [`Eq`](core.md#eq), [`Option`](core.md#option)

The list after `suffix` is removed from its end, or `None` when it does
not end with `suffix`.

An empty `suffix` returns the list unchanged.

```medaka
> stripSuffix [2, 3] [1, 2, 3]
Some [1]
> stripSuffix [2] [1, 2, 3]
None
```

[Source of `stripSuffix`](../../stdlib/list.mdk#L1059)

### `containsSub`

```
containsSub : Eq a => List a -> List a -> Bool
containsSub sub xs
```

Types: [`Eq`](core.md#eq)

Whether `sub` occurs as a contiguous run anywhere in the list.

The scan costs `O(n * m)`. For text, `string.contains` is faster.

```medaka
> containsSub [2, 3] [1, 2, 3, 4]
True
> containsSub [2, 4] [1, 2, 3, 4]
False
```

[Source of `containsSub`](../../stdlib/list.mdk#L1076)

## Sorting

### `sortBy`

```
sortBy : (a -> a -> <e> Ordering) -> List a -> <e> List a
sortBy cmp xs
```

Types: [`Ordering`](core.md#ordering)

The list sorted by `cmp`.

The sort is stable: elements that compare equal keep their original
order. It costs `O(n log n)`.

```medaka
> sortBy (x y => compare y x) [3, 1, 2]
[3, 2, 1]
```

[Source of `sortBy`](../../stdlib/list.mdk#L1095)

### `sort`

```
sort : Ord a => List a -> List a
sort xs
```

Types: [`Ord`](core.md#ord)

The list sorted in ascending order.

The sort is stable.

```medaka
> sort [3, 1, 2, 1]
[1, 1, 2, 3]
```

[Source of `sort`](../../stdlib/list.mdk#L1314)

### `isSortedBy`

```
isSortedBy : (a -> a -> <e> Bool) -> List a -> <e> Bool
isSortedBy rel _
```

Whether every element is related to the next by `rel`.

`True` for an empty or one-element list. The relation is a `Bool`, not an
`Ordering`, so strictly ascending is `isSortedBy (<)`. An effectful `rel` is
called on adjacent pairs from left to right and not again after the first
`False`.

```medaka
> isSortedBy (<) [1, 2, 2]
False
> isSortedBy (>=) [3, 2, 2, 1]
True
```

[Source of `isSortedBy`](../../stdlib/list.mdk#L1329)

### `isSorted`

```
isSorted : Ord a => List a -> Bool
isSorted xs
```

Types: [`Ord`](core.md#ord)

Whether each element is less than or equal to the next.

Equal neighbours are allowed. `True` for an empty or one-element list.

```medaka
> isSorted [1, 2, 2, 3]
True
> isSorted [2, 1]
False
```

[Source of `isSorted`](../../stdlib/list.mdk#L1369)

### `Down`

```
data Down a
  = Down a
```

A value ordered in reverse.

Comparing two `Down` values compares the wrapped values the other way
round, so `Down 1 > Down 2`. Use it in a sort key to sort descending.

```medaka
> Down 1 > Down 2
True
> sort [Down 1, Down 3, Down 2]
[Down 3, Down 2, Down 1]
```

Instances: `Eq`, `Debug`, `Ord`

[Source of `Down`](../../stdlib/list.mdk#L1385)

### `sortOn`

```
sortOn : Ord b => (a -> <e> b) -> List a -> <e> List a
sortOn key xs
```

Types: [`Ord`](core.md#ord)

The list sorted in ascending order of `key`.

`key` is computed once per element, so it may be expensive. The sort is
stable. Wrap a key in `Down` to sort that part descending.

```medaka
> sortOn (x => Down x) [1, 3, 2]
[3, 2, 1]
> sortOn (r => (Down (snd r), fst r)) [("b", 1), ("a", 2), ("c", 2)]
[("a", 2), ("c", 2), ("b", 1)]
```

[Source of `sortOn`](../../stdlib/list.mdk#L1399)

### `unique`

```
unique : Ord a => List a -> List a
unique xs
```

Types: [`Ord`](core.md#ord)

The list with duplicate elements removed.

The first occurrence of each element is kept, in its original position.
It costs `O(n log n)`. An element type without `Ord` takes `uniqueBy (==)`.

```medaka
> unique [3, 1, 3, 2, 1]
[3, 1, 2]
```

[Source of `unique`](../../stdlib/list.mdk#L1412)

### `uniqueOn`

```
uniqueOn : Ord k => (a -> <e> k) -> List a -> <e> List a
uniqueOn key xs
```

Types: [`Ord`](core.md#ord)

The list with one element kept for each `key`: the first that has it.

The kept elements stay in their original order. It costs `O(n log n)`, and
`key` is computed once per element.

```medaka
> uniqueOn (word => stringLength word) ["a", "bb", "c", "dd", "eee"]
["a", "bb", "eee"]
```

[Source of `uniqueOn`](../../stdlib/list.mdk#L1428)

### `uniqueBy`

```
uniqueBy : (a -> a -> <e> Bool) -> List a -> <e> List a
uniqueBy same xs
```

The list with duplicates removed, where `same` decides which elements
are duplicates.

The first occurrence is kept. It costs `O(n^2)`; `unique` and `uniqueOn`
cost `O(n log n)` when the elements, or a key of them, have an order.

```medaka
> uniqueBy (x y => x % 3 == y % 3) [1, 4, 2, 5, 3]
[1, 2, 3]
```

[Source of `uniqueBy`](../../stdlib/list.mdk#L1460)

### `deleteBy`

```
deleteBy : (a -> a -> <e> Bool) -> a -> List a -> <e> List a
deleteBy same x xs
```

The list without the first element that `same` matches against `x`.

Unchanged when nothing matches.

```medaka
> deleteBy (x y => x == y) 2 [1, 2, 3, 2]
[1, 3, 2]
```

[Source of `deleteBy`](../../stdlib/list.mdk#L1475)

### `delete`

```
delete : Eq a => a -> List a -> List a
delete x xs
```

Types: [`Eq`](core.md#eq)

The list without the first occurrence of `x`.

Unchanged when `x` is absent. `filter (/= x)` removes every occurrence.

```medaka
> delete 2 [1, 2, 3, 2]
[1, 3, 2]
```

[Source of `delete`](../../stdlib/list.mdk#L1490)

## Grouping

### `groupBy`

```
groupBy : (a -> a -> <e> Bool) -> List a -> <e> List (List a)
groupBy same _
```

The list split into runs of adjacent elements that `same` considers
equivalent.

To collect the elements that share a key, wherever they are in the list, use
[`map.groupOn`](map.md#groupon).

```medaka
> groupBy (x y => x == y) [1, 1, 2, 3, 3, 3]
[[1, 1], [2], [3, 3, 3]]
```

[Source of `groupBy`](../../stdlib/list.mdk#L1512)

### `group`

```
group : Eq a => List a -> List (List a)
group xs
```

Types: [`Eq`](core.md#eq)

The list split into runs of adjacent equal elements.

```medaka
> group [1, 1, 2, 3, 3]
[[1, 1], [2], [3, 3]]
```

[Source of `group`](../../stdlib/list.mdk#L1523)

### `partition`

```
partition : (a -> <e> Bool) -> List a -> <e> (List a, List a)
partition p xs
```

The elements satisfying `p`, and the elements that do not.

Both parts keep the input's order.

```medaka
> partition (x => x > 2) [1, 2, 3, 4]
([3, 4], [1, 2])
```

[Source of `partition`](../../stdlib/list.mdk#L1533)

### `somes`

```
somes : List (Option a) -> List a
```

Types: [`Option`](core.md#option)

The values inside the `Some`s, with the `None`s dropped.

```medaka
> somes [Some 1, None, Some 3]
[1, 3]
```

[Source of `somes`](../../stdlib/list.mdk#L1551)

### `oks`

```
oks : List (Result e a) -> List a
```

Types: [`Result`](core.md#result)

The values inside the `Ok`s, with the `Err`s dropped.

```medaka
> oks [Ok 1, Err "boom", Ok 3]
[1, 3]
```

[Source of `oks`](../../stdlib/list.mdk#L1564)

### `errs`

```
errs : List (Result e a) -> List e
```

Types: [`Result`](core.md#result)

The values inside the `Err`s, with the `Ok`s dropped.

```medaka
> errs [Ok 1, Err "boom", Ok 3]
["boom"]
```

[Source of `errs`](../../stdlib/list.mdk#L1574)

### `partitionResults`

```
partitionResults : List (Result e a) -> (List e, List a)
partitionResults rs
```

Types: [`Result`](core.md#result)

The `Err` values and the `Ok` values, as two lists.

```medaka
> partitionResults [Ok 1, Err "boom", Ok 3]
(["boom"], [1, 3])
```

[Source of `partitionResults`](../../stdlib/list.mdk#L1584)

### `tally`

```
tally : Eq a => List a -> List (a, Int)
tally xs
```

Types: [`Eq`](core.md#eq)

Each distinct element paired with the number of times it occurs.

Elements appear in the order they were first seen. Needs only `Eq`, so it
suits few distinct elements; for many, count into a `map.Map` or
`hash_map.HashMap`.

```medaka
> tally [1, 2, 1, 3, 1, 2]
[(1, 3), (2, 2), (3, 1)]
```

[Source of `tally`](../../stdlib/list.mdk#L1603)

## Zipping

### `zip`

```
zip : List a -> List b -> List (a, b)
```

The elements of two lists paired up by position.

The result is as long as the shorter input. Extra elements of the longer
one are dropped; `zipExact` refuses lists of different lengths instead.

```medaka
> zip [1, 2, 3] [10, 20]
[(1, 10), (2, 20)]
```

[Source of `zip`](../../stdlib/list.mdk#L1623)

### `zipLongest`

```
zipLongest : a -> b -> List a -> List b -> List (a, b)
zipLongest a b xs ys
```

The elements of two lists paired up by position, as long as the longer
list.

Where one list runs out, `a` stands in for its missing elements if it is the
first list, and `b` if it is the second.

```medaka
> zipLongest 0 "-" [1, 2, 3] ["a"]
[(1, "a"), (2, "-"), (3, "-")]
> zipLongest 0 "-" [1] ["a", "b"]
[(1, "a"), (0, "b")]
```

[Source of `zipLongest`](../../stdlib/list.mdk#L1642)

### `zip3`

```
zip3 : List a -> List b -> List c -> List (a, b, c)
```

The elements of three lists grouped into triples by position.

The result is as long as the shortest input.

```medaka
> zip3 [1, 2] [3, 4] [5, 6]
[(1, 3, 5), (2, 4, 6)]
```

[Source of `zip3`](../../stdlib/list.mdk#L1659)

### `zipWith`

```
zipWith : (a -> b -> <e> c) -> List a -> List b -> <e> List c
zipWith f _ _
```

The elements of two lists combined by position with `f`.

The result is as long as the shorter input; `zipWithExact` refuses lists
of different lengths instead. `zip` is `zipWith` with a pairing function.

```medaka
> zipWith (x y => x + y) [1, 2, 3] [10, 20, 30]
[11, 22, 33]
```

[Source of `zipWith`](../../stdlib/list.mdk#L1676)

### `zipExact`

```
zipExact : List a -> List b -> Option (List (a, b))
zipExact xs ys
```

Types: [`Option`](core.md#option)

The elements of two lists paired up by position, or `None` when their
lengths differ.

```medaka
> zipExact [1, 2] ["a", "b"]
Some [(1, "a"), (2, "b")]
> zipExact [1, 2, 3] ["a", "b"]
None
```

[Source of `zipExact`](../../stdlib/list.mdk#L1692)

### `zipWithExact`

```
zipWithExact : (a -> b -> <e> c) -> List a -> List b -> <e> Option (List c)
zipWithExact f xs ys
```

Types: [`Option`](core.md#option)

The elements of two lists combined by position with `f`, or `None` when
their lengths differ.

The lengths are compared first, so `f` is not called on lists of
different lengths.

```medaka
> zipWithExact (x y => x + y) [1, 2] [10, 20]
Some [11, 22]
> zipWithExact (x y => x + y) [1] [10, 20]
None
```

[Source of `zipWithExact`](../../stdlib/list.mdk#L1706)

### `zip4`

```
zip4 : List a -> List b -> List c -> List d -> List (a, b, c, d)
```

The elements of four lists grouped into 4-tuples by position.

The result is as long as the shortest input.

```medaka
> zip4 [1, 2] [3, 4] [5, 6] [7, 8]
[(1, 3, 5, 7), (2, 4, 6, 8)]
```

[Source of `zip4`](../../stdlib/list.mdk#L1717)

### `zipWith3`

```
zipWith3 : (a -> b -> c -> <e> d) -> List a -> List b -> List c -> <e> List d
zipWith3 f _ _ _
```

The elements of three lists combined by position with `f`.

The result is as long as the shortest input.

```medaka
> zipWith3 (x y z => x + y + z) [1, 2] [10, 20] [100, 200]
[111, 222]
```

[Source of `zipWith3`](../../stdlib/list.mdk#L1734)

### `unzip`

```
unzip : List (a, b) -> (List a, List b)
```

A list of pairs separated into a pair of lists. The inverse of `zip`.

```medaka
> unzip [(1, 2), (3, 4)]
([1, 3], [2, 4])
```

[Source of `unzip`](../../stdlib/list.mdk#L1748)

### `unzip3`

```
unzip3 : List (a, b, c) -> (List a, List b, List c)
```

A list of triples separated into three lists. The inverse of `zip3`.

```medaka
> unzip3 [(1, 2, 3), (4, 5, 6)]
([1, 4], [2, 5], [3, 6])
```

[Source of `unzip3`](../../stdlib/list.mdk#L1760)

## Re-exports

### `Filterable`

```
interface Filterable f
  filterMap : (a -> <e> Option b) -> f a -> <e> f b
  filter : (a -> <e> Bool) -> f a -> <e> f a  -- has a default
```

Types: [`Option`](core.md#option)

The prelude's own, exported here as well so that `List.filter` and
`List.filterMap` can be written after `import list`.

Implemented by: `Array`, `List`, [`Map`](map.md#map-1)

[Source of `Filterable`](../../stdlib/list.mdk#L22)

### `filter`

```
filter : Filterable f => (a -> <e> Bool) -> f a -> <e> f a
```

Types: [`Filterable`](#filterable)

The prelude's own, exported here as well so that `List.filter` and
`List.filterMap` can be written after `import list`.

[Source of `filter`](../../stdlib/list.mdk#L22)

### `filterMap`

```
filterMap : Filterable f => (a -> <e> Option b) -> f a -> <e> f b
```

Types: [`Filterable`](#filterable), [`Option`](core.md#option)

The prelude's own, exported here as well so that `List.filter` and
`List.filterMap` can be written after `import list`.

[Source of `filterMap`](../../stdlib/list.mdk#L22)

## Instances

- `List`: `Eq`, `Semigroup`, `Monoid`, [`Ord`](#ord-list-a), `Debug`, `Display`, `Hashable`, `Mappable`, `Applicative`, `Thenable`, `Alternative`, [`Index`](#index-list-a-int-a), [`Slice`](#slice-list-a), `Foldable`, `Traversable`, [`Filterable`](#filterable-list), [`Arbitrary`](#arbitrary-list-a)

### `Ord (List a)`

```
impl Ord (List a) requires Ord a
```

Types: [`Ord`](core.md#ord)

Lists compare lexicographically: element by element, with a proper
prefix sorting before any list that extends it (`[1] < [1, 2]`,
`[] < [0]`).

[Source of `Ord (List a)`](../../stdlib/core.mdk#L311)

### `Index (List a) Int a`

```
impl Index (List a) Int a
```

Types: [`Index`](core.md#index)

`xs[i]` walks the list to position `i`, so it costs `O(i)`.

Panics with an index error when `i` is out of range; `list.get` is the
`Option`-returning form. Lists are immutable, so there is no `IndexMut`
instance.

[Source of `Index (List a) Int a`](../../stdlib/core.mdk#L1661)

### `Slice (List a)`

```
impl Slice (List a)
```

Types: [`Slice`](core.md#slice)

The sublist over `[lo, hi)`, in `O(hi)`.

Panics with a slice error when the range runs outside the list;
`list.sliceClamped` clamps instead.

```medaka
> slice [10, 20, 30, 40] 1 3
[20, 30]
```

[Source of `Slice (List a)`](../../stdlib/core.mdk#L1735)

### `Filterable List`

```
impl Filterable List
```

Types: [`Filterable`](#filterable)

`filter` and `filterMap` on lists.

```medaka
> filter (x => x > 2) [1, 2, 3, 4]
[3, 4]
```

[Source of `Filterable List`](../../stdlib/core.mdk#L2036)

### `Arbitrary (List a)`

```
impl Arbitrary (List a) requires Arbitrary a
```

Types: [`Arbitrary`](core.md#arbitrary)

A random list of up to ten elements drawn from the element's instance.

[Source of `Arbitrary (List a)`](../../stdlib/core.mdk#L2432)

