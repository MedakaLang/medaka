# keyed_heap

A persistent priority queue in which every entry has a key.

Import it in either form:

```
import keyed_heap                      -- KeyedHeap.insert
import keyed_heap.{KeyedHeap, insert}  -- insert
```

A `KeyedHeap k p v` holds entries made of a key, a priority and a value,
at most one entry per key. Like a map, it finds, replaces and removes an
entry by its key. Like a priority queue, it hands out the entry with the
smallest priority first. Entries with equal priorities come out smallest
key first, so the order is fixed by the entries alone.

Use it instead of the heap module when an entry's priority changes while
it waits: lowering a node's distance in a shortest-path search, moving or
cancelling a timer by its id, re-ranking queued work. A plain heap cannot
find an entry to change it. `insertIfLower` is the step that lowers a
priority, and `alter` covers every other change to one key.

A keyed heap is a value: every operation returns a new queue and leaves
its argument unchanged. `fold`, `toList` and `map` visit the values in
ascending priority, and `entries` lists whole entries in the same order.

## `KeyedHeap`

```
data KeyedHeap k p v  -- abstract: the constructors are not exported
```

The queue type. Build one with `empty`, `singleton`, `fromList` or
`insert`.

Instances: [`Foldable`](#foldable-keyedheap-k-p), [`Mappable`](#mappable-keyedheap-k-p), [`Eq`](#eq-keyedheap-k-p-v), [`Debug`](#debug-keyedheap-k-p-v), [`Display`](#display-keyedheap-k-p-v)

[Source of `KeyedHeap`](../../stdlib/keyed_heap.mdk#L29)

## Construction

### `empty`

```
empty : KeyedHeap k p v
```

The queue with no entries.

```medaka
> size empty
0
```

[Source of `empty`](../../stdlib/keyed_heap.mdk#L37)

### `singleton`

```
singleton : k -> p -> v -> KeyedHeap k p v
singleton k p v
```

A queue holding one entry.

```medaka
> entries (singleton "a" 3 True)
[("a", 3, True)]
```

[Source of `singleton`](../../stdlib/keyed_heap.mdk#L45)

### `fromList`

```
fromList : (Ord k, Ord p) => List (k, p, v) -> KeyedHeap k p v
fromList xs
```

Types: [`Ord`](core.md#ord)

A queue holding the entries of a list of key, priority and value
triples.

When a key appears more than once, the later triple wins.

```medaka
> entries (fromList [("a", 2, 'x'), ("b", 1, 'y'), ("a", 5, 'z')])
[("b", 1, 'y'), ("a", 5, 'z')]
```

[Source of `fromList`](../../stdlib/keyed_heap.mdk#L56)

## Query

### `size`

```
size : KeyedHeap k p v -> Int
```

The number of entries, which is the number of keys.

```medaka
> size (fromList [("a", 1, ()), ("b", 2, ()), ("a", 3, ())])
2
```

[Source of `size`](../../stdlib/keyed_heap.mdk#L69)

### `get`

```
get : (Ord k, Ord p) => k -> KeyedHeap k p v -> Option (p, v)
get k _
```

Types: [`Ord`](core.md#ord), [`Option`](core.md#option)

The priority and value at `k`, or `None` when the key is absent.

```medaka
> get "a" (fromList [("a", 2, 'x'), ("b", 1, 'y')])
Some (2, 'x')
> get "c" (fromList [("a", 2, 'x')])
None
```

[Source of `get`](../../stdlib/keyed_heap.mdk#L79)

### `has`

```
has : Ord k => k -> KeyedHeap k p v -> Bool
has k _
```

Types: [`Ord`](core.md#ord)

Whether `k` has an entry.

```medaka
> has "a" (singleton "a" 1 ())
True
> has "b" (singleton "a" 1 ())
False
```

[Source of `has`](../../stdlib/keyed_heap.mdk#L90)

### `getMin`

```
getMin : KeyedHeap k p v -> Option (k, p, v)
```

Types: [`Option`](core.md#option)

The entry with the smallest priority, or `None` when the queue is empty.

Among equal priorities it is the entry with the smallest key.

```medaka
> getMin (fromList [("b", 1, 'y'), ("a", 2, 'x'), ("c", 1, 'z')])
Some ("b", 1, 'y')
```

[Source of `getMin`](../../stdlib/keyed_heap.mdk#L100)

### `entries`

```
entries : KeyedHeap k p v -> List (k, p, v)
```

All entries in ascending priority, equal priorities by ascending key.

```medaka
> entries (fromList [("b", 2, ()), ("a", 2, ()), ("c", 1, ())])
[("c", 1, ()), ("a", 2, ()), ("b", 2, ())]
```

[Source of `entries`](../../stdlib/keyed_heap.mdk#L116)

## Changing one key

### `insert`

```
insert : (Ord k, Ord p) => k -> p -> v -> KeyedHeap k p v -> KeyedHeap k p v
insert k p v q
```

Types: [`Ord`](core.md#ord)

The queue with the entry for `k` set to priority `p` and value `v`,
replacing any entry the key had.

```medaka
> entries (insert "a" 9 'n' (fromList [("a", 1, 'x'), ("b", 2, 'y')]))
[("b", 2, 'y'), ("a", 9, 'n')]
```

[Source of `insert`](../../stdlib/keyed_heap.mdk#L127)

### `insertIfLower`

```
insertIfLower : (Ord k, Ord p) => k -> p -> v -> KeyedHeap k p v -> KeyedHeap k p v
insertIfLower k p v q
```

Types: [`Ord`](core.md#ord)

The queue with an entry for `k` at priority `p` and value `v`, when the
key is absent or its priority is greater than `p`.

An entry whose priority is `p` or lower is kept as it is, value included.

```medaka
> get "a" (insertIfLower "a" 1 'n' (singleton "a" 4 'x'))
Some (1, 'n')
> get "a" (insertIfLower "a" 7 'n' (singleton "a" 4 'x'))
Some (4, 'x')
```

[Source of `insertIfLower`](../../stdlib/keyed_heap.mdk#L142)

### `delete`

```
delete : (Ord k, Ord p) => k -> KeyedHeap k p v -> KeyedHeap k p v
delete k q
```

Types: [`Ord`](core.md#ord)

The queue without the entry for `k`, or unchanged when the key is absent.

```medaka
> entries (delete "a" (fromList [("a", 1, ()), ("b", 2, ())]))
[("b", 2, ())]
```

[Source of `delete`](../../stdlib/keyed_heap.mdk#L156)

### `alter`

```
alter : (Ord k, Ord p) => (Option (p, v) -> <e> Option (p, v)) -> k -> KeyedHeap k p v -> <e> KeyedHeap k p v
alter f k q
```

Types: [`Ord`](core.md#ord), [`Option`](core.md#option)

The queue with the entry for `k` replaced by what `f` makes of it.

`f` receives the key's priority and value, or `None` when the key is
absent. When it returns `Some`, that priority and value are stored at the
key; when it returns `None`, the key's entry is removed.

```medaka
> entries (alter (_ => Some (0, 'n')) "c" (singleton "a" 1 'x'))
[("c", 0, 'n'), ("a", 1, 'x')]
> entries (alter (_ => None) "a" (singleton "a" 1 'x'))
[]
```

[Source of `alter`](../../stdlib/keyed_heap.mdk#L175)

## Taking the smallest

### `minView`

```
minView : Ord k => KeyedHeap k p v -> Option (k, p, v, KeyedHeap k p v)
```

Types: [`Ord`](core.md#ord), [`Option`](core.md#option)

The entry with the smallest priority and the queue without it, or `None`
when the queue is empty.

Among equal priorities the entry with the smallest key comes first.

```medaka
> map (t => match t
>   (k, p, v, _) => (k, p, v)) (minView (fromList [("a", 2, ()), ("b", 1, ())]))
Some ("b", 1, ())
```

[Source of `minView`](../../stdlib/keyed_heap.mdk#L195)

### `deleteMin`

```
deleteMin : Ord k => KeyedHeap k p v -> KeyedHeap k p v
deleteMin q
```

Types: [`Ord`](core.md#ord)

The queue without its entry of smallest priority, or unchanged when it is
empty.

```medaka
> entries (deleteMin (fromList [("a", 2, ()), ("b", 1, ())]))
[("a", 2, ())]
```

[Source of `deleteMin`](../../stdlib/keyed_heap.mdk#L212)

### `atMostView`

```
atMostView : (Ord k, Ord p) => p -> KeyedHeap k p v -> (List (k, p, v), KeyedHeap k p v)
atMostView p q
```

Types: [`Ord`](core.md#ord)

Every entry whose priority is at most `p`, in ascending priority, and the
queue of the entries that remain.

```medaka
> fst (atMostView 2 (fromList [("a", 3, ()), ("b", 1, ()), ("c", 2, ())]))
[("b", 1, ()), ("c", 2, ())]
> entries (snd (atMostView 2 (fromList [("a", 3, ()), ("b", 1, ())])))
[("a", 3, ())]
```

[Source of `atMostView`](../../stdlib/keyed_heap.mdk#L226)

## Instances

### `Foldable (KeyedHeap k p)`

```
impl Foldable (KeyedHeap k p)
```

Types: [`Foldable`](core.md#foldable)

`fold` and `toList` visit the values in ascending priority, and
`foldRight` combines from the greatest priority down. `length` is `size`.

```medaka
> toList (fromList [("a", 2, 'x'), ("b", 1, 'y')])
['y', 'x']
> fold (acc n => acc * 10 + n) 0 (fromList [("a", 2, 1), ("b", 1, 2)])
21
```

[Source of `Foldable (KeyedHeap k p)`](../../stdlib/keyed_heap.mdk#L259)

### `Mappable (KeyedHeap k p)`

```
impl Mappable (KeyedHeap k p)
```

Types: [`Mappable`](core.md#mappable)

`map` changes every value and keeps each key and priority. It visits the
values in ascending priority.

```medaka
> entries (map (n => n * 10) (fromList [("a", 2, 1), ("b", 1, 2)]))
[("b", 1, 20), ("a", 2, 10)]
```

[Source of `Mappable (KeyedHeap k p)`](../../stdlib/keyed_heap.mdk#L272)

### `Eq (KeyedHeap k p v)`

```
impl Eq (KeyedHeap k p v) requires Eq k, Eq p, Eq v
```

Types: [`Eq`](core.md#eq)

Two queues are equal when they hold equal entries, whatever order they
were built in.

```medaka
> eq (fromList [("a", 1, ()), ("b", 2, ())]) (fromList [("b", 2, ()), ("a", 1, ())])
True
```

[Source of `Eq (KeyedHeap k p v)`](../../stdlib/keyed_heap.mdk#L280)

### `Debug (KeyedHeap k p v)`

```
impl Debug (KeyedHeap k p v) requires Debug k, Debug p, Debug v
```

Types: [`Debug`](core.md#debug)

`debug` renders a queue as `fromList [(k, p, v), ...]` in ascending
priority.

```medaka
> debug (fromList [("a", 2, 'x'), ("b", 1, 'y')])
"fromList [(\"b\", 1, 'y'), (\"a\", 2, 'x')]"
```

[Source of `Debug (KeyedHeap k p v)`](../../stdlib/keyed_heap.mdk#L288)

### `Display (KeyedHeap k p v)`

```
impl Display (KeyedHeap k p v) requires Display k, Display p, Display v
```

Types: [`Display`](core.md#display)

`display` renders a queue as `fromList [(k, p, v), ...]` in ascending
priority, each part in its own `display` form.

```medaka
> display (fromList [("a", 2, 'x'), ("b", 1, 'y')])
"fromList [(b, 1, y), (a, 2, x)]"
```

[Source of `Display (KeyedHeap k p v)`](../../stdlib/keyed_heap.mdk#L296)

