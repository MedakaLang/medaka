# map

An immutable map from keys to values, ordered by key.

Import it in either form:

```
import map                -- Map.insert
import map.{Map, insert}  -- insert
```

`Map k v` is a balanced binary search tree. Lookup, insertion, and
deletion cost `O(log n)`, and `size` is `O(1)`. Every operation returns a
new map and leaves the original unchanged; the two share whatever
structure they have in common, so keeping old versions is cheap.

Keys are ordered by their `Ord` instance, and `keys`, `values`, `entries`,
and the folds visit entries in ascending key order (`foldRight` combines
from the largest key down). The literal `Map { k => v }` builds a map in a
file that imports the type, as `import map.{Map}` does; the empty map is
`Map.empty`. For keys that are `Hashable` but not `Ord`, or when order does
not matter, see `hash_map`.

The guide introduces
[maps and sets](../guide/06-working-with-data.md#map-and-set).

## `Map`

```
data Map k v  -- abstract: the constructors are not exported
```

An immutable map from keys to values, ordered by key.

The type is abstract: a map is made by `empty`, `singleton`, `fromList` or
a `Map { k => v }` literal, and read and changed through this module's
functions, which keep the tree balanced.

Instances: [`Index`](#index-map-k-v-k-v), [`Mappable`](#mappable-map-k), [`Filterable`](#filterable-map-k), [`Foldable`](#foldable-map-k), [`Eq`](#eq-map-k-v), [`Ord`](#ord-map-k-v), [`Hashable`](#hashable-map-k-v), [`Debug`](#debug-map-k-v), [`Display`](#display-map-k-v), [`Semigroup`](#semigroup-map-k-v), [`FromEntries`](#fromentries-map-k-v-k-v), [`Monoid`](#monoid-map-k-v)

[Source of `Map`](../../stdlib/map.mdk#L59)

## Construction

### `empty`

```
empty : Map k v
```

The map with no entries.

It needs no `Ord k`, where the prelude's `empty` at this type does.

```medaka
> entries (insert 1 "a" empty)
[(1, "a")]
```

[Source of `empty`](../../stdlib/map.mdk#L146)

### `singleton`

```
singleton : k -> v -> Map k v
singleton k v
```

A map with one entry.

```medaka
> size (singleton 1 "a")
1
```

[Source of `singleton`](../../stdlib/map.mdk#L154)

### `fromList`

```
fromList : Ord k => List (k, v) -> Map k v
fromList xs
```

Types: [`Ord`](core.md#ord)

A map holding the pairs of an association list.

When a key appears more than once, the later pair wins. The
`Map { k => v, ... }` literal is the same operation.

```medaka
> keys (fromList [(3, 0), (1, 0), (2, 0)])
[1, 2, 3]
> getOr 0 1 (fromList [(1, 10), (1, 20)])
20
> size (fromList [(0.0 / 0.0, 1), (1.0, 2), (0.0 / 0.0, 3)])
2
```

[Source of `fromList`](../../stdlib/map.mdk#L169)

### `fromListWith`

```
fromListWith : Ord k => (v -> v -> <e> v) -> List (k, v) -> <e> Map k v
fromListWith f xs
```

Types: [`Ord`](core.md#ord)

A map holding the pairs of an association list, combining the values of a
repeated key.

When a key appears more than once, the pairs are combined from the first to
the last, each step storing `f new old` as `insertWith` does.

```medaka
> toList (fromListWith (n o => n + o) [(1, 10), (2, 20), (1, 5)])
[15, 20]
> toList (fromListWith (n o => n ++ o) [("a", "x"), ("a", "y")])
["yx"]
```

[Source of `fromListWith`](../../stdlib/map.mdk#L185)

## Query

### `size`

```
size : Map k v -> Int
```

The number of entries, in `O(1)`.

```medaka
> size (fromList [(1, 10), (2, 20), (1, 30)])
2
```

[Source of `size`](../../stdlib/map.mdk#L386)

### `isEmpty`

```
isEmpty : Map k v -> Bool
```

Whether the map has no entries.

```medaka
> isEmpty (empty : Map Int Int)
True
```

[Source of `isEmpty`](../../stdlib/map.mdk#L395)

### `get`

```
get : Ord k => k -> Map k v -> Option v
get _k _
```

Types: [`Ord`](core.md#ord), [`Option`](core.md#option)

The value at `k`, or `None` when the key is absent.

```medaka
> get 2 (fromList [(1, 10), (2, 20)])
Some 20
> get 9 (fromList [(1, 10), (2, 20)])
None
```

[Source of `get`](../../stdlib/map.mdk#L406)

### `has`

```
has : Ord k => k -> Map k v -> Bool
has _k _
```

Types: [`Ord`](core.md#ord)

Whether `k` is present.

```medaka
> has 2 (fromList [(1, 10), (2, 20)])
True
> has 9 (fromList [(1, 10), (2, 20)])
False
```

[Source of `has`](../../stdlib/map.mdk#L430)

### `getOr`

```
getOr : Ord k => v -> k -> Map k v -> v
getOr d k m
```

Types: [`Ord`](core.md#ord)

The value at `k`, or `d` when the key is absent.

```medaka
> getOr 0 2 (fromList [(1, 10), (2, 20)])
20
> getOr 0 9 (fromList [(1, 10), (2, 20)])
0
```

[Source of `getOr`](../../stdlib/map.mdk#L444)

## Insertion

### `insert`

```
insert : Ord k => k -> v -> Map k v -> Map k v
insert k v _
```

Types: [`Ord`](core.md#ord)

The map with `v` stored at `k`, replacing any existing value.

```medaka
> getOr 0 2 (insert 2 99 (fromList [(1, 10), (2, 20)]))
99
```

[Source of `insert`](../../stdlib/map.mdk#L460)

### `insertWith`

```
insertWith : Ord k => (v -> v -> <e> v) -> k -> v -> Map k v -> <e> Map k v
insertWith _f k v _
```

Types: [`Ord`](core.md#ord)

The map with `v` stored at `k`, combining with an existing value.

When `k` is already present, the stored value becomes `f v old`. When it
is absent, `v` is stored as it is.

```medaka
> getOr 0 1 (insertWith (n o => n + o) 1 5 (fromList [(1, 10)]))
15
```

[Source of `insertWith`](../../stdlib/map.mdk#L477)

### `adjust`

```
adjust : Ord k => (v -> <e> v) -> k -> Map k v -> <e> Map k v
adjust f k m
```

Types: [`Ord`](core.md#ord)

The map with the function applied to the value at `k`.

Unchanged when `k` is absent.

```medaka
> getOr 0 1 (adjust (n => n * 10) 1 (fromList [(1, 5), (2, 6)]))
50
```

[Source of `adjust`](../../stdlib/map.mdk#L493)

### `alter`

```
alter : Ord k => (Option v -> <e> Option v) -> k -> Map k v -> <e> Map k v
alter f k m
```

Types: [`Ord`](core.md#ord), [`Option`](core.md#option)

The map with the value at `k` inserted, changed or removed by `f`.

`f` receives `Some old` when `k` is present and `None` when it is absent. A
result of `Some v` stores `v` at `k` and a result of `None` leaves `k` out.

```medaka
> entries (alter (_ => Some 0) 3 (fromList [(1, 10)]))
[(1, 10), (3, 0)]
> entries (alter (o => map (n => n + 1) o) 1 (fromList [(1, 10)]))
[(1, 11)]
> entries (alter (_ => None) 1 (fromList [(1, 10), (2, 20)]))
[(2, 20)]
```

[Source of `alter`](../../stdlib/map.mdk#L514)

## Deletion

### `delete`

```
delete : Ord k => k -> Map k v -> Map k v
delete _k _
```

Types: [`Ord`](core.md#ord)

The map without the entry at `k`.

Unchanged when `k` is absent.

```medaka
> has 2 (delete 2 (fromList [(1, 10), (2, 20)]))
False
```

[Source of `delete`](../../stdlib/map.mdk#L536)

## Minimum and maximum

### `minView`

```
minView : Map k v -> Option (k, v, Map k v)
minView m
```

Types: [`Option`](core.md#option)

The smallest entry and the map without it, or `None` when the map is
empty.

```medaka
> minView (fromList [(2, "b"), (1, "a")])
Some (1, "a", fromList [(2, "b")])
```

[Source of `minView`](../../stdlib/map.mdk#L577)

### `maxView`

```
maxView : Map k v -> Option (k, v, Map k v)
maxView m
```

Types: [`Option`](core.md#option)

The largest entry and the map without it, or `None` when the map is
empty.

```medaka
> maxView (fromList [(2, "b"), (1, "a")])
Some (2, "b", fromList [(1, "a")])
```

[Source of `maxView`](../../stdlib/map.mdk#L591)

### `getMin`

```
getMin : Map k v -> Option (k, v)
```

Types: [`Option`](core.md#option)

The entry with the smallest key, or `None` when the map is empty.

```medaka
> getMin (fromList [(3, 0), (1, 0), (2, 0)])
Some (1, 0)
```

[Source of `getMin`](../../stdlib/map.mdk#L604)

### `getMax`

```
getMax : Map k v -> Option (k, v)
```

Types: [`Option`](core.md#option)

The entry with the largest key, or `None` when the map is empty.

```medaka
> getMax (fromList [(3, 0), (1, 0), (2, 0)])
Some (3, 0)
```

[Source of `getMax`](../../stdlib/map.mdk#L614)

### `deleteMin`

```
deleteMin : Map k v -> Map k v
```

The map without its smallest entry.

Unchanged when the map is empty.

```medaka
> keys (deleteMin (fromList [(3, 0), (1, 0), (2, 0)]))
[2, 3]
```

[Source of `deleteMin`](../../stdlib/map.mdk#L626)

### `deleteMax`

```
deleteMax : Map k v -> Map k v
```

The map without its largest entry.

Unchanged when the map is empty.

```medaka
> keys (deleteMax (fromList [(3, 0), (1, 0), (2, 0)]))
[1, 2]
```

[Source of `deleteMax`](../../stdlib/map.mdk#L638)

## Folds and traversal

### `foldRightWithKey`

```
foldRightWithKey : (k -> v -> b -> <e> b) -> b -> Map k v -> <e> b
foldRightWithKey _f z _
```

A right fold over the entries in ascending key order.

```medaka
> foldRightWithKey (k v acc => k :: acc) [] (fromList [(2, 0), (1, 0)])
[1, 2]
```

[Source of `foldRightWithKey`](../../stdlib/map.mdk#L650)

### `foldWithKey`

```
foldWithKey : (b -> k -> v -> <e> b) -> b -> Map k v -> <e> b
foldWithKey _f z _
```

A left fold over the entries in ascending key order.

```medaka
> foldWithKey (acc k v => acc + v) 0 (fromList [(1, 10), (2, 20)])
30
```

[Source of `foldWithKey`](../../stdlib/map.mdk#L660)

### `entries`

```
entries : Map k v -> List (k, v)
entries m
```

The entries as pairs, in ascending key order.

```medaka
> entries (fromList [(2, 20), (1, 10), (3, 30)])
[(1, 10), (2, 20), (3, 30)]
```

[Source of `entries`](../../stdlib/map.mdk#L669)

### `entriesFrom`

```
entriesFrom : Ord k => Option k -> Option Int -> Map k v -> List (k, v)
entriesFrom start limit m
```

Types: [`Ord`](core.md#ord), [`Option`](core.md#option)

The entries from `start` upwards in ascending key order, at most `limit`
of them.

A `start` of `None` begins at the smallest key and a `limit` of `None` reads
to the end, so `entriesFrom None None` is `entries`. The start key is
inclusive and need not be present: the read begins at the next key above it.
A `limit` of zero or less reads nothing.

The read descends to `start` and stops as soon as the limit is met, without
visiting the entries on either side of what it returns, so a page of a large
map costs the page: `O(log n + limit)`, against the `O(n)` of taking a prefix
of `entries`.

```medaka
> entriesFrom (Some "b") (Some 2) (fromList [("a", 1), ("b", 2), ("c", 3), ("d", 4)])
[("b", 2), ("c", 3)]
> entriesFrom (Some "b") (Some 0) (fromList [("a", 1), ("b", 2)])
[]
> entriesFrom (Some "z") None (fromList [("a", 1), ("b", 2)])
[]
> entriesFrom None None (fromList [("b", 2), ("a", 1)])
[("a", 1), ("b", 2)]
```

[Source of `entriesFrom`](../../stdlib/map.mdk#L698)

### `toSeq`

```
toSeq : Map k v -> Seq (k, v)
toSeq m
```

Types: [`Seq`](seq.md#seq-1)

The entries in ascending key order, produced on demand.

```medaka
> toList (toSeq (fromList [(2, "b"), (1, "a")]))
[(1, "a"), (2, "b")]
```

[Source of `toSeq`](../../stdlib/map.mdk#L730)

### `toSeqFrom`

```
toSeqFrom : Ord k => k -> Map k v -> Seq (k, v)
toSeqFrom from m
```

Types: [`Ord`](core.md#ord), [`Seq`](seq.md#seq-1)

The entries whose key is at least `from`, in ascending key order.

```medaka
> toList (toSeqFrom 2 (fromList [(1, "a"), (2, "b"), (3, "c")]))
[(2, "b"), (3, "c")]
```

[Source of `toSeqFrom`](../../stdlib/map.mdk#L738)

### `keys`

```
keys : Map k v -> List k
keys m
```

The keys, in ascending order.

```medaka
> keys (fromList [(2, 0), (3, 0), (1, 0)])
[1, 2, 3]
```

[Source of `keys`](../../stdlib/map.mdk#L793)

### `values`

```
values : Map k v -> List v
values m
```

The values, in ascending order of their keys.

```medaka
> values (fromList [(2, 20), (1, 10), (3, 30)])
[10, 20, 30]
```

[Source of `values`](../../stdlib/map.mdk#L805)

### `mapWithKey`

```
mapWithKey : (k -> v -> <e> w) -> Map k v -> <e> Map k w
mapWithKey _f _
```

The map with the function applied to every value, where the function also
receives the key. The function runs once per entry, in ascending key order.

`map` is the form whose function sees only the value.

```medaka
> values (mapWithKey (k v => k + v) (fromList [(1, 10), (2, 20)]))
[11, 22]
```

[Source of `mapWithKey`](../../stdlib/map.mdk#L820)

### `mapKeys`

```
mapKeys : Ord j => (k -> <e> j) -> Map k v -> <e> Map j v
mapKeys f m
```

Types: [`Ord`](core.md#ord)

The map with the function applied to every key.

When two keys map to the same new key, the entry of the greater original key
stays. The function runs once per entry, in ascending key order.

```medaka
> entries (mapKeys (k => k * 10) (fromList [(1, "a"), (2, "b")]))
[(10, "a"), (20, "b")]
> entries (mapKeys (k => k / 10) (fromList [(11, "a"), (12, "b"), (25, "c")]))
[(1, "b"), (2, "c")]
```

[Source of `mapKeys`](../../stdlib/map.mdk#L842)

### `split`

```
split : Ord k => k -> Map k v -> (Map k v, Option v, Map k v)
split _k _
```

Types: [`Ord`](core.md#ord), [`Option`](core.md#option)

The entries below `k`, the value at `k`, and the entries above `k`.

The middle part is `None` when `k` is absent.

```medaka
> split 2 (fromList [(1, "a"), (2, "b"), (3, "c")])
(fromList [(1, "a")], Some "b", fromList [(3, "c")])
> split 5 (fromList [(1, "a"), (3, "c")])
(fromList [(1, "a"), (3, "c")], None, fromList [])
```

[Source of `split`](../../stdlib/map.mdk#L926)

## Filtering

### `filterWithKey`

```
filterWithKey : Ord k => (k -> v -> <e> Bool) -> Map k v -> <e> Map k v
filterWithKey _p _
```

Types: [`Ord`](core.md#ord)

The entries whose key and value satisfy the predicate. The predicate runs
once per entry, in ascending key order.

`filter` is the form whose predicate sees only the value.

```medaka
> keys (filterWithKey (k v => v > 15) (fromList [(1, 10), (2, 20), (3, 30)]))
[2, 3]
```

[Source of `filterWithKey`](../../stdlib/map.mdk#L947)

### `partition`

```
partition : Ord k => (v -> <e> Bool) -> Map k v -> <e> (Map k v, Map k v)
partition p m
```

Types: [`Ord`](core.md#ord)

The entries whose value satisfies the predicate, and the entries that do
not, as `(accepted, rejected)`. The predicate runs once per entry, in
ascending key order.

```medaka
> partition (v => v > 15) (fromList [(1, 10), (2, 20), (3, 30)])
(fromList [(2, 20), (3, 30)], fromList [(1, 10)])
```

[Source of `partition`](../../stdlib/map.mdk#L963)

### `partitionWithKey`

```
partitionWithKey : Ord k => (k -> v -> <e> Bool) -> Map k v -> <e> (Map k v, Map k v)
partitionWithKey _p _
```

Types: [`Ord`](core.md#ord)

The entries whose key and value satisfy the predicate, and the entries that
do not, as `(accepted, rejected)`. The predicate runs once per entry, in
ascending key order.

`partition` is the form whose predicate sees only the value.

```medaka
> partitionWithKey (k _ => k > 1) (fromList [(1, "a"), (2, "b"), (3, "c")])
(fromList [(2, "b"), (3, "c")], fromList [(1, "a")])
```

[Source of `partitionWithKey`](../../stdlib/map.mdk#L975)

### `restrictKeys`

```
restrictKeys : (Foldable t, Ord k) => t k -> Map k v -> Map k v
restrictKeys keys m
```

Types: [`Foldable`](core.md#foldable), [`Ord`](core.md#ord)

The entries whose key is among `keys`.

`keys` is any container of keys: a list, a set, an array. A key with no
entry is passed over.

```medaka
> entries (restrictKeys [1, 3, 9] (fromList [(1, "a"), (2, "b"), (3, "c")]))
[(1, "a"), (3, "c")]
```

[Source of `restrictKeys`](../../stdlib/map.mdk#L998)

### `withoutKeys`

```
withoutKeys : (Foldable t, Ord k) => t k -> Map k v -> Map k v
withoutKeys keys m
```

Types: [`Foldable`](core.md#foldable), [`Ord`](core.md#ord)

The entries whose key is not among `keys`.

`keys` is any container of keys: a list, a set, an array.

```medaka
> entries (withoutKeys [1, 3, 9] (fromList [(1, "a"), (2, "b"), (3, "c")]))
[(2, "b")]
```

[Source of `withoutKeys`](../../stdlib/map.mdk#L1012)

## Neighbours

### `getBelow`

```
getBelow : Ord k => k -> Map k v -> Option (k, v)
getBelow k m
```

Types: [`Ord`](core.md#ord), [`Option`](core.md#option)

The entry with the greatest key below `k`, or `None` when there is none.

`k` itself does not count.

```medaka
> getBelow 3 (fromList [(1, "a"), (3, "c"), (5, "e")])
Some (1, "a")
> getBelow 1 (fromList [(1, "a"), (3, "c")])
None
```

[Source of `getBelow`](../../stdlib/map.mdk#L1026)

### `getAtMost`

```
getAtMost : Ord k => k -> Map k v -> Option (k, v)
getAtMost k m
```

Types: [`Ord`](core.md#ord), [`Option`](core.md#option)

The entry with the greatest key at or below `k`, or `None` when there is
none.

```medaka
> getAtMost 3 (fromList [(1, "a"), (3, "c"), (5, "e")])
Some (3, "c")
> getAtMost 4 (fromList [(1, "a"), (3, "c"), (5, "e")])
Some (3, "c")
```

[Source of `getAtMost`](../../stdlib/map.mdk#L1042)

### `getAtLeast`

```
getAtLeast : Ord k => k -> Map k v -> Option (k, v)
getAtLeast k m
```

Types: [`Ord`](core.md#ord), [`Option`](core.md#option)

The entry with the least key at or above `k`, or `None` when there is
none.

```medaka
> getAtLeast 3 (fromList [(1, "a"), (3, "c"), (5, "e")])
Some (3, "c")
> getAtLeast 4 (fromList [(1, "a"), (3, "c"), (5, "e")])
Some (5, "e")
```

[Source of `getAtLeast`](../../stdlib/map.mdk#L1059)

### `getAbove`

```
getAbove : Ord k => k -> Map k v -> Option (k, v)
getAbove k m
```

Types: [`Ord`](core.md#ord), [`Option`](core.md#option)

The entry with the least key above `k`, or `None` when there is none.

`k` itself does not count.

```medaka
> getAbove 3 (fromList [(1, "a"), (3, "c"), (5, "e")])
Some (5, "e")
> getAbove 5 (fromList [(1, "a"), (3, "c"), (5, "e")])
None
```

[Source of `getAbove`](../../stdlib/map.mdk#L1077)

## Combining

### `union`

```
union : Ord k => Map k v -> Map k v -> Map k v
union a b
```

Types: [`Ord`](core.md#ord)

The entries of both maps. On a shared key, the first map's value wins.

`++` on maps is `union`.

```medaka
> getOr 0 1 (union (fromList [(1, 1)]) (fromList [(1, 2), (2, 2)]))
1
```

[Source of `union`](../../stdlib/map.mdk#L1097)

### `unions`

```
unions : Ord k => List (Map k v) -> Map k v
unions ms
```

Types: [`Ord`](core.md#ord)

The entries of every map in the list. On a key in more than one map, the
earliest map's value wins, so `unions [a, b]` is `union a b`.

```medaka
> entries (unions [fromList [(1, "a")], fromList [(1, "b"), (2, "b")]])
[(1, "a"), (2, "b")]
```

[Source of `unions`](../../stdlib/map.mdk#L1133)

### `unionWith`

```
unionWith : Ord k => (v -> v -> <e> v) -> Map k v -> Map k v -> <e> Map k v
unionWith _f a b
```

Types: [`Ord`](core.md#ord)

The entries of both maps. On a shared key, the value is `f left right`.

`f` runs once for each shared key, in ascending key order.

```medaka
> getOr 0 1 (unionWith (x y => x + y) (fromList [(1, 1)]) (fromList [(1, 2)]))
3
```

[Source of `unionWith`](../../stdlib/map.mdk#L1159)

### `difference`

```
difference : Ord k => Map k v -> Map k w -> Map k v
difference a _b
```

Types: [`Ord`](core.md#ord)

The entries of the first map whose keys are absent from the second.

```medaka
> keys (difference (fromList [(1, 0), (2, 0), (3, 0)]) (fromList [(2, 0)]))
[1, 3]
```

[Source of `difference`](../../stdlib/map.mdk#L1198)

### `intersectionWith`

```
intersectionWith : Ord k => (v -> w -> <e> x) -> Map k v -> Map k w -> <e> Map k x
intersectionWith _f _a _b
```

Types: [`Ord`](core.md#ord)

The keys present in both maps, each with the value `f left right`.

`f` runs once for each shared key, in ascending key order.

```medaka
> entries (intersectionWith (x y => x + y) (fromList [(1, 10), (2, 20)]) (fromList [(2, 2), (3, 3)]))
[(2, 22)]
```

[Source of `intersectionWith`](../../stdlib/map.mdk#L1213)

### `intersection`

```
intersection : Ord k => Map k v -> Map k w -> Map k v
intersection a b
```

Types: [`Ord`](core.md#ord)

The keys present in both maps, each with the first map's value.

```medaka
> entries (intersection (fromList [(1, 10), (2, 20)]) (fromList [(2, 2), (3, 3)]))
[(2, 20)]
```

[Source of `intersection`](../../stdlib/map.mdk#L1235)

## Grouping

### `countOn`

```
countOn : Ord k => (a -> <e> k) -> List a -> <e> Map k Int
countOn key xs
```

Types: [`Ord`](core.md#ord)

How many elements of the list map to each key.

Only keys that occur are present.

```medaka
> countOn (x => x % 2) [1, 2, 3, 5]
fromList [(0, 1), (1, 3)]
> countOn (x => x) ([] : List Int)
fromList []
```

[Source of `countOn`](../../stdlib/map.mdk#L1390)

### `groupOn`

```
groupOn : Ord k => (a -> <e> k) -> List a -> <e> Map k (List a)
groupOn key xs
```

Types: [`Ord`](core.md#ord)

The elements of the list collected under the key each maps to.

Within a group the elements keep their order in the input.

```medaka
> groupOn (x => x % 2) [1, 2, 3, 4, 5]
fromList [(0, [2, 4]), (1, [1, 3, 5])]
> groupOn (x => x) ([] : List Int)
fromList []
```

[Source of `groupOn`](../../stdlib/map.mdk#L1419)

## Invariants

### `wellFormed`

```
wellFormed : Ord k => Map k v -> Bool
```

Types: [`Ord`](core.md#ord)

Whether the map's internal tree satisfies its invariants: keys in
search order, correct cached sizes, and balanced subtrees.

Every map built with this module's functions is well formed. This is a
debugging aid and the basis of the module's property tests. It costs
`O(n log n)`.

[Source of `wellFormed`](../../stdlib/map.mdk#L1432)

## Instances

### `Index (Map k v) k v`

```
impl Index (Map k v) k v requires Ord k, Debug k
```

Types: [`Index`](core.md#index), [`Ord`](core.md#ord), [`Debug`](core.md#debug)

`m[k]` is the value at `k`.

Panics with an index error when the key is absent; `get` is the
`Option`-returning form. The `Index` interface takes the map first, so
this is `index m k` where `get` is `get k m`.

[Source of `Index (Map k v) k v`](../../stdlib/map.mdk#L419)

### `Mappable (Map k)`

```
impl Mappable (Map k)
```

Types: [`Mappable`](core.md#mappable)

`map` applies a function to every value, keeping the keys. The function
runs once per entry, in ascending key order.

```medaka
> values (map (n => n * 10) (fromList [(1, 1), (2, 2)]))
[10, 20]
```

[Source of `Mappable (Map k)`](../../stdlib/map.mdk#L1246)

### `Filterable (Map k)`

```
impl Filterable (Map k)
```

Types: [`Filterable`](core.md#filterable)

`filter` and `filterMap` test each value, keeping the keys of the
entries that survive. The function runs once per entry, in ascending key
order. `filterWithKey` is the form that also sees the key.

[Source of `Filterable (Map k)`](../../stdlib/map.mdk#L1258)

### `Foldable (Map k)`

```
impl Foldable (Map k)
```

Types: [`Foldable`](core.md#foldable)

The `Foldable` methods visit the values in ascending key order, so
`toList`, `length`, `elem`, `sum`, `maximum`, `any`, and `all` fold over
the values, not the `(k, v)` pairs. `entries` gives the pairs.
`foldRight` combines from the largest key down.

```medaka
> toList (fromList [(2, 20), (1, 10)])
[10, 20]
> length (fromList [(1, 10), (2, 20)])
2
> isEmpty (fromList [(1, 10)] : Map Int Int)
False
> elem 20 (fromList [(1, 10), (2, 20)])
True
> sum (fromList [(1, 10), (2, 20)])
30
```

[Source of `Foldable (Map k)`](../../stdlib/map.mdk#L1308)

### `Eq (Map k v)`

```
impl Eq (Map k v) requires Eq k, Eq v
```

Types: [`Eq`](core.md#eq)

Two maps are equal when they hold the same keys with equal values,
regardless of how they were built.

```medaka
> eq (fromList [(1, 10), (2, 20)]) (fromList [(2, 20), (1, 10)])
True
```

[Source of `Eq (Map k v)`](../../stdlib/map.mdk#L1324)

### `Ord (Map k v)`

```
impl Ord (Map k v) requires Ord k, Ord v
```

Types: [`Ord`](core.md#ord)

Maps compare lexicographically by their ascending `(key, value)` pairs.

```medaka
> compare (fromList [(1, 10)]) (fromList [(1, 20)])
Lt
```

[Source of `Ord (Map k v)`](../../stdlib/map.mdk#L1331)

### `Hashable (Map k v)`

```
impl Hashable (Map k v) requires Hashable k, Hashable v
```

Types: [`Hashable`](core.md#hashable)

Maps hash by their ascending `(key, value)` pairs, so equal maps hash equally.

[Source of `Hashable (Map k v)`](../../stdlib/map.mdk#L1335)

### `Debug (Map k v)`

```
impl Debug (Map k v) requires Debug k, Debug v
```

Types: [`Debug`](core.md#debug)

`debug` renders a map as `fromList [(k, v), ...]`.

```medaka
> debug (fromList [(1, 10), (2, 20)])
"fromList [(1, 10), (2, 20)]"
```

[Source of `Debug (Map k v)`](../../stdlib/map.mdk#L1342)

### `Display (Map k v)`

```
impl Display (Map k v) requires Display k, Display v
```

Types: [`Display`](core.md#display)

`display` renders a map in its literal syntax, `Map { k => v, ... }`.

```medaka
> display (fromList [(1, 10), (2, 20)])
"Map { 1 => 10, 2 => 20 }"
> display (empty : Map Int Int)
"Map {}"
```

[Source of `Display (Map k v)`](../../stdlib/map.mdk#L1357)

### `Semigroup (Map k v)`

```
impl Semigroup (Map k v) requires Ord k
```

Types: [`Semigroup`](core.md#semigroup), [`Ord`](core.md#ord)

`++` on maps is `union`: the left map wins on shared keys.

[Source of `Semigroup (Map k v)`](../../stdlib/map.mdk#L1363)

### `FromEntries (Map k v) (k, v)`

```
impl FromEntries (Map k v) (k, v) requires Ord k
```

Types: [`FromEntries`](core.md#fromentries), [`Ord`](core.md#ord)

The `Map { k => v, ... }` literal builds its map through this instance.

[Source of `FromEntries (Map k v) (k, v)`](../../stdlib/map.mdk#L1367)

### `Monoid (Map k v)`

```
impl Monoid (Map k v) requires Ord k
```

Types: [`Monoid`](core.md#monoid), [`Ord`](core.md#ord)

The map with no entries.

```medaka
> isEmpty (empty : Map Int Int)
True
```

[Source of `Monoid (Map k v)`](../../stdlib/map.mdk#L1377)

