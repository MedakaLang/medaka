# META
source_lines=748
stages=DESUGAR,MARK
# SOURCE
{- | A mutable hash table from keys to values.

   `HashMap k v` gives `O(1)` average lookup, insertion, and deletion. The
   writing operations, `insertInPlace`, `deleteInPlace`, `insertWithInPlace`,
   and `adjustInPlace`, change the table in place and return `Unit`; every
   other operation reads it. Iteration order is unspecified. Use `map`
   instead when you want an immutable value or ordered keys.

   Keys need `Eq` and `Hashable`, and the two must agree: equal keys must
   hash equally. `deriving (Hashable)` gives a key type an instance that
   agrees with its derived `Eq`. -}

-- Separate chaining: each bucket is a `Chain` in an `Array` held by a `Ref` so
-- it can be swapped on resize, plus a `Ref Int` count.  Mutation is untracked
-- (no effect in the signature).  The array's length is a power of two at all
-- times: `slotOf` depends on it.
--
-- The order `entries` gives is the buckets from the last index down to 0, each
-- chain front to back.  An insert of a new key goes to the front of its chain,
-- and a resize walks the old buckets from 0 up, each chain front to back.

-- Bodies equal their `hash_set.mdk` twins: `slotOf`, `resize`, `maybeResize`, `moveAll`. One copy needs a shared bucket-array module (a new file) that both tables import; the stdlib has none.
-- lint-disable-file rule-duplicate-body

import core.{Ordering(..), Ord, Debug, Display, Option, Hashable, Index}
import list as L

-- One entry of a bucket. Its first field is the key's hash: a probe compares
-- two integers before it compares two keys, and a resize moves an entry
-- without hashing its key again.
data Chain k v = End | Link Int k v (Chain k v)

{- | A mutable hash table from keys to values.

   The type is abstract: a table is made by `new` or `fromList` and read and
   changed through this module's functions. -}
export data HashMap k v = HashMap (Ref (Array (Chain k v))) (Ref Int)

initialCapacity : Int
initialCapacity = 8

{- Bucket index of a hash at a capacity that is a power of two. `Hashable`
   promises only that equal keys hash equally, so a hash may be any `Int`, a
   negative one included. The mask keeps the low bits, which index the array
   for every `Int`, and which are the same bits where `Int` wraps at 63 bits
   (native) and at 64 (Wasm, #368). -}
slotOf : Int -> Int -> Int
slotOf h cap = bitAnd h (cap - 1)

-- # Construction

{- | A new, empty table.

   Each call allocates its own table, which is why it takes `Unit`.

   > size (new () : HashMap Int Int)
   0 -}
export
new : Unit -> HashMap k v
new _ = HashMap (Ref (arrayMake initialCapacity End)) (Ref 0)

{- | A table holding the pairs of an association list.

   When a key appears more than once, the later pair wins.

   > size (fromList [(1, 10), (2, 20), (1, 30)])
   2 -}
export
fromList : (Eq k, Hashable k) => List (k, v) -> HashMap k v
fromList pairs =
  let m = new ()
  insertAll pairs m
  m

-- > size (fromList [(1, 1), (2, 2), (3, 3), (4, 4), (5, 5), (6, 6), (7, 7), (8, 8)])
-- 8

{- | A table holding the pairs of an association list, combining the values of
   a repeated key.

   When a key appears more than once, the pairs are combined from the first to
   the last, each step storing `f new old` as `insertWithInPlace` does.

   > entries (fromListWith (n o => n + o) [(1, 10), (1, 5)])
   [(1, 15)] -}
export
fromListWith : (Eq k, Hashable k) =>
  (v -> v -> <e> v) ->
  List (k, v) ->
  <e> HashMap k v
fromListWith f pairs =
  let m = new ()
  insertAllWith f pairs m
  m

insertAll : (Eq k, Hashable k) => List (k, v) -> HashMap k v -> Unit
-- `each` with a closure costs 12% more instructions over a whole `fromList`.
-- lint-disable-next-line rule-list-recursion
insertAll [] _ = ()
insertAll ((k, v) :: rest) m =
  insertInPlace k v m
  insertAll rest m

{- | A table holding the one entry `key => val`.

   > get 1 (singleton 1 10)
   Some 10 -}
export
singleton : (Eq k, Hashable k) => k -> v -> HashMap k v
singleton key val = fromList [(key, val)]

-- # Query

{- | The number of entries, in `O(1)`.

   > size (fromList [(1, 10), (2, 20)])
   2 -}
export
size : HashMap k v -> Int
size (HashMap _ count) = !count

{- | Whether the table has no entries.

   > isEmpty (new () : HashMap Int Int)
   True -}
export
isEmpty : HashMap k v -> Bool
isEmpty m = size m == 0

{- | The value at `key`, or `None` when the key is absent.

   > get 2 (fromList [(1, 10), (2, 20)])
   Some 20
   > get 9 (fromList [(1, 10), (2, 20)])
   None -}
export
get : (Eq k, Hashable k) => k -> HashMap k v -> Option v
get key m = getHashed (hash key) key m

getHashed : Eq k => Int -> k -> HashMap k v -> Option v
getHashed h key (HashMap buckets _) =
  let arr = !buckets
  chainGet h key (arrayGetUnsafe (slotOf h (arrayLength arr)) arr)

{- | Whether `key` is present.

   > has 2 (fromList [(1, 10), (2, 20)])
   True -}
export
has : (Eq k, Hashable k) => k -> HashMap k v -> Bool
has key m = hasHashed (hash key) key m

hasHashed : Eq k => Int -> k -> HashMap k v -> Bool
hasHashed h key (HashMap buckets _) =
  let arr = !buckets
  chainHas h key (arrayGetUnsafe (slotOf h (arrayLength arr)) arr)

{- | The value at `key`, or `d` when the key is absent.

   > getOr 0 9 (fromList [(1, 10)])
   0 -}
export
getOr : (Eq k, Hashable k) => v -> k -> HashMap k v -> v
getOr d key m = optionOr d (get key m)

-- ── Chain helpers ───────────────────────────────────────────────────────

chainGet : Eq k => Int -> k -> Chain k v -> Option v
-- Bound: a where-local go gets no per-instance copy from the specialize pass, so it would compare through the dictionary.
-- lint-disable-next-line rule-threaded-invariant
chainGet _ _ End = None
chainGet h key (Link h2 k v rest)
  | h == h2 && key == k = Some v
  | otherwise = chainGet h key rest

chainHas : Eq k => Int -> k -> Chain k v -> Bool
-- Bound: a where-local go gets no per-instance copy from the specialize pass, so it would compare through the dictionary.
-- lint-disable-next-line rule-threaded-invariant
chainHas _ _ End = False
chainHas h key (Link h2 k _ rest)
  | h == h2 && key == k = True
  | otherwise = chainHas h key rest

-- The entry at `key` keeps its place in the chain and takes the new key.
chainReplace : Eq k => Int -> k -> v -> Chain k v -> Chain k v
-- Bound: a where-local go gets no per-instance copy from the specialize pass, so it would compare through the dictionary.
-- lint-disable-next-line rule-threaded-invariant
chainReplace _ _ _ End = End
chainReplace h key val (Link h2 k v rest)
  | h == h2 && key == k = Link h key val rest
  | otherwise = Link h2 k v (chainReplace h key val rest)

chainRemove : Eq k => Int -> k -> Chain k v -> Chain k v
-- Bound: a where-local go gets no per-instance copy from the specialize pass, so it would compare through the dictionary.
-- lint-disable-next-line rule-threaded-invariant
chainRemove _ _ End = End
chainRemove h key (Link h2 k v rest)
  | h == h2 && key == k = rest
  | otherwise = Link h2 k v (chainRemove h key rest)

chainLength : Chain k v -> Int
chainLength chain0 = go chain0 0
  where
    go End n = n
    go (Link _ _ _ rest) n = go rest (n + 1)

-- The chain's entries front to back, then `acc`.
chainOnto : Chain k v -> List (k, v) -> List (k, v)
chainOnto End acc = acc
chainOnto (Link _ k v rest) acc = (k, v) :: chainOnto rest acc

-- # Insertion

{- | Stores `val` at `key`, replacing any existing value.

   The table is changed in place and grows as needed.

   > let m = singleton "a" 1 in let _ = insertInPlace "a" 2 m in get "a" m
   Some 2 -}
export
insertInPlace : (Eq k, Hashable k) => k -> v -> HashMap k v -> Unit
insertInPlace key val m = insertHashed (hash key) key val m

insertHashed : Eq k => Int -> k -> v -> HashMap k v -> Unit
insertHashed h key val (HashMap buckets count) =
  let arr = !buckets
  let idx = slotOf h (arrayLength arr)
  let chain = arrayGetUnsafe idx arr
  if chainHas h key chain then
    arraySetUnsafe idx (chainReplace h key val chain) arr
  else
    arraySetUnsafe idx (Link h key val chain) arr
    count := !count + 1
    maybeResize buckets count

-- Doubles the bucket array when the load factor passes 0.75.
maybeResize : Ref (Array (Chain k v)) -> Ref Int -> Unit
maybeResize buckets count
  | !count * 4 > arrayLength !buckets * 3 = resize buckets
  | otherwise = ()

resize : Ref (Array (Chain k v)) -> Unit
resize buckets =
  let old = !buckets
  let fresh = arrayMake (arrayLength old * 2) End
  moveAll old 0 (arrayLength old) fresh
  buckets := fresh

-- Moves the chains of `old` from index `i` up into `fresh`, which holds none
-- of their keys.
moveAll : Array (Chain k v) -> Int -> Int -> Array (Chain k v) -> Unit
moveAll old i0 n fresh = go i0
  where
    go i
      | i >= n = ()
      | otherwise =
        moveChain (arrayGetUnsafe i old) fresh
        go (i + 1)

moveChain : Chain k v -> Array (Chain k v) -> Unit
moveChain End _ = ()
moveChain (Link h k v rest) fresh =
  let idx = slotOf h (arrayLength fresh)
  arraySetUnsafe idx (Link h k v (arrayGetUnsafe idx fresh)) fresh
  moveChain rest fresh

{- | Stores `val` at `key`, combining with the value already there.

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
   ``` -}
export
insertWithInPlace : (Eq k, Hashable k) =>
  (v -> v -> <e> v) ->
  k ->
  v ->
  HashMap k v ->
  <e> Unit
insertWithInPlace f key val m =
  let h = hash key
  match getHashed h key m
    Some old => insertHashed h key (f val old) m
    None => insertHashed h key val m

{- | Replaces the value at `key` with `f` of it, in place.

   Nothing happens when the key is absent. With `m` holding `1 => 10`, after
   `adjustInPlace (+ 1) 1 m` the call `get 1 m` answers `Some 11`. -}
export
adjustInPlace : (Eq k, Hashable k) =>
  (v -> <e> v) ->
  k ->
  HashMap k v ->
  <e> Unit
adjustInPlace f key m =
  let h = hash key
  match getHashed h key m
    Some old => insertHashed h key (f old) m
    None => ()

{- | Inserts, changes or removes the entry at `key` with `f`, in place.

   `f` receives `Some old` when `key` is present and `None` when it is absent.
   A result of `Some v` stores `v` at `key` and a result of `None` removes the
   entry, or leaves the key absent. With `m` holding `1 => 10`, after
   `alterInPlace (_ => None) 1 m` the call `get 1 m` answers `None`. -}
export
alterInPlace : (Eq k, Hashable k) =>
  (Option v -> <e> Option v) ->
  k ->
  HashMap k v ->
  <e> Unit
alterInPlace f key m =
  let h = hash key
  match f (getHashed h key m)
    Some v => insertHashed h key v m
    None => deleteHashed h key m

{- | The value at `key`, storing `f key` there first when the key is absent.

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
   ``` -}
export
getOrInsertWithInPlace : (Eq k, Hashable k) =>
  (k -> <e> v) ->
  k ->
  HashMap k v ->
  <e> v
getOrInsertWithInPlace f key m =
  let h = hash key
  match getHashed h key m
    Some v => v
    None =>
      let v = f key
      insertHashed h key v m
      v

-- # Deletion

{- | Removes the entry at `key` from the table, in place.

   Nothing happens when the key is absent.

   > let m = fromList [(1, 10), (2, 20)] in let _ = deleteInPlace 1 m in entries m
   [(2, 20)] -}
export
deleteInPlace : (Eq k, Hashable k) => k -> HashMap k v -> Unit
deleteInPlace key m = deleteHashed (hash key) key m

deleteHashed : Eq k => Int -> k -> HashMap k v -> Unit
deleteHashed h key (HashMap buckets count) =
  let arr = !buckets
  let idx = slotOf h (arrayLength arr)
  let chain = arrayGetUnsafe idx arr
  if chainHas h key chain then
    arraySetUnsafe idx (chainRemove h key chain) arr
    count := !count - 1

{- | Removes every entry from the table, in place.

   The table keeps working afterwards: a later `insertInPlace` adds to an empty
   table. -}
export
clearInPlace : HashMap k v -> Unit
clearInPlace (HashMap buckets count) =
  buckets := arrayMake initialCapacity End
  count := 0

-- # Combining

{- | A new table holding the entries of both, `a` winning on a shared key.

   The result shares nothing mutable with either argument.

   > get 1 (union (fromList [(1, 10)]) (fromList [(1, 99), (2, 20)]))
   Some 10
   > size (union (fromList [(1, 10)]) (fromList [(1, 99), (2, 20)]))
   2 -}
export
union : (Eq k, Hashable k) => HashMap k v -> HashMap k v -> HashMap k v
union a b = unionWith const a b

{- | A new table holding the entries of both, where a shared key holds
   `f va vb`, the value from `a` first.

   The result shares nothing mutable with either argument.

   > get 1 (unionWith (-) (fromList [(1, 10)]) (fromList [(1, 3), (2, 20)]))
   Some 7 -}
export
unionWith : (Eq k, Hashable k) =>
  (v -> v -> <e> v) ->
  HashMap k v ->
  HashMap k v ->
  <e> HashMap k v
unionWith f a b =
  let m = fromList (entries b)
  insertAllWith f (entries a) m
  m

insertAllWith : (Eq k, Hashable k) =>
  (v -> v -> <e> v) ->
  List (k, v) ->
  HashMap k v ->
  <e> Unit
insertAllWith f xs0 m = go xs0
  where
    go [] = ()
    go ((k, v) :: rest) =
      insertWithInPlace f k v m
      go rest

{- | A new table holding the entries of `a` whose key is not in `b`.

   The values of `b` may have any type. The result shares nothing mutable with
   either argument.

   > entries (difference (fromList [(1, 10), (2, 20)]) (fromList [(2, "x")]))
   [(1, 10)] -}
export
difference : (Eq k, Hashable k) => HashMap k v -> HashMap k w -> HashMap k v
difference a b = fromList (filter ((k, _) => not (has k b)) (entries a))

{- | A new table holding `f va vb` for each key present in both `a` and `b`,
   the value from `a` first.

   The result shares nothing mutable with either argument.

   > entries (intersectionWith (-) (fromList [(1, 10), (2, 20)]) (fromList [(1, 3), (3, 30)]))
   [(1, 7)] -}
export
intersectionWith : (Eq k, Hashable k) =>
  (v -> w -> <e> x) ->
  HashMap k v ->
  HashMap k w ->
  <e> HashMap k x
intersectionWith f a b = fromList (intersectEntries f (entries a) b)

intersectEntries : (Eq k, Hashable k) =>
  (v -> w -> <e> x) ->
  List (k, v) ->
  HashMap k w ->
  <e> List (k, x)
intersectEntries f xs b =
  filterMap ((k, v) => map (w => (k, f v w)) (get k b)) xs

-- # Transformation

{- | A new table holding the entries for which `p key val` is true.

   `p` runs once per entry, in an unspecified order, and may have effects.
   The result shares nothing mutable with the argument. `p` sees the table as
   it was when the call began; changes `p` makes to the argument reach the
   argument only.

   > entries (filterWithKey (k _ => k > 1) (fromList [(1, 10), (2, 20)]))
   [(2, 20)] -}
export
filterWithKey : (Eq k, Hashable k) =>
  (k -> v -> <e> Bool) ->
  HashMap k v ->
  <e> HashMap k v
filterWithKey p (HashMap buckets _) =
  let snapshot = arrayCopy !buckets
  let out = arrayMakeWith (arrayLength snapshot) (i =>
    chainFilter p (arrayGetUnsafe i snapshot))
  HashMap (Ref out) (Ref (countEntries out))

chainFilter : (k -> v -> <e> Bool) -> Chain k v -> <e> Chain k v
chainFilter _ End = End
chainFilter p (Link h k v rest) =
  if p k v then Link h k v (chainFilter p rest) else chainFilter p rest

{- | A new table holding `f key val` at each key.

   `f` runs once per entry, in an unspecified order, and may have effects.
   The result shares nothing mutable with the argument. `f` sees the table as
   it was when the call began; changes `f` makes to the argument reach the
   argument only.

   > entries (mapWithKey (k v => k + v) (fromList [(1, 10)]))
   [(1, 11)] -}
export
mapWithKey : (Eq k, Hashable k) =>
  (k -> v -> <e> w) ->
  HashMap k v ->
  <e> HashMap k w
mapWithKey f (HashMap buckets _) =
  let snapshot = arrayCopy !buckets
  let out = arrayMakeWith (arrayLength snapshot) (i =>
    chainMap f (arrayGetUnsafe i snapshot))
  HashMap (Ref out) (Ref (countEntries snapshot))

chainMap : (k -> v -> <e> w) -> Chain k v -> <e> Chain k w
chainMap _ End = End
chainMap f (Link h k v rest) =
  let w = f k v
  Link h k w (chainMap f rest)

countEntries : Array (Chain k v) -> Int
countEntries arr = go 0 0
  where
    n = arrayLength arr
    go i acc
      | i >= n = acc
      | otherwise = go (i + 1) (acc + chainLength (arrayGetUnsafe i arr))

-- # Iteration

collectBuckets : Array (Chain k v) -> Int -> Int -> List (k, v) -> List (k, v)
collectBuckets arr i0 n acc0 = go i0 acc0
  where
    go i acc
      | i >= n = acc
      | otherwise = go (i + 1) (chainOnto (arrayGetUnsafe i arr) acc)

{- | The entries as pairs, in unspecified order.

   > entries (fromList [(5, 50)])
   [(5, 50)] -}
export
entries : HashMap k v -> List (k, v)
entries (HashMap buckets _) =
  collectBuckets !buckets 0 (arrayLength !buckets) []

{- | The keys, in unspecified order.

   > keys (fromList [(5, 50)])
   [5] -}
export
keys : HashMap k v -> List k
keys m = map fst (entries m)

{- | The values, in unspecified order.

   > values (fromList [(5, 50)])
   [50] -}
export
values : HashMap k v -> List v
values m = map snd (entries m)

{- | A left fold over the entries, in the order of `entries`.

   `f` runs once per entry and may have effects. It sees the table as it was
   when the call began: an entry `f` inserts or removes on the way does not
   change which entries it is given.

   > foldWithKey (acc k v => acc + k * v) 0 (fromList [(1, 10), (2, 20)])
   50 -}
export
foldWithKey : (b -> k -> v -> <e> b) -> b -> HashMap k v -> <e> b
foldWithKey f z (HashMap buckets _) =
  foldBucketsWithKey f (arrayCopy !buckets) z

-- Buckets from the last index down to 0, each front to back: the order
-- `collectBuckets` gives `entries`.
foldBucketsWithKey : (b -> k -> v -> <e> b) -> Array (Chain k v) -> b -> <e> b
foldBucketsWithKey f arr z0 = go z0 (arrayLength arr - 1)
  where
    go z next
      | next < 0 = z
      | otherwise = go (chainFold f z (arrayGetUnsafe next arr)) (next - 1)

chainFold : (b -> k -> v -> <e> b) -> b -> Chain k v -> <e> b
chainFold _ z End = z
chainFold f z (Link _ k v rest) = chainFold f (f z k v) rest

-- ── Instances ───────────────────────────────────────────────────────────

-- Walks one bucket from the value `v` on and returns the step's own
-- `ControlFlow` for its last value, so the bucket's frames are gone before
-- the next bucket starts.
foldUntilChain : (b -> v -> <e> ControlFlow b) ->
  b ->
  v ->
  Chain k v ->
  <e> ControlFlow b
foldUntilChain f z v End = f z v
foldUntilChain f z v (Link _ _ v2 rest) = match f z v
  Continue z' => foldUntilChain f z' v2 rest
  Break r => Break r

-- Visits the values in the order of `values`: buckets from the last index
-- down to 0, each bucket front to back. The depth is the bucket count plus
-- the longest bucket, not the element count.
foldUntilBuckets : (b -> v -> <e> ControlFlow b) ->
  Array (Chain k v) ->
  b ->
  <e> b
foldUntilBuckets f arr z0 = go z0 (arrayLength arr - 1)
  where
    go z next
      | next < 0 = z
      | otherwise = match arrayGetUnsafe next arr
        End => go z (next - 1)
        Link _ _ v rest => match foldUntilChain f z v rest
          Continue z' => go z' (next - 1)
          Break r => r

{- | The `Foldable` methods fold over the values, in the same unspecified
   order as `keys` and `entries`. `toList`, `length`, `elem`, `sum`, and
   `any` all work on a table, but the order they see the elements in is not
   one a caller can rely on. A step that changes the table while `foldUntil`
   runs may see the change; `fold` sees the table as it was when it started.

   > toList (fromList [(5, 50)])
   [50]
   > length (fromList [(1, 10), (2, 20)])
   2
   > isEmpty (fromList [(1, 10)] : HashMap Int Int)
   False
   > elem 20 (fromList [(1, 10), (2, 20)])
   True
   > sum (fromList [(1, 10), (2, 20)])
   30 -}
export impl Foldable (HashMap k) where
  fold f z m = fold f z (values m)
  foldRight f z m = foldRight f z (values m)
  foldUntil f z (HashMap buckets _) = foldUntilBuckets f !buckets z
  toList m = values m
  isEmpty m = size m == 0
  length m = size m

allEntriesIn : (Eq k, Eq v, Hashable k) => List (k, v) -> HashMap k v -> Bool
-- `all` with a closure costs 37% more instructions over a whole comparison.
-- lint-disable-next-line rule-list-recursion
allEntriesIn [] _ = True
allEntriesIn ((k, v) :: rest) m
  | get k m == Some v = allEntriesIn rest m
  | otherwise = False

{- | Two tables are equal when they hold the same entries, whatever their
   internal layout.

   > eq (fromList [(1, 10), (2, 20)]) (fromList [(2, 20), (1, 10)])
   True -}
export impl Eq (HashMap k v) requires Eq k, Eq v, Hashable k where
  eq a b = if size a /= size b then False else allEntriesIn (entries a) b

{- | `debug` renders a table as `fromList [(k, v), ...]` in internal order,
   so the text depends on the table's layout. Compare tables with `eq`, not
   by their rendering. -}
export impl Debug (HashMap k v) requires Debug k, Debug v where
  debug m = "fromList \{debug (entries m)}"

-- `Debug` above renders in hash order, which is layout-dependent by design.
-- `Display` may not be: a rendering that changes when the table is rebuilt
-- with the same entries is not a rendering of the value.  So `Display` sorts
-- by key, which is why it asks for `Ord k` that `Debug` does not, and the law
-- it buys is `display m == display (fromList (entries m))`.  The sort is
-- `list.sortOn fst`: one ordering routine for the whole stdlib.

-- Comma-joined `k => v` entries, mirroring `map.mdk`'s `displayMapEntries`.
displayEntries : (Display k, Display v) => List (k, v) -> String
displayEntries es =
  stringConcat (L.intersperse ", " (map ((k, v) => "\{k} => \{v}") es))

{- | `display` renders a table as `HashMap { k => v, ... }` with the entries
   in ascending key order, so the text depends only on the entries.

   > display (fromList [(2, 20), (1, 10)])
   "HashMap { 1 => 10, 2 => 20 }"
   > display (new () : HashMap Int Int)
   "HashMap {}" -}
export impl Display (HashMap k v) requires Display k, Display v, Ord k where
  display m = match L.sortOn fst (entries m)
    [] => "HashMap {}"
    es => "HashMap { \{displayEntries es} }"

{- | `m[k]` is the value at `k`.

   Panics with an index error when the key is absent; `get` is the
   `Option`-returning form.

   > (fromList [(1, 10), (2, 20)])[2]
   20 -}
export impl Index (HashMap k v) k v requires Eq k, Hashable k, Debug k where
  index m k = match get k m
    Some v => v
    None => indexError "key not found: \{debug k}"

-- ── Property tests ──────────────────────────────────────────────────────

-- LAW: `Display` must depend on the VALUE, not on the table's internal
-- layout.  Rebuilding a table from its own entries (and from those entries
-- reversed, which lands them in different buckets in a different order) must
-- not change the rendering.  This is the law the ordering choice exists for,
-- and it is what `Debug` -- documented as hash-ordered -- cannot satisfy.
prop "Display HashMap is layout-independent" (xs : List (Int, Int)) =
  let m = fromList xs
  display m == display (fromList (entries m))
    && display m == display (fromList (L.reverse (entries m)))

-- LAW: the fixed order is ascending by key, and `Display` agrees with `Eq` --
-- two tables that compare equal render identically.
prop "Display HashMap agrees with Eq and lists keys ascending" (xs : List (Int, Int)) =
  let a = fromList xs
  let b = fromList (L.reverse xs)
  ascendingKeys (L.sortOn fst (entries a)) && eq a b == (display a == display b)

ascendingKeys : Ord k => List (k, v) -> Bool
ascendingKeys [] = True
ascendingKeys (_ :: []) = True
ascendingKeys ((k1, _) :: (k2, v2) :: rest) =
  lte k1 k2 && ascendingKeys ((k2, v2) :: rest)

-- LAW: `Index` is `get` with the `None` case turned into the coded index
-- error -- i.e. for every key the table HAS, `m[k]` is exactly `get k m`'s
-- payload.  (The absent-key panic is exercised by the `Index (Map k v)`
-- convention this mirrors; a prop cannot catch a panic.)
prop "Index HashMap agrees with get on present keys" (xs : List (Int, Int)) =
  let m = fromList xs
  all (k => eq (Some m[k]) (get k m)) (keys m)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("core") ((mem "Ordering" true) (mem "Ord" false) (mem "Debug" false) (mem "Display" false) (mem "Option" false) (mem "Hashable" false) (mem "Index" false))))
(DUse false (UseAlias ("list") "L"))
(DData Private "Chain" ("k" "v") ((variant "End" (ConPos)) (variant "Link" (ConPos (TyCon "Int") (TyVar "k") (TyVar "v") (TyApp (TyApp (TyCon "Chain") (TyVar "k")) (TyVar "v"))))) ())
(DData Abstract "HashMap" ("k" "v") ((variant "HashMap" (ConPos (TyApp (TyCon "Ref") (TyApp (TyCon "Array") (TyApp (TyApp (TyCon "Chain") (TyVar "k")) (TyVar "v")))) (TyApp (TyCon "Ref") (TyCon "Int"))))) ())
(DTypeSig false "initialCapacity" (TyCon "Int"))
(DFunDef false "initialCapacity" () (ELit (LInt 8)))
(DTypeSig false "slotOf" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "slotOf" ((PVar "h") (PVar "cap")) (EApp (EApp (EVar "bitAnd") (EVar "h")) (EBinOp "-" (EVar "cap") (ELit (LInt 1)))))
(DTypeSig true "new" (TyFun (TyCon "Unit") (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v"))))
(DFunDef false "new" (PWild) (EApp (EApp (EVar "HashMap") (EApp (EVar "Ref") (EApp (EApp (EVar "arrayMake") (EVar "initialCapacity")) (EVar "End")))) (EApp (EVar "Ref") (ELit (LInt 0)))))
(DTypeSig true "fromList" (TyConstrained ((cstr "Eq" (TyVar "k")) (cstr "Hashable" (TyVar "k"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "v"))) (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v")))))
(DFunDef false "fromList" ((PVar "pairs")) (EBlock (DoLet false false (PVar "m") (EApp (EVar "new") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "insertAll") (EVar "pairs")) (EVar "m"))) (DoExpr (EVar "m"))))
(DTypeSig true "fromListWith" (TyConstrained ((cstr "Eq" (TyVar "k")) (cstr "Hashable" (TyVar "k"))) (TyFun (TyFun (TyVar "v") (TyFun (TyVar "v") (TyEffect () (Some "e") (TyVar "v")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "v"))) (TyEffect () (Some "e") (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v")))))))
(DFunDef false "fromListWith" ((PVar "f") (PVar "pairs")) (EBlock (DoLet false false (PVar "m") (EApp (EVar "new") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "insertAllWith") (EVar "f")) (EVar "pairs")) (EVar "m"))) (DoExpr (EVar "m"))))
(DTypeSig false "insertAll" (TyConstrained ((cstr "Eq" (TyVar "k")) (cstr "Hashable" (TyVar "k"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "v"))) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v")) (TyCon "Unit")))))
(DFunDef false "insertAll" ((PList) PWild) (ELit LUnit))
(DFunDef false "insertAll" ((PCons (PTuple (PVar "k") (PVar "v")) (PVar "rest")) (PVar "m")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "insertInPlace") (EVar "k")) (EVar "v")) (EVar "m"))) (DoExpr (EApp (EApp (EVar "insertAll") (EVar "rest")) (EVar "m")))))
(DTypeSig true "singleton" (TyConstrained ((cstr "Eq" (TyVar "k")) (cstr "Hashable" (TyVar "k"))) (TyFun (TyVar "k") (TyFun (TyVar "v") (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v"))))))
(DFunDef false "singleton" ((PVar "key") (PVar "val")) (EApp (EVar "fromList") (EListLit (ETuple (EVar "key") (EVar "val")))))
(DTypeSig true "size" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v")) (TyCon "Int")))
(DFunDef false "size" ((PCon "HashMap" PWild (PVar "count"))) (EUnOp "!" (EVar "count")))
(DTypeSig true "isEmpty" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v")) (TyCon "Bool")))
(DFunDef false "isEmpty" ((PVar "m")) (EBinOp "==" (EApp (EVar "size") (EVar "m")) (ELit (LInt 0))))
(DTypeSig true "get" (TyConstrained ((cstr "Eq" (TyVar "k")) (cstr "Hashable" (TyVar "k"))) (TyFun (TyVar "k") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v")) (TyApp (TyCon "Option") (TyVar "v"))))))
(DFunDef false "get" ((PVar "key") (PVar "m")) (EApp (EApp (EApp (EVar "getHashed") (EApp (EVar "hash") (EVar "key"))) (EVar "key")) (EVar "m")))
(DTypeSig false "getHashed" (TyConstrained ((cstr "Eq" (TyVar "k"))) (TyFun (TyCon "Int") (TyFun (TyVar "k") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v")) (TyApp (TyCon "Option") (TyVar "v")))))))
(DFunDef false "getHashed" ((PVar "h") (PVar "key") (PCon "HashMap" (PVar "buckets") PWild)) (EBlock (DoLet false false (PVar "arr") (EUnOp "!" (EVar "buckets"))) (DoExpr (EApp (EApp (EApp (EVar "chainGet") (EVar "h")) (EVar "key")) (EApp (EApp (EVar "arrayGetUnsafe") (EApp (EApp (EVar "slotOf") (EVar "h")) (EApp (EVar "arrayLength") (EVar "arr")))) (EVar "arr"))))))
(DTypeSig true "has" (TyConstrained ((cstr "Eq" (TyVar "k")) (cstr "Hashable" (TyVar "k"))) (TyFun (TyVar "k") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v")) (TyCon "Bool")))))
(DFunDef false "has" ((PVar "key") (PVar "m")) (EApp (EApp (EApp (EVar "hasHashed") (EApp (EVar "hash") (EVar "key"))) (EVar "key")) (EVar "m")))
(DTypeSig false "hasHashed" (TyConstrained ((cstr "Eq" (TyVar "k"))) (TyFun (TyCon "Int") (TyFun (TyVar "k") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v")) (TyCon "Bool"))))))
(DFunDef false "hasHashed" ((PVar "h") (PVar "key") (PCon "HashMap" (PVar "buckets") PWild)) (EBlock (DoLet false false (PVar "arr") (EUnOp "!" (EVar "buckets"))) (DoExpr (EApp (EApp (EApp (EVar "chainHas") (EVar "h")) (EVar "key")) (EApp (EApp (EVar "arrayGetUnsafe") (EApp (EApp (EVar "slotOf") (EVar "h")) (EApp (EVar "arrayLength") (EVar "arr")))) (EVar "arr"))))))
(DTypeSig true "getOr" (TyConstrained ((cstr "Eq" (TyVar "k")) (cstr "Hashable" (TyVar "k"))) (TyFun (TyVar "v") (TyFun (TyVar "k") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v")) (TyVar "v"))))))
(DFunDef false "getOr" ((PVar "d") (PVar "key") (PVar "m")) (EApp (EApp (EVar "optionOr") (EVar "d")) (EApp (EApp (EVar "get") (EVar "key")) (EVar "m"))))
(DTypeSig false "chainGet" (TyConstrained ((cstr "Eq" (TyVar "k"))) (TyFun (TyCon "Int") (TyFun (TyVar "k") (TyFun (TyApp (TyApp (TyCon "Chain") (TyVar "k")) (TyVar "v")) (TyApp (TyCon "Option") (TyVar "v")))))))
(DFunDef false "chainGet" (PWild PWild (PCon "End")) (EVar "None"))
(DFunDef false "chainGet" ((PVar "h") (PVar "key") (PCon "Link" (PVar "h2") (PVar "k") (PVar "v") (PVar "rest"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "h") (EVar "h2")) (EBinOp "==" (EVar "key") (EVar "k"))) (EApp (EVar "Some") (EVar "v")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "chainGet") (EVar "h")) (EVar "key")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "chainHas" (TyConstrained ((cstr "Eq" (TyVar "k"))) (TyFun (TyCon "Int") (TyFun (TyVar "k") (TyFun (TyApp (TyApp (TyCon "Chain") (TyVar "k")) (TyVar "v")) (TyCon "Bool"))))))
(DFunDef false "chainHas" (PWild PWild (PCon "End")) (EVar "False"))
(DFunDef false "chainHas" ((PVar "h") (PVar "key") (PCon "Link" (PVar "h2") (PVar "k") PWild (PVar "rest"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "h") (EVar "h2")) (EBinOp "==" (EVar "key") (EVar "k"))) (EVar "True") (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "chainHas") (EVar "h")) (EVar "key")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "chainReplace" (TyConstrained ((cstr "Eq" (TyVar "k"))) (TyFun (TyCon "Int") (TyFun (TyVar "k") (TyFun (TyVar "v") (TyFun (TyApp (TyApp (TyCon "Chain") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Chain") (TyVar "k")) (TyVar "v"))))))))
(DFunDef false "chainReplace" (PWild PWild PWild (PCon "End")) (EVar "End"))
(DFunDef false "chainReplace" ((PVar "h") (PVar "key") (PVar "val") (PCon "Link" (PVar "h2") (PVar "k") (PVar "v") (PVar "rest"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "h") (EVar "h2")) (EBinOp "==" (EVar "key") (EVar "k"))) (EApp (EApp (EApp (EApp (EVar "Link") (EVar "h")) (EVar "key")) (EVar "val")) (EVar "rest")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "Link") (EVar "h2")) (EVar "k")) (EVar "v")) (EApp (EApp (EApp (EApp (EVar "chainReplace") (EVar "h")) (EVar "key")) (EVar "val")) (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "chainRemove" (TyConstrained ((cstr "Eq" (TyVar "k"))) (TyFun (TyCon "Int") (TyFun (TyVar "k") (TyFun (TyApp (TyApp (TyCon "Chain") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Chain") (TyVar "k")) (TyVar "v")))))))
(DFunDef false "chainRemove" (PWild PWild (PCon "End")) (EVar "End"))
(DFunDef false "chainRemove" ((PVar "h") (PVar "key") (PCon "Link" (PVar "h2") (PVar "k") (PVar "v") (PVar "rest"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "h") (EVar "h2")) (EBinOp "==" (EVar "key") (EVar "k"))) (EVar "rest") (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "Link") (EVar "h2")) (EVar "k")) (EVar "v")) (EApp (EApp (EApp (EVar "chainRemove") (EVar "h")) (EVar "key")) (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "chainLength" (TyFun (TyApp (TyApp (TyCon "Chain") (TyVar "k")) (TyVar "v")) (TyCon "Int")))
(DFunDef false "chainLength" ((PVar "chain0")) (ELetGroup ((lgb "go" (clause ((PCon "End") (PVar "n")) (EVar "n")) (clause ((PCon "Link" PWild PWild PWild (PVar "rest")) (PVar "n")) (EApp (EApp (EVar "go") (EVar "rest")) (EBinOp "+" (EVar "n") (ELit (LInt 1))))))) (EApp (EApp (EVar "go") (EVar "chain0")) (ELit (LInt 0)))))
(DTypeSig false "chainOnto" (TyFun (TyApp (TyApp (TyCon "Chain") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "v"))) (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "v"))))))
(DFunDef false "chainOnto" ((PCon "End") (PVar "acc")) (EVar "acc"))
(DFunDef false "chainOnto" ((PCon "Link" PWild (PVar "k") (PVar "v") (PVar "rest")) (PVar "acc")) (EBinOp "::" (ETuple (EVar "k") (EVar "v")) (EApp (EApp (EVar "chainOnto") (EVar "rest")) (EVar "acc"))))
(DTypeSig true "insertInPlace" (TyConstrained ((cstr "Eq" (TyVar "k")) (cstr "Hashable" (TyVar "k"))) (TyFun (TyVar "k") (TyFun (TyVar "v") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v")) (TyCon "Unit"))))))
(DFunDef false "insertInPlace" ((PVar "key") (PVar "val") (PVar "m")) (EApp (EApp (EApp (EApp (EVar "insertHashed") (EApp (EVar "hash") (EVar "key"))) (EVar "key")) (EVar "val")) (EVar "m")))
(DTypeSig false "insertHashed" (TyConstrained ((cstr "Eq" (TyVar "k"))) (TyFun (TyCon "Int") (TyFun (TyVar "k") (TyFun (TyVar "v") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v")) (TyCon "Unit")))))))
(DFunDef false "insertHashed" ((PVar "h") (PVar "key") (PVar "val") (PCon "HashMap" (PVar "buckets") (PVar "count"))) (EBlock (DoLet false false (PVar "arr") (EUnOp "!" (EVar "buckets"))) (DoLet false false (PVar "idx") (EApp (EApp (EVar "slotOf") (EVar "h")) (EApp (EVar "arrayLength") (EVar "arr")))) (DoLet false false (PVar "chain") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "idx")) (EVar "arr"))) (DoExpr (EIf (EApp (EApp (EApp (EVar "chainHas") (EVar "h")) (EVar "key")) (EVar "chain")) (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "idx")) (EApp (EApp (EApp (EApp (EVar "chainReplace") (EVar "h")) (EVar "key")) (EVar "val")) (EVar "chain"))) (EVar "arr")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "idx")) (EApp (EApp (EApp (EApp (EVar "Link") (EVar "h")) (EVar "key")) (EVar "val")) (EVar "chain"))) (EVar "arr"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "count")) (EBinOp "+" (EUnOp "!" (EVar "count")) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "maybeResize") (EVar "buckets")) (EVar "count"))))))))
(DTypeSig false "maybeResize" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Array") (TyApp (TyApp (TyCon "Chain") (TyVar "k")) (TyVar "v")))) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyCon "Unit"))))
(DFunDef false "maybeResize" ((PVar "buckets") (PVar "count")) (EIf (EBinOp ">" (EBinOp "*" (EUnOp "!" (EVar "count")) (ELit (LInt 4))) (EBinOp "*" (EApp (EVar "arrayLength") (EUnOp "!" (EVar "buckets"))) (ELit (LInt 3)))) (EApp (EVar "resize") (EVar "buckets")) (EIf (EVar "otherwise") (ELit LUnit) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "resize" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Array") (TyApp (TyApp (TyCon "Chain") (TyVar "k")) (TyVar "v")))) (TyCon "Unit")))
(DFunDef false "resize" ((PVar "buckets")) (EBlock (DoLet false false (PVar "old") (EUnOp "!" (EVar "buckets"))) (DoLet false false (PVar "fresh") (EApp (EApp (EVar "arrayMake") (EBinOp "*" (EApp (EVar "arrayLength") (EVar "old")) (ELit (LInt 2)))) (EVar "End"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "moveAll") (EVar "old")) (ELit (LInt 0))) (EApp (EVar "arrayLength") (EVar "old"))) (EVar "fresh"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "buckets")) (EVar "fresh")))))
(DTypeSig false "moveAll" (TyFun (TyApp (TyCon "Array") (TyApp (TyApp (TyCon "Chain") (TyVar "k")) (TyVar "v"))) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyApp (TyApp (TyCon "Chain") (TyVar "k")) (TyVar "v"))) (TyCon "Unit"))))))
(DFunDef false "moveAll" ((PVar "old") (PVar "i0") (PVar "n") (PVar "fresh")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (ELit LUnit) (EIf (EVar "otherwise") (EBlock (DoExpr (EApp (EApp (EVar "moveChain") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "old"))) (EVar "fresh"))) (DoExpr (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "moveChain" (TyFun (TyApp (TyApp (TyCon "Chain") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyCon "Array") (TyApp (TyApp (TyCon "Chain") (TyVar "k")) (TyVar "v"))) (TyCon "Unit"))))
(DFunDef false "moveChain" ((PCon "End") PWild) (ELit LUnit))
(DFunDef false "moveChain" ((PCon "Link" (PVar "h") (PVar "k") (PVar "v") (PVar "rest")) (PVar "fresh")) (EBlock (DoLet false false (PVar "idx") (EApp (EApp (EVar "slotOf") (EVar "h")) (EApp (EVar "arrayLength") (EVar "fresh")))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "idx")) (EApp (EApp (EApp (EApp (EVar "Link") (EVar "h")) (EVar "k")) (EVar "v")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "idx")) (EVar "fresh")))) (EVar "fresh"))) (DoExpr (EApp (EApp (EVar "moveChain") (EVar "rest")) (EVar "fresh")))))
(DTypeSig true "insertWithInPlace" (TyConstrained ((cstr "Eq" (TyVar "k")) (cstr "Hashable" (TyVar "k"))) (TyFun (TyFun (TyVar "v") (TyFun (TyVar "v") (TyEffect () (Some "e") (TyVar "v")))) (TyFun (TyVar "k") (TyFun (TyVar "v") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v")) (TyEffect () (Some "e") (TyCon "Unit"))))))))
(DFunDef false "insertWithInPlace" ((PVar "f") (PVar "key") (PVar "val") (PVar "m")) (EBlock (DoLet false false (PVar "h") (EApp (EVar "hash") (EVar "key"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "getHashed") (EVar "h")) (EVar "key")) (EVar "m")) (arm (PCon "Some" (PVar "old")) () (EApp (EApp (EApp (EApp (EVar "insertHashed") (EVar "h")) (EVar "key")) (EApp (EApp (EVar "f") (EVar "val")) (EVar "old"))) (EVar "m"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "insertHashed") (EVar "h")) (EVar "key")) (EVar "val")) (EVar "m")))))))
(DTypeSig true "adjustInPlace" (TyConstrained ((cstr "Eq" (TyVar "k")) (cstr "Hashable" (TyVar "k"))) (TyFun (TyFun (TyVar "v") (TyEffect () (Some "e") (TyVar "v"))) (TyFun (TyVar "k") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v")) (TyEffect () (Some "e") (TyCon "Unit")))))))
(DFunDef false "adjustInPlace" ((PVar "f") (PVar "key") (PVar "m")) (EBlock (DoLet false false (PVar "h") (EApp (EVar "hash") (EVar "key"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "getHashed") (EVar "h")) (EVar "key")) (EVar "m")) (arm (PCon "Some" (PVar "old")) () (EApp (EApp (EApp (EApp (EVar "insertHashed") (EVar "h")) (EVar "key")) (EApp (EVar "f") (EVar "old"))) (EVar "m"))) (arm (PCon "None") () (ELit LUnit))))))
(DTypeSig true "alterInPlace" (TyConstrained ((cstr "Eq" (TyVar "k")) (cstr "Hashable" (TyVar "k"))) (TyFun (TyFun (TyApp (TyCon "Option") (TyVar "v")) (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyVar "v")))) (TyFun (TyVar "k") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v")) (TyEffect () (Some "e") (TyCon "Unit")))))))
(DFunDef false "alterInPlace" ((PVar "f") (PVar "key") (PVar "m")) (EBlock (DoLet false false (PVar "h") (EApp (EVar "hash") (EVar "key"))) (DoExpr (EMatch (EApp (EVar "f") (EApp (EApp (EApp (EVar "getHashed") (EVar "h")) (EVar "key")) (EVar "m"))) (arm (PCon "Some" (PVar "v")) () (EApp (EApp (EApp (EApp (EVar "insertHashed") (EVar "h")) (EVar "key")) (EVar "v")) (EVar "m"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "deleteHashed") (EVar "h")) (EVar "key")) (EVar "m")))))))
(DTypeSig true "getOrInsertWithInPlace" (TyConstrained ((cstr "Eq" (TyVar "k")) (cstr "Hashable" (TyVar "k"))) (TyFun (TyFun (TyVar "k") (TyEffect () (Some "e") (TyVar "v"))) (TyFun (TyVar "k") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v")) (TyEffect () (Some "e") (TyVar "v")))))))
(DFunDef false "getOrInsertWithInPlace" ((PVar "f") (PVar "key") (PVar "m")) (EBlock (DoLet false false (PVar "h") (EApp (EVar "hash") (EVar "key"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "getHashed") (EVar "h")) (EVar "key")) (EVar "m")) (arm (PCon "Some" (PVar "v")) () (EVar "v")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "v") (EApp (EVar "f") (EVar "key"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "insertHashed") (EVar "h")) (EVar "key")) (EVar "v")) (EVar "m"))) (DoExpr (EVar "v"))))))))
(DTypeSig true "deleteInPlace" (TyConstrained ((cstr "Eq" (TyVar "k")) (cstr "Hashable" (TyVar "k"))) (TyFun (TyVar "k") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v")) (TyCon "Unit")))))
(DFunDef false "deleteInPlace" ((PVar "key") (PVar "m")) (EApp (EApp (EApp (EVar "deleteHashed") (EApp (EVar "hash") (EVar "key"))) (EVar "key")) (EVar "m")))
(DTypeSig false "deleteHashed" (TyConstrained ((cstr "Eq" (TyVar "k"))) (TyFun (TyCon "Int") (TyFun (TyVar "k") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v")) (TyCon "Unit"))))))
(DFunDef false "deleteHashed" ((PVar "h") (PVar "key") (PCon "HashMap" (PVar "buckets") (PVar "count"))) (EBlock (DoLet false false (PVar "arr") (EUnOp "!" (EVar "buckets"))) (DoLet false false (PVar "idx") (EApp (EApp (EVar "slotOf") (EVar "h")) (EApp (EVar "arrayLength") (EVar "arr")))) (DoLet false false (PVar "chain") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "idx")) (EVar "arr"))) (DoExpr (EIf (EApp (EApp (EApp (EVar "chainHas") (EVar "h")) (EVar "key")) (EVar "chain")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "idx")) (EApp (EApp (EApp (EVar "chainRemove") (EVar "h")) (EVar "key")) (EVar "chain"))) (EVar "arr"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "count")) (EBinOp "-" (EUnOp "!" (EVar "count")) (ELit (LInt 1)))))) (ELit LUnit)))))
(DTypeSig true "clearInPlace" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v")) (TyCon "Unit")))
(DFunDef false "clearInPlace" ((PCon "HashMap" (PVar "buckets") (PVar "count"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "buckets")) (EApp (EApp (EVar "arrayMake") (EVar "initialCapacity")) (EVar "End")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "count")) (ELit (LInt 0))))))
(DTypeSig true "union" (TyConstrained ((cstr "Eq" (TyVar "k")) (cstr "Hashable" (TyVar "k"))) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v"))))))
(DFunDef false "union" ((PVar "a") (PVar "b")) (EApp (EApp (EApp (EVar "unionWith") (EVar "const")) (EVar "a")) (EVar "b")))
(DTypeSig true "unionWith" (TyConstrained ((cstr "Eq" (TyVar "k")) (cstr "Hashable" (TyVar "k"))) (TyFun (TyFun (TyVar "v") (TyFun (TyVar "v") (TyEffect () (Some "e") (TyVar "v")))) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v")) (TyEffect () (Some "e") (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v"))))))))
(DFunDef false "unionWith" ((PVar "f") (PVar "a") (PVar "b")) (EBlock (DoLet false false (PVar "m") (EApp (EVar "fromList") (EApp (EVar "entries") (EVar "b")))) (DoExpr (EApp (EApp (EApp (EVar "insertAllWith") (EVar "f")) (EApp (EVar "entries") (EVar "a"))) (EVar "m"))) (DoExpr (EVar "m"))))
(DTypeSig false "insertAllWith" (TyConstrained ((cstr "Eq" (TyVar "k")) (cstr "Hashable" (TyVar "k"))) (TyFun (TyFun (TyVar "v") (TyFun (TyVar "v") (TyEffect () (Some "e") (TyVar "v")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "v"))) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v")) (TyEffect () (Some "e") (TyCon "Unit")))))))
(DFunDef false "insertAllWith" ((PVar "f") (PVar "xs0") (PVar "m")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PTuple (PVar "k") (PVar "v")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "insertWithInPlace") (EVar "f")) (EVar "k")) (EVar "v")) (EVar "m"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "difference" (TyConstrained ((cstr "Eq" (TyVar "k")) (cstr "Hashable" (TyVar "k"))) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "w")) (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v"))))))
(DFunDef false "difference" ((PVar "a") (PVar "b")) (EApp (EVar "fromList") (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "k") PWild)) (EApp (EVar "not") (EApp (EApp (EVar "has") (EVar "k")) (EVar "b"))))) (EApp (EVar "entries") (EVar "a")))))
(DTypeSig true "intersectionWith" (TyConstrained ((cstr "Eq" (TyVar "k")) (cstr "Hashable" (TyVar "k"))) (TyFun (TyFun (TyVar "v") (TyFun (TyVar "w") (TyEffect () (Some "e") (TyVar "x")))) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "w")) (TyEffect () (Some "e") (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "x"))))))))
(DFunDef false "intersectionWith" ((PVar "f") (PVar "a") (PVar "b")) (EApp (EVar "fromList") (EApp (EApp (EApp (EVar "intersectEntries") (EVar "f")) (EApp (EVar "entries") (EVar "a"))) (EVar "b"))))
(DTypeSig false "intersectEntries" (TyConstrained ((cstr "Eq" (TyVar "k")) (cstr "Hashable" (TyVar "k"))) (TyFun (TyFun (TyVar "v") (TyFun (TyVar "w") (TyEffect () (Some "e") (TyVar "x")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "v"))) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "w")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "x")))))))))
(DFunDef false "intersectEntries" ((PVar "f") (PVar "xs") (PVar "b")) (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "k") (PVar "v"))) (EApp (EApp (EVar "map") (ELam ((PVar "w")) (ETuple (EVar "k") (EApp (EApp (EVar "f") (EVar "v")) (EVar "w"))))) (EApp (EApp (EVar "get") (EVar "k")) (EVar "b"))))) (EVar "xs")))
(DTypeSig true "filterWithKey" (TyConstrained ((cstr "Eq" (TyVar "k")) (cstr "Hashable" (TyVar "k"))) (TyFun (TyFun (TyVar "k") (TyFun (TyVar "v") (TyEffect () (Some "e") (TyCon "Bool")))) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v")) (TyEffect () (Some "e") (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v")))))))
(DFunDef false "filterWithKey" ((PVar "p") (PCon "HashMap" (PVar "buckets") PWild)) (EBlock (DoLet false false (PVar "snapshot") (EApp (EVar "arrayCopy") (EUnOp "!" (EVar "buckets")))) (DoLet false false (PVar "out") (EApp (EApp (EVar "arrayMakeWith") (EApp (EVar "arrayLength") (EVar "snapshot"))) (ELam ((PVar "i")) (EApp (EApp (EVar "chainFilter") (EVar "p")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "snapshot")))))) (DoExpr (EApp (EApp (EVar "HashMap") (EApp (EVar "Ref") (EVar "out"))) (EApp (EVar "Ref") (EApp (EVar "countEntries") (EVar "out")))))))
(DTypeSig false "chainFilter" (TyFun (TyFun (TyVar "k") (TyFun (TyVar "v") (TyEffect () (Some "e") (TyCon "Bool")))) (TyFun (TyApp (TyApp (TyCon "Chain") (TyVar "k")) (TyVar "v")) (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Chain") (TyVar "k")) (TyVar "v"))))))
(DFunDef false "chainFilter" (PWild (PCon "End")) (EVar "End"))
(DFunDef false "chainFilter" ((PVar "p") (PCon "Link" (PVar "h") (PVar "k") (PVar "v") (PVar "rest"))) (EIf (EApp (EApp (EVar "p") (EVar "k")) (EVar "v")) (EApp (EApp (EApp (EApp (EVar "Link") (EVar "h")) (EVar "k")) (EVar "v")) (EApp (EApp (EVar "chainFilter") (EVar "p")) (EVar "rest"))) (EApp (EApp (EVar "chainFilter") (EVar "p")) (EVar "rest"))))
(DTypeSig true "mapWithKey" (TyConstrained ((cstr "Eq" (TyVar "k")) (cstr "Hashable" (TyVar "k"))) (TyFun (TyFun (TyVar "k") (TyFun (TyVar "v") (TyEffect () (Some "e") (TyVar "w")))) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v")) (TyEffect () (Some "e") (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "w")))))))
(DFunDef false "mapWithKey" ((PVar "f") (PCon "HashMap" (PVar "buckets") PWild)) (EBlock (DoLet false false (PVar "snapshot") (EApp (EVar "arrayCopy") (EUnOp "!" (EVar "buckets")))) (DoLet false false (PVar "out") (EApp (EApp (EVar "arrayMakeWith") (EApp (EVar "arrayLength") (EVar "snapshot"))) (ELam ((PVar "i")) (EApp (EApp (EVar "chainMap") (EVar "f")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "snapshot")))))) (DoExpr (EApp (EApp (EVar "HashMap") (EApp (EVar "Ref") (EVar "out"))) (EApp (EVar "Ref") (EApp (EVar "countEntries") (EVar "snapshot")))))))
(DTypeSig false "chainMap" (TyFun (TyFun (TyVar "k") (TyFun (TyVar "v") (TyEffect () (Some "e") (TyVar "w")))) (TyFun (TyApp (TyApp (TyCon "Chain") (TyVar "k")) (TyVar "v")) (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Chain") (TyVar "k")) (TyVar "w"))))))
(DFunDef false "chainMap" (PWild (PCon "End")) (EVar "End"))
(DFunDef false "chainMap" ((PVar "f") (PCon "Link" (PVar "h") (PVar "k") (PVar "v") (PVar "rest"))) (EBlock (DoLet false false (PVar "w") (EApp (EApp (EVar "f") (EVar "k")) (EVar "v"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "Link") (EVar "h")) (EVar "k")) (EVar "w")) (EApp (EApp (EVar "chainMap") (EVar "f")) (EVar "rest"))))))
(DTypeSig false "countEntries" (TyFun (TyApp (TyCon "Array") (TyApp (TyApp (TyCon "Chain") (TyVar "k")) (TyVar "v"))) (TyCon "Int")))
(DFunDef false "countEntries" ((PVar "arr")) (ELetGroup ((lgb "n" (clause () (EApp (EVar "arrayLength") (EVar "arr")))) (lgb "go" (clause ((PVar "i") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "acc") (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "acc") (EApp (EVar "chainLength") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (ELit (LInt 0)))))
(DTypeSig false "collectBuckets" (TyFun (TyApp (TyCon "Array") (TyApp (TyApp (TyCon "Chain") (TyVar "k")) (TyVar "v"))) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "v"))) (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "v"))))))))
(DFunDef false "collectBuckets" ((PVar "arr") (PVar "i0") (PVar "n") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "acc") (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EApp (EVar "chainOnto") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (EVar "acc"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "acc0"))))
(DTypeSig true "entries" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v")) (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "v")))))
(DFunDef false "entries" ((PCon "HashMap" (PVar "buckets") PWild)) (EApp (EApp (EApp (EApp (EVar "collectBuckets") (EUnOp "!" (EVar "buckets"))) (ELit (LInt 0))) (EApp (EVar "arrayLength") (EUnOp "!" (EVar "buckets")))) (EListLit)))
(DTypeSig true "keys" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v")) (TyApp (TyCon "List") (TyVar "k"))))
(DFunDef false "keys" ((PVar "m")) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EVar "entries") (EVar "m"))))
(DTypeSig true "values" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v")) (TyApp (TyCon "List") (TyVar "v"))))
(DFunDef false "values" ((PVar "m")) (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EVar "entries") (EVar "m"))))
(DTypeSig true "foldWithKey" (TyFun (TyFun (TyVar "b") (TyFun (TyVar "k") (TyFun (TyVar "v") (TyEffect () (Some "e") (TyVar "b"))))) (TyFun (TyVar "b") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v")) (TyEffect () (Some "e") (TyVar "b"))))))
(DFunDef false "foldWithKey" ((PVar "f") (PVar "z") (PCon "HashMap" (PVar "buckets") PWild)) (EApp (EApp (EApp (EVar "foldBucketsWithKey") (EVar "f")) (EApp (EVar "arrayCopy") (EUnOp "!" (EVar "buckets")))) (EVar "z")))
(DTypeSig false "foldBucketsWithKey" (TyFun (TyFun (TyVar "b") (TyFun (TyVar "k") (TyFun (TyVar "v") (TyEffect () (Some "e") (TyVar "b"))))) (TyFun (TyApp (TyCon "Array") (TyApp (TyApp (TyCon "Chain") (TyVar "k")) (TyVar "v"))) (TyFun (TyVar "b") (TyEffect () (Some "e") (TyVar "b"))))))
(DFunDef false "foldBucketsWithKey" ((PVar "f") (PVar "arr") (PVar "z0")) (ELetGroup ((lgb "go" (clause ((PVar "z") (PVar "next")) (EIf (EBinOp "<" (EVar "next") (ELit (LInt 0))) (EVar "z") (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "chainFold") (EVar "f")) (EVar "z")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "next")) (EVar "arr")))) (EBinOp "-" (EVar "next") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "z0")) (EBinOp "-" (EApp (EVar "arrayLength") (EVar "arr")) (ELit (LInt 1))))))
(DTypeSig false "chainFold" (TyFun (TyFun (TyVar "b") (TyFun (TyVar "k") (TyFun (TyVar "v") (TyEffect () (Some "e") (TyVar "b"))))) (TyFun (TyVar "b") (TyFun (TyApp (TyApp (TyCon "Chain") (TyVar "k")) (TyVar "v")) (TyEffect () (Some "e") (TyVar "b"))))))
(DFunDef false "chainFold" (PWild (PVar "z") (PCon "End")) (EVar "z"))
(DFunDef false "chainFold" ((PVar "f") (PVar "z") (PCon "Link" PWild (PVar "k") (PVar "v") (PVar "rest"))) (EApp (EApp (EApp (EVar "chainFold") (EVar "f")) (EApp (EApp (EApp (EVar "f") (EVar "z")) (EVar "k")) (EVar "v"))) (EVar "rest")))
(DTypeSig false "foldUntilChain" (TyFun (TyFun (TyVar "b") (TyFun (TyVar "v") (TyEffect () (Some "e") (TyApp (TyCon "ControlFlow") (TyVar "b"))))) (TyFun (TyVar "b") (TyFun (TyVar "v") (TyFun (TyApp (TyApp (TyCon "Chain") (TyVar "k")) (TyVar "v")) (TyEffect () (Some "e") (TyApp (TyCon "ControlFlow") (TyVar "b"))))))))
(DFunDef false "foldUntilChain" ((PVar "f") (PVar "z") (PVar "v") (PCon "End")) (EApp (EApp (EVar "f") (EVar "z")) (EVar "v")))
(DFunDef false "foldUntilChain" ((PVar "f") (PVar "z") (PVar "v") (PCon "Link" PWild PWild (PVar "v2") (PVar "rest"))) (EMatch (EApp (EApp (EVar "f") (EVar "z")) (EVar "v")) (arm (PCon "Continue" (PVar "z'")) () (EApp (EApp (EApp (EApp (EVar "foldUntilChain") (EVar "f")) (EVar "z'")) (EVar "v2")) (EVar "rest"))) (arm (PCon "Break" (PVar "r")) () (EApp (EVar "Break") (EVar "r")))))
(DTypeSig false "foldUntilBuckets" (TyFun (TyFun (TyVar "b") (TyFun (TyVar "v") (TyEffect () (Some "e") (TyApp (TyCon "ControlFlow") (TyVar "b"))))) (TyFun (TyApp (TyCon "Array") (TyApp (TyApp (TyCon "Chain") (TyVar "k")) (TyVar "v"))) (TyFun (TyVar "b") (TyEffect () (Some "e") (TyVar "b"))))))
(DFunDef false "foldUntilBuckets" ((PVar "f") (PVar "arr") (PVar "z0")) (ELetGroup ((lgb "go" (clause ((PVar "z") (PVar "next")) (EIf (EBinOp "<" (EVar "next") (ELit (LInt 0))) (EVar "z") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "arrayGetUnsafe") (EVar "next")) (EVar "arr")) (arm (PCon "End") () (EApp (EApp (EVar "go") (EVar "z")) (EBinOp "-" (EVar "next") (ELit (LInt 1))))) (arm (PCon "Link" PWild PWild (PVar "v") (PVar "rest")) () (EMatch (EApp (EApp (EApp (EApp (EVar "foldUntilChain") (EVar "f")) (EVar "z")) (EVar "v")) (EVar "rest")) (arm (PCon "Continue" (PVar "z'")) () (EApp (EApp (EVar "go") (EVar "z'")) (EBinOp "-" (EVar "next") (ELit (LInt 1))))) (arm (PCon "Break" (PVar "r")) () (EVar "r"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "z0")) (EBinOp "-" (EApp (EVar "arrayLength") (EVar "arr")) (ELit (LInt 1))))))
(DImpl true "Foldable" ((TyApp (TyCon "HashMap") (TyVar "k"))) () ((im "fold" ((PVar "f") (PVar "z") (PVar "m")) (EApp (EApp (EApp (EVar "fold") (EVar "f")) (EVar "z")) (EApp (EVar "values") (EVar "m")))) (im "foldRight" ((PVar "f") (PVar "z") (PVar "m")) (EApp (EApp (EApp (EVar "foldRight") (EVar "f")) (EVar "z")) (EApp (EVar "values") (EVar "m")))) (im "foldUntil" ((PVar "f") (PVar "z") (PCon "HashMap" (PVar "buckets") PWild)) (EApp (EApp (EApp (EVar "foldUntilBuckets") (EVar "f")) (EUnOp "!" (EVar "buckets"))) (EVar "z"))) (im "toList" ((PVar "m")) (EApp (EVar "values") (EVar "m"))) (im "isEmpty" ((PVar "m")) (EBinOp "==" (EApp (EVar "size") (EVar "m")) (ELit (LInt 0)))) (im "length" ((PVar "m")) (EApp (EVar "size") (EVar "m")))))
(DTypeSig false "allEntriesIn" (TyConstrained ((cstr "Eq" (TyVar "k")) (cstr "Eq" (TyVar "v")) (cstr "Hashable" (TyVar "k"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "v"))) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v")) (TyCon "Bool")))))
(DFunDef false "allEntriesIn" ((PList) PWild) (EVar "True"))
(DFunDef false "allEntriesIn" ((PCons (PTuple (PVar "k") (PVar "v")) (PVar "rest")) (PVar "m")) (EIf (EBinOp "==" (EApp (EApp (EVar "get") (EVar "k")) (EVar "m")) (EApp (EVar "Some") (EVar "v"))) (EApp (EApp (EVar "allEntriesIn") (EVar "rest")) (EVar "m")) (EIf (EVar "otherwise") (EVar "False") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DImpl true "Eq" ((TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v"))) ((req "Eq" ((TyVar "k"))) (req "Eq" ((TyVar "v"))) (req "Hashable" ((TyVar "k")))) ((im "eq" ((PVar "a") (PVar "b")) (EIf (EBinOp "/=" (EApp (EVar "size") (EVar "a")) (EApp (EVar "size") (EVar "b"))) (EVar "False") (EApp (EApp (EVar "allEntriesIn") (EApp (EVar "entries") (EVar "a"))) (EVar "b"))))))
(DImpl true "Debug" ((TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v"))) ((req "Debug" ((TyVar "k"))) (req "Debug" ((TyVar "v")))) ((im "debug" ((PVar "m")) (EBinOp "++" (EBinOp "++" (ELit (LString "fromList ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EApp (EVar "entries") (EVar "m"))))) (ELit (LString ""))))))
(DTypeSig false "displayEntries" (TyConstrained ((cstr "Display" (TyVar "k")) (cstr "Display" (TyVar "v"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "v"))) (TyCon "String"))))
(DFunDef false "displayEntries" ((PVar "es")) (EApp (EVar "stringConcat") (EApp (EApp (EVar "L.intersperse") (ELit (LString ", "))) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "k") (PVar "v"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString " => "))) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString ""))))) (EVar "es")))))
(DImpl true "Display" ((TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v"))) ((req "Display" ((TyVar "k"))) (req "Display" ((TyVar "v"))) (req "Ord" ((TyVar "k")))) ((im "display" ((PVar "m")) (EMatch (EApp (EApp (EVar "L.sortOn") (EVar "fst")) (EApp (EVar "entries") (EVar "m"))) (arm (PList) () (ELit (LString "HashMap {}"))) (arm (PVar "es") () (EBinOp "++" (EBinOp "++" (ELit (LString "HashMap { ")) (EApp (EVar "$core.display") (EApp (EVar "displayEntries") (EVar "es")))) (ELit (LString " }"))))))))
(DImpl true "Index" ((TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v")) (TyVar "k") (TyVar "v")) ((req "Eq" ((TyVar "k"))) (req "Hashable" ((TyVar "k"))) (req "Debug" ((TyVar "k")))) ((im "index" ((PVar "m") (PVar "k")) (EMatch (EApp (EApp (EVar "get") (EVar "k")) (EVar "m")) (arm (PCon "Some" (PVar "v")) () (EVar "v")) (arm (PCon "None") () (EApp (EVar "indexError") (EBinOp "++" (EBinOp "++" (ELit (LString "key not found: ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "k")))) (ELit (LString "")))))))))
(DProp false "Display HashMap is layout-independent" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "m") (EApp (EVar "fromList") (EVar "xs"))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EVar "display") (EVar "m")) (EApp (EVar "display") (EApp (EVar "fromList") (EApp (EVar "entries") (EVar "m"))))) (EBinOp "==" (EApp (EVar "display") (EVar "m")) (EApp (EVar "display") (EApp (EVar "fromList") (EApp (EVar "L.reverse") (EApp (EVar "entries") (EVar "m"))))))))))
(DProp false "Display HashMap agrees with Eq and lists keys ascending" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "a") (EApp (EVar "fromList") (EVar "xs"))) (DoLet false false (PVar "b") (EApp (EVar "fromList") (EApp (EVar "L.reverse") (EVar "xs")))) (DoExpr (EBinOp "&&" (EApp (EVar "ascendingKeys") (EApp (EApp (EVar "L.sortOn") (EVar "fst")) (EApp (EVar "entries") (EVar "a")))) (EBinOp "==" (EApp (EApp (EVar "eq") (EVar "a")) (EVar "b")) (EBinOp "==" (EApp (EVar "display") (EVar "a")) (EApp (EVar "display") (EVar "b"))))))))
(DTypeSig false "ascendingKeys" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "v"))) (TyCon "Bool"))))
(DFunDef false "ascendingKeys" ((PList)) (EVar "True"))
(DFunDef false "ascendingKeys" ((PCons PWild (PList))) (EVar "True"))
(DFunDef false "ascendingKeys" ((PCons (PTuple (PVar "k1") PWild) (PCons (PTuple (PVar "k2") (PVar "v2")) (PVar "rest")))) (EBinOp "&&" (EApp (EApp (EVar "lte") (EVar "k1")) (EVar "k2")) (EApp (EVar "ascendingKeys") (EBinOp "::" (ETuple (EVar "k2") (EVar "v2")) (EVar "rest")))))
(DProp false "Index HashMap agrees with get on present keys" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "m") (EApp (EVar "fromList") (EVar "xs"))) (DoExpr (EApp (EApp (EVar "all") (ELam ((PVar "k")) (EApp (EApp (EVar "eq") (EApp (EVar "Some") (EApp (EApp (EVar "$core.index") (EVar "m")) (EVar "k")))) (EApp (EApp (EVar "get") (EVar "k")) (EVar "m"))))) (EApp (EVar "keys") (EVar "m"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("core") ((mem "Ordering" true) (mem "Ord" false) (mem "Debug" false) (mem "Display" false) (mem "Option" false) (mem "Hashable" false) (mem "Index" false))))
(DUse false (UseAlias ("list") "L"))
(DData Private "Chain" ("k" "v") ((variant "End" (ConPos)) (variant "Link" (ConPos (TyCon "Int") (TyVar "k") (TyVar "v") (TyApp (TyApp (TyCon "Chain") (TyVar "k")) (TyVar "v"))))) ())
(DData Abstract "HashMap" ("k" "v") ((variant "HashMap" (ConPos (TyApp (TyCon "Ref") (TyApp (TyCon "Array") (TyApp (TyApp (TyCon "Chain") (TyVar "k")) (TyVar "v")))) (TyApp (TyCon "Ref") (TyCon "Int"))))) ())
(DTypeSig false "initialCapacity" (TyCon "Int"))
(DFunDef false "initialCapacity" () (ELit (LInt 8)))
(DTypeSig false "slotOf" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "slotOf" ((PVar "h") (PVar "cap")) (EApp (EApp (EVar "bitAnd") (EVar "h")) (EBinOp "-" (EVar "cap") (ELit (LInt 1)))))
(DTypeSig true "new" (TyFun (TyCon "Unit") (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v"))))
(DFunDef false "new" (PWild) (EApp (EApp (EVar "HashMap") (EApp (EVar "Ref") (EApp (EApp (EVar "arrayMake") (EVar "initialCapacity")) (EVar "End")))) (EApp (EVar "Ref") (ELit (LInt 0)))))
(DTypeSig true "fromList" (TyConstrained ((cstr "Eq" (TyVar "k")) (cstr "Hashable" (TyVar "k"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "v"))) (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v")))))
(DFunDef false "fromList" ((PVar "pairs")) (EBlock (DoLet false false (PVar "m") (EApp (EVar "new") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "insertAll") (EVar "pairs")) (EVar "m"))) (DoExpr (EVar "m"))))
(DTypeSig true "fromListWith" (TyConstrained ((cstr "Eq" (TyVar "k")) (cstr "Hashable" (TyVar "k"))) (TyFun (TyFun (TyVar "v") (TyFun (TyVar "v") (TyEffect () (Some "e") (TyVar "v")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "v"))) (TyEffect () (Some "e") (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v")))))))
(DFunDef false "fromListWith" ((PVar "f") (PVar "pairs")) (EBlock (DoLet false false (PVar "m") (EApp (EVar "new") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EDictApp "insertAllWith") (EVar "f")) (EVar "pairs")) (EVar "m"))) (DoExpr (EVar "m"))))
(DTypeSig false "insertAll" (TyConstrained ((cstr "Eq" (TyVar "k")) (cstr "Hashable" (TyVar "k"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "v"))) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v")) (TyCon "Unit")))))
(DFunDef false "insertAll" ((PList) PWild) (ELit LUnit))
(DFunDef false "insertAll" ((PCons (PTuple (PVar "k") (PVar "v")) (PVar "rest")) (PVar "m")) (EBlock (DoExpr (EApp (EApp (EApp (EDictApp "insertInPlace") (EVar "k")) (EVar "v")) (EVar "m"))) (DoExpr (EApp (EApp (EDictApp "insertAll") (EVar "rest")) (EVar "m")))))
(DTypeSig true "singleton" (TyConstrained ((cstr "Eq" (TyVar "k")) (cstr "Hashable" (TyVar "k"))) (TyFun (TyVar "k") (TyFun (TyVar "v") (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v"))))))
(DFunDef false "singleton" ((PVar "key") (PVar "val")) (EApp (EDictApp "fromList") (EListLit (ETuple (EVar "key") (EVar "val")))))
(DTypeSig true "size" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v")) (TyCon "Int")))
(DFunDef false "size" ((PCon "HashMap" PWild (PVar "count"))) (EUnOp "!" (EDictApp "count")))
(DTypeSig true "isEmpty#shadow" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v")) (TyCon "Bool")))
(DFunDef false "isEmpty#shadow" ((PVar "m")) (EBinOp "==" (EApp (EVar "size") (EVar "m")) (ELit (LInt 0))))
(DTypeSig true "get" (TyConstrained ((cstr "Eq" (TyVar "k")) (cstr "Hashable" (TyVar "k"))) (TyFun (TyVar "k") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v")) (TyApp (TyCon "Option") (TyVar "v"))))))
(DFunDef false "get" ((PVar "key") (PVar "m")) (EApp (EApp (EApp (EDictApp "getHashed") (EApp (EMethodRef "hash") (EVar "key"))) (EVar "key")) (EVar "m")))
(DTypeSig false "getHashed" (TyConstrained ((cstr "Eq" (TyVar "k"))) (TyFun (TyCon "Int") (TyFun (TyVar "k") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v")) (TyApp (TyCon "Option") (TyVar "v")))))))
(DFunDef false "getHashed" ((PVar "h") (PVar "key") (PCon "HashMap" (PVar "buckets") PWild)) (EBlock (DoLet false false (PVar "arr") (EUnOp "!" (EVar "buckets"))) (DoExpr (EApp (EApp (EApp (EDictApp "chainGet") (EVar "h")) (EVar "key")) (EApp (EApp (EVar "arrayGetUnsafe") (EApp (EApp (EVar "slotOf") (EVar "h")) (EApp (EVar "arrayLength") (EVar "arr")))) (EVar "arr"))))))
(DTypeSig true "has" (TyConstrained ((cstr "Eq" (TyVar "k")) (cstr "Hashable" (TyVar "k"))) (TyFun (TyVar "k") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v")) (TyCon "Bool")))))
(DFunDef false "has" ((PVar "key") (PVar "m")) (EApp (EApp (EApp (EDictApp "hasHashed") (EApp (EMethodRef "hash") (EVar "key"))) (EVar "key")) (EVar "m")))
(DTypeSig false "hasHashed" (TyConstrained ((cstr "Eq" (TyVar "k"))) (TyFun (TyCon "Int") (TyFun (TyVar "k") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v")) (TyCon "Bool"))))))
(DFunDef false "hasHashed" ((PVar "h") (PVar "key") (PCon "HashMap" (PVar "buckets") PWild)) (EBlock (DoLet false false (PVar "arr") (EUnOp "!" (EVar "buckets"))) (DoExpr (EApp (EApp (EApp (EDictApp "chainHas") (EVar "h")) (EVar "key")) (EApp (EApp (EVar "arrayGetUnsafe") (EApp (EApp (EVar "slotOf") (EVar "h")) (EApp (EVar "arrayLength") (EVar "arr")))) (EVar "arr"))))))
(DTypeSig true "getOr" (TyConstrained ((cstr "Eq" (TyVar "k")) (cstr "Hashable" (TyVar "k"))) (TyFun (TyVar "v") (TyFun (TyVar "k") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v")) (TyVar "v"))))))
(DFunDef false "getOr" ((PVar "d") (PVar "key") (PVar "m")) (EApp (EApp (EVar "optionOr") (EVar "d")) (EApp (EApp (EDictApp "get") (EVar "key")) (EVar "m"))))
(DTypeSig false "chainGet" (TyConstrained ((cstr "Eq" (TyVar "k"))) (TyFun (TyCon "Int") (TyFun (TyVar "k") (TyFun (TyApp (TyApp (TyCon "Chain") (TyVar "k")) (TyVar "v")) (TyApp (TyCon "Option") (TyVar "v")))))))
(DFunDef false "chainGet" (PWild PWild (PCon "End")) (EVar "None"))
(DFunDef false "chainGet" ((PVar "h") (PVar "key") (PCon "Link" (PVar "h2") (PVar "k") (PVar "v") (PVar "rest"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "h") (EVar "h2")) (EBinOp "==" (EVar "key") (EVar "k"))) (EApp (EVar "Some") (EVar "v")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EDictApp "chainGet") (EVar "h")) (EVar "key")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "chainHas" (TyConstrained ((cstr "Eq" (TyVar "k"))) (TyFun (TyCon "Int") (TyFun (TyVar "k") (TyFun (TyApp (TyApp (TyCon "Chain") (TyVar "k")) (TyVar "v")) (TyCon "Bool"))))))
(DFunDef false "chainHas" (PWild PWild (PCon "End")) (EVar "False"))
(DFunDef false "chainHas" ((PVar "h") (PVar "key") (PCon "Link" (PVar "h2") (PVar "k") PWild (PVar "rest"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "h") (EVar "h2")) (EBinOp "==" (EVar "key") (EVar "k"))) (EVar "True") (EIf (EVar "otherwise") (EApp (EApp (EApp (EDictApp "chainHas") (EVar "h")) (EVar "key")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "chainReplace" (TyConstrained ((cstr "Eq" (TyVar "k"))) (TyFun (TyCon "Int") (TyFun (TyVar "k") (TyFun (TyVar "v") (TyFun (TyApp (TyApp (TyCon "Chain") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Chain") (TyVar "k")) (TyVar "v"))))))))
(DFunDef false "chainReplace" (PWild PWild PWild (PCon "End")) (EVar "End"))
(DFunDef false "chainReplace" ((PVar "h") (PVar "key") (PVar "val") (PCon "Link" (PVar "h2") (PVar "k") (PVar "v") (PVar "rest"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "h") (EVar "h2")) (EBinOp "==" (EVar "key") (EVar "k"))) (EApp (EApp (EApp (EApp (EVar "Link") (EVar "h")) (EVar "key")) (EVar "val")) (EVar "rest")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "Link") (EVar "h2")) (EVar "k")) (EVar "v")) (EApp (EApp (EApp (EApp (EDictApp "chainReplace") (EVar "h")) (EVar "key")) (EVar "val")) (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "chainRemove" (TyConstrained ((cstr "Eq" (TyVar "k"))) (TyFun (TyCon "Int") (TyFun (TyVar "k") (TyFun (TyApp (TyApp (TyCon "Chain") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Chain") (TyVar "k")) (TyVar "v")))))))
(DFunDef false "chainRemove" (PWild PWild (PCon "End")) (EVar "End"))
(DFunDef false "chainRemove" ((PVar "h") (PVar "key") (PCon "Link" (PVar "h2") (PVar "k") (PVar "v") (PVar "rest"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "h") (EVar "h2")) (EBinOp "==" (EVar "key") (EVar "k"))) (EVar "rest") (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "Link") (EVar "h2")) (EVar "k")) (EVar "v")) (EApp (EApp (EApp (EDictApp "chainRemove") (EVar "h")) (EVar "key")) (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "chainLength" (TyFun (TyApp (TyApp (TyCon "Chain") (TyVar "k")) (TyVar "v")) (TyCon "Int")))
(DFunDef false "chainLength" ((PVar "chain0")) (ELetGroup ((lgb "go" (clause ((PCon "End") (PVar "n")) (EVar "n")) (clause ((PCon "Link" PWild PWild PWild (PVar "rest")) (PVar "n")) (EApp (EApp (EVar "go") (EVar "rest")) (EBinOp "+" (EVar "n") (ELit (LInt 1))))))) (EApp (EApp (EVar "go") (EVar "chain0")) (ELit (LInt 0)))))
(DTypeSig false "chainOnto" (TyFun (TyApp (TyApp (TyCon "Chain") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "v"))) (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "v"))))))
(DFunDef false "chainOnto" ((PCon "End") (PVar "acc")) (EVar "acc"))
(DFunDef false "chainOnto" ((PCon "Link" PWild (PVar "k") (PVar "v") (PVar "rest")) (PVar "acc")) (EBinOp "::" (ETuple (EVar "k") (EVar "v")) (EApp (EApp (EVar "chainOnto") (EVar "rest")) (EVar "acc"))))
(DTypeSig true "insertInPlace" (TyConstrained ((cstr "Eq" (TyVar "k")) (cstr "Hashable" (TyVar "k"))) (TyFun (TyVar "k") (TyFun (TyVar "v") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v")) (TyCon "Unit"))))))
(DFunDef false "insertInPlace" ((PVar "key") (PVar "val") (PVar "m")) (EApp (EApp (EApp (EApp (EDictApp "insertHashed") (EApp (EMethodRef "hash") (EVar "key"))) (EVar "key")) (EVar "val")) (EVar "m")))
(DTypeSig false "insertHashed" (TyConstrained ((cstr "Eq" (TyVar "k"))) (TyFun (TyCon "Int") (TyFun (TyVar "k") (TyFun (TyVar "v") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v")) (TyCon "Unit")))))))
(DFunDef false "insertHashed" ((PVar "h") (PVar "key") (PVar "val") (PCon "HashMap" (PVar "buckets") (PVar "count"))) (EBlock (DoLet false false (PVar "arr") (EUnOp "!" (EVar "buckets"))) (DoLet false false (PVar "idx") (EApp (EApp (EVar "slotOf") (EVar "h")) (EApp (EVar "arrayLength") (EVar "arr")))) (DoLet false false (PVar "chain") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "idx")) (EVar "arr"))) (DoExpr (EIf (EApp (EApp (EApp (EDictApp "chainHas") (EVar "h")) (EVar "key")) (EVar "chain")) (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "idx")) (EApp (EApp (EApp (EApp (EDictApp "chainReplace") (EVar "h")) (EVar "key")) (EVar "val")) (EVar "chain"))) (EVar "arr")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "idx")) (EApp (EApp (EApp (EApp (EVar "Link") (EVar "h")) (EVar "key")) (EVar "val")) (EVar "chain"))) (EVar "arr"))) (DoExpr (EApp (EApp (EVar "$setRef") (EDictApp "count")) (EBinOp "+" (EUnOp "!" (EDictApp "count")) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "maybeResize") (EVar "buckets")) (EDictApp "count"))))))))
(DTypeSig false "maybeResize" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Array") (TyApp (TyApp (TyCon "Chain") (TyVar "k")) (TyVar "v")))) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyCon "Unit"))))
(DFunDef false "maybeResize" ((PVar "buckets") (PVar "count")) (EIf (EBinOp ">" (EBinOp "*" (EUnOp "!" (EDictApp "count")) (ELit (LInt 4))) (EBinOp "*" (EApp (EVar "arrayLength") (EUnOp "!" (EVar "buckets"))) (ELit (LInt 3)))) (EApp (EVar "resize") (EVar "buckets")) (EIf (EVar "otherwise") (ELit LUnit) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "resize" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Array") (TyApp (TyApp (TyCon "Chain") (TyVar "k")) (TyVar "v")))) (TyCon "Unit")))
(DFunDef false "resize" ((PVar "buckets")) (EBlock (DoLet false false (PVar "old") (EUnOp "!" (EVar "buckets"))) (DoLet false false (PVar "fresh") (EApp (EApp (EVar "arrayMake") (EBinOp "*" (EApp (EVar "arrayLength") (EVar "old")) (ELit (LInt 2)))) (EVar "End"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "moveAll") (EVar "old")) (ELit (LInt 0))) (EApp (EVar "arrayLength") (EVar "old"))) (EVar "fresh"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "buckets")) (EVar "fresh")))))
(DTypeSig false "moveAll" (TyFun (TyApp (TyCon "Array") (TyApp (TyApp (TyCon "Chain") (TyVar "k")) (TyVar "v"))) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyApp (TyApp (TyCon "Chain") (TyVar "k")) (TyVar "v"))) (TyCon "Unit"))))))
(DFunDef false "moveAll" ((PVar "old") (PVar "i0") (PVar "n") (PVar "fresh")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (ELit LUnit) (EIf (EVar "otherwise") (EBlock (DoExpr (EApp (EApp (EVar "moveChain") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "old"))) (EVar "fresh"))) (DoExpr (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "moveChain" (TyFun (TyApp (TyApp (TyCon "Chain") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyCon "Array") (TyApp (TyApp (TyCon "Chain") (TyVar "k")) (TyVar "v"))) (TyCon "Unit"))))
(DFunDef false "moveChain" ((PCon "End") PWild) (ELit LUnit))
(DFunDef false "moveChain" ((PCon "Link" (PVar "h") (PVar "k") (PVar "v") (PVar "rest")) (PVar "fresh")) (EBlock (DoLet false false (PVar "idx") (EApp (EApp (EVar "slotOf") (EVar "h")) (EApp (EVar "arrayLength") (EVar "fresh")))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "idx")) (EApp (EApp (EApp (EApp (EVar "Link") (EVar "h")) (EVar "k")) (EVar "v")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "idx")) (EVar "fresh")))) (EVar "fresh"))) (DoExpr (EApp (EApp (EVar "moveChain") (EVar "rest")) (EVar "fresh")))))
(DTypeSig true "insertWithInPlace" (TyConstrained ((cstr "Eq" (TyVar "k")) (cstr "Hashable" (TyVar "k"))) (TyFun (TyFun (TyVar "v") (TyFun (TyVar "v") (TyEffect () (Some "e") (TyVar "v")))) (TyFun (TyVar "k") (TyFun (TyVar "v") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v")) (TyEffect () (Some "e") (TyCon "Unit"))))))))
(DFunDef false "insertWithInPlace" ((PVar "f") (PVar "key") (PVar "val") (PVar "m")) (EBlock (DoLet false false (PVar "h") (EApp (EMethodRef "hash") (EVar "key"))) (DoExpr (EMatch (EApp (EApp (EApp (EDictApp "getHashed") (EVar "h")) (EVar "key")) (EVar "m")) (arm (PCon "Some" (PVar "old")) () (EApp (EApp (EApp (EApp (EDictApp "insertHashed") (EVar "h")) (EVar "key")) (EApp (EApp (EVar "f") (EVar "val")) (EVar "old"))) (EVar "m"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EDictApp "insertHashed") (EVar "h")) (EVar "key")) (EVar "val")) (EVar "m")))))))
(DTypeSig true "adjustInPlace" (TyConstrained ((cstr "Eq" (TyVar "k")) (cstr "Hashable" (TyVar "k"))) (TyFun (TyFun (TyVar "v") (TyEffect () (Some "e") (TyVar "v"))) (TyFun (TyVar "k") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v")) (TyEffect () (Some "e") (TyCon "Unit")))))))
(DFunDef false "adjustInPlace" ((PVar "f") (PVar "key") (PVar "m")) (EBlock (DoLet false false (PVar "h") (EApp (EMethodRef "hash") (EVar "key"))) (DoExpr (EMatch (EApp (EApp (EApp (EDictApp "getHashed") (EVar "h")) (EVar "key")) (EVar "m")) (arm (PCon "Some" (PVar "old")) () (EApp (EApp (EApp (EApp (EDictApp "insertHashed") (EVar "h")) (EVar "key")) (EApp (EVar "f") (EVar "old"))) (EVar "m"))) (arm (PCon "None") () (ELit LUnit))))))
(DTypeSig true "alterInPlace" (TyConstrained ((cstr "Eq" (TyVar "k")) (cstr "Hashable" (TyVar "k"))) (TyFun (TyFun (TyApp (TyCon "Option") (TyVar "v")) (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyVar "v")))) (TyFun (TyVar "k") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v")) (TyEffect () (Some "e") (TyCon "Unit")))))))
(DFunDef false "alterInPlace" ((PVar "f") (PVar "key") (PVar "m")) (EBlock (DoLet false false (PVar "h") (EApp (EMethodRef "hash") (EVar "key"))) (DoExpr (EMatch (EApp (EVar "f") (EApp (EApp (EApp (EDictApp "getHashed") (EVar "h")) (EVar "key")) (EVar "m"))) (arm (PCon "Some" (PVar "v")) () (EApp (EApp (EApp (EApp (EDictApp "insertHashed") (EVar "h")) (EVar "key")) (EVar "v")) (EVar "m"))) (arm (PCon "None") () (EApp (EApp (EApp (EDictApp "deleteHashed") (EVar "h")) (EVar "key")) (EVar "m")))))))
(DTypeSig true "getOrInsertWithInPlace" (TyConstrained ((cstr "Eq" (TyVar "k")) (cstr "Hashable" (TyVar "k"))) (TyFun (TyFun (TyVar "k") (TyEffect () (Some "e") (TyVar "v"))) (TyFun (TyVar "k") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v")) (TyEffect () (Some "e") (TyVar "v")))))))
(DFunDef false "getOrInsertWithInPlace" ((PVar "f") (PVar "key") (PVar "m")) (EBlock (DoLet false false (PVar "h") (EApp (EMethodRef "hash") (EVar "key"))) (DoExpr (EMatch (EApp (EApp (EApp (EDictApp "getHashed") (EVar "h")) (EVar "key")) (EVar "m")) (arm (PCon "Some" (PVar "v")) () (EVar "v")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "v") (EApp (EVar "f") (EVar "key"))) (DoExpr (EApp (EApp (EApp (EApp (EDictApp "insertHashed") (EVar "h")) (EVar "key")) (EVar "v")) (EVar "m"))) (DoExpr (EVar "v"))))))))
(DTypeSig true "deleteInPlace" (TyConstrained ((cstr "Eq" (TyVar "k")) (cstr "Hashable" (TyVar "k"))) (TyFun (TyVar "k") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v")) (TyCon "Unit")))))
(DFunDef false "deleteInPlace" ((PVar "key") (PVar "m")) (EApp (EApp (EApp (EDictApp "deleteHashed") (EApp (EMethodRef "hash") (EVar "key"))) (EVar "key")) (EVar "m")))
(DTypeSig false "deleteHashed" (TyConstrained ((cstr "Eq" (TyVar "k"))) (TyFun (TyCon "Int") (TyFun (TyVar "k") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v")) (TyCon "Unit"))))))
(DFunDef false "deleteHashed" ((PVar "h") (PVar "key") (PCon "HashMap" (PVar "buckets") (PVar "count"))) (EBlock (DoLet false false (PVar "arr") (EUnOp "!" (EVar "buckets"))) (DoLet false false (PVar "idx") (EApp (EApp (EVar "slotOf") (EVar "h")) (EApp (EVar "arrayLength") (EVar "arr")))) (DoLet false false (PVar "chain") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "idx")) (EVar "arr"))) (DoExpr (EIf (EApp (EApp (EApp (EDictApp "chainHas") (EVar "h")) (EVar "key")) (EVar "chain")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "idx")) (EApp (EApp (EApp (EDictApp "chainRemove") (EVar "h")) (EVar "key")) (EVar "chain"))) (EVar "arr"))) (DoExpr (EApp (EApp (EVar "$setRef") (EDictApp "count")) (EBinOp "-" (EUnOp "!" (EDictApp "count")) (ELit (LInt 1)))))) (ELit LUnit)))))
(DTypeSig true "clearInPlace" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v")) (TyCon "Unit")))
(DFunDef false "clearInPlace" ((PCon "HashMap" (PVar "buckets") (PVar "count"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "buckets")) (EApp (EApp (EVar "arrayMake") (EVar "initialCapacity")) (EVar "End")))) (DoExpr (EApp (EApp (EVar "$setRef") (EDictApp "count")) (ELit (LInt 0))))))
(DTypeSig true "union" (TyConstrained ((cstr "Eq" (TyVar "k")) (cstr "Hashable" (TyVar "k"))) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v"))))))
(DFunDef false "union" ((PVar "a") (PVar "b")) (EApp (EApp (EApp (EDictApp "unionWith") (EVar "const")) (EVar "a")) (EVar "b")))
(DTypeSig true "unionWith" (TyConstrained ((cstr "Eq" (TyVar "k")) (cstr "Hashable" (TyVar "k"))) (TyFun (TyFun (TyVar "v") (TyFun (TyVar "v") (TyEffect () (Some "e") (TyVar "v")))) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v")) (TyEffect () (Some "e") (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v"))))))))
(DFunDef false "unionWith" ((PVar "f") (PVar "a") (PVar "b")) (EBlock (DoLet false false (PVar "m") (EApp (EDictApp "fromList") (EApp (EVar "entries") (EVar "b")))) (DoExpr (EApp (EApp (EApp (EDictApp "insertAllWith") (EVar "f")) (EApp (EVar "entries") (EVar "a"))) (EVar "m"))) (DoExpr (EVar "m"))))
(DTypeSig false "insertAllWith" (TyConstrained ((cstr "Eq" (TyVar "k")) (cstr "Hashable" (TyVar "k"))) (TyFun (TyFun (TyVar "v") (TyFun (TyVar "v") (TyEffect () (Some "e") (TyVar "v")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "v"))) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v")) (TyEffect () (Some "e") (TyCon "Unit")))))))
(DFunDef false "insertAllWith" ((PVar "f") (PVar "xs0") (PVar "m")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PTuple (PVar "k") (PVar "v")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EDictApp "insertWithInPlace") (EVar "f")) (EVar "k")) (EVar "v")) (EVar "m"))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "difference" (TyConstrained ((cstr "Eq" (TyVar "k")) (cstr "Hashable" (TyVar "k"))) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "w")) (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v"))))))
(DFunDef false "difference" ((PVar "a") (PVar "b")) (EApp (EDictApp "fromList") (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "k") PWild)) (EApp (EVar "not") (EApp (EApp (EDictApp "has") (EVar "k")) (EVar "b"))))) (EApp (EVar "entries") (EVar "a")))))
(DTypeSig true "intersectionWith" (TyConstrained ((cstr "Eq" (TyVar "k")) (cstr "Hashable" (TyVar "k"))) (TyFun (TyFun (TyVar "v") (TyFun (TyVar "w") (TyEffect () (Some "e") (TyVar "x")))) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "w")) (TyEffect () (Some "e") (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "x"))))))))
(DFunDef false "intersectionWith" ((PVar "f") (PVar "a") (PVar "b")) (EApp (EDictApp "fromList") (EApp (EApp (EApp (EDictApp "intersectEntries") (EVar "f")) (EApp (EVar "entries") (EVar "a"))) (EVar "b"))))
(DTypeSig false "intersectEntries" (TyConstrained ((cstr "Eq" (TyVar "k")) (cstr "Hashable" (TyVar "k"))) (TyFun (TyFun (TyVar "v") (TyFun (TyVar "w") (TyEffect () (Some "e") (TyVar "x")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "v"))) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "w")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "x")))))))))
(DFunDef false "intersectEntries" ((PVar "f") (PVar "xs") (PVar "b")) (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "k") (PVar "v"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "w")) (ETuple (EVar "k") (EApp (EApp (EVar "f") (EVar "v")) (EVar "w"))))) (EApp (EApp (EDictApp "get") (EVar "k")) (EVar "b"))))) (EVar "xs")))
(DTypeSig true "filterWithKey" (TyConstrained ((cstr "Eq" (TyVar "k")) (cstr "Hashable" (TyVar "k"))) (TyFun (TyFun (TyVar "k") (TyFun (TyVar "v") (TyEffect () (Some "e") (TyCon "Bool")))) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v")) (TyEffect () (Some "e") (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v")))))))
(DFunDef false "filterWithKey" ((PVar "p") (PCon "HashMap" (PVar "buckets") PWild)) (EBlock (DoLet false false (PVar "snapshot") (EApp (EVar "arrayCopy") (EUnOp "!" (EVar "buckets")))) (DoLet false false (PVar "out") (EApp (EApp (EVar "arrayMakeWith") (EApp (EVar "arrayLength") (EVar "snapshot"))) (ELam ((PVar "i")) (EApp (EApp (EVar "chainFilter") (EVar "p")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "snapshot")))))) (DoExpr (EApp (EApp (EVar "HashMap") (EApp (EVar "Ref") (EVar "out"))) (EApp (EVar "Ref") (EApp (EVar "countEntries") (EVar "out")))))))
(DTypeSig false "chainFilter" (TyFun (TyFun (TyVar "k") (TyFun (TyVar "v") (TyEffect () (Some "e") (TyCon "Bool")))) (TyFun (TyApp (TyApp (TyCon "Chain") (TyVar "k")) (TyVar "v")) (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Chain") (TyVar "k")) (TyVar "v"))))))
(DFunDef false "chainFilter" (PWild (PCon "End")) (EVar "End"))
(DFunDef false "chainFilter" ((PVar "p") (PCon "Link" (PVar "h") (PVar "k") (PVar "v") (PVar "rest"))) (EIf (EApp (EApp (EVar "p") (EVar "k")) (EVar "v")) (EApp (EApp (EApp (EApp (EVar "Link") (EVar "h")) (EVar "k")) (EVar "v")) (EApp (EApp (EVar "chainFilter") (EVar "p")) (EVar "rest"))) (EApp (EApp (EVar "chainFilter") (EVar "p")) (EVar "rest"))))
(DTypeSig true "mapWithKey" (TyConstrained ((cstr "Eq" (TyVar "k")) (cstr "Hashable" (TyVar "k"))) (TyFun (TyFun (TyVar "k") (TyFun (TyVar "v") (TyEffect () (Some "e") (TyVar "w")))) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v")) (TyEffect () (Some "e") (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "w")))))))
(DFunDef false "mapWithKey" ((PVar "f") (PCon "HashMap" (PVar "buckets") PWild)) (EBlock (DoLet false false (PVar "snapshot") (EApp (EVar "arrayCopy") (EUnOp "!" (EVar "buckets")))) (DoLet false false (PVar "out") (EApp (EApp (EVar "arrayMakeWith") (EApp (EVar "arrayLength") (EVar "snapshot"))) (ELam ((PVar "i")) (EApp (EApp (EVar "chainMap") (EVar "f")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "snapshot")))))) (DoExpr (EApp (EApp (EVar "HashMap") (EApp (EVar "Ref") (EVar "out"))) (EApp (EVar "Ref") (EApp (EVar "countEntries") (EVar "snapshot")))))))
(DTypeSig false "chainMap" (TyFun (TyFun (TyVar "k") (TyFun (TyVar "v") (TyEffect () (Some "e") (TyVar "w")))) (TyFun (TyApp (TyApp (TyCon "Chain") (TyVar "k")) (TyVar "v")) (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Chain") (TyVar "k")) (TyVar "w"))))))
(DFunDef false "chainMap" (PWild (PCon "End")) (EVar "End"))
(DFunDef false "chainMap" ((PVar "f") (PCon "Link" (PVar "h") (PVar "k") (PVar "v") (PVar "rest"))) (EBlock (DoLet false false (PVar "w") (EApp (EApp (EVar "f") (EVar "k")) (EVar "v"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "Link") (EVar "h")) (EVar "k")) (EVar "w")) (EApp (EApp (EVar "chainMap") (EVar "f")) (EVar "rest"))))))
(DTypeSig false "countEntries" (TyFun (TyApp (TyCon "Array") (TyApp (TyApp (TyCon "Chain") (TyVar "k")) (TyVar "v"))) (TyCon "Int")))
(DFunDef false "countEntries" ((PVar "arr")) (ELetGroup ((lgb "n" (clause () (EApp (EVar "arrayLength") (EVar "arr")))) (lgb "go" (clause ((PVar "i") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "acc") (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "acc") (EApp (EVar "chainLength") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (ELit (LInt 0)))))
(DTypeSig false "collectBuckets" (TyFun (TyApp (TyCon "Array") (TyApp (TyApp (TyCon "Chain") (TyVar "k")) (TyVar "v"))) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "v"))) (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "v"))))))))
(DFunDef false "collectBuckets" ((PVar "arr") (PVar "i0") (PVar "n") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "acc") (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EApp (EVar "chainOnto") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (EVar "acc"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "acc0"))))
(DTypeSig true "entries" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v")) (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "v")))))
(DFunDef false "entries" ((PCon "HashMap" (PVar "buckets") PWild)) (EApp (EApp (EApp (EApp (EVar "collectBuckets") (EUnOp "!" (EVar "buckets"))) (ELit (LInt 0))) (EApp (EVar "arrayLength") (EUnOp "!" (EVar "buckets")))) (EListLit)))
(DTypeSig true "keys" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v")) (TyApp (TyCon "List") (TyVar "k"))))
(DFunDef false "keys" ((PVar "m")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EVar "entries") (EVar "m"))))
(DTypeSig true "values" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v")) (TyApp (TyCon "List") (TyVar "v"))))
(DFunDef false "values" ((PVar "m")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EVar "entries") (EVar "m"))))
(DTypeSig true "foldWithKey" (TyFun (TyFun (TyVar "b") (TyFun (TyVar "k") (TyFun (TyVar "v") (TyEffect () (Some "e") (TyVar "b"))))) (TyFun (TyVar "b") (TyFun (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v")) (TyEffect () (Some "e") (TyVar "b"))))))
(DFunDef false "foldWithKey" ((PVar "f") (PVar "z") (PCon "HashMap" (PVar "buckets") PWild)) (EApp (EApp (EApp (EVar "foldBucketsWithKey") (EVar "f")) (EApp (EVar "arrayCopy") (EUnOp "!" (EVar "buckets")))) (EVar "z")))
(DTypeSig false "foldBucketsWithKey" (TyFun (TyFun (TyVar "b") (TyFun (TyVar "k") (TyFun (TyVar "v") (TyEffect () (Some "e") (TyVar "b"))))) (TyFun (TyApp (TyCon "Array") (TyApp (TyApp (TyCon "Chain") (TyVar "k")) (TyVar "v"))) (TyFun (TyVar "b") (TyEffect () (Some "e") (TyVar "b"))))))
(DFunDef false "foldBucketsWithKey" ((PVar "f") (PVar "arr") (PVar "z0")) (ELetGroup ((lgb "go" (clause ((PVar "z") (PVar "next")) (EIf (EBinOp "<" (EVar "next") (ELit (LInt 0))) (EVar "z") (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "chainFold") (EVar "f")) (EVar "z")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "next")) (EVar "arr")))) (EBinOp "-" (EVar "next") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "z0")) (EBinOp "-" (EApp (EVar "arrayLength") (EVar "arr")) (ELit (LInt 1))))))
(DTypeSig false "chainFold" (TyFun (TyFun (TyVar "b") (TyFun (TyVar "k") (TyFun (TyVar "v") (TyEffect () (Some "e") (TyVar "b"))))) (TyFun (TyVar "b") (TyFun (TyApp (TyApp (TyCon "Chain") (TyVar "k")) (TyVar "v")) (TyEffect () (Some "e") (TyVar "b"))))))
(DFunDef false "chainFold" (PWild (PVar "z") (PCon "End")) (EVar "z"))
(DFunDef false "chainFold" ((PVar "f") (PVar "z") (PCon "Link" PWild (PVar "k") (PVar "v") (PVar "rest"))) (EApp (EApp (EApp (EVar "chainFold") (EVar "f")) (EApp (EApp (EApp (EVar "f") (EVar "z")) (EVar "k")) (EVar "v"))) (EVar "rest")))
(DTypeSig false "foldUntilChain" (TyFun (TyFun (TyVar "b") (TyFun (TyVar "v") (TyEffect () (Some "e") (TyApp (TyCon "ControlFlow") (TyVar "b"))))) (TyFun (TyVar "b") (TyFun (TyVar "v") (TyFun (TyApp (TyApp (TyCon "Chain") (TyVar "k")) (TyVar "v")) (TyEffect () (Some "e") (TyApp (TyCon "ControlFlow") (TyVar "b"))))))))
(DFunDef false "foldUntilChain" ((PVar "f") (PVar "z") (PVar "v") (PCon "End")) (EApp (EApp (EVar "f") (EVar "z")) (EVar "v")))
(DFunDef false "foldUntilChain" ((PVar "f") (PVar "z") (PVar "v") (PCon "Link" PWild PWild (PVar "v2") (PVar "rest"))) (EMatch (EApp (EApp (EVar "f") (EVar "z")) (EVar "v")) (arm (PCon "Continue" (PVar "z'")) () (EApp (EApp (EApp (EApp (EVar "foldUntilChain") (EVar "f")) (EVar "z'")) (EVar "v2")) (EVar "rest"))) (arm (PCon "Break" (PVar "r")) () (EApp (EVar "Break") (EVar "r")))))
(DTypeSig false "foldUntilBuckets" (TyFun (TyFun (TyVar "b") (TyFun (TyVar "v") (TyEffect () (Some "e") (TyApp (TyCon "ControlFlow") (TyVar "b"))))) (TyFun (TyApp (TyCon "Array") (TyApp (TyApp (TyCon "Chain") (TyVar "k")) (TyVar "v"))) (TyFun (TyVar "b") (TyEffect () (Some "e") (TyVar "b"))))))
(DFunDef false "foldUntilBuckets" ((PVar "f") (PVar "arr") (PVar "z0")) (ELetGroup ((lgb "go" (clause ((PVar "z") (PVar "next")) (EIf (EBinOp "<" (EVar "next") (ELit (LInt 0))) (EVar "z") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "arrayGetUnsafe") (EVar "next")) (EVar "arr")) (arm (PCon "End") () (EApp (EApp (EVar "go") (EVar "z")) (EBinOp "-" (EVar "next") (ELit (LInt 1))))) (arm (PCon "Link" PWild PWild (PVar "v") (PVar "rest")) () (EMatch (EApp (EApp (EApp (EApp (EVar "foldUntilChain") (EVar "f")) (EVar "z")) (EVar "v")) (EVar "rest")) (arm (PCon "Continue" (PVar "z'")) () (EApp (EApp (EVar "go") (EVar "z'")) (EBinOp "-" (EVar "next") (ELit (LInt 1))))) (arm (PCon "Break" (PVar "r")) () (EVar "r"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "z0")) (EBinOp "-" (EApp (EVar "arrayLength") (EVar "arr")) (ELit (LInt 1))))))
(DImpl true "Foldable" ((TyApp (TyCon "HashMap") (TyVar "k"))) () ((im "fold" ((PVar "f") (PVar "z") (PVar "m")) (EApp (EApp (EApp (EMethodRef "fold") (EVar "f")) (EVar "z")) (EApp (EVar "values") (EVar "m")))) (im "foldRight" ((PVar "f") (PVar "z") (PVar "m")) (EApp (EApp (EApp (EMethodRef "foldRight") (EVar "f")) (EVar "z")) (EApp (EVar "values") (EVar "m")))) (im "foldUntil" ((PVar "f") (PVar "z") (PCon "HashMap" (PVar "buckets") PWild)) (EApp (EApp (EApp (EVar "foldUntilBuckets") (EVar "f")) (EUnOp "!" (EVar "buckets"))) (EVar "z"))) (im "toList" ((PVar "m")) (EApp (EVar "values") (EVar "m"))) (im "isEmpty" ((PVar "m")) (EBinOp "==" (EApp (EVar "size") (EVar "m")) (ELit (LInt 0)))) (im "length" ((PVar "m")) (EApp (EVar "size") (EVar "m")))))
(DTypeSig false "allEntriesIn" (TyConstrained ((cstr "Eq" (TyVar "k")) (cstr "Eq" (TyVar "v")) (cstr "Hashable" (TyVar "k"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "v"))) (TyFun (TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v")) (TyCon "Bool")))))
(DFunDef false "allEntriesIn" ((PList) PWild) (EVar "True"))
(DFunDef false "allEntriesIn" ((PCons (PTuple (PVar "k") (PVar "v")) (PVar "rest")) (PVar "m")) (EIf (EBinOp "==" (EApp (EApp (EDictApp "get") (EVar "k")) (EVar "m")) (EApp (EVar "Some") (EVar "v"))) (EApp (EApp (EDictApp "allEntriesIn") (EVar "rest")) (EVar "m")) (EIf (EVar "otherwise") (EVar "False") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DImpl true "Eq" ((TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v"))) ((req "Eq" ((TyVar "k"))) (req "Eq" ((TyVar "v"))) (req "Hashable" ((TyVar "k")))) ((im "eq" ((PVar "a") (PVar "b")) (EIf (EBinOp "/=" (EApp (EVar "size") (EVar "a")) (EApp (EVar "size") (EVar "b"))) (EVar "False") (EApp (EApp (EDictApp "allEntriesIn") (EApp (EVar "entries") (EVar "a"))) (EVar "b"))))))
(DImpl true "Debug" ((TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v"))) ((req "Debug" ((TyVar "k"))) (req "Debug" ((TyVar "v")))) ((im "debug" ((PVar "m")) (EBinOp "++" (EBinOp "++" (ELit (LString "fromList ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EApp (EVar "entries") (EVar "m"))))) (ELit (LString ""))))))
(DTypeSig false "displayEntries" (TyConstrained ((cstr "Display" (TyVar "k")) (cstr "Display" (TyVar "v"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "v"))) (TyCon "String"))))
(DFunDef false "displayEntries" ((PVar "es")) (EApp (EVar "stringConcat") (EApp (EApp (EVar "L.intersperse") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "k") (PVar "v"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString " => "))) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString ""))))) (EVar "es")))))
(DImpl true "Display" ((TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v"))) ((req "Display" ((TyVar "k"))) (req "Display" ((TyVar "v"))) (req "Ord" ((TyVar "k")))) ((im "display" ((PVar "m")) (EMatch (EApp (EApp (EVar "L.sortOn") (EVar "fst")) (EApp (EVar "entries") (EVar "m"))) (arm (PList) () (ELit (LString "HashMap {}"))) (arm (PVar "es") () (EBinOp "++" (EBinOp "++" (ELit (LString "HashMap { ")) (EApp (EVar "$core.display") (EApp (EDictApp "displayEntries") (EVar "es")))) (ELit (LString " }"))))))))
(DImpl true "Index" ((TyApp (TyApp (TyCon "HashMap") (TyVar "k")) (TyVar "v")) (TyVar "k") (TyVar "v")) ((req "Eq" ((TyVar "k"))) (req "Hashable" ((TyVar "k"))) (req "Debug" ((TyVar "k")))) ((im "index" ((PVar "m") (PVar "k")) (EMatch (EApp (EApp (EDictApp "get") (EVar "k")) (EVar "m")) (arm (PCon "Some" (PVar "v")) () (EVar "v")) (arm (PCon "None") () (EApp (EVar "indexError") (EBinOp "++" (EBinOp "++" (ELit (LString "key not found: ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "k")))) (ELit (LString "")))))))))
(DProp false "Display HashMap is layout-independent" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "m") (EApp (EDictApp "fromList") (EVar "xs"))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EMethodRef "display") (EVar "m")) (EApp (EMethodRef "display") (EApp (EDictApp "fromList") (EApp (EVar "entries") (EVar "m"))))) (EBinOp "==" (EApp (EMethodRef "display") (EVar "m")) (EApp (EMethodRef "display") (EApp (EDictApp "fromList") (EApp (EVar "L.reverse") (EApp (EVar "entries") (EVar "m"))))))))))
(DProp false "Display HashMap agrees with Eq and lists keys ascending" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "a") (EApp (EDictApp "fromList") (EVar "xs"))) (DoLet false false (PVar "b") (EApp (EDictApp "fromList") (EApp (EVar "L.reverse") (EVar "xs")))) (DoExpr (EBinOp "&&" (EApp (EDictApp "ascendingKeys") (EApp (EApp (EVar "L.sortOn") (EVar "fst")) (EApp (EVar "entries") (EVar "a")))) (EBinOp "==" (EApp (EApp (EMethodRef "eq") (EVar "a")) (EVar "b")) (EBinOp "==" (EApp (EMethodRef "display") (EVar "a")) (EApp (EMethodRef "display") (EVar "b"))))))))
(DTypeSig false "ascendingKeys" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "v"))) (TyCon "Bool"))))
(DFunDef false "ascendingKeys" ((PList)) (EVar "True"))
(DFunDef false "ascendingKeys" ((PCons PWild (PList))) (EVar "True"))
(DFunDef false "ascendingKeys" ((PCons (PTuple (PVar "k1") PWild) (PCons (PTuple (PVar "k2") (PVar "v2")) (PVar "rest")))) (EBinOp "&&" (EApp (EApp (EMethodRef "lte") (EVar "k1")) (EVar "k2")) (EApp (EDictApp "ascendingKeys") (EBinOp "::" (ETuple (EVar "k2") (EVar "v2")) (EVar "rest")))))
(DProp false "Index HashMap agrees with get on present keys" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "m") (EApp (EDictApp "fromList") (EVar "xs"))) (DoExpr (EApp (EApp (EDictApp "all") (ELam ((PVar "k")) (EApp (EApp (EMethodRef "eq") (EApp (EVar "Some") (EApp (EApp (EVar "$core.index") (EVar "m")) (EVar "k")))) (EApp (EApp (EDictApp "get") (EVar "k")) (EVar "m"))))) (EApp (EVar "keys") (EVar "m"))))))
