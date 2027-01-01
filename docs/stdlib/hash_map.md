# hash_map

A mutable hash table from keys to values.

Import it in either form:

```
import hash_map                           -- HashMap.insertInPlace
import hash_map.{HashMap, insertInPlace}  -- insertInPlace
```

`HashMap k v` gives `O(1)` average lookup, insertion, and deletion. The
writing operations, `insertInPlace`, `deleteInPlace`, `insertWithInPlace`,
and `adjustInPlace`, change the table in place and return `Unit`; every
other operation reads it. Iteration order is unspecified. Use `map`
instead when you want an immutable value or ordered keys.

Keys need `Eq` and `Hashable`, and the two must agree: equal keys must
hash equally. `deriving (Hashable)` gives a key type an instance that
agrees with its derived `Eq`.

## `HashMap`

```
data HashMap k v  -- abstract: the constructors are not exported
```

A mutable hash table from keys to values.

The type is abstract: a table is made by `new` or `fromList` and read and
changed through this module's functions.

Instances: [`Foldable`](#foldable-hashmap-k), [`Eq`](#eq-hashmap-k-v), [`Debug`](#debug-hashmap-k-v), [`Display`](#display-hashmap-k-v), [`Index`](#index-hashmap-k-v-k-v)

[Source of `HashMap`](../../stdlib/hash_map.mdk#L37)

## Construction

### `new`

```
new : Unit -> HashMap k v
```

A new, empty table.

Each call allocates its own table, which is why it takes `Unit`.

```medaka
> size (new () : HashMap Int Int)
0
```

[Source of `new`](../../stdlib/hash_map.mdk#L58)

### `fromList`

```
fromList : (Eq k, Hashable k) => List (k, v) -> HashMap k v
fromList pairs
```

Types: [`Eq`](core.md#eq), [`Hashable`](core.md#hashable)

A table holding the pairs of an association list.

When a key appears more than once, the later pair wins.

```medaka
> size (fromList [(1, 10), (2, 20), (1, 30)])
2
```

[Source of `fromList`](../../stdlib/hash_map.mdk#L68)

### `fromListWith`

```
fromListWith : (Eq k, Hashable k) => (v -> v -> <e> v) -> List (k, v) -> <e> HashMap k v
fromListWith f pairs
```

Types: [`Eq`](core.md#eq), [`Hashable`](core.md#hashable)

A table holding the pairs of an association list, combining the values of
a repeated key.

When a key appears more than once, the pairs are combined from the first to
the last, each step storing `f new old` as `insertWithInPlace` does.

```medaka
> entries (fromListWith (n o => n + o) [(1, 10), (1, 5)])
[(1, 15)]
```

[Source of `fromListWith`](../../stdlib/hash_map.mdk#L86)

### `singleton`

```
singleton : (Eq k, Hashable k) => k -> v -> HashMap k v
singleton key val
```

Types: [`Eq`](core.md#eq), [`Hashable`](core.md#hashable)

A table holding the one entry `key => val`.

```medaka
> get 1 (singleton 1 10)
Some 10
```

[Source of `singleton`](../../stdlib/hash_map.mdk#L108)

## Query

### `size`

```
size : HashMap k v -> Int
```

The number of entries, in `O(1)`.

```medaka
> size (fromList [(1, 10), (2, 20)])
2
```

[Source of `size`](../../stdlib/hash_map.mdk#L118)

### `isEmpty`

```
isEmpty : HashMap k v -> Bool
isEmpty m
```

Whether the table has no entries.

```medaka
> isEmpty (new () : HashMap Int Int)
True
```

[Source of `isEmpty`](../../stdlib/hash_map.mdk#L126)

### `get`

```
get : (Eq k, Hashable k) => k -> HashMap k v -> Option v
get key m
```

Types: [`Eq`](core.md#eq), [`Hashable`](core.md#hashable), [`Option`](core.md#option)

The value at `key`, or `None` when the key is absent.

```medaka
> get 2 (fromList [(1, 10), (2, 20)])
Some 20
> get 9 (fromList [(1, 10), (2, 20)])
None
```

[Source of `get`](../../stdlib/hash_map.mdk#L136)

### `has`

```
has : (Eq k, Hashable k) => k -> HashMap k v -> Bool
has key m
```

Types: [`Eq`](core.md#eq), [`Hashable`](core.md#hashable)

Whether `key` is present.

```medaka
> has 2 (fromList [(1, 10), (2, 20)])
True
```

[Source of `has`](../../stdlib/hash_map.mdk#L149)

### `getOr`

```
getOr : (Eq k, Hashable k) => v -> k -> HashMap k v -> v
getOr d key m
```

Types: [`Eq`](core.md#eq), [`Hashable`](core.md#hashable)

The value at `key`, or `d` when the key is absent.

```medaka
> getOr 0 9 (fromList [(1, 10)])
0
```

[Source of `getOr`](../../stdlib/hash_map.mdk#L162)

## Insertion

### `insertInPlace`

```
insertInPlace : (Eq k, Hashable k) => k -> v -> HashMap k v -> Unit
insertInPlace key val m
```

Types: [`Eq`](core.md#eq), [`Hashable`](core.md#hashable)

Stores `val` at `key`, replacing any existing value.

The table is changed in place and grows as needed.

```medaka
> let m = singleton "a" 1 in let _ = insertInPlace "a" 2 m in get "a" m
Some 2
```

[Source of `insertInPlace`](../../stdlib/hash_map.mdk#L220)

### `insertWithInPlace`

```
insertWithInPlace : (Eq k, Hashable k) => (v -> v -> <e> v) -> k -> v -> HashMap k v -> <e> Unit
insertWithInPlace f key val m
```

Types: [`Eq`](core.md#eq), [`Hashable`](core.md#hashable)

Stores `val` at `key`, combining with the value already there.

When `key` is present the table keeps `f val old`, the new value first, as
`map.insertWith` does; when it is absent the table keeps `val`. The table is
changed in place. With `m` holding `1 => 10`, after
`insertWithInPlace (new old => new * 100 + old) 1 7 m` the call `get 1 m`
answers `Some 710`.

It keeps a running total for each key:

```medaka
import hash_map as HashMap
import hash_map.{HashMap}

totals : List (String, Int) -> HashMap String Int
totals sales =
  let found = HashMap.new ()
  each ((name, amount) => HashMap.insertWithInPlace (+) name amount found) sales
  found
```

[Source of `insertWithInPlace`](../../stdlib/hash_map.mdk#L287)

### `adjustInPlace`

```
adjustInPlace : (Eq k, Hashable k) => (v -> <e> v) -> k -> HashMap k v -> <e> Unit
adjustInPlace f key m
```

Types: [`Eq`](core.md#eq), [`Hashable`](core.md#hashable)

Replaces the value at `key` with `f` of it, in place.

Nothing happens when the key is absent. With `m` holding `1 => 10`, after
`adjustInPlace (+ 1) 1 m` the call `get 1 m` answers `Some 11`.

[Source of `adjustInPlace`](../../stdlib/hash_map.mdk#L304)

### `alterInPlace`

```
alterInPlace : (Eq k, Hashable k) => (Option v -> <e> Option v) -> k -> HashMap k v -> <e> Unit
alterInPlace f key m
```

Types: [`Eq`](core.md#eq), [`Hashable`](core.md#hashable), [`Option`](core.md#option)

Inserts, changes or removes the entry at `key` with `f`, in place.

`f` receives `Some old` when `key` is present and `None` when it is absent.
A result of `Some v` stores `v` at `key` and a result of `None` removes the
entry, or leaves the key absent. With `m` holding `1 => 10`, after
`alterInPlace (_ => None) 1 m` the call `get 1 m` answers `None`.

[Source of `alterInPlace`](../../stdlib/hash_map.mdk#L322)

### `getOrInsertWithInPlace`

```
getOrInsertWithInPlace : (Eq k, Hashable k) => (k -> <e> v) -> k -> HashMap k v -> <e> v
getOrInsertWithInPlace f key m
```

Types: [`Eq`](core.md#eq), [`Hashable`](core.md#hashable)

The value at `key`, storing `f key` there first when the key is absent.

`f` runs only when the key is absent, and then once. The table is changed
in place. `f` may itself write to the table; a value it stores at `key` is
replaced by its result. With `m` empty, `getOrInsertWithInPlace (* 10) 4 m`
answers `40`, and afterwards `get 4 m` answers `Some 40`.

It can keep results that are slow to compute:

```medaka
import hash_map as HashMap
import hash_map.{HashMap}

fib : HashMap Int Int -> Int -> Int
fib seen n
  | n < 2 = n
  | otherwise =
    HashMap.getOrInsertWithInPlace
      (k => fib seen (k - 1) + fib seen (k - 2))
      n
      seen

main = println (fib (HashMap.new ()) 80)
```

[Source of `getOrInsertWithInPlace`](../../stdlib/hash_map.mdk#L358)

## Deletion

### `deleteInPlace`

```
deleteInPlace : (Eq k, Hashable k) => k -> HashMap k v -> Unit
deleteInPlace key m
```

Types: [`Eq`](core.md#eq), [`Hashable`](core.md#hashable)

Removes the entry at `key` from the table, in place.

Nothing happens when the key is absent.

```medaka
> let m = fromList [(1, 10), (2, 20)] in let _ = deleteInPlace 1 m in entries m
[(2, 20)]
```

[Source of `deleteInPlace`](../../stdlib/hash_map.mdk#L381)

### `clearInPlace`

```
clearInPlace : HashMap k v -> Unit
```

Removes every entry from the table, in place.

The table keeps working afterwards: a later `insertInPlace` adds to an empty
table.

[Source of `clearInPlace`](../../stdlib/hash_map.mdk#L398)

## Combining

### `union`

```
union : (Eq k, Hashable k) => HashMap k v -> HashMap k v -> HashMap k v
union a b
```

Types: [`Eq`](core.md#eq), [`Hashable`](core.md#hashable)

A new table holding the entries of both, `a` winning on a shared key.

The result shares nothing mutable with either argument.

```medaka
> get 1 (union (fromList [(1, 10)]) (fromList [(1, 99), (2, 20)]))
Some 10
> size (union (fromList [(1, 10)]) (fromList [(1, 99), (2, 20)]))
2
```

[Source of `union`](../../stdlib/hash_map.mdk#L414)

### `unionWith`

```
unionWith : (Eq k, Hashable k) => (v -> v -> <e> v) -> HashMap k v -> HashMap k v -> <e> HashMap k v
unionWith f a b
```

Types: [`Eq`](core.md#eq), [`Hashable`](core.md#hashable)

A new table holding the entries of both, where a shared key holds
`f va vb`, the value from `a` first.

The result shares nothing mutable with either argument.

```medaka
> get 1 (unionWith (-) (fromList [(1, 10)]) (fromList [(1, 3), (2, 20)]))
Some 7
```

[Source of `unionWith`](../../stdlib/hash_map.mdk#L425)

### `difference`

```
difference : (Eq k, Hashable k) => HashMap k v -> HashMap k w -> HashMap k v
difference a b
```

Types: [`Eq`](core.md#eq), [`Hashable`](core.md#hashable)

A new table holding the entries of `a` whose key is not in `b`.

The values of `b` may have any type. The result shares nothing mutable with
either argument.

```medaka
> entries (difference (fromList [(1, 10), (2, 20)]) (fromList [(2, "x")]))
[(1, 10)]
```

[Source of `difference`](../../stdlib/hash_map.mdk#L455)

### `intersectionWith`

```
intersectionWith : (Eq k, Hashable k) => (v -> w -> <e> x) -> HashMap k v -> HashMap k w -> <e> HashMap k x
intersectionWith f a b
```

Types: [`Eq`](core.md#eq), [`Hashable`](core.md#hashable)

A new table holding `f va vb` for each key present in both `a` and `b`,
the value from `a` first.

The result shares nothing mutable with either argument.

```medaka
> entries (intersectionWith (-) (fromList [(1, 10), (2, 20)]) (fromList [(1, 3), (3, 30)]))
[(1, 7)]
```

[Source of `intersectionWith`](../../stdlib/hash_map.mdk#L466)

## Transformation

### `filterWithKey`

```
filterWithKey : (Eq k, Hashable k) => (k -> v -> <e> Bool) -> HashMap k v -> <e> HashMap k v
filterWithKey p _
```

Types: [`Eq`](core.md#eq), [`Hashable`](core.md#hashable)

A new table holding the entries for which `p key val` is true.

`p` runs once per entry, in an unspecified order, and may have effects.
The result shares nothing mutable with the argument. `p` sees the table as
it was when the call began; changes `p` makes to the argument reach the
argument only.

```medaka
> entries (filterWithKey (k _ => k > 1) (fromList [(1, 10), (2, 20)]))
[(2, 20)]
```

[Source of `filterWithKey`](../../stdlib/hash_map.mdk#L493)

### `mapWithKey`

```
mapWithKey : (Eq k, Hashable k) => (k -> v -> <e> w) -> HashMap k v -> <e> HashMap k w
mapWithKey f _
```

Types: [`Eq`](core.md#eq), [`Hashable`](core.md#hashable)

A new table holding `f key val` at each key.

`f` runs once per entry, in an unspecified order, and may have effects.
The result shares nothing mutable with the argument. `f` sees the table as
it was when the call began; changes `f` makes to the argument reach the
argument only.

```medaka
> entries (mapWithKey (k v => k + v) (fromList [(1, 10)]))
[(1, 11)]
```

[Source of `mapWithKey`](../../stdlib/hash_map.mdk#L518)

## Iteration

### `entries`

```
entries : HashMap k v -> List (k, v)
```

The entries as pairs, in unspecified order.

```medaka
> entries (fromList [(5, 50)])
[(5, 50)]
```

[Source of `entries`](../../stdlib/hash_map.mdk#L556)

### `keys`

```
keys : HashMap k v -> List k
keys m
```

The keys, in unspecified order.

```medaka
> keys (fromList [(5, 50)])
[5]
```

[Source of `keys`](../../stdlib/hash_map.mdk#L565)

### `values`

```
values : HashMap k v -> List v
values m
```

The values, in unspecified order.

```medaka
> values (fromList [(5, 50)])
[50]
```

[Source of `values`](../../stdlib/hash_map.mdk#L573)

### `foldWithKey`

```
foldWithKey : (b -> k -> v -> <e> b) -> b -> HashMap k v -> <e> b
foldWithKey f z _
```

A left fold over the entries, in the order of `entries`.

`f` runs once per entry and may have effects. It sees the table as it was
when the call began: an entry `f` inserts or removes on the way does not
change which entries it is given.

```medaka
> foldWithKey (acc k v => acc + k * v) 0 (fromList [(1, 10), (2, 20)])
50
```

[Source of `foldWithKey`](../../stdlib/hash_map.mdk#L585)

## Instances

### `Foldable (HashMap k)`

```
impl Foldable (HashMap k)
```

Types: [`Foldable`](core.md#foldable)

The `Foldable` methods fold over the values, in the same unspecified
order as `keys` and `entries`. `toList`, `length`, `elem`, `sum`, and
`any` all work on a table, but the order they see the elements in is not
one a caller can rely on. A step that changes the table while `foldUntil`
runs may see the change; `fold` sees the table as it was when it started.

```medaka
> toList (fromList [(5, 50)])
[50]
> length (fromList [(1, 10), (2, 20)])
2
> isEmpty (fromList [(1, 10)] : HashMap Int Int)
False
> elem 20 (fromList [(1, 10), (2, 20)])
True
> sum (fromList [(1, 10), (2, 20)])
30
```

[Source of `Foldable (HashMap k)`](../../stdlib/hash_map.mdk#L651)

### `Eq (HashMap k v)`

```
impl Eq (HashMap k v) requires Eq k, Eq v, Hashable k
```

Types: [`Eq`](core.md#eq), [`Hashable`](core.md#hashable)

Two tables are equal when they hold the same entries, whatever their
internal layout.

```medaka
> eq (fromList [(1, 10), (2, 20)]) (fromList [(2, 20), (1, 10)])
True
```

[Source of `Eq (HashMap k v)`](../../stdlib/hash_map.mdk#L672)

### `Debug (HashMap k v)`

```
impl Debug (HashMap k v) requires Debug k, Debug v
```

Types: [`Debug`](core.md#debug)

`debug` renders a table as `fromList [(k, v), ...]` in internal order,
so the text depends on the table's layout. Compare tables with `eq`, not
by their rendering.

[Source of `Debug (HashMap k v)`](../../stdlib/hash_map.mdk#L678)

### `Display (HashMap k v)`

```
impl Display (HashMap k v) requires Display k, Display v, Ord k
```

Types: [`Display`](core.md#display), [`Ord`](core.md#ord)

`display` renders a table as `HashMap { k => v, ... }` with the entries
in ascending key order, so the text depends only on the entries.

```medaka
> display (fromList [(2, 20), (1, 10)])
"HashMap { 1 => 10, 2 => 20 }"
> display (new () : HashMap Int Int)
"HashMap {}"
```

[Source of `Display (HashMap k v)`](../../stdlib/hash_map.mdk#L700)

### `Index (HashMap k v) k v`

```
impl Index (HashMap k v) k v requires Eq k, Hashable k, Debug k
```

Types: [`Index`](core.md#index), [`Eq`](core.md#eq), [`Hashable`](core.md#hashable), [`Debug`](core.md#debug)

`m[k]` is the value at `k`.

Panics with an index error when the key is absent; `get` is the
`Option`-returning form.

```medaka
> (fromList [(1, 10), (2, 20)])[2]
20
```

[Source of `Index (HashMap k v) k v`](../../stdlib/hash_map.mdk#L712)

