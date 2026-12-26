# META
source_lines=1950
stages=DESUGAR,MARK
# SOURCE
{- | An immutable map from keys to values, ordered by key.

   `Map k v` is a balanced binary search tree. Lookup, insertion, and
   deletion cost `O(log n)`, and `size` is `O(1)`. Every operation returns a
   new map and leaves the original unchanged; the two share whatever
   structure they have in common, so keeping old versions is cheap.

   Keys are ordered by their `Ord` instance, and `keys`, `values`, `entries`,
   and the folds visit entries in ascending key order (`foldRight` combines
   from the largest key down). The `Map { k => v }`
   literal builds a map; the empty map is `Map.empty`. For keys that are
   `Hashable` but not `Ord`, or when order does not matter, see
   `hash_map`. -}

-- `Map k v` is a weight-balanced binary search tree (the Adams / Haskell
-- `Data.Map` scheme): every interior node caches the size of its subtree,
-- and the two invariants
--
--   • search:   keys in the left subtree < node key < keys in the right
--   • balance:  neither subtree is more than delta times the size of the
--               other (`delta = 3`)
--
-- are maintained by a single smart constructor, `balance`, that rotates when
-- an insert or delete tips a node out of balance.  Caching the size makes
-- `size` O(1) and the balancing decision a couple of integer comparisons; it
-- also pays for the `split`-style operations.
--
-- Most operations carry an `Ord k` constraint; the few that only walk an
-- existing tree (`size`, `map`, `keys`, the folds) do not, because the tree
-- is already in order.

-- map/set are identical weight-balanced-tree bodies over DISTINCT ADTs; consolidation needs a Set = Map _ Unit refactor (out of scope).
-- lint-disable-file rule-duplicate-body

import core.{
  Ordering(..),
  Ord,
  Debug,
  Display,
  Mappable,
  Filterable,
  Semigroup,
  Monoid,
  Option,
  FromEntries,
  Index,
}
import list.{intersperse, isSortedBy, reverse, take, sort}
import seq.{Seq, unfold}

{- | An immutable map from keys to values, ordered by key.

   The type is abstract: a map is made by `empty`, `singleton`, `fromList` or
   a `Map { k => v }` literal, and read and changed through this module's
   functions, which keep the tree balanced. -}
export data Map k v = Tip | Bin Int k v (Map k v) (Map k v)

-- ── Internal smart constructors ─────────────────────────────────────────

{- `bin` assembles a node and computes its cached size from the children.
   Use it whenever the children are already balanced relative to each other
   (after a rotation, or when only values changed). -}
bin : k -> v -> Map k v -> Map k v -> Map k v
bin k v l r = Bin (size l + size r + 1) k v l r

{- `balance` is `bin` plus a rebalancing check.  When one subtree grows past
   delta (= 3) times the other, a single or double rotation restores the
   weight invariant.  The ratio 2 decides single vs. double: a double
   rotation is needed when the heavy subtree's *inner* grandchild is the bulk. -}
balance : k -> v -> Map k v -> Map k v -> Map k v
balance k v l r
  | size l + size r <= 1 = bin k v l r
  | size r > 3 * size l = rotateL k v l r
  | size l > 3 * size r = rotateR k v l r
  | otherwise = bin k v l r

-- `balanceL` repairs a node whose left subtree may have grown (an insert into
-- `l`) or whose right subtree may have shrunk (a delete from `r`). Only the
-- left-heavy check can fire, so the right side is never inspected for a
-- rotation. Matching each child once reads the cached sizes directly; the
-- result is identical to `balance` under that precondition.
balanceL : k -> v -> Map k v -> Map k v -> Map k v
balanceL k v Tip r = Bin (size r + 1) k v Tip r
balanceL k v (l@(Bin sl _ _ _ _)) Tip =
  if sl <= 1 then Bin (sl + 1) k v l Tip else rotateR k v l Tip
balanceL k v (l@(Bin sl _ _ _ _)) (r@(Bin sr _ _ _ _)) =
  if sl > 3 * sr && sl + sr > 1 then
    rotateR k v l r
  else
    Bin (sl + sr + 1) k v l r

-- Mirror of `balanceL`: the right subtree may have grown (an insert into `r`)
-- or the left subtree may have shrunk (a delete from `l`).
balanceR : k -> v -> Map k v -> Map k v -> Map k v
balanceR k v l Tip = Bin (size l + 1) k v l Tip
balanceR k v Tip (r@(Bin sr _ _ _ _)) =
  if sr <= 1 then Bin (sr + 1) k v Tip r else rotateL k v Tip r
balanceR k v (l@(Bin sl _ _ _ _)) (r@(Bin sr _ _ _ _)) =
  if sr > 3 * sl && sl + sr > 1 then
    rotateL k v l r
  else
    Bin (sl + sr + 1) k v l r

-- Right subtree too heavy: single left rotation, or double if its left
-- grandchild outweighs its right.
rotateL : k -> v -> Map k v -> Map k v -> Map k v
rotateL k v l (r@(Bin _ _ _ rl rr)) =
  if size rl < 2 * size rr then singleL k v l r else doubleL k v l r
rotateL _k _v _l Tip = panic "Map.rotateL: empty right subtree"

-- Left subtree too heavy: mirror of rotateL.
rotateR : k -> v -> Map k v -> Map k v -> Map k v
rotateR k v (l@(Bin _ _ _ ll lr)) r =
  if size lr < 2 * size ll then singleR k v l r else doubleR k v l r
rotateR _k _v Tip _r = panic "Map.rotateR: empty left subtree"

singleL : k -> v -> Map k v -> Map k v -> Map k v
singleL k1 v1 t1 (Bin _ k2 v2 t2 t3) = bin k2 v2 (bin k1 v1 t1 t2) t3
singleL _k1 _v1 _t1 Tip = panic "Map.singleL: empty right subtree"

singleR : k -> v -> Map k v -> Map k v -> Map k v
singleR k1 v1 (Bin _ k2 v2 t1 t2) t3 = bin k2 v2 t1 (bin k1 v1 t2 t3)
singleR _k1 _v1 Tip _t3 = panic "Map.singleR: empty left subtree"

doubleL : k -> v -> Map k v -> Map k v -> Map k v
doubleL k1 v1 t1 (Bin _ k2 v2 (Bin _ k3 v3 t2 t3) t4) =
  bin k3 v3 (bin k1 v1 t1 t2) (bin k2 v2 t3 t4)
doubleL _k1 _v1 _t1 _ = panic "Map.doubleL: malformed right subtree"

doubleR : k -> v -> Map k v -> Map k v -> Map k v
doubleR k1 v1 (Bin _ k2 v2 t1 (Bin _ k3 v3 t2 t3)) t4 =
  bin k3 v3 (bin k2 v2 t1 t2) (bin k1 v1 t3 t4)
doubleR _k1 _v1 _ _t4 = panic "Map.doubleR: malformed left subtree"

-- # Construction

{- | The map with no entries.

   It needs no `Ord k`, where the prelude's `empty` at this type does.

   > entries (insert 1 "a" empty)
   [(1, "a")] -}
export
empty : Map k v
empty = Tip

{- | A map with one entry.

   > size (singleton 1 "a")
   1 -}
export
singleton : k -> v -> Map k v
singleton k v = Bin 1 k v Tip Tip

{- | A map holding the pairs of an association list.

   When a key appears more than once, the later pair wins. The
   `Map { k => v, ... }` literal is the same operation.

   > keys (fromList [(3, 0), (1, 0), (2, 0)])
   [1, 2, 3]
   > getOr 0 1 (fromList [(1, 10), (1, 20)])
   20
   > size (fromList [(0.0 / 0.0, 1), (1.0, 2), (0.0 / 0.0, 3)])
   2 -}
export
fromList : Ord k => List (k, v) -> Map k v
fromList xs =
  let n = ascendingRunLength xs
  if n == length xs then fst (buildAscending n xs) else fromUnsorted xs

{- | A map holding the pairs of an association list, combining the values of a
   repeated key.

   When a key appears more than once, the pairs are combined from the first to
   the last, each step storing `f new old` as `insertWith` does.

   > toList (fromListWith (n o => n + o) [(1, 10), (2, 20), (1, 5)])
   [15, 20]
   > toList (fromListWith (n o => n ++ o) [("a", "x"), ("a", "y")])
   ["yx"] -}
export
fromListWith : Ord k => (v -> v -> <e> v) -> List (k, v) -> <e> Map k v
fromListWith f xs = fold (m (k, v) => insertWith f k v m) Tip xs

-- Stable-sorts the pairs by key in an array, keeps the last pair of each run of
-- keys that `compare` calls equal (the later pair wins, as `insert` decides it),
-- and builds the tree from the array. The list holds two or more pairs: `fromList`
-- sends a shorter one down the ascending path.
fromUnsorted : Ord k => List (k, v) -> Map k v
fromUnsorted xs =
  let src = arrayFromList xs
  let n = arrayLength src
  sortRunsByKey src n 0
  let sorted =
    if n <= sortRunWidth then
      src
    else
      mergePassesByKey src (arrayMake n (arrayGetUnsafe 0 src)) n sortRunWidth
  buildRange sorted 0 (keepLastOfEachKey sorted n 0 0)

-- The run length `sortRunsByKey` insertion-sorts before the merge passes start.
sortRunWidth : Int
sortRunWidth = 8

keyGt : Ord k => (k, v) -> (k, v) -> Bool
keyGt (a, _) (b, _) = match compare a b
  Gt => True
  _ => False

keyEq : Ord k => (k, v) -> (k, v) -> Bool
keyEq (a, _) (b, _) = match compare a b
  Eq => True
  _ => False

-- Insertion-sorts each run of `sortRunWidth` pairs of `a[lo, n)` in place.
-- Stable: a pair moves left only past pairs with a strictly greater key.
sortRunsByKey : Ord k => Array (k, v) -> Int -> Int -> Unit
-- Bound: the specialize pass copies a top-level function per instance and not a where-local go, which would compare through the dictionary. The same holds for every `ByKey` function below.
-- lint-disable-next-line rule-threaded-invariant
sortRunsByKey a n lo
  | lo >= n = ()
  | otherwise =
    let hi = min (lo + sortRunWidth) n
    insertionRunByKey a lo hi (lo + 1)
    sortRunsByKey a n hi

insertionRunByKey : Ord k => Array (k, v) -> Int -> Int -> Int -> Unit
-- Bound: kept top-level so the specialize pass copies it per instance, as `sortRunsByKey` is.
-- lint-disable-next-line rule-threaded-invariant
insertionRunByKey a lo hi i
  | i >= hi = ()
  | otherwise =
    insertionShiftByKey a lo i (arrayGetUnsafe i a)
    insertionRunByKey a lo hi (i + 1)

insertionShiftByKey : Ord k => Array (k, v) -> Int -> Int -> (k, v) -> Unit
-- Bound: kept top-level so the specialize pass copies it per instance, as `sortRunsByKey` is.
-- lint-disable-next-line rule-threaded-invariant
insertionShiftByKey a lo j x
  | j <= lo = arraySetUnsafe j x a
  | keyGt (arrayGetUnsafe (j - 1) a) x =
    arraySetUnsafe j (arrayGetUnsafe (j - 1) a) a
    insertionShiftByKey a lo (j - 1) x
  | otherwise = arraySetUnsafe j x a

-- Bottom-up merge sort over two buffers of `n` pairs. Each pass merges adjacent
-- runs of `width` from `src` into `dst`, then the buffers swap and `width`
-- doubles; the buffer that holds the sorted pairs is returned. Stable: on a tie
-- the left run's pair is taken first.
mergePassesByKey : Ord k =>
  Array (k, v) ->
  Array (k, v) ->
  Int ->
  Int ->
  Array (k, v)
-- Bound: kept top-level so the specialize pass copies it per instance, as `sortRunsByKey` is.
-- lint-disable-next-line rule-threaded-invariant
mergePassesByKey src dst n width
  | width >= n = src
  | otherwise =
    mergeRunsByKey src dst n width 0
    mergePassesByKey dst src n (width * 2)

mergeRunsByKey : Ord k =>
  Array (k, v) ->
  Array (k, v) ->
  Int ->
  Int ->
  Int ->
  Unit
-- Bound: kept top-level so the specialize pass copies it per instance, as `sortRunsByKey` is.
-- lint-disable-next-line rule-threaded-invariant
mergeRunsByKey src dst n width lo
  | lo >= n = ()
  | otherwise =
    let mid = min (lo + width) n
    let hi = min (lo + width + width) n
    mergePairByKey src dst lo mid hi
    mergeRunsByKey src dst n width hi

-- Merges the adjacent runs `src[lo, mid)` and `src[mid, hi)` into `dst`. Two
-- runs already in order are copied without a merge.
mergePairByKey : Ord k =>
  Array (k, v) ->
  Array (k, v) ->
  Int ->
  Int ->
  Int ->
  Unit
mergePairByKey src dst lo mid hi
  | mid < hi && keyGt (arrayGetUnsafe (mid - 1) src) (arrayGetUnsafe mid src) =
    mergeByKey src dst lo mid mid hi lo
  | otherwise = arrayBlit src lo dst lo (hi - lo)

-- Merges `src[i, iEnd)` and `src[j, jEnd)` into `dst` from index `k` on.
mergeByKey : Ord k =>
  Array (k, v) ->
  Array (k, v) ->
  Int ->
  Int ->
  Int ->
  Int ->
  Int ->
  Unit
-- Bound: kept top-level so the specialize pass copies it per instance, as `sortRunsByKey` is.
-- lint-disable-next-line rule-threaded-invariant
mergeByKey src dst i iEnd j jEnd k
  | i >= iEnd = arrayBlit src j dst k (jEnd - j)
  | j >= jEnd = arrayBlit src i dst k (iEnd - i)
  | keyGt (arrayGetUnsafe i src) (arrayGetUnsafe j src) =
    arraySetUnsafe k (arrayGetUnsafe j src) dst
    mergeByKey src dst i iEnd (j + 1) jEnd (k + 1)
  | otherwise =
    arraySetUnsafe k (arrayGetUnsafe i src) dst
    mergeByKey src dst (i + 1) iEnd j jEnd (k + 1)

-- Moves the last pair of each run of equal keys in the sorted `a[0, n)` to the
-- front of `a`, in order, and returns how many there are. `i` reads and `w`
-- writes; `w` never passes `i`.
keepLastOfEachKey : Ord k => Array (k, v) -> Int -> Int -> Int -> Int
-- Bound: kept top-level so the specialize pass copies it per instance, as `sortRunsByKey` is.
-- lint-disable-next-line rule-threaded-invariant
keepLastOfEachKey a n i w
  | i >= n = w
  | i + 1 < n && keyEq (arrayGetUnsafe i a) (arrayGetUnsafe (i + 1) a) =
    keepLastOfEachKey a n (i + 1) w
  | otherwise =
    arraySetUnsafe w (arrayGetUnsafe i a) a
    keepLastOfEachKey a n (i + 1) (w + 1)

-- A perfectly balanced tree of `a[lo, hi)`, whose keys must be strictly
-- ascending. The left subtree takes the smaller half, as `buildNode` splits.
buildRange : Array (k, v) -> Int -> Int -> Map k v
buildRange a lo hi
  | lo >= hi = Tip
  | otherwise =
    let mid = lo + (hi - lo - 1) / 2
    let (k, v) = arrayGetUnsafe mid a
    Bin (hi - lo) k v (buildRange a lo mid) (buildRange a (mid + 1) hi)

-- Length of the longest prefix whose keys are strictly ascending.
ascendingRunLength : Ord k => List (k, v) -> Int
ascendingRunLength [] = 0
ascendingRunLength ((k, _) :: rest) = ascendingRunFrom k 1 rest

ascendingRunFrom : Ord k => k -> Int -> List (k, v) -> Int
ascendingRunFrom _ n [] = n
ascendingRunFrom prev n ((k, _) :: rest) =
  if lt prev k then ascendingRunFrom k (n + 1) rest else n

-- Builds a perfectly balanced tree from the first `n` pairs and returns it
-- with the pairs that follow. The first `n` keys must be strictly ascending.
buildAscending : Int -> List (k, v) -> (Map k v, List (k, v))
buildAscending n xs
  | n <= 0 = (Tip, xs)
  | otherwise = buildNode n xs

buildNode : Int -> List (k, v) -> (Map k v, List (k, v))
buildNode n xs =
  let nl = (n - 1) / 2
  let nr = n - 1 - nl
  let (l, rest) = buildAscending nl xs
  match rest
    (k, v) :: rest2 =>
      let (r, rest3) = buildAscending nr rest2
      (Bin n k v l r, rest3)
    [] => panic "Map.buildNode: fewer pairs than the run length"

-- > size (Map { 1 => 10, 2 => 20, 3 => 30 })
-- 3
-- > getOr 0 2 (Map { 1 => 10, 2 => 20 })
-- 20
-- > size (Map { } : Map Int Int)
-- 0

-- # Query

{- | The number of entries, in `O(1)`.

   > size (fromList [(1, 10), (2, 20), (1, 30)])
   2 -}
export
size : Map k v -> Int
size Tip = 0
size (Bin s _ _ _ _) = s

{- | Whether the map has no entries.

   > isEmpty (empty : Map Int Int)
   True -}
export
isEmpty : Map k v -> Bool
isEmpty Tip = True
isEmpty _ = False

{- | The value at `k`, or `None` when the key is absent.

   > get 2 (fromList [(1, 10), (2, 20)])
   Some 20
   > get 9 (fromList [(1, 10), (2, 20)])
   None -}
export
get : Ord k => k -> Map k v -> Option v
get _k Tip = None
get k (Bin _ k2 v l r) = match compare k k2
  Lt => get k l
  Gt => get k r
  Eq => Some v

{- | `m[k]` is the value at `k`.

   Panics with an index error when the key is absent; `get` is the
   `Option`-returning form. The `Index` interface takes the map first, so
   this is `index m k` where `get` is `get k m`. -}
export impl Index (Map k v) k v requires Ord k, Debug k where
  index m k = match get k m
    Some v => v
    None => indexError "key not found: \{debug k}"

{- | Whether `k` is present.

   > has 2 (fromList [(1, 10), (2, 20)])
   True
   > has 9 (fromList [(1, 10), (2, 20)])
   False -}
export
has : Ord k => k -> Map k v -> Bool
has _k Tip = False
has k (Bin _ k2 _ l r) = match compare k k2
  Lt => has k l
  Gt => has k r
  Eq => True

{- | The value at `k`, or `d` when the key is absent.

   > getOr 0 2 (fromList [(1, 10), (2, 20)])
   20
   > getOr 0 9 (fromList [(1, 10), (2, 20)])
   0 -}
export
getOr : Ord k => v -> k -> Map k v -> v
getOr d k m = go m
  where
    go Tip = d
    go (Bin _ k2 v l r) = match compare k k2
      Lt => go l
      Gt => go r
      Eq => v

-- # Insertion

{- | The map with `v` stored at `k`, replacing any existing value.

   > getOr 0 2 (insert 2 99 (fromList [(1, 10), (2, 20)]))
   99 -}
export
insert : Ord k => k -> v -> Map k v -> Map k v
-- Bound: a where-local go gets no per-instance copy from the specialize pass, so it would compare through the dictionary.
-- lint-disable-next-line rule-threaded-invariant
insert k v Tip = singleton k v
insert k v (Bin s k2 v2 l r) = match compare k k2
  Lt => balanceL k2 v2 (insert k v l) r
  Gt => balanceR k2 v2 l (insert k v r)
  Eq => Bin s k v l r

{- | The map with `v` stored at `k`, combining with an existing value.

   When `k` is already present, the stored value becomes `f v old`. When it
   is absent, `v` is stored as it is.

   > getOr 0 1 (insertWith (n o => n + o) 1 5 (fromList [(1, 10)]))
   15 -}
export
insertWith : Ord k => (v -> v -> <e> v) -> k -> v -> Map k v -> <e> Map k v
-- Bound: the specialize pass copies this function per instance; the copies of a where-local go share its name, so none is lifted.
-- lint-disable-next-line rule-threaded-invariant
insertWith _f k v Tip = singleton k v
insertWith f k v (Bin s k2 v2 l r) = match compare k k2
  Lt => balanceL k2 v2 (insertWith f k v l) r
  Gt => balanceR k2 v2 l (insertWith f k v r)
  Eq => Bin s k2 (f v v2) l r

{- | The map with the function applied to the value at `k`.

   Unchanged when `k` is absent.

   > getOr 0 1 (adjust (n => n * 10) 1 (fromList [(1, 5), (2, 6)]))
   50 -}
export
adjust : Ord k => (v -> <e> v) -> k -> Map k v -> <e> Map k v
adjust f k m = go m
  where
    go Tip = Tip
    go (Bin s k2 v2 l r) = match compare k k2
      Lt => Bin s k2 v2 (go l) r
      Gt => Bin s k2 v2 l (go r)
      Eq => Bin s k2 (f v2) l r

{- | The map with the value at `k` inserted, changed or removed by `f`.

   `f` receives `Some old` when `k` is present and `None` when it is absent. A
   result of `Some v` stores `v` at `k` and a result of `None` leaves `k` out.

   > entries (alter (_ => Some 0) 3 (fromList [(1, 10)]))
   [(1, 10), (3, 0)]
   > entries (alter (o => map (n => n + 1) o) 1 (fromList [(1, 10)]))
   [(1, 11)]
   > entries (alter (_ => None) 1 (fromList [(1, 10), (2, 20)]))
   [(2, 20)] -}
export
alter : Ord k => (Option v -> <e> Option v) -> k -> Map k v -> <e> Map k v
alter f k m = go m
  where
    go Tip = match f None
      None => Tip
      Some v => singleton k v
    go (Bin s k2 v2 l r) = match compare k k2
      Lt => balance k2 v2 (go l) r
      Gt => balance k2 v2 l (go r)
      Eq => match f (Some v2)
        None => glue l r
        Some v => Bin s k2 v l r

-- # Deletion

{- | The map without the entry at `k`.

   Unchanged when `k` is absent.

   > has 2 (delete 2 (fromList [(1, 10), (2, 20)]))
   False -}
export
delete : Ord k => k -> Map k v -> Map k v
delete _k Tip = Tip
delete k (Bin _ k2 v2 l r) = match compare k k2
  Lt => balanceR k2 v2 (delete k l) r
  Gt => balanceL k2 v2 l (delete k r)
  Eq => glue l r

-- > size (delete 9 (fromList [(1, 10), (2, 20)]))
-- 2

{- `glue` joins two subtrees that were siblings under a now-deleted node, so
   every key on the left is below every key on the right.  It promotes the max
   of the larger side (or the min of the other) to be the new root, keeping the
   result balanced. -}
glue : Map k v -> Map k v -> Map k v
glue Tip r = r
glue l Tip = l
glue l r
  | size l > size r = glueMax l r
  | otherwise = glueMin l r

-- `glueMax` removes the maximum of `l`, so only the left subtree shrinks and
-- only the right-heavy check can fire; `glueMin` is the mirror image.
glueMax : Map k v -> Map k v -> Map k v
glueMax l r = match getMax l
  None => r
  Some (k, v) => balanceR k v (deleteMax l) r

glueMin : Map k v -> Map k v -> Map k v
glueMin l r = match getMin r
  None => l
  Some (k, v) => balanceL k v l (deleteMin r)

-- # Minimum and maximum

{- | The smallest entry and the map without it, or `None` when the map is
   empty.

   > minView (fromList [(2, "b"), (1, "a")])
   Some (1, "a", fromList [(2, "b")]) -}
export
minView : Map k v -> Option (k, v, Map k v)
minView Tip = None
-- The explicit match avoids the closure that `map` would allocate per call.
-- lint-disable-next-line rule-match-to-map
minView m = match getMin m
  None => None
  Some (k, v) => Some (k, v, deleteMin m)

{- | The largest entry and the map without it, or `None` when the map is
   empty.

   > maxView (fromList [(2, "b"), (1, "a")])
   Some (2, "b", fromList [(1, "a")]) -}
export
maxView : Map k v -> Option (k, v, Map k v)
maxView Tip = None
-- The explicit match avoids the closure that `map` would allocate per call.
-- lint-disable-next-line rule-match-to-map
maxView m = match getMax m
  None => None
  Some (k, v) => Some (k, v, deleteMax m)

{- | The entry with the smallest key, or `None` when the map is empty.

   > getMin (fromList [(3, 0), (1, 0), (2, 0)])
   Some (1, 0) -}
export
getMin : Map k v -> Option (k, v)
getMin Tip = None
getMin (Bin _ k v Tip _) = Some (k, v)
getMin (Bin _ _ _ l _) = getMin l

{- | The entry with the largest key, or `None` when the map is empty.

   > getMax (fromList [(3, 0), (1, 0), (2, 0)])
   Some (3, 0) -}
export
getMax : Map k v -> Option (k, v)
getMax Tip = None
getMax (Bin _ k v _ Tip) = Some (k, v)
getMax (Bin _ _ _ _ r) = getMax r

{- | The map without its smallest entry.

   Unchanged when the map is empty.

   > keys (deleteMin (fromList [(3, 0), (1, 0), (2, 0)]))
   [2, 3] -}
export
deleteMin : Map k v -> Map k v
deleteMin Tip = Tip
deleteMin (Bin _ _ _ Tip r) = r
deleteMin (Bin _ k v l r) = balanceR k v (deleteMin l) r

{- | The map without its largest entry.

   Unchanged when the map is empty.

   > keys (deleteMax (fromList [(3, 0), (1, 0), (2, 0)]))
   [1, 2] -}
export
deleteMax : Map k v -> Map k v
deleteMax Tip = Tip
deleteMax (Bin _ _ _ l Tip) = l
deleteMax (Bin _ k v l r) = balanceL k v l (deleteMax r)

-- # Folds and traversal

{- | A right fold over the entries in ascending key order.

   > foldRightWithKey (k v acc => k :: acc) [] (fromList [(2, 0), (1, 0)])
   [1, 2] -}
export
foldRightWithKey : (k -> v -> b -> <e> b) -> b -> Map k v -> <e> b
foldRightWithKey _f z Tip = z
foldRightWithKey f z (Bin _ k v l r) =
  foldRightWithKey f (f k v (foldRightWithKey f z r)) l

{- | A left fold over the entries in ascending key order.

   > foldWithKey (acc k v => acc + v) 0 (fromList [(1, 10), (2, 20)])
   30 -}
export
foldWithKey : (b -> k -> v -> <e> b) -> b -> Map k v -> <e> b
foldWithKey _f z Tip = z
foldWithKey f z (Bin _ k v l r) = foldWithKey f (f (foldWithKey f z l) k v) r

{- | The entries as pairs, in ascending key order.

   > entries (fromList [(2, 20), (1, 10), (3, 30)])
   [(1, 10), (2, 20), (3, 30)] -}
export
entries : Map k v -> List (k, v)
entries m = entriesOnto m []

entriesOnto : Map k v -> List (k, v) -> List (k, v)
entriesOnto Tip acc = acc
entriesOnto (Bin _ k v l r) acc = entriesOnto l ((k, v) :: entriesOnto r acc)

{- | The entries from `start` upwards in ascending key order, at most `limit`
   of them.

   A `start` of `None` begins at the smallest key and a `limit` of `None` reads
   to the end, so `entriesFrom None None` is `entries`. The start key is
   inclusive and need not be present: the read begins at the next key above it.
   A `limit` of zero or less reads nothing.

   The read descends to `start` and stops as soon as the limit is met, without
   visiting the entries on either side of what it returns, so a page of a large
   map costs the page: `O(log n + limit)`, against the `O(n)` of taking a prefix
   of `entries`.

   > entriesFrom (Some "b") (Some 2) (fromList [("a", 1), ("b", 2), ("c", 3), ("d", 4)])
   [("b", 2), ("c", 3)]
   > entriesFrom (Some "b") (Some 0) (fromList [("a", 1), ("b", 2)])
   []
   > entriesFrom (Some "z") None (fromList [("a", 1), ("b", 2)])
   []
   > entriesFrom None None (fromList [("b", 2), ("a", 1)])
   [("a", 1), ("b", 2)] -}
export
entriesFrom : Ord k => Option k -> Option Int -> Map k v -> List (k, v)
entriesFrom start limit m =
  let (Scan taken _ _) = scanFrom start m (scanStart limit)
  reverse taken

-- The entries still to visit: the next node's key and value, its right
-- subtree, and the frames above it. Invariant: every key in a frame's right
-- subtree is above the frame's key and below the key of the frame above it,
-- so the head of an `Enum` is always the smallest entry not yet produced.
data Enum k v = End | More k v (Map k v) (Enum k v)

consEnum : Map k v -> Enum k v -> Enum k v
consEnum Tip e = e
consEnum (Bin _ k v l r) e = consEnum l (More k v r e)

consEnumFrom : Ord k => k -> Map k v -> Enum k v -> Enum k v
consEnumFrom _ Tip e = e
consEnumFrom from (Bin _ k v l r) e =
  if k < from then consEnumFrom from r e else consEnumFrom from l (More k v r e)

-- An adapter's sequence carries its `Enum` as a thunk, so the descent that
-- builds it runs when an entry is requested, not when the sequence is built.
stepEnum : (Unit -> Enum k v) -> Option ((k, v), Unit -> Enum k v)
stepEnum pending = match pending ()
  End => None
  More k v r e => Some ((k, v), _ => consEnum r e)

{- | The entries in ascending key order, produced on demand.

   > toList (toSeq (fromList [(2, "b"), (1, "a")]))
   [(1, "a"), (2, "b")] -}
export
toSeq : Map k v -> Seq (k, v)
toSeq m = unfold stepEnum (_ => consEnum m End)

{- | The entries whose key is at least `from`, in ascending key order.

   > toList (toSeqFrom 2 (fromList [(1, "a"), (2, "b"), (3, "c")]))
   [(2, "b"), (3, "c")] -}
export
toSeqFrom : Ord k => k -> Map k v -> Seq (k, v)
toSeqFrom from m = unfold stepEnum (_ => consEnumFrom from m End)

{- The entries taken so far in reverse traversal order, how many more the limit
   still allows, and whether the limit is filled. Every later step is a no-op
   once it is. -}
data Scan k v = Scan (List (k, v)) (Option Int) Bool

scanDone : Scan k v -> Bool
scanDone (Scan _ _ done) = done

-- A limit of no entries at all leaves the scan with nothing to do.
scanStart : Option Int -> Scan k v
scanStart None = Scan [] None False
scanStart (Some limit) = Scan [] (Some limit) (limit <= 0)

-- Take one in-range entry, ending the scan when it was the last the limit
-- allows.
takeEntry : k -> v -> Scan k v -> Scan k v
takeEntry k v (Scan taken remaining _) =
  let kept = (k, v) :: taken
  match remaining
    None => Scan kept None False
    Some left => Scan kept (Some (left - 1)) (left <= 1)

belowBound : Ord k => k -> Option k -> Bool
belowBound _ None = False
belowBound k (Some bound) = lt k bound

{- Walk from `start` in key order, entering a subtree only when it can still
   hold an entry the read wants. A node below the bound puts its whole left
   subtree below the bound too, by the search invariant, so that subtree is
   discarded without one of its nodes being visited; at or above the bound the
   bound is discharged, because every key right of an in-range key is in range
   as well. A filled limit ends the descent where it stands rather than
   trimming a larger result. -}
scanFrom : Ord k => Option k -> Map k v -> Scan k v -> Scan k v
scanFrom _ Tip scan = scan
scanFrom lo (Bin _ k v l r) scan =
  if scanDone scan then
    scan
  else if belowBound k lo then
    scanFrom lo r scan
  else
    let afterLeft = scanFrom lo l scan
    if scanDone afterLeft then
      afterLeft
    else
      scanFrom None r (takeEntry k v afterLeft)

{- | The keys, in ascending order.

   > keys (fromList [(2, 0), (3, 0), (1, 0)])
   [1, 2, 3] -}
export
keys : Map k v -> List k
keys m = keysOnto m []

keysOnto : Map k v -> List k -> List k
keysOnto Tip acc = acc
keysOnto (Bin _ k _ l r) acc = keysOnto l (k :: keysOnto r acc)

{- | The values, in ascending order of their keys.

   > values (fromList [(2, 20), (1, 10), (3, 30)])
   [10, 20, 30] -}
export
values : Map k v -> List v
values m = valuesOnto m []

valuesOnto : Map k v -> List v -> List v
valuesOnto Tip acc = acc
valuesOnto (Bin _ _ v l r) acc = valuesOnto l (v :: valuesOnto r acc)

{- | The map with the function applied to every value, where the function also
   receives the key. The function runs once per entry, in ascending key order.

   `map` is the form whose function sees only the value.

   > values (mapWithKey (k v => k + v) (fromList [(1, 10), (2, 20)]))
   [11, 22] -}
export
mapWithKey : (k -> v -> <e> w) -> Map k v -> <e> Map k w
-- The `let` chain fixes the order the callback runs in: left subtree, this
-- entry, right subtree. A single `Bin s k (f k v) (go l) (go r)` leaves the
-- argument evaluation order, and with it the order of the callback's effects,
-- to the engine.
mapWithKey _f Tip = Tip
mapWithKey f (Bin s k v l r) =
  let l2 = mapWithKey f l
  let w = f k v
  let r2 = mapWithKey f r
  Bin s k w l2 r2

{- | The map with the function applied to every key.

   When two keys map to the same new key, the entry of the greater original key
   stays. The function runs once per entry, in ascending key order.

   > entries (mapKeys (k => k * 10) (fromList [(1, "a"), (2, "b")]))
   [(10, "a"), (20, "b")]
   > entries (mapKeys (k => k / 10) (fromList [(11, "a"), (12, "b"), (25, "c")]))
   [(1, "b"), (2, "c")] -}
export
mapKeys : Ord j => (k -> <e> j) -> Map k v -> <e> Map j v
mapKeys f m = fromList (reverse (foldWithKey (acc k v => (f k, v) :: acc) [] m))

-- ── Split / join ────────────────────────────────────────────────────────

{- The join-based kit (Adams 1992; Blelloch, Ferizovic & Sun 2016).  `balance`
   above only ever repairs an imbalance of *one* element, which is all an
   insert or a delete can create.  Combining two whole maps needs two stronger
   primitives that cope with subtrees of wildly different weights:

     • `link k v l r`  — rebuild `l < k < r` into one balanced map, for any
                         weights of `l` and `r`.  Adams' concat3.
     • `link2 l r`     — the same without a dividing key, for when that key is
                         being dropped (`difference`, `filterWithKey`).

   Both descend the heavier side until the two weights are within delta, then
   hand back to `balance` on the way out — so each is O(|log |l| - log |r||).
   With `splitAt`, every combining operation below becomes a divide-and-conquer
   over the *structure* instead of a re-insert of every element, which is what
   turns O(m·log(n+m)) into O(m·log(n/m + 1)).

   None of these need `Ord` except `splitAt`/`split`, which compare keys. -}

-- Insert at the far left / far right.  Used when one side of a `link` is empty:
-- the key still has to be pushed down to its extreme and rebalanced.
insertMin : k -> v -> Map k v -> Map k v
insertMin k v x0 = go x0
  where
    go Tip = singleton k v
    go (Bin _ k2 v2 l r) = balanceL k2 v2 (go l) r

insertMax : k -> v -> Map k v -> Map k v
insertMax k v m0 = go m0
  where
    go Tip = singleton k v
    go (Bin _ k2 v2 l r) = balanceR k2 v2 l (go r)

{- `link` joins `l < k,v < r` for arbitrarily unbalanced `l`/`r`.  When one side
   outweighs the other by more than delta we cannot just `bin` them: we
   recurse into the heavy side's inner subtree, which brings the weights into
   range, and rebalance on the way back out. -}
link : k -> v -> Map k v -> Map k v -> Map k v
link k v m0 r0 = go m0 r0
  where
    go Tip r = insertMin k v r
    go l Tip = insertMax k v l
    go (l@(Bin sl kl vl ll rl)) (r@(Bin sr kr vr lr rr))
      | 3 * sl < sr = balance kr vr (go l lr) rr
      | 3 * sr < sl = balance kl vl ll (go rl r)
      | otherwise = bin k v l r

{- `link2` is `link` with no dividing key — every key in `l` is below every key
   in `r`.  Once the weights are comparable it falls back to `glue`, which
   promotes an extreme element to be the new root. -}
link2 : Map k v -> Map k v -> Map k v
link2 Tip r = r
link2 l Tip = l
link2 (l@(Bin sl kl vl ll rl)) (r@(Bin sr kr vr lr rr))
  | 3 * sl < sr = balance kr vr (link2 l lr) rr
  | 3 * sr < sl = balance kl vl ll (link2 rl r)
  | otherwise = glue l r

{- Split a map around a key: every entry below `k`, and every entry above it.
   The entry *at* `k` (if any) is dropped -- `split` hands it back. -}
splitAt : Ord k => k -> Map k v -> (Map k v, Map k v)
splitAt _k Tip = (Tip, Tip)
splitAt k (Bin _ k2 v2 l r) = match compare k k2
  Lt =>
    let (below, above) = splitAt k l
    (below, link k2 v2 above r)
  Gt =>
    let (below, above) = splitAt k r
    (link k2 v2 l below, above)
  Eq => (l, r)

{- | The entries below `k`, the value at `k`, and the entries above `k`.

   The middle part is `None` when `k` is absent.

   > split 2 (fromList [(1, "a"), (2, "b"), (3, "c")])
   (fromList [(1, "a")], Some "b", fromList [(3, "c")])
   > split 5 (fromList [(1, "a"), (3, "c")])
   (fromList [(1, "a"), (3, "c")], None, fromList []) -}
export
split : Ord k => k -> Map k v -> (Map k v, Option v, Map k v)
split _k Tip = (Tip, None, Tip)
split k (Bin _ k2 v2 l r) = match compare k k2
  Lt =>
    let (below, found, above) = split k l
    (below, found, link k2 v2 above r)
  Gt =>
    let (below, found, above) = split k r
    (link k2 v2 l below, found, above)
  Eq => (l, Some v2, r)

-- # Filtering

{- | The entries whose key and value satisfy the predicate. The predicate runs
   once per entry, in ascending key order.

   `filter` is the form whose predicate sees only the value.

   > keys (filterWithKey (k v => v > 15) (fromList [(1, 10), (2, 20), (3, 30)]))
   [2, 3] -}
export
filterWithKey : Ord k => (k -> v -> <e> Bool) -> Map k v -> <e> Map k v
-- Same order, same reason as `mapWithKey`: left, this entry, right.
filterWithKey _p Tip = Tip
filterWithKey p (Bin _ k v l r) =
  let l2 = filterWithKey p l
  let keep = p k v
  let r2 = filterWithKey p r
  if keep then link k v l2 r2 else link2 l2 r2

{- | The entries whose value satisfies the predicate, and the entries that do
   not, as `(accepted, rejected)`. The predicate runs once per entry, in
   ascending key order.

   > partition (v => v > 15) (fromList [(1, 10), (2, 20), (3, 30)])
   (fromList [(2, 20), (3, 30)], fromList [(1, 10)]) -}
export
partition : Ord k => (v -> <e> Bool) -> Map k v -> <e> (Map k v, Map k v)
partition p m = partitionWithKey (_ v => p v) m

{- | The entries whose key and value satisfy the predicate, and the entries that
   do not, as `(accepted, rejected)`. The predicate runs once per entry, in
   ascending key order.

   `partition` is the form whose predicate sees only the value.

   > partitionWithKey (k _ => k > 1) (fromList [(1, "a"), (2, "b"), (3, "c")])
   (fromList [(2, "b"), (3, "c")], fromList [(1, "a")]) -}
export
partitionWithKey : Ord k =>
  (k -> v -> <e> Bool) ->
  Map k v ->
  <e> (Map k v, Map k v)
-- Same order, same reason as `mapWithKey`: left, this entry, right.
partitionWithKey _p Tip = (Tip, Tip)
partitionWithKey p (Bin _ k v l r) =
  let (lyes, lno) = partitionWithKey p l
  let keep = p k v
  let (ryes, rno) = partitionWithKey p r
  if keep then
    (link k v lyes ryes, link2 lno rno)
  else
    (link2 lyes ryes, link k v lno rno)

{- | The entries whose key is among `keys`.

   `keys` is any container of keys: a list, a set, an array. A key with no
   entry is passed over.

   > entries (restrictKeys [1, 3, 9] (fromList [(1, "a"), (2, "b"), (3, "c")]))
   [(1, "a"), (3, "c")] -}
export
restrictKeys : (Foldable t, Ord k) => t k -> Map k v -> Map k v
restrictKeys keys m = fold keep Tip keys
  where
    keep acc k = match get k m
      Some v => insert k v acc
      None => acc

{- | The entries whose key is not among `keys`.

   `keys` is any container of keys: a list, a set, an array.

   > entries (withoutKeys [1, 3, 9] (fromList [(1, "a"), (2, "b"), (3, "c")]))
   [(2, "b")] -}
export
withoutKeys : (Foldable t, Ord k) => t k -> Map k v -> Map k v
withoutKeys keys m = fold (acc k => delete k acc) m keys

-- # Neighbours

{- | The entry with the greatest key below `k`, or `None` when there is none.

   `k` itself does not count.

   > getBelow 3 (fromList [(1, "a"), (3, "c"), (5, "e")])
   Some (1, "a")
   > getBelow 1 (fromList [(1, "a"), (3, "c")])
   None -}
export
getBelow : Ord k => k -> Map k v -> Option (k, v)
getBelow k m = go None m
  where
    go best Tip = best
    go best (Bin _ k2 v l r) = match compare k k2
      Gt => go (Some (k2, v)) r
      _ => go best l

{- | The entry with the greatest key at or below `k`, or `None` when there is
   none.

   > getAtMost 3 (fromList [(1, "a"), (3, "c"), (5, "e")])
   Some (3, "c")
   > getAtMost 4 (fromList [(1, "a"), (3, "c"), (5, "e")])
   Some (3, "c") -}
export
getAtMost : Ord k => k -> Map k v -> Option (k, v)
getAtMost k m = go None m
  where
    go best Tip = best
    go best (Bin _ k2 v l r) = match compare k k2
      Lt => go best l
      Eq => Some (k2, v)
      Gt => go (Some (k2, v)) r

{- | The entry with the least key at or above `k`, or `None` when there is
   none.

   > getAtLeast 3 (fromList [(1, "a"), (3, "c"), (5, "e")])
   Some (3, "c")
   > getAtLeast 4 (fromList [(1, "a"), (3, "c"), (5, "e")])
   Some (5, "e") -}
export
getAtLeast : Ord k => k -> Map k v -> Option (k, v)
getAtLeast k m = go None m
  where
    go best Tip = best
    go best (Bin _ k2 v l r) = match compare k k2
      Lt => go (Some (k2, v)) l
      Eq => Some (k2, v)
      Gt => go best r

{- | The entry with the least key above `k`, or `None` when there is none.

   `k` itself does not count.

   > getAbove 3 (fromList [(1, "a"), (3, "c"), (5, "e")])
   Some (5, "e")
   > getAbove 5 (fromList [(1, "a"), (3, "c"), (5, "e")])
   None -}
export
getAbove : Ord k => k -> Map k v -> Option (k, v)
getAbove k m = go None m
  where
    go best Tip = best
    go best (Bin _ k2 v l r) = match compare k k2
      Lt => go (Some (k2, v)) l
      _ => go best r

-- # Combining

-- The combining operations are divide-and-conquer over the tree structure,
-- costing `O(m log(n/m + 1))` for maps of sizes `m <= n`.

{- | The entries of both maps. On a shared key, the first map's value wins.

   `++` on maps is `union`.

   > getOr 0 1 (union (fromList [(1, 1)]) (fromList [(1, 2), (2, 2)]))
   1 -}
export
union : Ord k => Map k v -> Map k v -> Map k v
union Tip b = b
union a Tip = a
-- A side at most a sixteenth the size of the other is cheaper to insert entry by entry.
union a b
  | size b * 16 <= size a = foldWithKey (acc k v => insertAbsent k v acc) a b
  | size a * 16 <= size b = foldWithKey (acc k v => insert k v acc) b a
  | otherwise = unionSplit a b

-- `insertAbsent` adds `k` only when it is missing; an existing entry is kept.
insertAbsent : Ord k => k -> v -> Map k v -> Map k v
insertAbsent k v m0 = go m0
  where
    go Tip = singleton k v
    go (m@(Bin _ k2 v2 l r)) = match compare k k2
      Lt => balanceL k2 v2 (go l) r
      Gt => balanceR k2 v2 l (go r)
      Eq => m

unionSplit : Ord k => Map k v -> Map k v -> Map k v
unionSplit Tip b = b
unionSplit a Tip = a
unionSplit (Bin _ k v l r) b =
  let (bl, br) = splitAt k b
  -- `k`'s own entry in `b` was dropped by `splitAt`, so the left map wins.
  link k v (unionSplit l bl) (unionSplit r br)

-- > size (union (fromList [(1, 1)]) (fromList [(1, 2), (2, 2)]))
-- 2

{- | The entries of every map in the list. On a key in more than one map, the
   earliest map's value wins, so `unions [a, b]` is `union a b`.

   > entries (unions [fromList [(1, "a")], fromList [(1, "b"), (2, "b")]])
   [(1, "a"), (2, "b")] -}
export
unions : Ord k => List (Map k v) -> Map k v
unions ms = unionsFrom Tip ms

-- The list is walked in chunks of 1024 maps, so a list of `n` maps costs at
-- most `n / 1024 + 1024` frames on an evaluator with no tail calls.
unionsFrom : Ord k => Map k v -> List (Map k v) -> Map k v
unionsFrom acc [] = acc
unionsFrom acc ms = match unionsChunk 1024 acc ms
  (acc2, rest) => unionsFrom acc2 rest

unionsChunk : Ord k =>
  Int ->
  Map k v ->
  List (Map k v) ->
  (Map k v, List (Map k v))
unionsChunk _ acc [] = (acc, [])
unionsChunk 0 acc ms = (acc, ms)
unionsChunk k acc (m :: rest) = unionsChunk (k - 1) (union acc m) rest

{- | The entries of both maps. On a shared key, the value is `f left right`.

   `f` runs once for each shared key, in ascending key order.

   > getOr 0 1 (unionWith (x y => x + y) (fromList [(1, 1)]) (fromList [(1, 2)]))
   3 -}
export
unionWith : Ord k => (v -> v -> <e> v) -> Map k v -> Map k v -> <e> Map k v
unionWith _f Tip b = b
unionWith _f a Tip = a
unionWith f a b
  | size b * 16 <= size a =
    foldWithKey (acc k w => insertWith (x y => f y x) k w acc) a b
  | size a * 16 <= size b = foldWithKey (acc k v => setWith f k v acc) b a
  | otherwise = unionWithSplit f a b

-- `insertWith` that stores the given key on a collision, so a key of the first
-- map survives a union even when `Eq`-equal keys are distinguishable.
setWith : Ord k => (v -> v -> <e> v) -> k -> v -> Map k v -> <e> Map k v
setWith f k v x0 = go x0
  where
    go Tip = singleton k v
    go (Bin s k2 v2 l r) = match compare k k2
      Lt => balanceL k2 v2 (go l) r
      Gt => balanceR k2 v2 l (go r)
      Eq => Bin s k (f v v2) l r

unionWithSplit : Ord k => (v -> v -> <e> v) -> Map k v -> Map k v -> <e> Map k v
unionWithSplit _f Tip b = b
unionWithSplit _f a Tip = a
unionWithSplit f (Bin _ k v l r) b =
  let (bl, found, br) = split k b
  -- The `let` chain runs `f` in ascending key order: left subtree, this
  -- entry, right subtree.
  let l2 = unionWithSplit f l bl
  let v2 = match found
    None => v
    Some w => f v w
  let r2 = unionWithSplit f r br
  link k v2 l2 r2

{- | The entries of the first map whose keys are absent from the second.

   > keys (difference (fromList [(1, 0), (2, 0), (3, 0)]) (fromList [(2, 0)]))
   [1, 3] -}
export
difference : Ord k => Map k v -> Map k w -> Map k v
difference Tip _b = Tip
difference a Tip = a
difference a (Bin _ k _ l r) =
  let (al, ar) = splitAt k a
  -- `splitAt` already dropped `k` from both halves, so it is simply not rebuilt.
  link2 (difference al l) (difference ar r)

{- | The keys present in both maps, each with the value `f left right`.

   `f` runs once for each shared key, in ascending key order.

   > entries (intersectionWith (x y => x + y) (fromList [(1, 10), (2, 20)]) (fromList [(2, 2), (3, 3)]))
   [(2, 22)] -}
export
intersectionWith : Ord k =>
  (v -> w -> <e> x) ->
  Map k v ->
  Map k w ->
  <e> Map k x
intersectionWith _f Tip _b = Tip
intersectionWith _f _a Tip = Tip
intersectionWith f (Bin _ k v l r) b =
  let (bl, found, br) = split k b
  -- `f` runs in ascending key order: left subtree, this entry, right subtree.
  let l2 = intersectionWith f l bl
  match found
    None => link2 l2 (intersectionWith f r br)
    Some w =>
      let x = f v w
      link k x l2 (intersectionWith f r br)

{- | The keys present in both maps, each with the first map's value.

   > entries (intersection (fromList [(1, 10), (2, 20)]) (fromList [(2, 2), (3, 3)]))
   [(2, 20)] -}
export
intersection : Ord k => Map k v -> Map k w -> Map k v
intersection a b = intersectionWith (x _ => x) a b

-- ── Typeclass instances ─────────────────────────────────────────────────

{- | `map` applies a function to every value, keeping the keys. The function
   runs once per entry, in ascending key order.

   > values (map (n => n * 10) (fromList [(1, 1), (2, 2)]))
   [10, 20] -}
export impl Mappable (Map k) where
  -- Same order, same reason as `mapWithKey`: left, this entry, right.
  map _f Tip = Tip
  map f (Bin s k v l r) =
    let l2 = map f l
    let v2 = f v
    let r2 = map f r
    Bin s k v2 l2 r2

{- | `filter` and `filterMap` test each value, keeping the keys of the
   entries that survive. The function runs once per entry, in ascending key
   order. `filterWithKey` is the form that also sees the key. -}
export impl Filterable (Map k) where
  -- Same order, same reason as `mapWithKey`: left, this entry, right.
  filterMap _f Tip = Tip
  filterMap f (Bin _ k v l r) =
    let l2 = filterMap f l
    let kept = f v
    let r2 = filterMap f r
    match kept
      Some w => link k w l2 r2
      None => link2 l2 r2

-- In-order walk that stops at the first `Break`. A step's own `ControlFlow` is
-- returned as it came, so a walk allocates nothing beyond what `f` allocates.
foldUntilTree : (b -> v -> <e> ControlFlow b) ->
  b ->
  Map k v ->
  <e> ControlFlow b
foldUntilTree f z0 t0 = go z0 t0
  where
    go z Tip = Continue z
    go z (Bin _ _ v l r) = match l
      Tip => visit z v r
      _ =>
        let left = go z l
        match left
          Break _ => left
          Continue z' => visit z' v r
    visit z v r =
      let step = f z v
      match step
        Break _ => step
        Continue z' => match r
          Tip => step
          _ => go z' r

{- | The `Foldable` methods visit the values in ascending key order, so
   `toList`, `length`, `elem`, `sum`, `maximum`, `any`, and `all` fold over
   the values, not the `(k, v)` pairs. `entries` gives the pairs.
   `foldRight` combines from the largest key down.

   > toList (fromList [(2, 20), (1, 10)])
   [10, 20]
   > length (fromList [(1, 10), (2, 20)])
   2
   > isEmpty (fromList [(1, 10)] : Map Int Int)
   False
   > elem 20 (fromList [(1, 10), (2, 20)])
   True
   > sum (fromList [(1, 10), (2, 20)])
   30 -}
export impl Foldable (Map k) where
  fold f z m = foldWithKey (acc _ v => f acc v) z m
  foldRight f z m = foldRightWithKey (_ v acc => f v acc) z m
  foldUntil f z m = match foldUntilTree f z m
    Continue r => r
    Break r => r
  toList m = values m
  isEmpty Tip = True
  isEmpty _ = False
  length m = size m

{- | Two maps are equal when they hold the same keys with equal values,
   regardless of how they were built.

   > eq (fromList [(1, 10), (2, 20)]) (fromList [(2, 20), (1, 10)])
   True -}
export impl Eq (Map k v) requires Eq k, Eq v where
  eq a b = size a == size b && walkEnums eqLeaf (enumAll a) (enumAll b)

{- | Maps compare lexicographically by their ascending `(key, value)` pairs.

   > compare (fromList [(1, 10)]) (fromList [(1, 20)])
   Lt -}
export impl Ord (Map k v) requires Ord k, Ord v where
  compare a b = walkEnums compareLeaf (enumAll a) (enumAll b)

{- | Maps hash by their ascending `(key, value)` pairs, so equal maps hash equally. -}
export impl Hashable (Map k v) requires Hashable k, Hashable v where
  hash m = hash (entries m)

{- | `debug` renders a map as `fromList [(k, v), ...]`.

   > debug (fromList [(1, 10), (2, 20)])
   "fromList [(1, 10), (2, 20)]" -}
export impl Debug (Map k v) requires Debug k, Debug v where
  debug m = "fromList \{debug (entries m)}"

-- Comma-joined `k => v` entries for `Display (Map k v)`; keys/values render via
-- `display` (unquoted), the Display convention.  `entries` gives ascending pairs.
displayMapEntries : (Display k, Display v) => List (k, v) -> String
displayMapEntries es =
  stringConcat (intersperse ", " (map ((k, v) => "\{k} => \{v}") es))

{- | `display` renders a map in its literal syntax, `Map { k => v, ... }`.

   > display (fromList [(1, 10), (2, 20)])
   "Map { 1 => 10, 2 => 20 }"
   > display (empty : Map Int Int)
   "Map {}" -}
export impl Display (Map k v) requires Display k, Display v where
  display m = match entries m
    [] => "Map {}"
    es => "Map { \{displayMapEntries es} }"

-- | `++` on maps is `union`: the left map wins on shared keys.
export impl Semigroup (Map k v) requires Ord k where
  append a b = union a b

-- | The `Map { k => v, ... }` literal builds its map through this instance.
export impl FromEntries (Map k v) (k, v) requires Ord k where
  fromEntries es = fromList es

-- `empty` is nullary and so dispatches on its result type; the impl's
-- `requires Ord k` carries no dict here because `Tip` needs none, so a
-- return-position `empty : Map k v` grounds cleanly.
{- | The map with no entries.

   > isEmpty (empty : Map Int Int)
   True -}
export impl Monoid (Map k v) requires Ord k where
  empty = Tip

-- # Grouping

{- | How many elements of the list map to each key.

   Only keys that occur are present.

   > countOn (x => x % 2) [1, 2, 3, 5]
   fromList [(0, 1), (1, 3)]
   > countOn (x => x) ([] : List Int)
   fromList [] -}
export
countOn : Ord k => (a -> <e> k) -> List a -> <e> Map k Int
countOn key xs = map (cell => !cell) (fold (m x => countKey (key x) m) Tip xs)

-- `countKey` and `collectAt` write the cell a repeat key already has, so only
-- a new key rebuilds a path. The cells stay inside the fold that made them:
-- `countOn` and `groupOn` return a map of what the cells hold at the end.
countKey : Ord k => k -> Map k (Ref Int) -> Map k (Ref Int)
countKey k cells = match get k cells
  Some cell =>
    cell := !cell + 1
    cells
  None => insert k (Ref 1) cells

collectAt : Ord k => k -> a -> Map k (Ref (List a)) -> Map k (Ref (List a))
collectAt k x cells = match get k cells
  Some cell =>
    cell := x :: !cell
    cells
  None => insert k (Ref [x]) cells

{- | The elements of the list collected under the key each maps to.

   Within a group the elements keep their order in the input.

   > groupOn (x => x % 2) [1, 2, 3, 4, 5]
   fromList [(0, [2, 4]), (1, [1, 3, 5])]
   > groupOn (x => x) ([] : List Int)
   fromList [] -}
export
groupOn : Ord k => (a -> <e> k) -> List a -> <e> Map k (List a)
groupOn key xs =
  map (cell => reverse !cell) (fold (m x => collectAt (key x) x m) Tip xs)

-- # Invariants

{- | Whether the map's internal tree satisfies its invariants: keys in
   search order, correct cached sizes, and balanced subtrees.

   Every map built with this module's functions is well formed. This is a
   debugging aid and the basis of the module's property tests. It costs
   `O(n log n)`. -}
export
wellFormed : Ord k => Map k v -> Bool
wellFormed Tip = True
wellFormed (Bin s k _v l r) =
  let sizeOk = size l + size r + 1 == s
  let orderOk = allKeys (lk => lt lk k) l && allKeys (gk => gt gk k) r
  sizeOk && balancedAt l r && orderOk && wellFormed l && wellFormed r

-- Every key in the subtree satisfies the predicate.
allKeys : (k -> Bool) -> Map k v -> Bool
allKeys _p Tip = True
allKeys p (Bin _ k _ l r) = p k && allKeys p l && allKeys p r

-- The weight-balance bound between two siblings: tiny pairs are exempt,
-- otherwise neither may exceed delta (= 3) times the other.
balancedAt : Map k v -> Map k v -> Bool
balancedAt l r =
  let sl = size l
  let sr = size r
  if sl + sr <= 1 then True else sl <= 3 * sr && sr <= 3 * sl

-- # Lockstep walks for Eq and Ord

enumAll : Map k v -> Enum k v
enumAll m = consEnum m End

-- A lockstep walk over two enumerations: a verdict, or both enumerations
-- resumed after a chunk. A verdict ends the walk without visiting the rest.
data Walk k v r = Decided r | Resume (Enum k v) (Enum k v)

-- Chunks of 16 entries, then doubling sizes: the per-entry step stays a leaf
-- call, and the recursion depth stays logarithmic in the entry count.
walkEnums : (Int -> Enum k v -> Enum k v -> Walk k v r) ->
  Enum k v ->
  Enum k v ->
  r
walkEnums leaf x0 y0 = more 16 x0 y0
  where
    more size x y = match walkChunk leaf size x y
      Decided result => result
      Resume x1 y1 => more (walkNextSize size) x1 y1

walkNextSize : Int -> Int
walkNextSize size = if size < 1073741824 then size * 2 else size

walkChunk : (Int -> Enum k v -> Enum k v -> Walk k v r) ->
  Int ->
  Enum k v ->
  Enum k v ->
  Walk k v r
walkChunk leaf size x y =
  if size <= 16 then
    leaf size x y
  else
    let left = size / 2
    match walkChunk leaf left x y
      Resume x1 y1 => walkChunk leaf (size - left) x1 y1
      done => done

eqLeaf : (Eq k, Eq v) => Int -> Enum k v -> Enum k v -> Walk k v Bool
eqLeaf 0 x y = Resume x y
eqLeaf _ End End = Decided True
eqLeaf count (More k1 v1 r1 e1) (More k2 v2 r2 e2) =
  if k1 == k2 && v1 == v2 then
    eqLeaf (count - 1) (consEnum r1 e1) (consEnum r2 e2)
  else
    Decided False
eqLeaf _ _ _ = Decided False

compareLeaf : (Ord k, Ord v) => Int -> Enum k v -> Enum k v -> Walk k v Ordering
compareLeaf 0 x y = Resume x y
compareLeaf _ End End = Decided Eq
compareLeaf _ End _ = Decided Lt
compareLeaf _ _ End = Decided Gt
compareLeaf count (More k1 v1 r1 e1) (More k2 v2 r2 e2) = match compare k1 k2
  Eq => match compare v1 v2
    Eq => compareLeaf (count - 1) (consEnum r1 e1) (consEnum r2 e2)
    other => Decided other
  other => Decided other

-- ── Properties ──────────────────────────────────────────────────────────

prop "fromList builds a well-formed tree" (xs : List (Int, Int)) =
  wellFormed (fromList xs)

prop "keys come out strictly ascending" (xs : List (Int, Int)) =
  isSortedBy (<) (keys (fromList xs))

prop "insert then lookup returns the inserted value" (k : Int) (v : Int) (xs : List (Int, Int)) =
  eq (get k (insert k v (fromList xs))) (Some v)

prop "insert preserves well-formedness" (k : Int) (v : Int) (xs : List (Int, Int)) =
  wellFormed (insert k v (fromList xs))

prop "delete removes the key and preserves well-formedness" (k : Int) (xs : List (Int, Int)) =
  let m = delete k (fromList xs)
  not (has k m) && wellFormed m

prop "union preserves well-formedness" (xs : List (Int, Int)) (ys : List (Int, Int)) =
  wellFormed (union (fromList xs) (fromList ys))

prop "union is left-biased on shared keys" (k : Int) (xs : List (Int, Int)) =
  let l = insert k 1 (fromList xs)
  let r = insert k 2 (fromList xs)
  eq (get k (union l r)) (Some 1)

{- The naive fold-insert bodies the join-based combining operations replaced.
   They are obviously correct and obviously slow, which makes them the
   differential oracle for the fast versions: the properties below assert the
   two agree entry-for-entry on random inputs.  A join-based operation that
   silently corrupted the weight-balance invariant would still answer every
   doctest correctly, so `wellFormed` is asserted alongside each one. -}

naiveUnion : Ord k => Map k v -> Map k v -> Map k v
naiveUnion a b = foldRightWithKey (k v acc => insert k v acc) b a

naiveUnionWith : Ord k => (v -> v -> v) -> Map k v -> Map k v -> Map k v
naiveUnionWith f a b = foldRightWithKey (k v acc => insertWith f k v acc) b a

naiveDifference : Ord k => Map k v -> Map k w -> Map k v
naiveDifference a b = foldRightWithKey (k _ acc => delete k acc) a b

naiveIntersectionWith : Ord k => (v -> w -> x) -> Map k v -> Map k w -> Map k x
naiveIntersectionWith f a b = foldRightWithKey (naiveIntersectStep f b) Tip a

naiveIntersectStep : Ord k =>
  (v -> w -> x) ->
  Map k w ->
  k ->
  v ->
  Map k x ->
  Map k x
naiveIntersectStep f b k v acc = match get k b
  None => acc
  Some w => insert k (f v w) acc

naiveFilterWithKey : Ord k => (k -> v -> Bool) -> Map k v -> Map k v
naiveFilterWithKey p m = foldRightWithKey (naiveFilterStep p) Tip m

naiveFilterStep : Ord k => (k -> v -> Bool) -> k -> v -> Map k v -> Map k v
naiveFilterStep p k v acc = if p k v then insert k v acc else acc

-- Reference bodies built on `balance` alone, for the shape props below, which
-- compare node for node.
setOld : Ord k => k -> v -> Map k v -> Map k v
setOld k v x0 = go x0
  where
    go Tip = singleton k v
    go (Bin s k2 v2 l r) = match compare k k2
      Lt => balance k2 v2 (go l) r
      Gt => balance k2 v2 l (go r)
      Eq => Bin s k v l r

insertWithOld : Ord k => (v -> v -> v) -> k -> v -> Map k v -> Map k v
insertWithOld f k v x0 = go x0
  where
    go Tip = singleton k v
    go (Bin s k2 v2 l r) = match compare k k2
      Lt => balance k2 v2 (go l) r
      Gt => balance k2 v2 l (go r)
      Eq => Bin s k2 (f v v2) l r

deleteOld : Ord k => k -> Map k v -> Map k v
deleteOld _k Tip = Tip
deleteOld k (Bin _ k2 v2 l r) = match compare k k2
  Lt => balance k2 v2 (deleteOld k l) r
  Gt => balance k2 v2 l (deleteOld k r)
  Eq => glueOld l r

insertMinOld : k -> v -> Map k v -> Map k v
insertMinOld k v x0 = go x0
  where
    go Tip = singleton k v
    go (Bin _ k2 v2 l r) = balance k2 v2 (go l) r

insertMaxOld : k -> v -> Map k v -> Map k v
insertMaxOld k v x0 = go x0
  where
    go Tip = singleton k v
    go (Bin _ k2 v2 l r) = balance k2 v2 l (go r)

glueOld : Map k v -> Map k v -> Map k v
glueOld Tip r = r
glueOld l Tip = l
glueOld l r
  | size l > size r = glueMaxOld l r
  | otherwise = glueMinOld l r

glueMaxOld : Map k v -> Map k v -> Map k v
glueMaxOld l r = match maxViewOld l
  None => r
  Some (k, v, l') => balance k v l' r

glueMinOld : Map k v -> Map k v -> Map k v
glueMinOld l r = match minViewOld r
  None => l
  Some (k, v, r') => balance k v l r'

minViewOld : Map k v -> Option (k, v, Map k v)
minViewOld Tip = None
minViewOld (Bin _ k v l r) = match minViewOld l
  None => Some (k, v, r)
  Some (km, vm, l') => Some (km, vm, balance k v l' r)

maxViewOld : Map k v -> Option (k, v, Map k v)
maxViewOld Tip = None
maxViewOld (Bin _ k v l r) = match maxViewOld r
  None => Some (k, v, l)
  Some (km, vm, r') => Some (km, vm, balance k v l r')

getMinOld : Map k v -> Option (k, v)
getMinOld m = map ((k, v, _) => (k, v)) (minViewOld m)

getMaxOld : Map k v -> Option (k, v)
getMaxOld m = map ((k, v, _) => (k, v)) (maxViewOld m)

deleteMinOld : Map k v -> Map k v
deleteMinOld m = match minViewOld m
  None => Tip
  Some (_, _, m') => m'

deleteMaxOld : Map k v -> Map k v
deleteMaxOld m = match maxViewOld m
  None => Tip
  Some (_, _, m') => m'

-- Structural equality: same shape, cached sizes, keys and values at every node.
sameShape : (Eq k, Eq v) => Map k v -> Map k v -> Bool
sameShape Tip Tip = True
sameShape (Bin s1 k1 v1 l1 r1) (Bin s2 k2 v2 l2 r2) =
  s1 == s2 && eq k1 k2 && eq v1 v2 && sameShape l1 l2 && sameShape r1 r2
sameShape _ _ = False

-- Applies `step` to each pair in order, left to right.
foldInserts : (k -> v -> Map k v -> Map k v) ->
  List (k, v) ->
  Map k v ->
  Map k v
foldInserts _step [] m = m
foldInserts step ((k, v) :: rest) m = foldInserts step rest (step k v m)

-- Folds each key through `step` in order, for the delete props.
foldDeletes : (k -> Map k v -> Map k v) -> List k -> Map k v -> Map k v
foldDeletes _step [] m = m
foldDeletes step (k :: rest) m = foldDeletes step rest (step k m)

-- Collapses keys onto 0..7 so that the props hit the duplicate (`Eq`) paths.
modKeys : List (Int, Int) -> List (Int, Int)
modKeys [] = []
modKeys ((k, v) :: rest) = (k % 8, v) :: modKeys rest

fstKeys : List (Int, Int) -> List Int
fstKeys [] = []
fstKeys ((k, _) :: rest) = k :: fstKeys rest

prop "insert builds the same tree shape as the balance-only body" (xs : List (Int, Int)) =
  let got = foldInserts insert xs Tip
  sameShape got (foldInserts setOld xs Tip) && wellFormed got

prop "insert on duplicate keys builds the same tree shape as the balance-only body" (xs : List (Int, Int)) =
  let ys = modKeys xs
  let got = foldInserts insert ys Tip
  sameShape got (foldInserts setOld ys Tip) && wellFormed got

prop "insertWith builds the same tree shape as the balance-only body" (xs : List (Int, Int)) =
  let ys = modKeys xs
  let got = foldInserts (k v m => insertWith (+) k v m) ys Tip
  sameShape got (foldInserts (k v m => insertWithOld (+) k v m) ys Tip)
    && wellFormed got

prop "insertMin and insertMax match the balance-only body shape" (xs : List (Int, Int)) =
  let got = foldInserts (k v m => insertMin k v m) xs Tip
  let gotMax = foldInserts (k v m => insertMax k v m) xs Tip
  sameShape got (foldInserts (k v m => insertMinOld k v m) xs Tip)
    && sameShape gotMax (foldInserts (k v m => insertMaxOld k v m) xs Tip)

prop "delete matches the balance-only body shape" (xs : List (Int, Int)) (ks : List Int) =
  let ys = modKeys xs
  let base = foldInserts insert ys Tip
  let got = foldDeletes delete ks (foldDeletes delete (fstKeys ys) base)
  sameShape
      got
      (foldDeletes deleteOld ks (foldDeletes deleteOld (fstKeys ys) base))
    && wellFormed got

-- Walks the new tree and the balance-only tree through repeated removals of
-- the minimum (or maximum) in lockstep, so every intermediate shape is compared.
minChainOk : Map Int Int -> Map Int Int -> Bool
minChainOk got old =
  if isEmpty old then
    isEmpty got
  else
    sameShape got old
      && wellFormed got
      && minChainOk (deleteMin got) (deleteMinOld old)

maxChainOk : Map Int Int -> Map Int Int -> Bool
maxChainOk got old =
  if isEmpty old then
    isEmpty got
  else
    sameShape got old
      && wellFormed got
      && maxChainOk (deleteMax got) (deleteMaxOld old)

-- Checks `glue` at every node of a tree, where its two arguments are siblings.
glueAgrees : Map Int Int -> Bool
glueAgrees Tip = True
glueAgrees (Bin _ _ _ l r) =
  sameShape (glue l r) (glueOld l r)
    && wellFormed (glue l r)
    && glueAgrees l
    && glueAgrees r

minViewAgrees : Map Int Int -> Bool
minViewAgrees m = match minView m
  None => isEmpty m
  Some (k, v, rest) =>
    eq (getMinOld m) (Some (k, v))
      && sameShape rest (deleteMinOld m)
      && wellFormed rest

maxViewAgrees : Map Int Int -> Bool
maxViewAgrees m = match maxView m
  None => isEmpty m
  Some (k, v, rest) =>
    eq (getMaxOld m) (Some (k, v))
      && sameShape rest (deleteMaxOld m)
      && wellFormed rest

prop "deleteMin matches the balance-only body shape at every step" (xs : List (Int, Int)) =
  let m = foldInserts insert xs Tip
  minChainOk m m

prop "deleteMax matches the balance-only body shape at every step" (xs : List (Int, Int)) =
  let m = foldInserts insert xs Tip
  maxChainOk m m

prop "getMin, getMax, minView and maxView agree with the balance-only bodies" (xs : List (Int, Int)) =
  let m = foldInserts insert xs Tip
  eq (getMin m) (getMinOld m)
    && eq (getMax m) (getMaxOld m)
    && minViewAgrees m
    && maxViewAgrees m

prop "glue matches the balance-only body shape at every node" (xs : List (Int, Int)) =
  glueAgrees (foldInserts insert xs Tip) && glueAgrees (fromList xs)

prop "glue on duplicate-heavy inserts matches the balance-only body shape" (xs : List (Int, Int)) =
  glueAgrees (foldInserts insert (modKeys xs) Tip)

naiveFromList : Ord k => List (k, v) -> Map k v
naiveFromList xs = fold (m (k, v) => insert k v m) Tip xs

prop "fromList agrees with naive fold-insert" (xs : List (Int, Int)) =
  eq (entries (fromList xs)) (entries (naiveFromList xs))
    && wellFormed (fromList xs)

prop "fromList agrees with naive on sorted input" (xs : List (Int, Int)) =
  let ys = sort xs
  eq (entries (fromList ys)) (entries (naiveFromList ys))
    && wellFormed (fromList ys)

prop "fromList agrees with naive on sorted duplicate-heavy input" (xs : List (Int, Int)) =
  let ys = sort (map (p => (fst p % 50, snd p)) xs)
  eq (entries (fromList ys)) (entries (naiveFromList ys))
    && wellFormed (fromList ys)

prop "fromList agrees with naive on sorted prefix then unsorted tail" (xs : List (Int, Int)) =
  let ys = sort xs ++ xs
  eq (entries (fromList ys)) (entries (naiveFromList ys))
    && wellFormed (fromList ys)

prop "fromList agrees with naive on sorted prefix then duplicate-heavy tail" (xs : List (Int, Int)) =
  let ys = sort xs ++ map (p => (fst p % 50, snd p)) xs
  eq (entries (fromList ys)) (entries (naiveFromList ys))
    && wellFormed (fromList ys)

prop "a later pair overrides an entry from the ascending prefix" (k : Int) (v : Int) (xs : List (Int, Int)) =
  let ys = sort xs ++ [(k, v)]
  eq (get k (fromList ys)) (Some v) && wellFormed (fromList ys)

prop "union agrees with naive fold-insert" (xs : List (Int, Int)) (ys : List (Int, Int)) =
  let a = fromList xs
  let b = fromList ys
  eq (entries (union a b)) (entries (naiveUnion a b))

prop "union with a tiny side agrees with naive in both orders" (xs : List (Int, Int)) (ys : List (Int, Int)) =
  let big = fromList (map (i => (i, i)) [0..=63] ++ xs)
  let small = fromList (map ((k, v) => (k % 64, v)) (take 2 ys))
  eq (entries (union big small)) (entries (naiveUnion big small))
    && eq (entries (union small big)) (entries (naiveUnion small big))
    && wellFormed (union big small)
    && wellFormed (union small big)

prop "unionWith with a tiny side agrees with naive in both orders" (xs : List (Int, Int)) (ys : List (Int, Int)) =
  let big = fromList (map (i => (i, i)) [0..=63] ++ xs)
  let small = fromList (map ((k, v) => (k % 64, v)) (take 2 ys))
  let f = x y => 2 * x + y
  eq (entries (unionWith f big small)) (entries (naiveUnionWith f big small))
    && eq
      (entries (unionWith f small big))
      (entries (naiveUnionWith f small big))
    && wellFormed (unionWith f big small)
    && wellFormed (unionWith f small big)

-- A key whose `Eq` and `Ord` ignore the tag, so two keys can be equal yet
-- distinguishable by which map they came from.
data Tagged = Tagged Int Int

impl Eq Tagged where
  eq (Tagged a _) (Tagged b _) = a == b

impl Ord Tagged where
  compare (Tagged a _) (Tagged b _) = compare a b

taggedAt : Int -> Map Tagged Int -> List Int
taggedAt n m = filterMap (tagIfAt n) (keys m)

tagIfAt : Int -> Tagged -> Option Int
tagIfAt n (Tagged i t) = if i == n then Some t else None

prop "union and unionWith keep the first map's key on a shared key" (j : Int) =
  let n = bitAnd j 63
  let big = fromList (map (i => (Tagged i 0, i)) [0..=63])
  let small = fromList [(Tagged n 1, 7)]
  let sameSize = fromList (map (i => (Tagged i 1, i)) [0..=63])
  eq (taggedAt n (union small big)) [1]
    && eq (taggedAt n (union big small)) [0]
    && eq (taggedAt n (unionWith (+) small big)) [1]
    && eq (taggedAt n (unionWith (+) big small)) [0]
    && eq (taggedAt n (union sameSize big)) [1]
    && eq (taggedAt n (unionWith (+) sameSize big)) [1]

prop "union keys stay strictly ascending" (xs : List (Int, Int)) (ys : List (Int, Int)) =
  isSortedBy (<) (keys (union (fromList xs) (fromList ys)))

prop "unionWith agrees with naive and stays well-formed" (xs : List (Int, Int)) (ys : List (Int, Int)) =
  let a = fromList xs
  let b = fromList ys
  let got = unionWith (+) a b
  eq (entries got) (entries (naiveUnionWith (+) a b)) && wellFormed got

prop "difference agrees with naive and stays well-formed" (xs : List (Int, Int)) (ys : List (Int, Int)) =
  let a = fromList xs
  let b = fromList ys
  let got = difference a b
  eq (entries got) (entries (naiveDifference a b)) && wellFormed got

prop "intersectionWith agrees with naive and stays well-formed" (xs : List (Int, Int)) (ys : List (Int, Int)) =
  let a = fromList xs
  let b = fromList ys
  let got = intersectionWith (+) a b
  eq (entries got) (entries (naiveIntersectionWith (+) a b)) && wellFormed got

-- LAW: `intersection` is exactly the left-biased `intersectionWith`, and its
-- key set is the set intersection of the two key sets — the same relationship
-- `union`/`unionWith` and `set.intersection` already satisfy.
prop "intersection is the left-biased intersectionWith" (xs : List (Int, Int)) (ys : List (Int, Int)) =
  let a = fromList xs
  let b = fromList ys
  let got = intersection a b
  eq (entries got) (entries (intersectionWith (x _ => x) a b)) && wellFormed got

prop "intersection keeps exactly the shared keys, with the left value" (xs : List (Int, Int)) (ys : List (Int, Int)) =
  let a = fromList xs
  let b = fromList ys
  let got = intersection a b
  -- every surviving key is in both inputs and carries the LEFT value ...
  all (k => isSome (get k b) && get k got == get k a) (keys got)
    -- ... and every key shared by both inputs survives.
    && all (k => isNone (get k b) || isSome (get k got)) (keys a)

-- LAW (Filterable): `filterMap Some` is the identity, `filter` agrees with the
-- key-aware `filterWithKey` that ignores its key, and the result is still a
-- well-formed search tree.
prop "Filterable: filterMap Some is the identity" (xs : List (Int, Int)) =
  let m = fromList xs
  let got = filterMap (v => Some v) m
  eq (entries got) (entries m) && wellFormed got

prop "Filterable: filter agrees with filterWithKey ignoring the key" (xs : List (Int, Int)) =
  let m = fromList xs
  let got = filter (> 0) m
  eq (entries got) (entries (filterWithKey (_ v => v > 0) m)) && wellFormed got

prop "filterWithKey agrees with naive and stays well-formed" (xs : List (Int, Int)) =
  let m = fromList xs
  let got = filterWithKey (k v => v > 0) m
  eq (entries got) (entries (naiveFilterWithKey (k v => v > 0) m))
    && wellFormed got

prop "splitAt partitions around the key and both halves stay well-formed" (k : Int) (xs : List (Int, Int)) =
  let (below, above) = splitAt k (fromList xs)
  wellFormed below
    && wellFormed above
    && allKeys (bk => lt bk k) below
    && allKeys (ak => gt ak k) above

prop "link rebuilds a well-formed map from a split" (k : Int) (xs : List (Int, Int)) =
  let (below, above) = splitAt k (fromList xs)
  let rebuilt = link k 0 below above
  wellFormed rebuilt && eq (get k rebuilt) (Some 0)

prop "link2 rejoins a split without its key" (k : Int) (xs : List (Int, Int)) =
  let (below, above) = splitAt k (fromList xs)
  let rebuilt = link2 below above
  wellFormed rebuilt && eq (entries rebuilt) (entries (delete k (fromList xs)))

prop "entriesFrom is the limited run of entries from the start key" (k : Int) (n : Int) (xs : List (Int, Int)) =
  let m = fromList xs
  eq
    (entriesFrom (Some k) (Some n) m)
    (take n (filter ((key, _) => gte key k) (entries m)))

prop "entriesFrom bounded on one side only still agrees with entries" (k : Int) (n : Int) (xs : List (Int, Int)) =
  let m = fromList xs
  eq (entriesFrom None None m) (entries m)
    && eq (entriesFrom None (Some n) m) (take n (entries m))
    && eq
      (entriesFrom (Some k) None m)
      (filter ((key, _) => gte key k) (entries m))
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("core") ((mem "Ordering" true) (mem "Ord" false) (mem "Debug" false) (mem "Display" false) (mem "Mappable" false) (mem "Filterable" false) (mem "Semigroup" false) (mem "Monoid" false) (mem "Option" false) (mem "FromEntries" false) (mem "Index" false))))
(DUse false (UseGroup ("list") ((mem "intersperse" false) (mem "isSortedBy" false) (mem "reverse" false) (mem "take" false) (mem "sort" false))))
(DUse false (UseGroup ("seq") ((mem "Seq" false) (mem "unfold" false))))
(DData Abstract "Map" ("k" "v") ((variant "Tip" (ConPos)) (variant "Bin" (ConPos (TyCon "Int") (TyVar "k") (TyVar "v") (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))))) ())
(DTypeSig false "bin" (TyFun (TyVar "k") (TyFun (TyVar "v") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")))))))
(DFunDef false "bin" ((PVar "k") (PVar "v") (PVar "l") (PVar "r")) (EApp (EApp (EApp (EApp (EApp (EVar "Bin") (EBinOp "+" (EBinOp "+" (EApp (EVar "size") (EVar "l")) (EApp (EVar "size") (EVar "r"))) (ELit (LInt 1)))) (EVar "k")) (EVar "v")) (EVar "l")) (EVar "r")))
(DTypeSig false "balance" (TyFun (TyVar "k") (TyFun (TyVar "v") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")))))))
(DFunDef false "balance" ((PVar "k") (PVar "v") (PVar "l") (PVar "r")) (EIf (EBinOp "<=" (EBinOp "+" (EApp (EVar "size") (EVar "l")) (EApp (EVar "size") (EVar "r"))) (ELit (LInt 1))) (EApp (EApp (EApp (EApp (EVar "bin") (EVar "k")) (EVar "v")) (EVar "l")) (EVar "r")) (EIf (EBinOp ">" (EApp (EVar "size") (EVar "r")) (EBinOp "*" (ELit (LInt 3)) (EApp (EVar "size") (EVar "l")))) (EApp (EApp (EApp (EApp (EVar "rotateL") (EVar "k")) (EVar "v")) (EVar "l")) (EVar "r")) (EIf (EBinOp ">" (EApp (EVar "size") (EVar "l")) (EBinOp "*" (ELit (LInt 3)) (EApp (EVar "size") (EVar "r")))) (EApp (EApp (EApp (EApp (EVar "rotateR") (EVar "k")) (EVar "v")) (EVar "l")) (EVar "r")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "bin") (EVar "k")) (EVar "v")) (EVar "l")) (EVar "r")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "balanceL" (TyFun (TyVar "k") (TyFun (TyVar "v") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")))))))
(DFunDef false "balanceL" ((PVar "k") (PVar "v") (PCon "Tip") (PVar "r")) (EApp (EApp (EApp (EApp (EApp (EVar "Bin") (EBinOp "+" (EApp (EVar "size") (EVar "r")) (ELit (LInt 1)))) (EVar "k")) (EVar "v")) (EVar "Tip")) (EVar "r")))
(DFunDef false "balanceL" ((PVar "k") (PVar "v") (PAs "l" (PCon "Bin" (PVar "sl") PWild PWild PWild PWild)) (PCon "Tip")) (EIf (EBinOp "<=" (EVar "sl") (ELit (LInt 1))) (EApp (EApp (EApp (EApp (EApp (EVar "Bin") (EBinOp "+" (EVar "sl") (ELit (LInt 1)))) (EVar "k")) (EVar "v")) (EVar "l")) (EVar "Tip")) (EApp (EApp (EApp (EApp (EVar "rotateR") (EVar "k")) (EVar "v")) (EVar "l")) (EVar "Tip"))))
(DFunDef false "balanceL" ((PVar "k") (PVar "v") (PAs "l" (PCon "Bin" (PVar "sl") PWild PWild PWild PWild)) (PAs "r" (PCon "Bin" (PVar "sr") PWild PWild PWild PWild))) (EIf (EBinOp "&&" (EBinOp ">" (EVar "sl") (EBinOp "*" (ELit (LInt 3)) (EVar "sr"))) (EBinOp ">" (EBinOp "+" (EVar "sl") (EVar "sr")) (ELit (LInt 1)))) (EApp (EApp (EApp (EApp (EVar "rotateR") (EVar "k")) (EVar "v")) (EVar "l")) (EVar "r")) (EApp (EApp (EApp (EApp (EApp (EVar "Bin") (EBinOp "+" (EBinOp "+" (EVar "sl") (EVar "sr")) (ELit (LInt 1)))) (EVar "k")) (EVar "v")) (EVar "l")) (EVar "r"))))
(DTypeSig false "balanceR" (TyFun (TyVar "k") (TyFun (TyVar "v") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")))))))
(DFunDef false "balanceR" ((PVar "k") (PVar "v") (PVar "l") (PCon "Tip")) (EApp (EApp (EApp (EApp (EApp (EVar "Bin") (EBinOp "+" (EApp (EVar "size") (EVar "l")) (ELit (LInt 1)))) (EVar "k")) (EVar "v")) (EVar "l")) (EVar "Tip")))
(DFunDef false "balanceR" ((PVar "k") (PVar "v") (PCon "Tip") (PAs "r" (PCon "Bin" (PVar "sr") PWild PWild PWild PWild))) (EIf (EBinOp "<=" (EVar "sr") (ELit (LInt 1))) (EApp (EApp (EApp (EApp (EApp (EVar "Bin") (EBinOp "+" (EVar "sr") (ELit (LInt 1)))) (EVar "k")) (EVar "v")) (EVar "Tip")) (EVar "r")) (EApp (EApp (EApp (EApp (EVar "rotateL") (EVar "k")) (EVar "v")) (EVar "Tip")) (EVar "r"))))
(DFunDef false "balanceR" ((PVar "k") (PVar "v") (PAs "l" (PCon "Bin" (PVar "sl") PWild PWild PWild PWild)) (PAs "r" (PCon "Bin" (PVar "sr") PWild PWild PWild PWild))) (EIf (EBinOp "&&" (EBinOp ">" (EVar "sr") (EBinOp "*" (ELit (LInt 3)) (EVar "sl"))) (EBinOp ">" (EBinOp "+" (EVar "sl") (EVar "sr")) (ELit (LInt 1)))) (EApp (EApp (EApp (EApp (EVar "rotateL") (EVar "k")) (EVar "v")) (EVar "l")) (EVar "r")) (EApp (EApp (EApp (EApp (EApp (EVar "Bin") (EBinOp "+" (EBinOp "+" (EVar "sl") (EVar "sr")) (ELit (LInt 1)))) (EVar "k")) (EVar "v")) (EVar "l")) (EVar "r"))))
(DTypeSig false "rotateL" (TyFun (TyVar "k") (TyFun (TyVar "v") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")))))))
(DFunDef false "rotateL" ((PVar "k") (PVar "v") (PVar "l") (PAs "r" (PCon "Bin" PWild PWild PWild (PVar "rl") (PVar "rr")))) (EIf (EBinOp "<" (EApp (EVar "size") (EVar "rl")) (EBinOp "*" (ELit (LInt 2)) (EApp (EVar "size") (EVar "rr")))) (EApp (EApp (EApp (EApp (EVar "singleL") (EVar "k")) (EVar "v")) (EVar "l")) (EVar "r")) (EApp (EApp (EApp (EApp (EVar "doubleL") (EVar "k")) (EVar "v")) (EVar "l")) (EVar "r"))))
(DFunDef false "rotateL" ((PVar "_k") (PVar "_v") (PVar "_l") (PCon "Tip")) (EApp (EVar "panic") (ELit (LString "Map.rotateL: empty right subtree"))))
(DTypeSig false "rotateR" (TyFun (TyVar "k") (TyFun (TyVar "v") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")))))))
(DFunDef false "rotateR" ((PVar "k") (PVar "v") (PAs "l" (PCon "Bin" PWild PWild PWild (PVar "ll") (PVar "lr"))) (PVar "r")) (EIf (EBinOp "<" (EApp (EVar "size") (EVar "lr")) (EBinOp "*" (ELit (LInt 2)) (EApp (EVar "size") (EVar "ll")))) (EApp (EApp (EApp (EApp (EVar "singleR") (EVar "k")) (EVar "v")) (EVar "l")) (EVar "r")) (EApp (EApp (EApp (EApp (EVar "doubleR") (EVar "k")) (EVar "v")) (EVar "l")) (EVar "r"))))
(DFunDef false "rotateR" ((PVar "_k") (PVar "_v") (PCon "Tip") (PVar "_r")) (EApp (EVar "panic") (ELit (LString "Map.rotateR: empty left subtree"))))
(DTypeSig false "singleL" (TyFun (TyVar "k") (TyFun (TyVar "v") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")))))))
(DFunDef false "singleL" ((PVar "k1") (PVar "v1") (PVar "t1") (PCon "Bin" PWild (PVar "k2") (PVar "v2") (PVar "t2") (PVar "t3"))) (EApp (EApp (EApp (EApp (EVar "bin") (EVar "k2")) (EVar "v2")) (EApp (EApp (EApp (EApp (EVar "bin") (EVar "k1")) (EVar "v1")) (EVar "t1")) (EVar "t2"))) (EVar "t3")))
(DFunDef false "singleL" ((PVar "_k1") (PVar "_v1") (PVar "_t1") (PCon "Tip")) (EApp (EVar "panic") (ELit (LString "Map.singleL: empty right subtree"))))
(DTypeSig false "singleR" (TyFun (TyVar "k") (TyFun (TyVar "v") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")))))))
(DFunDef false "singleR" ((PVar "k1") (PVar "v1") (PCon "Bin" PWild (PVar "k2") (PVar "v2") (PVar "t1") (PVar "t2")) (PVar "t3")) (EApp (EApp (EApp (EApp (EVar "bin") (EVar "k2")) (EVar "v2")) (EVar "t1")) (EApp (EApp (EApp (EApp (EVar "bin") (EVar "k1")) (EVar "v1")) (EVar "t2")) (EVar "t3"))))
(DFunDef false "singleR" ((PVar "_k1") (PVar "_v1") (PCon "Tip") (PVar "_t3")) (EApp (EVar "panic") (ELit (LString "Map.singleR: empty left subtree"))))
(DTypeSig false "doubleL" (TyFun (TyVar "k") (TyFun (TyVar "v") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")))))))
(DFunDef false "doubleL" ((PVar "k1") (PVar "v1") (PVar "t1") (PCon "Bin" PWild (PVar "k2") (PVar "v2") (PCon "Bin" PWild (PVar "k3") (PVar "v3") (PVar "t2") (PVar "t3")) (PVar "t4"))) (EApp (EApp (EApp (EApp (EVar "bin") (EVar "k3")) (EVar "v3")) (EApp (EApp (EApp (EApp (EVar "bin") (EVar "k1")) (EVar "v1")) (EVar "t1")) (EVar "t2"))) (EApp (EApp (EApp (EApp (EVar "bin") (EVar "k2")) (EVar "v2")) (EVar "t3")) (EVar "t4"))))
(DFunDef false "doubleL" ((PVar "_k1") (PVar "_v1") (PVar "_t1") PWild) (EApp (EVar "panic") (ELit (LString "Map.doubleL: malformed right subtree"))))
(DTypeSig false "doubleR" (TyFun (TyVar "k") (TyFun (TyVar "v") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")))))))
(DFunDef false "doubleR" ((PVar "k1") (PVar "v1") (PCon "Bin" PWild (PVar "k2") (PVar "v2") (PVar "t1") (PCon "Bin" PWild (PVar "k3") (PVar "v3") (PVar "t2") (PVar "t3"))) (PVar "t4")) (EApp (EApp (EApp (EApp (EVar "bin") (EVar "k3")) (EVar "v3")) (EApp (EApp (EApp (EApp (EVar "bin") (EVar "k2")) (EVar "v2")) (EVar "t1")) (EVar "t2"))) (EApp (EApp (EApp (EApp (EVar "bin") (EVar "k1")) (EVar "v1")) (EVar "t3")) (EVar "t4"))))
(DFunDef false "doubleR" ((PVar "_k1") (PVar "_v1") PWild (PVar "_t4")) (EApp (EVar "panic") (ELit (LString "Map.doubleR: malformed left subtree"))))
(DTypeSig true "empty" (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")))
(DFunDef false "empty" () (EVar "Tip"))
(DTypeSig true "singleton" (TyFun (TyVar "k") (TyFun (TyVar "v") (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")))))
(DFunDef false "singleton" ((PVar "k") (PVar "v")) (EApp (EApp (EApp (EApp (EApp (EVar "Bin") (ELit (LInt 1))) (EVar "k")) (EVar "v")) (EVar "Tip")) (EVar "Tip")))
(DTypeSig true "fromList" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "v"))) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")))))
(DFunDef false "fromList" ((PVar "xs")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "ascendingRunLength") (EVar "xs"))) (DoExpr (EIf (EBinOp "==" (EVar "n") (EApp (EVar "length") (EVar "xs"))) (EApp (EVar "fst") (EApp (EApp (EVar "buildAscending") (EVar "n")) (EVar "xs"))) (EApp (EVar "fromUnsorted") (EVar "xs"))))))
(DTypeSig true "fromListWith" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyFun (TyVar "v") (TyFun (TyVar "v") (TyEffect () (Some "e") (TyVar "v")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "v"))) (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")))))))
(DFunDef false "fromListWith" ((PVar "f") (PVar "xs")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PTuple (PVar "k") (PVar "v"))) (EApp (EApp (EApp (EApp (EVar "insertWith") (EVar "f")) (EVar "k")) (EVar "v")) (EVar "m")))) (EVar "Tip")) (EVar "xs")))
(DTypeSig false "fromUnsorted" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "v"))) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")))))
(DFunDef false "fromUnsorted" ((PVar "xs")) (EBlock (DoLet false false (PVar "src") (EApp (EVar "arrayFromList") (EVar "xs"))) (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "src"))) (DoExpr (EApp (EApp (EApp (EVar "sortRunsByKey") (EVar "src")) (EVar "n")) (ELit (LInt 0)))) (DoLet false false (PVar "sorted") (EIf (EBinOp "<=" (EVar "n") (EVar "sortRunWidth")) (EVar "src") (EApp (EApp (EApp (EApp (EVar "mergePassesByKey") (EVar "src")) (EApp (EApp (EVar "arrayMake") (EVar "n")) (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "src")))) (EVar "n")) (EVar "sortRunWidth")))) (DoExpr (EApp (EApp (EApp (EVar "buildRange") (EVar "sorted")) (ELit (LInt 0))) (EApp (EApp (EApp (EApp (EVar "keepLastOfEachKey") (EVar "sorted")) (EVar "n")) (ELit (LInt 0))) (ELit (LInt 0)))))))
(DTypeSig false "sortRunWidth" (TyCon "Int"))
(DFunDef false "sortRunWidth" () (ELit (LInt 8)))
(DTypeSig false "keyGt" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyTuple (TyVar "k") (TyVar "v")) (TyFun (TyTuple (TyVar "k") (TyVar "v")) (TyCon "Bool")))))
(DFunDef false "keyGt" ((PTuple (PVar "a") PWild) (PTuple (PVar "b") PWild)) (EMatch (EApp (EApp (EVar "compare") (EVar "a")) (EVar "b")) (arm (PCon "Gt") () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "keyEq" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyTuple (TyVar "k") (TyVar "v")) (TyFun (TyTuple (TyVar "k") (TyVar "v")) (TyCon "Bool")))))
(DFunDef false "keyEq" ((PTuple (PVar "a") PWild) (PTuple (PVar "b") PWild)) (EMatch (EApp (EApp (EVar "compare") (EVar "a")) (EVar "b")) (arm (PCon "Eq") () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "sortRunsByKey" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyCon "Array") (TyTuple (TyVar "k") (TyVar "v"))) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit"))))))
(DFunDef false "sortRunsByKey" ((PVar "a") (PVar "n") (PVar "lo")) (EIf (EBinOp ">=" (EVar "lo") (EVar "n")) (ELit LUnit) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "hi") (EApp (EApp (EVar "min") (EBinOp "+" (EVar "lo") (EVar "sortRunWidth"))) (EVar "n"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "insertionRunByKey") (EVar "a")) (EVar "lo")) (EVar "hi")) (EBinOp "+" (EVar "lo") (ELit (LInt 1))))) (DoExpr (EApp (EApp (EApp (EVar "sortRunsByKey") (EVar "a")) (EVar "n")) (EVar "hi")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "insertionRunByKey" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyCon "Array") (TyTuple (TyVar "k") (TyVar "v"))) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit")))))))
(DFunDef false "insertionRunByKey" ((PVar "a") (PVar "lo") (PVar "hi") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "hi")) (ELit LUnit) (EIf (EVar "otherwise") (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "insertionShiftByKey") (EVar "a")) (EVar "lo")) (EVar "i")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "a")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "insertionRunByKey") (EVar "a")) (EVar "lo")) (EVar "hi")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "insertionShiftByKey" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyCon "Array") (TyTuple (TyVar "k") (TyVar "v"))) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyTuple (TyVar "k") (TyVar "v")) (TyCon "Unit")))))))
(DFunDef false "insertionShiftByKey" ((PVar "a") (PVar "lo") (PVar "j") (PVar "x")) (EIf (EBinOp "<=" (EVar "j") (EVar "lo")) (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "j")) (EVar "x")) (EVar "a")) (EIf (EApp (EApp (EVar "keyGt") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "j") (ELit (LInt 1)))) (EVar "a"))) (EVar "x")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "j")) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "j") (ELit (LInt 1)))) (EVar "a"))) (EVar "a"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "insertionShiftByKey") (EVar "a")) (EVar "lo")) (EBinOp "-" (EVar "j") (ELit (LInt 1)))) (EVar "x")))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "j")) (EVar "x")) (EVar "a")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "mergePassesByKey" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyCon "Array") (TyTuple (TyVar "k") (TyVar "v"))) (TyFun (TyApp (TyCon "Array") (TyTuple (TyVar "k") (TyVar "v"))) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Array") (TyTuple (TyVar "k") (TyVar "v")))))))))
(DFunDef false "mergePassesByKey" ((PVar "src") (PVar "dst") (PVar "n") (PVar "width")) (EIf (EBinOp ">=" (EVar "width") (EVar "n")) (EVar "src") (EIf (EVar "otherwise") (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "mergeRunsByKey") (EVar "src")) (EVar "dst")) (EVar "n")) (EVar "width")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EApp (EApp (EVar "mergePassesByKey") (EVar "dst")) (EVar "src")) (EVar "n")) (EBinOp "*" (EVar "width") (ELit (LInt 2)))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "mergeRunsByKey" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyCon "Array") (TyTuple (TyVar "k") (TyVar "v"))) (TyFun (TyApp (TyCon "Array") (TyTuple (TyVar "k") (TyVar "v"))) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit"))))))))
(DFunDef false "mergeRunsByKey" ((PVar "src") (PVar "dst") (PVar "n") (PVar "width") (PVar "lo")) (EIf (EBinOp ">=" (EVar "lo") (EVar "n")) (ELit LUnit) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "mid") (EApp (EApp (EVar "min") (EBinOp "+" (EVar "lo") (EVar "width"))) (EVar "n"))) (DoLet false false (PVar "hi") (EApp (EApp (EVar "min") (EBinOp "+" (EBinOp "+" (EVar "lo") (EVar "width")) (EVar "width"))) (EVar "n"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "mergePairByKey") (EVar "src")) (EVar "dst")) (EVar "lo")) (EVar "mid")) (EVar "hi"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "mergeRunsByKey") (EVar "src")) (EVar "dst")) (EVar "n")) (EVar "width")) (EVar "hi")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "mergePairByKey" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyCon "Array") (TyTuple (TyVar "k") (TyVar "v"))) (TyFun (TyApp (TyCon "Array") (TyTuple (TyVar "k") (TyVar "v"))) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit"))))))))
(DFunDef false "mergePairByKey" ((PVar "src") (PVar "dst") (PVar "lo") (PVar "mid") (PVar "hi")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "mid") (EVar "hi")) (EApp (EApp (EVar "keyGt") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "mid") (ELit (LInt 1)))) (EVar "src"))) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "mid")) (EVar "src")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "mergeByKey") (EVar "src")) (EVar "dst")) (EVar "lo")) (EVar "mid")) (EVar "mid")) (EVar "hi")) (EVar "lo")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EVar "arrayBlit") (EVar "src")) (EVar "lo")) (EVar "dst")) (EVar "lo")) (EBinOp "-" (EVar "hi") (EVar "lo"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "mergeByKey" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyCon "Array") (TyTuple (TyVar "k") (TyVar "v"))) (TyFun (TyApp (TyCon "Array") (TyTuple (TyVar "k") (TyVar "v"))) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit"))))))))))
(DFunDef false "mergeByKey" ((PVar "src") (PVar "dst") (PVar "i") (PVar "iEnd") (PVar "j") (PVar "jEnd") (PVar "k")) (EIf (EBinOp ">=" (EVar "i") (EVar "iEnd")) (EApp (EApp (EApp (EApp (EApp (EVar "arrayBlit") (EVar "src")) (EVar "j")) (EVar "dst")) (EVar "k")) (EBinOp "-" (EVar "jEnd") (EVar "j"))) (EIf (EBinOp ">=" (EVar "j") (EVar "jEnd")) (EApp (EApp (EApp (EApp (EApp (EVar "arrayBlit") (EVar "src")) (EVar "i")) (EVar "dst")) (EVar "k")) (EBinOp "-" (EVar "iEnd") (EVar "i"))) (EIf (EApp (EApp (EVar "keyGt") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "src"))) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "j")) (EVar "src"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "k")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "j")) (EVar "src"))) (EVar "dst"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "mergeByKey") (EVar "src")) (EVar "dst")) (EVar "i")) (EVar "iEnd")) (EBinOp "+" (EVar "j") (ELit (LInt 1)))) (EVar "jEnd")) (EBinOp "+" (EVar "k") (ELit (LInt 1)))))) (EIf (EVar "otherwise") (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "k")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "src"))) (EVar "dst"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "mergeByKey") (EVar "src")) (EVar "dst")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "iEnd")) (EVar "j")) (EVar "jEnd")) (EBinOp "+" (EVar "k") (ELit (LInt 1)))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "keepLastOfEachKey" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyCon "Array") (TyTuple (TyVar "k") (TyVar "v"))) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))))
(DFunDef false "keepLastOfEachKey" ((PVar "a") (PVar "n") (PVar "i") (PVar "w")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "w") (EIf (EBinOp "&&" (EBinOp "<" (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EVar "n")) (EApp (EApp (EVar "keyEq") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "a"))) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "a")))) (EApp (EApp (EApp (EApp (EVar "keepLastOfEachKey") (EVar "a")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "w")) (EIf (EVar "otherwise") (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "w")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "a"))) (EVar "a"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "keepLastOfEachKey") (EVar "a")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "w") (ELit (LInt 1)))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "buildRange" (TyFun (TyApp (TyCon "Array") (TyTuple (TyVar "k") (TyVar "v"))) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))))))
(DFunDef false "buildRange" ((PVar "a") (PVar "lo") (PVar "hi")) (EIf (EBinOp ">=" (EVar "lo") (EVar "hi")) (EVar "Tip") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "mid") (EBinOp "+" (EVar "lo") (EBinOp "/" (EBinOp "-" (EBinOp "-" (EVar "hi") (EVar "lo")) (ELit (LInt 1))) (ELit (LInt 2))))) (DoLet false false (PTuple (PVar "k") (PVar "v")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "mid")) (EVar "a"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "Bin") (EBinOp "-" (EVar "hi") (EVar "lo"))) (EVar "k")) (EVar "v")) (EApp (EApp (EApp (EVar "buildRange") (EVar "a")) (EVar "lo")) (EVar "mid"))) (EApp (EApp (EApp (EVar "buildRange") (EVar "a")) (EBinOp "+" (EVar "mid") (ELit (LInt 1)))) (EVar "hi"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "ascendingRunLength" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "v"))) (TyCon "Int"))))
(DFunDef false "ascendingRunLength" ((PList)) (ELit (LInt 0)))
(DFunDef false "ascendingRunLength" ((PCons (PTuple (PVar "k") PWild) (PVar "rest"))) (EApp (EApp (EApp (EVar "ascendingRunFrom") (EVar "k")) (ELit (LInt 1))) (EVar "rest")))
(DTypeSig false "ascendingRunFrom" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyVar "k") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "v"))) (TyCon "Int"))))))
(DFunDef false "ascendingRunFrom" (PWild (PVar "n") (PList)) (EVar "n"))
(DFunDef false "ascendingRunFrom" ((PVar "prev") (PVar "n") (PCons (PTuple (PVar "k") PWild) (PVar "rest"))) (EIf (EApp (EApp (EVar "lt") (EVar "prev")) (EVar "k")) (EApp (EApp (EApp (EVar "ascendingRunFrom") (EVar "k")) (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "rest")) (EVar "n")))
(DTypeSig false "buildAscending" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "v"))) (TyTuple (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "v")))))))
(DFunDef false "buildAscending" ((PVar "n") (PVar "xs")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (ETuple (EVar "Tip") (EVar "xs")) (EIf (EVar "otherwise") (EApp (EApp (EVar "buildNode") (EVar "n")) (EVar "xs")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "buildNode" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "v"))) (TyTuple (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "v")))))))
(DFunDef false "buildNode" ((PVar "n") (PVar "xs")) (EBlock (DoLet false false (PVar "nl") (EBinOp "/" (EBinOp "-" (EVar "n") (ELit (LInt 1))) (ELit (LInt 2)))) (DoLet false false (PVar "nr") (EBinOp "-" (EBinOp "-" (EVar "n") (ELit (LInt 1))) (EVar "nl"))) (DoLet false false (PTuple (PVar "l") (PVar "rest")) (EApp (EApp (EVar "buildAscending") (EVar "nl")) (EVar "xs"))) (DoExpr (EMatch (EVar "rest") (arm (PCons (PTuple (PVar "k") (PVar "v")) (PVar "rest2")) () (EBlock (DoLet false false (PTuple (PVar "r") (PVar "rest3")) (EApp (EApp (EVar "buildAscending") (EVar "nr")) (EVar "rest2"))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EApp (EVar "Bin") (EVar "n")) (EVar "k")) (EVar "v")) (EVar "l")) (EVar "r")) (EVar "rest3"))))) (arm (PList) () (EApp (EVar "panic") (ELit (LString "Map.buildNode: fewer pairs than the run length"))))))))
(DTypeSig true "size" (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyCon "Int")))
(DFunDef false "size" ((PCon "Tip")) (ELit (LInt 0)))
(DFunDef false "size" ((PCon "Bin" (PVar "s") PWild PWild PWild PWild)) (EVar "s"))
(DTypeSig true "isEmpty" (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyCon "Bool")))
(DFunDef false "isEmpty" ((PCon "Tip")) (EVar "True"))
(DFunDef false "isEmpty" (PWild) (EVar "False"))
(DTypeSig true "get" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyVar "k") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyCon "Option") (TyVar "v"))))))
(DFunDef false "get" ((PVar "_k") (PCon "Tip")) (EVar "None"))
(DFunDef false "get" ((PVar "k") (PCon "Bin" PWild (PVar "k2") (PVar "v") (PVar "l") (PVar "r"))) (EMatch (EApp (EApp (EVar "compare") (EVar "k")) (EVar "k2")) (arm (PCon "Lt") () (EApp (EApp (EVar "get") (EVar "k")) (EVar "l"))) (arm (PCon "Gt") () (EApp (EApp (EVar "get") (EVar "k")) (EVar "r"))) (arm (PCon "Eq") () (EApp (EVar "Some") (EVar "v")))))
(DImpl true "Index" ((TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyVar "k") (TyVar "v")) ((req "Ord" ((TyVar "k"))) (req "Debug" ((TyVar "k")))) ((im "index" ((PVar "m") (PVar "k")) (EMatch (EApp (EApp (EVar "get") (EVar "k")) (EVar "m")) (arm (PCon "Some" (PVar "v")) () (EVar "v")) (arm (PCon "None") () (EApp (EVar "indexError") (EBinOp "++" (EBinOp "++" (ELit (LString "key not found: ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "k")))) (ELit (LString "")))))))))
(DTypeSig true "has" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyVar "k") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyCon "Bool")))))
(DFunDef false "has" ((PVar "_k") (PCon "Tip")) (EVar "False"))
(DFunDef false "has" ((PVar "k") (PCon "Bin" PWild (PVar "k2") PWild (PVar "l") (PVar "r"))) (EMatch (EApp (EApp (EVar "compare") (EVar "k")) (EVar "k2")) (arm (PCon "Lt") () (EApp (EApp (EVar "has") (EVar "k")) (EVar "l"))) (arm (PCon "Gt") () (EApp (EApp (EVar "has") (EVar "k")) (EVar "r"))) (arm (PCon "Eq") () (EVar "True"))))
(DTypeSig true "getOr" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyVar "v") (TyFun (TyVar "k") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyVar "v"))))))
(DFunDef false "getOr" ((PVar "d") (PVar "k") (PVar "m")) (ELetGroup ((lgb "go" (clause ((PCon "Tip")) (EVar "d")) (clause ((PCon "Bin" PWild (PVar "k2") (PVar "v") (PVar "l") (PVar "r"))) (EMatch (EApp (EApp (EVar "compare") (EVar "k")) (EVar "k2")) (arm (PCon "Lt") () (EApp (EVar "go") (EVar "l"))) (arm (PCon "Gt") () (EApp (EVar "go") (EVar "r"))) (arm (PCon "Eq") () (EVar "v")))))) (EApp (EVar "go") (EVar "m"))))
(DTypeSig true "insert" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyVar "k") (TyFun (TyVar "v") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")))))))
(DFunDef false "insert" ((PVar "k") (PVar "v") (PCon "Tip")) (EApp (EApp (EVar "singleton") (EVar "k")) (EVar "v")))
(DFunDef false "insert" ((PVar "k") (PVar "v") (PCon "Bin" (PVar "s") (PVar "k2") (PVar "v2") (PVar "l") (PVar "r"))) (EMatch (EApp (EApp (EVar "compare") (EVar "k")) (EVar "k2")) (arm (PCon "Lt") () (EApp (EApp (EApp (EApp (EVar "balanceL") (EVar "k2")) (EVar "v2")) (EApp (EApp (EApp (EVar "insert") (EVar "k")) (EVar "v")) (EVar "l"))) (EVar "r"))) (arm (PCon "Gt") () (EApp (EApp (EApp (EApp (EVar "balanceR") (EVar "k2")) (EVar "v2")) (EVar "l")) (EApp (EApp (EApp (EVar "insert") (EVar "k")) (EVar "v")) (EVar "r")))) (arm (PCon "Eq") () (EApp (EApp (EApp (EApp (EApp (EVar "Bin") (EVar "s")) (EVar "k")) (EVar "v")) (EVar "l")) (EVar "r")))))
(DTypeSig true "insertWith" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyFun (TyVar "v") (TyFun (TyVar "v") (TyEffect () (Some "e") (TyVar "v")))) (TyFun (TyVar "k") (TyFun (TyVar "v") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")))))))))
(DFunDef false "insertWith" ((PVar "_f") (PVar "k") (PVar "v") (PCon "Tip")) (EApp (EApp (EVar "singleton") (EVar "k")) (EVar "v")))
(DFunDef false "insertWith" ((PVar "f") (PVar "k") (PVar "v") (PCon "Bin" (PVar "s") (PVar "k2") (PVar "v2") (PVar "l") (PVar "r"))) (EMatch (EApp (EApp (EVar "compare") (EVar "k")) (EVar "k2")) (arm (PCon "Lt") () (EApp (EApp (EApp (EApp (EVar "balanceL") (EVar "k2")) (EVar "v2")) (EApp (EApp (EApp (EApp (EVar "insertWith") (EVar "f")) (EVar "k")) (EVar "v")) (EVar "l"))) (EVar "r"))) (arm (PCon "Gt") () (EApp (EApp (EApp (EApp (EVar "balanceR") (EVar "k2")) (EVar "v2")) (EVar "l")) (EApp (EApp (EApp (EApp (EVar "insertWith") (EVar "f")) (EVar "k")) (EVar "v")) (EVar "r")))) (arm (PCon "Eq") () (EApp (EApp (EApp (EApp (EApp (EVar "Bin") (EVar "s")) (EVar "k2")) (EApp (EApp (EVar "f") (EVar "v")) (EVar "v2"))) (EVar "l")) (EVar "r")))))
(DTypeSig true "adjust" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyFun (TyVar "v") (TyEffect () (Some "e") (TyVar "v"))) (TyFun (TyVar "k") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))))))))
(DFunDef false "adjust" ((PVar "f") (PVar "k") (PVar "m")) (ELetGroup ((lgb "go" (clause ((PCon "Tip")) (EVar "Tip")) (clause ((PCon "Bin" (PVar "s") (PVar "k2") (PVar "v2") (PVar "l") (PVar "r"))) (EMatch (EApp (EApp (EVar "compare") (EVar "k")) (EVar "k2")) (arm (PCon "Lt") () (EApp (EApp (EApp (EApp (EApp (EVar "Bin") (EVar "s")) (EVar "k2")) (EVar "v2")) (EApp (EVar "go") (EVar "l"))) (EVar "r"))) (arm (PCon "Gt") () (EApp (EApp (EApp (EApp (EApp (EVar "Bin") (EVar "s")) (EVar "k2")) (EVar "v2")) (EVar "l")) (EApp (EVar "go") (EVar "r")))) (arm (PCon "Eq") () (EApp (EApp (EApp (EApp (EApp (EVar "Bin") (EVar "s")) (EVar "k2")) (EApp (EVar "f") (EVar "v2"))) (EVar "l")) (EVar "r"))))))) (EApp (EVar "go") (EVar "m"))))
(DTypeSig true "alter" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyFun (TyApp (TyCon "Option") (TyVar "v")) (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyVar "v")))) (TyFun (TyVar "k") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))))))))
(DFunDef false "alter" ((PVar "f") (PVar "k") (PVar "m")) (ELetGroup ((lgb "go" (clause ((PCon "Tip")) (EMatch (EApp (EVar "f") (EVar "None")) (arm (PCon "None") () (EVar "Tip")) (arm (PCon "Some" (PVar "v")) () (EApp (EApp (EVar "singleton") (EVar "k")) (EVar "v"))))) (clause ((PCon "Bin" (PVar "s") (PVar "k2") (PVar "v2") (PVar "l") (PVar "r"))) (EMatch (EApp (EApp (EVar "compare") (EVar "k")) (EVar "k2")) (arm (PCon "Lt") () (EApp (EApp (EApp (EApp (EVar "balance") (EVar "k2")) (EVar "v2")) (EApp (EVar "go") (EVar "l"))) (EVar "r"))) (arm (PCon "Gt") () (EApp (EApp (EApp (EApp (EVar "balance") (EVar "k2")) (EVar "v2")) (EVar "l")) (EApp (EVar "go") (EVar "r")))) (arm (PCon "Eq") () (EMatch (EApp (EVar "f") (EApp (EVar "Some") (EVar "v2"))) (arm (PCon "None") () (EApp (EApp (EVar "glue") (EVar "l")) (EVar "r"))) (arm (PCon "Some" (PVar "v")) () (EApp (EApp (EApp (EApp (EApp (EVar "Bin") (EVar "s")) (EVar "k2")) (EVar "v")) (EVar "l")) (EVar "r"))))))))) (EApp (EVar "go") (EVar "m"))))
(DTypeSig true "delete" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyVar "k") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))))))
(DFunDef false "delete" ((PVar "_k") (PCon "Tip")) (EVar "Tip"))
(DFunDef false "delete" ((PVar "k") (PCon "Bin" PWild (PVar "k2") (PVar "v2") (PVar "l") (PVar "r"))) (EMatch (EApp (EApp (EVar "compare") (EVar "k")) (EVar "k2")) (arm (PCon "Lt") () (EApp (EApp (EApp (EApp (EVar "balanceR") (EVar "k2")) (EVar "v2")) (EApp (EApp (EVar "delete") (EVar "k")) (EVar "l"))) (EVar "r"))) (arm (PCon "Gt") () (EApp (EApp (EApp (EApp (EVar "balanceL") (EVar "k2")) (EVar "v2")) (EVar "l")) (EApp (EApp (EVar "delete") (EVar "k")) (EVar "r")))) (arm (PCon "Eq") () (EApp (EApp (EVar "glue") (EVar "l")) (EVar "r")))))
(DTypeSig false "glue" (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")))))
(DFunDef false "glue" ((PCon "Tip") (PVar "r")) (EVar "r"))
(DFunDef false "glue" ((PVar "l") (PCon "Tip")) (EVar "l"))
(DFunDef false "glue" ((PVar "l") (PVar "r")) (EIf (EBinOp ">" (EApp (EVar "size") (EVar "l")) (EApp (EVar "size") (EVar "r"))) (EApp (EApp (EVar "glueMax") (EVar "l")) (EVar "r")) (EIf (EVar "otherwise") (EApp (EApp (EVar "glueMin") (EVar "l")) (EVar "r")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "glueMax" (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")))))
(DFunDef false "glueMax" ((PVar "l") (PVar "r")) (EMatch (EApp (EVar "getMax") (EVar "l")) (arm (PCon "None") () (EVar "r")) (arm (PCon "Some" (PTuple (PVar "k") (PVar "v"))) () (EApp (EApp (EApp (EApp (EVar "balanceR") (EVar "k")) (EVar "v")) (EApp (EVar "deleteMax") (EVar "l"))) (EVar "r")))))
(DTypeSig false "glueMin" (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")))))
(DFunDef false "glueMin" ((PVar "l") (PVar "r")) (EMatch (EApp (EVar "getMin") (EVar "r")) (arm (PCon "None") () (EVar "l")) (arm (PCon "Some" (PTuple (PVar "k") (PVar "v"))) () (EApp (EApp (EApp (EApp (EVar "balanceL") (EVar "k")) (EVar "v")) (EVar "l")) (EApp (EVar "deleteMin") (EVar "r"))))))
(DTypeSig true "minView" (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyCon "Option") (TyTuple (TyVar "k") (TyVar "v") (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))))))
(DFunDef false "minView" ((PCon "Tip")) (EVar "None"))
(DFunDef false "minView" ((PVar "m")) (EMatch (EApp (EVar "getMin") (EVar "m")) (arm (PCon "None") () (EVar "None")) (arm (PCon "Some" (PTuple (PVar "k") (PVar "v"))) () (EApp (EVar "Some") (ETuple (EVar "k") (EVar "v") (EApp (EVar "deleteMin") (EVar "m")))))))
(DTypeSig true "maxView" (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyCon "Option") (TyTuple (TyVar "k") (TyVar "v") (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))))))
(DFunDef false "maxView" ((PCon "Tip")) (EVar "None"))
(DFunDef false "maxView" ((PVar "m")) (EMatch (EApp (EVar "getMax") (EVar "m")) (arm (PCon "None") () (EVar "None")) (arm (PCon "Some" (PTuple (PVar "k") (PVar "v"))) () (EApp (EVar "Some") (ETuple (EVar "k") (EVar "v") (EApp (EVar "deleteMax") (EVar "m")))))))
(DTypeSig true "getMin" (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyCon "Option") (TyTuple (TyVar "k") (TyVar "v")))))
(DFunDef false "getMin" ((PCon "Tip")) (EVar "None"))
(DFunDef false "getMin" ((PCon "Bin" PWild (PVar "k") (PVar "v") (PCon "Tip") PWild)) (EApp (EVar "Some") (ETuple (EVar "k") (EVar "v"))))
(DFunDef false "getMin" ((PCon "Bin" PWild PWild PWild (PVar "l") PWild)) (EApp (EVar "getMin") (EVar "l")))
(DTypeSig true "getMax" (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyCon "Option") (TyTuple (TyVar "k") (TyVar "v")))))
(DFunDef false "getMax" ((PCon "Tip")) (EVar "None"))
(DFunDef false "getMax" ((PCon "Bin" PWild (PVar "k") (PVar "v") PWild (PCon "Tip"))) (EApp (EVar "Some") (ETuple (EVar "k") (EVar "v"))))
(DFunDef false "getMax" ((PCon "Bin" PWild PWild PWild PWild (PVar "r"))) (EApp (EVar "getMax") (EVar "r")))
(DTypeSig true "deleteMin" (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))))
(DFunDef false "deleteMin" ((PCon "Tip")) (EVar "Tip"))
(DFunDef false "deleteMin" ((PCon "Bin" PWild PWild PWild (PCon "Tip") (PVar "r"))) (EVar "r"))
(DFunDef false "deleteMin" ((PCon "Bin" PWild (PVar "k") (PVar "v") (PVar "l") (PVar "r"))) (EApp (EApp (EApp (EApp (EVar "balanceR") (EVar "k")) (EVar "v")) (EApp (EVar "deleteMin") (EVar "l"))) (EVar "r")))
(DTypeSig true "deleteMax" (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))))
(DFunDef false "deleteMax" ((PCon "Tip")) (EVar "Tip"))
(DFunDef false "deleteMax" ((PCon "Bin" PWild PWild PWild (PVar "l") (PCon "Tip"))) (EVar "l"))
(DFunDef false "deleteMax" ((PCon "Bin" PWild (PVar "k") (PVar "v") (PVar "l") (PVar "r"))) (EApp (EApp (EApp (EApp (EVar "balanceL") (EVar "k")) (EVar "v")) (EVar "l")) (EApp (EVar "deleteMax") (EVar "r"))))
(DTypeSig true "foldRightWithKey" (TyFun (TyFun (TyVar "k") (TyFun (TyVar "v") (TyFun (TyVar "b") (TyEffect () (Some "e") (TyVar "b"))))) (TyFun (TyVar "b") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyEffect () (Some "e") (TyVar "b"))))))
(DFunDef false "foldRightWithKey" ((PVar "_f") (PVar "z") (PCon "Tip")) (EVar "z"))
(DFunDef false "foldRightWithKey" ((PVar "f") (PVar "z") (PCon "Bin" PWild (PVar "k") (PVar "v") (PVar "l") (PVar "r"))) (EApp (EApp (EApp (EVar "foldRightWithKey") (EVar "f")) (EApp (EApp (EApp (EVar "f") (EVar "k")) (EVar "v")) (EApp (EApp (EApp (EVar "foldRightWithKey") (EVar "f")) (EVar "z")) (EVar "r")))) (EVar "l")))
(DTypeSig true "foldWithKey" (TyFun (TyFun (TyVar "b") (TyFun (TyVar "k") (TyFun (TyVar "v") (TyEffect () (Some "e") (TyVar "b"))))) (TyFun (TyVar "b") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyEffect () (Some "e") (TyVar "b"))))))
(DFunDef false "foldWithKey" ((PVar "_f") (PVar "z") (PCon "Tip")) (EVar "z"))
(DFunDef false "foldWithKey" ((PVar "f") (PVar "z") (PCon "Bin" PWild (PVar "k") (PVar "v") (PVar "l") (PVar "r"))) (EApp (EApp (EApp (EVar "foldWithKey") (EVar "f")) (EApp (EApp (EApp (EVar "f") (EApp (EApp (EApp (EVar "foldWithKey") (EVar "f")) (EVar "z")) (EVar "l"))) (EVar "k")) (EVar "v"))) (EVar "r")))
(DTypeSig true "entries" (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "v")))))
(DFunDef false "entries" ((PVar "m")) (EApp (EApp (EVar "entriesOnto") (EVar "m")) (EListLit)))
(DTypeSig false "entriesOnto" (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "v"))) (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "v"))))))
(DFunDef false "entriesOnto" ((PCon "Tip") (PVar "acc")) (EVar "acc"))
(DFunDef false "entriesOnto" ((PCon "Bin" PWild (PVar "k") (PVar "v") (PVar "l") (PVar "r")) (PVar "acc")) (EApp (EApp (EVar "entriesOnto") (EVar "l")) (EBinOp "::" (ETuple (EVar "k") (EVar "v")) (EApp (EApp (EVar "entriesOnto") (EVar "r")) (EVar "acc")))))
(DTypeSig true "entriesFrom" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyCon "Option") (TyVar "k")) (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "v"))))))))
(DFunDef false "entriesFrom" ((PVar "start") (PVar "limit") (PVar "m")) (EBlock (DoLet false false (PCon "Scan" (PVar "taken") PWild PWild) (EApp (EApp (EApp (EVar "scanFrom") (EVar "start")) (EVar "m")) (EApp (EVar "scanStart") (EVar "limit")))) (DoExpr (EApp (EVar "reverse") (EVar "taken")))))
(DData Private "Enum" ("k" "v") ((variant "End" (ConPos)) (variant "More" (ConPos (TyVar "k") (TyVar "v") (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Enum") (TyVar "k")) (TyVar "v"))))) ())
(DTypeSig false "consEnum" (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Enum") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Enum") (TyVar "k")) (TyVar "v")))))
(DFunDef false "consEnum" ((PCon "Tip") (PVar "e")) (EVar "e"))
(DFunDef false "consEnum" ((PCon "Bin" PWild (PVar "k") (PVar "v") (PVar "l") (PVar "r")) (PVar "e")) (EApp (EApp (EVar "consEnum") (EVar "l")) (EApp (EApp (EApp (EApp (EVar "More") (EVar "k")) (EVar "v")) (EVar "r")) (EVar "e"))))
(DTypeSig false "consEnumFrom" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyVar "k") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Enum") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Enum") (TyVar "k")) (TyVar "v")))))))
(DFunDef false "consEnumFrom" (PWild (PCon "Tip") (PVar "e")) (EVar "e"))
(DFunDef false "consEnumFrom" ((PVar "from") (PCon "Bin" PWild (PVar "k") (PVar "v") (PVar "l") (PVar "r")) (PVar "e")) (EIf (EBinOp "<" (EVar "k") (EVar "from")) (EApp (EApp (EApp (EVar "consEnumFrom") (EVar "from")) (EVar "r")) (EVar "e")) (EApp (EApp (EApp (EVar "consEnumFrom") (EVar "from")) (EVar "l")) (EApp (EApp (EApp (EApp (EVar "More") (EVar "k")) (EVar "v")) (EVar "r")) (EVar "e")))))
(DTypeSig false "stepEnum" (TyFun (TyFun (TyCon "Unit") (TyApp (TyApp (TyCon "Enum") (TyVar "k")) (TyVar "v"))) (TyApp (TyCon "Option") (TyTuple (TyTuple (TyVar "k") (TyVar "v")) (TyFun (TyCon "Unit") (TyApp (TyApp (TyCon "Enum") (TyVar "k")) (TyVar "v")))))))
(DFunDef false "stepEnum" ((PVar "pending")) (EMatch (EApp (EVar "pending") (ELit LUnit)) (arm (PCon "End") () (EVar "None")) (arm (PCon "More" (PVar "k") (PVar "v") (PVar "r") (PVar "e")) () (EApp (EVar "Some") (ETuple (ETuple (EVar "k") (EVar "v")) (ELam (PWild) (EApp (EApp (EVar "consEnum") (EVar "r")) (EVar "e"))))))))
(DTypeSig true "toSeq" (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyCon "Seq") (TyTuple (TyVar "k") (TyVar "v")))))
(DFunDef false "toSeq" ((PVar "m")) (EApp (EApp (EVar "unfold") (EVar "stepEnum")) (ELam (PWild) (EApp (EApp (EVar "consEnum") (EVar "m")) (EVar "End")))))
(DTypeSig true "toSeqFrom" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyVar "k") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyCon "Seq") (TyTuple (TyVar "k") (TyVar "v")))))))
(DFunDef false "toSeqFrom" ((PVar "from") (PVar "m")) (EApp (EApp (EVar "unfold") (EVar "stepEnum")) (ELam (PWild) (EApp (EApp (EApp (EVar "consEnumFrom") (EVar "from")) (EVar "m")) (EVar "End")))))
(DData Private "Scan" ("k" "v") ((variant "Scan" (ConPos (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "v"))) (TyApp (TyCon "Option") (TyCon "Int")) (TyCon "Bool")))) ())
(DTypeSig false "scanDone" (TyFun (TyApp (TyApp (TyCon "Scan") (TyVar "k")) (TyVar "v")) (TyCon "Bool")))
(DFunDef false "scanDone" ((PCon "Scan" PWild PWild (PVar "done"))) (EVar "done"))
(DTypeSig false "scanStart" (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyApp (TyApp (TyCon "Scan") (TyVar "k")) (TyVar "v"))))
(DFunDef false "scanStart" ((PCon "None")) (EApp (EApp (EApp (EVar "Scan") (EListLit)) (EVar "None")) (EVar "False")))
(DFunDef false "scanStart" ((PCon "Some" (PVar "limit"))) (EApp (EApp (EApp (EVar "Scan") (EListLit)) (EApp (EVar "Some") (EVar "limit"))) (EBinOp "<=" (EVar "limit") (ELit (LInt 0)))))
(DTypeSig false "takeEntry" (TyFun (TyVar "k") (TyFun (TyVar "v") (TyFun (TyApp (TyApp (TyCon "Scan") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Scan") (TyVar "k")) (TyVar "v"))))))
(DFunDef false "takeEntry" ((PVar "k") (PVar "v") (PCon "Scan" (PVar "taken") (PVar "remaining") PWild)) (EBlock (DoLet false false (PVar "kept") (EBinOp "::" (ETuple (EVar "k") (EVar "v")) (EVar "taken"))) (DoExpr (EMatch (EVar "remaining") (arm (PCon "None") () (EApp (EApp (EApp (EVar "Scan") (EVar "kept")) (EVar "None")) (EVar "False"))) (arm (PCon "Some" (PVar "left")) () (EApp (EApp (EApp (EVar "Scan") (EVar "kept")) (EApp (EVar "Some") (EBinOp "-" (EVar "left") (ELit (LInt 1))))) (EBinOp "<=" (EVar "left") (ELit (LInt 1)))))))))
(DTypeSig false "belowBound" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyVar "k") (TyFun (TyApp (TyCon "Option") (TyVar "k")) (TyCon "Bool")))))
(DFunDef false "belowBound" (PWild (PCon "None")) (EVar "False"))
(DFunDef false "belowBound" ((PVar "k") (PCon "Some" (PVar "bound"))) (EApp (EApp (EVar "lt") (EVar "k")) (EVar "bound")))
(DTypeSig false "scanFrom" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyCon "Option") (TyVar "k")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Scan") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Scan") (TyVar "k")) (TyVar "v")))))))
(DFunDef false "scanFrom" (PWild (PCon "Tip") (PVar "scan")) (EVar "scan"))
(DFunDef false "scanFrom" ((PVar "lo") (PCon "Bin" PWild (PVar "k") (PVar "v") (PVar "l") (PVar "r")) (PVar "scan")) (EIf (EApp (EVar "scanDone") (EVar "scan")) (EVar "scan") (EIf (EApp (EApp (EVar "belowBound") (EVar "k")) (EVar "lo")) (EApp (EApp (EApp (EVar "scanFrom") (EVar "lo")) (EVar "r")) (EVar "scan")) (EBlock (DoLet false false (PVar "afterLeft") (EApp (EApp (EApp (EVar "scanFrom") (EVar "lo")) (EVar "l")) (EVar "scan"))) (DoExpr (EIf (EApp (EVar "scanDone") (EVar "afterLeft")) (EVar "afterLeft") (EApp (EApp (EApp (EVar "scanFrom") (EVar "None")) (EVar "r")) (EApp (EApp (EApp (EVar "takeEntry") (EVar "k")) (EVar "v")) (EVar "afterLeft")))))))))
(DTypeSig true "keys" (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyCon "List") (TyVar "k"))))
(DFunDef false "keys" ((PVar "m")) (EApp (EApp (EVar "keysOnto") (EVar "m")) (EListLit)))
(DTypeSig false "keysOnto" (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyCon "List") (TyVar "k")) (TyApp (TyCon "List") (TyVar "k")))))
(DFunDef false "keysOnto" ((PCon "Tip") (PVar "acc")) (EVar "acc"))
(DFunDef false "keysOnto" ((PCon "Bin" PWild (PVar "k") PWild (PVar "l") (PVar "r")) (PVar "acc")) (EApp (EApp (EVar "keysOnto") (EVar "l")) (EBinOp "::" (EVar "k") (EApp (EApp (EVar "keysOnto") (EVar "r")) (EVar "acc")))))
(DTypeSig true "values" (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyCon "List") (TyVar "v"))))
(DFunDef false "values" ((PVar "m")) (EApp (EApp (EVar "valuesOnto") (EVar "m")) (EListLit)))
(DTypeSig false "valuesOnto" (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyCon "List") (TyVar "v")) (TyApp (TyCon "List") (TyVar "v")))))
(DFunDef false "valuesOnto" ((PCon "Tip") (PVar "acc")) (EVar "acc"))
(DFunDef false "valuesOnto" ((PCon "Bin" PWild PWild (PVar "v") (PVar "l") (PVar "r")) (PVar "acc")) (EApp (EApp (EVar "valuesOnto") (EVar "l")) (EBinOp "::" (EVar "v") (EApp (EApp (EVar "valuesOnto") (EVar "r")) (EVar "acc")))))
(DTypeSig true "mapWithKey" (TyFun (TyFun (TyVar "k") (TyFun (TyVar "v") (TyEffect () (Some "e") (TyVar "w")))) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "w"))))))
(DFunDef false "mapWithKey" ((PVar "_f") (PCon "Tip")) (EVar "Tip"))
(DFunDef false "mapWithKey" ((PVar "f") (PCon "Bin" (PVar "s") (PVar "k") (PVar "v") (PVar "l") (PVar "r"))) (EBlock (DoLet false false (PVar "l2") (EApp (EApp (EVar "mapWithKey") (EVar "f")) (EVar "l"))) (DoLet false false (PVar "w") (EApp (EApp (EVar "f") (EVar "k")) (EVar "v"))) (DoLet false false (PVar "r2") (EApp (EApp (EVar "mapWithKey") (EVar "f")) (EVar "r"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "Bin") (EVar "s")) (EVar "k")) (EVar "w")) (EVar "l2")) (EVar "r2")))))
(DTypeSig true "mapKeys" (TyConstrained ((cstr "Ord" (TyVar "j"))) (TyFun (TyFun (TyVar "k") (TyEffect () (Some "e") (TyVar "j"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Map") (TyVar "j")) (TyVar "v")))))))
(DFunDef false "mapKeys" ((PVar "f") (PVar "m")) (EApp (EVar "fromList") (EApp (EVar "reverse") (EApp (EApp (EApp (EVar "foldWithKey") (ELam ((PVar "acc") (PVar "k") (PVar "v")) (EBinOp "::" (ETuple (EApp (EVar "f") (EVar "k")) (EVar "v")) (EVar "acc")))) (EListLit)) (EVar "m")))))
(DTypeSig false "insertMin" (TyFun (TyVar "k") (TyFun (TyVar "v") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))))))
(DFunDef false "insertMin" ((PVar "k") (PVar "v") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PCon "Tip")) (EApp (EApp (EVar "singleton") (EVar "k")) (EVar "v"))) (clause ((PCon "Bin" PWild (PVar "k2") (PVar "v2") (PVar "l") (PVar "r"))) (EApp (EApp (EApp (EApp (EVar "balanceL") (EVar "k2")) (EVar "v2")) (EApp (EVar "go") (EVar "l"))) (EVar "r"))))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "insertMax" (TyFun (TyVar "k") (TyFun (TyVar "v") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))))))
(DFunDef false "insertMax" ((PVar "k") (PVar "v") (PVar "m0")) (ELetGroup ((lgb "go" (clause ((PCon "Tip")) (EApp (EApp (EVar "singleton") (EVar "k")) (EVar "v"))) (clause ((PCon "Bin" PWild (PVar "k2") (PVar "v2") (PVar "l") (PVar "r"))) (EApp (EApp (EApp (EApp (EVar "balanceR") (EVar "k2")) (EVar "v2")) (EVar "l")) (EApp (EVar "go") (EVar "r")))))) (EApp (EVar "go") (EVar "m0"))))
(DTypeSig false "link" (TyFun (TyVar "k") (TyFun (TyVar "v") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")))))))
(DFunDef false "link" ((PVar "k") (PVar "v") (PVar "m0") (PVar "r0")) (ELetGroup ((lgb "go" (clause ((PCon "Tip") (PVar "r")) (EApp (EApp (EApp (EVar "insertMin") (EVar "k")) (EVar "v")) (EVar "r"))) (clause ((PVar "l") (PCon "Tip")) (EApp (EApp (EApp (EVar "insertMax") (EVar "k")) (EVar "v")) (EVar "l"))) (clause ((PAs "l" (PCon "Bin" (PVar "sl") (PVar "kl") (PVar "vl") (PVar "ll") (PVar "rl"))) (PAs "r" (PCon "Bin" (PVar "sr") (PVar "kr") (PVar "vr") (PVar "lr") (PVar "rr")))) (EIf (EBinOp "<" (EBinOp "*" (ELit (LInt 3)) (EVar "sl")) (EVar "sr")) (EApp (EApp (EApp (EApp (EVar "balance") (EVar "kr")) (EVar "vr")) (EApp (EApp (EVar "go") (EVar "l")) (EVar "lr"))) (EVar "rr")) (EIf (EBinOp "<" (EBinOp "*" (ELit (LInt 3)) (EVar "sr")) (EVar "sl")) (EApp (EApp (EApp (EApp (EVar "balance") (EVar "kl")) (EVar "vl")) (EVar "ll")) (EApp (EApp (EVar "go") (EVar "rl")) (EVar "r"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "bin") (EVar "k")) (EVar "v")) (EVar "l")) (EVar "r")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EApp (EVar "go") (EVar "m0")) (EVar "r0"))))
(DTypeSig false "link2" (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")))))
(DFunDef false "link2" ((PCon "Tip") (PVar "r")) (EVar "r"))
(DFunDef false "link2" ((PVar "l") (PCon "Tip")) (EVar "l"))
(DFunDef false "link2" ((PAs "l" (PCon "Bin" (PVar "sl") (PVar "kl") (PVar "vl") (PVar "ll") (PVar "rl"))) (PAs "r" (PCon "Bin" (PVar "sr") (PVar "kr") (PVar "vr") (PVar "lr") (PVar "rr")))) (EIf (EBinOp "<" (EBinOp "*" (ELit (LInt 3)) (EVar "sl")) (EVar "sr")) (EApp (EApp (EApp (EApp (EVar "balance") (EVar "kr")) (EVar "vr")) (EApp (EApp (EVar "link2") (EVar "l")) (EVar "lr"))) (EVar "rr")) (EIf (EBinOp "<" (EBinOp "*" (ELit (LInt 3)) (EVar "sr")) (EVar "sl")) (EApp (EApp (EApp (EApp (EVar "balance") (EVar "kl")) (EVar "vl")) (EVar "ll")) (EApp (EApp (EVar "link2") (EVar "rl")) (EVar "r"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "glue") (EVar "l")) (EVar "r")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "splitAt" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyVar "k") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyTuple (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")))))))
(DFunDef false "splitAt" ((PVar "_k") (PCon "Tip")) (ETuple (EVar "Tip") (EVar "Tip")))
(DFunDef false "splitAt" ((PVar "k") (PCon "Bin" PWild (PVar "k2") (PVar "v2") (PVar "l") (PVar "r"))) (EMatch (EApp (EApp (EVar "compare") (EVar "k")) (EVar "k2")) (arm (PCon "Lt") () (EBlock (DoLet false false (PTuple (PVar "below") (PVar "above")) (EApp (EApp (EVar "splitAt") (EVar "k")) (EVar "l"))) (DoExpr (ETuple (EVar "below") (EApp (EApp (EApp (EApp (EVar "link") (EVar "k2")) (EVar "v2")) (EVar "above")) (EVar "r")))))) (arm (PCon "Gt") () (EBlock (DoLet false false (PTuple (PVar "below") (PVar "above")) (EApp (EApp (EVar "splitAt") (EVar "k")) (EVar "r"))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EVar "link") (EVar "k2")) (EVar "v2")) (EVar "l")) (EVar "below")) (EVar "above"))))) (arm (PCon "Eq") () (ETuple (EVar "l") (EVar "r")))))
(DTypeSig true "split" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyVar "k") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyTuple (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyCon "Option") (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")))))))
(DFunDef false "split" ((PVar "_k") (PCon "Tip")) (ETuple (EVar "Tip") (EVar "None") (EVar "Tip")))
(DFunDef false "split" ((PVar "k") (PCon "Bin" PWild (PVar "k2") (PVar "v2") (PVar "l") (PVar "r"))) (EMatch (EApp (EApp (EVar "compare") (EVar "k")) (EVar "k2")) (arm (PCon "Lt") () (EBlock (DoLet false false (PTuple (PVar "below") (PVar "found") (PVar "above")) (EApp (EApp (EVar "split") (EVar "k")) (EVar "l"))) (DoExpr (ETuple (EVar "below") (EVar "found") (EApp (EApp (EApp (EApp (EVar "link") (EVar "k2")) (EVar "v2")) (EVar "above")) (EVar "r")))))) (arm (PCon "Gt") () (EBlock (DoLet false false (PTuple (PVar "below") (PVar "found") (PVar "above")) (EApp (EApp (EVar "split") (EVar "k")) (EVar "r"))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EVar "link") (EVar "k2")) (EVar "v2")) (EVar "l")) (EVar "below")) (EVar "found") (EVar "above"))))) (arm (PCon "Eq") () (ETuple (EVar "l") (EApp (EVar "Some") (EVar "v2")) (EVar "r")))))
(DTypeSig true "filterWithKey" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyFun (TyVar "k") (TyFun (TyVar "v") (TyEffect () (Some "e") (TyCon "Bool")))) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")))))))
(DFunDef false "filterWithKey" ((PVar "_p") (PCon "Tip")) (EVar "Tip"))
(DFunDef false "filterWithKey" ((PVar "p") (PCon "Bin" PWild (PVar "k") (PVar "v") (PVar "l") (PVar "r"))) (EBlock (DoLet false false (PVar "l2") (EApp (EApp (EVar "filterWithKey") (EVar "p")) (EVar "l"))) (DoLet false false (PVar "keep") (EApp (EApp (EVar "p") (EVar "k")) (EVar "v"))) (DoLet false false (PVar "r2") (EApp (EApp (EVar "filterWithKey") (EVar "p")) (EVar "r"))) (DoExpr (EIf (EVar "keep") (EApp (EApp (EApp (EApp (EVar "link") (EVar "k")) (EVar "v")) (EVar "l2")) (EVar "r2")) (EApp (EApp (EVar "link2") (EVar "l2")) (EVar "r2"))))))
(DTypeSig true "partition" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyFun (TyVar "v") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyEffect () (Some "e") (TyTuple (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))))))))
(DFunDef false "partition" ((PVar "p") (PVar "m")) (EApp (EApp (EVar "partitionWithKey") (ELam (PWild (PVar "v")) (EApp (EVar "p") (EVar "v")))) (EVar "m")))
(DTypeSig true "partitionWithKey" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyFun (TyVar "k") (TyFun (TyVar "v") (TyEffect () (Some "e") (TyCon "Bool")))) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyEffect () (Some "e") (TyTuple (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))))))))
(DFunDef false "partitionWithKey" ((PVar "_p") (PCon "Tip")) (ETuple (EVar "Tip") (EVar "Tip")))
(DFunDef false "partitionWithKey" ((PVar "p") (PCon "Bin" PWild (PVar "k") (PVar "v") (PVar "l") (PVar "r"))) (EBlock (DoLet false false (PTuple (PVar "lyes") (PVar "lno")) (EApp (EApp (EVar "partitionWithKey") (EVar "p")) (EVar "l"))) (DoLet false false (PVar "keep") (EApp (EApp (EVar "p") (EVar "k")) (EVar "v"))) (DoLet false false (PTuple (PVar "ryes") (PVar "rno")) (EApp (EApp (EVar "partitionWithKey") (EVar "p")) (EVar "r"))) (DoExpr (EIf (EVar "keep") (ETuple (EApp (EApp (EApp (EApp (EVar "link") (EVar "k")) (EVar "v")) (EVar "lyes")) (EVar "ryes")) (EApp (EApp (EVar "link2") (EVar "lno")) (EVar "rno"))) (ETuple (EApp (EApp (EVar "link2") (EVar "lyes")) (EVar "ryes")) (EApp (EApp (EApp (EApp (EVar "link") (EVar "k")) (EVar "v")) (EVar "lno")) (EVar "rno")))))))
(DTypeSig true "restrictKeys" (TyConstrained ((cstr "Foldable" (TyVar "t")) (cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyVar "t") (TyVar "k")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))))))
(DFunDef false "restrictKeys" ((PVar "keys") (PVar "m")) (ELetGroup ((lgb "keep" (clause ((PVar "acc") (PVar "k")) (EMatch (EApp (EApp (EVar "get") (EVar "k")) (EVar "m")) (arm (PCon "Some" (PVar "v")) () (EApp (EApp (EApp (EVar "insert") (EVar "k")) (EVar "v")) (EVar "acc"))) (arm (PCon "None") () (EVar "acc")))))) (EApp (EApp (EApp (EVar "fold") (EVar "keep")) (EVar "Tip")) (EVar "keys"))))
(DTypeSig true "withoutKeys" (TyConstrained ((cstr "Foldable" (TyVar "t")) (cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyVar "t") (TyVar "k")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))))))
(DFunDef false "withoutKeys" ((PVar "keys") (PVar "m")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "k")) (EApp (EApp (EVar "delete") (EVar "k")) (EVar "acc")))) (EVar "m")) (EVar "keys")))
(DTypeSig true "getBelow" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyVar "k") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyCon "Option") (TyTuple (TyVar "k") (TyVar "v")))))))
(DFunDef false "getBelow" ((PVar "k") (PVar "m")) (ELetGroup ((lgb "go" (clause ((PVar "best") (PCon "Tip")) (EVar "best")) (clause ((PVar "best") (PCon "Bin" PWild (PVar "k2") (PVar "v") (PVar "l") (PVar "r"))) (EMatch (EApp (EApp (EVar "compare") (EVar "k")) (EVar "k2")) (arm (PCon "Gt") () (EApp (EApp (EVar "go") (EApp (EVar "Some") (ETuple (EVar "k2") (EVar "v")))) (EVar "r"))) (arm PWild () (EApp (EApp (EVar "go") (EVar "best")) (EVar "l"))))))) (EApp (EApp (EVar "go") (EVar "None")) (EVar "m"))))
(DTypeSig true "getAtMost" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyVar "k") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyCon "Option") (TyTuple (TyVar "k") (TyVar "v")))))))
(DFunDef false "getAtMost" ((PVar "k") (PVar "m")) (ELetGroup ((lgb "go" (clause ((PVar "best") (PCon "Tip")) (EVar "best")) (clause ((PVar "best") (PCon "Bin" PWild (PVar "k2") (PVar "v") (PVar "l") (PVar "r"))) (EMatch (EApp (EApp (EVar "compare") (EVar "k")) (EVar "k2")) (arm (PCon "Lt") () (EApp (EApp (EVar "go") (EVar "best")) (EVar "l"))) (arm (PCon "Eq") () (EApp (EVar "Some") (ETuple (EVar "k2") (EVar "v")))) (arm (PCon "Gt") () (EApp (EApp (EVar "go") (EApp (EVar "Some") (ETuple (EVar "k2") (EVar "v")))) (EVar "r"))))))) (EApp (EApp (EVar "go") (EVar "None")) (EVar "m"))))
(DTypeSig true "getAtLeast" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyVar "k") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyCon "Option") (TyTuple (TyVar "k") (TyVar "v")))))))
(DFunDef false "getAtLeast" ((PVar "k") (PVar "m")) (ELetGroup ((lgb "go" (clause ((PVar "best") (PCon "Tip")) (EVar "best")) (clause ((PVar "best") (PCon "Bin" PWild (PVar "k2") (PVar "v") (PVar "l") (PVar "r"))) (EMatch (EApp (EApp (EVar "compare") (EVar "k")) (EVar "k2")) (arm (PCon "Lt") () (EApp (EApp (EVar "go") (EApp (EVar "Some") (ETuple (EVar "k2") (EVar "v")))) (EVar "l"))) (arm (PCon "Eq") () (EApp (EVar "Some") (ETuple (EVar "k2") (EVar "v")))) (arm (PCon "Gt") () (EApp (EApp (EVar "go") (EVar "best")) (EVar "r"))))))) (EApp (EApp (EVar "go") (EVar "None")) (EVar "m"))))
(DTypeSig true "getAbove" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyVar "k") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyCon "Option") (TyTuple (TyVar "k") (TyVar "v")))))))
(DFunDef false "getAbove" ((PVar "k") (PVar "m")) (ELetGroup ((lgb "go" (clause ((PVar "best") (PCon "Tip")) (EVar "best")) (clause ((PVar "best") (PCon "Bin" PWild (PVar "k2") (PVar "v") (PVar "l") (PVar "r"))) (EMatch (EApp (EApp (EVar "compare") (EVar "k")) (EVar "k2")) (arm (PCon "Lt") () (EApp (EApp (EVar "go") (EApp (EVar "Some") (ETuple (EVar "k2") (EVar "v")))) (EVar "l"))) (arm PWild () (EApp (EApp (EVar "go") (EVar "best")) (EVar "r"))))))) (EApp (EApp (EVar "go") (EVar "None")) (EVar "m"))))
(DTypeSig true "union" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))))))
(DFunDef false "union" ((PCon "Tip") (PVar "b")) (EVar "b"))
(DFunDef false "union" ((PVar "a") (PCon "Tip")) (EVar "a"))
(DFunDef false "union" ((PVar "a") (PVar "b")) (EIf (EBinOp "<=" (EBinOp "*" (EApp (EVar "size") (EVar "b")) (ELit (LInt 16))) (EApp (EVar "size") (EVar "a"))) (EApp (EApp (EApp (EVar "foldWithKey") (ELam ((PVar "acc") (PVar "k") (PVar "v")) (EApp (EApp (EApp (EVar "insertAbsent") (EVar "k")) (EVar "v")) (EVar "acc")))) (EVar "a")) (EVar "b")) (EIf (EBinOp "<=" (EBinOp "*" (EApp (EVar "size") (EVar "a")) (ELit (LInt 16))) (EApp (EVar "size") (EVar "b"))) (EApp (EApp (EApp (EVar "foldWithKey") (ELam ((PVar "acc") (PVar "k") (PVar "v")) (EApp (EApp (EApp (EVar "insert") (EVar "k")) (EVar "v")) (EVar "acc")))) (EVar "b")) (EVar "a")) (EIf (EVar "otherwise") (EApp (EApp (EVar "unionSplit") (EVar "a")) (EVar "b")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "insertAbsent" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyVar "k") (TyFun (TyVar "v") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")))))))
(DFunDef false "insertAbsent" ((PVar "k") (PVar "v") (PVar "m0")) (ELetGroup ((lgb "go" (clause ((PCon "Tip")) (EApp (EApp (EVar "singleton") (EVar "k")) (EVar "v"))) (clause ((PAs "m" (PCon "Bin" PWild (PVar "k2") (PVar "v2") (PVar "l") (PVar "r")))) (EMatch (EApp (EApp (EVar "compare") (EVar "k")) (EVar "k2")) (arm (PCon "Lt") () (EApp (EApp (EApp (EApp (EVar "balanceL") (EVar "k2")) (EVar "v2")) (EApp (EVar "go") (EVar "l"))) (EVar "r"))) (arm (PCon "Gt") () (EApp (EApp (EApp (EApp (EVar "balanceR") (EVar "k2")) (EVar "v2")) (EVar "l")) (EApp (EVar "go") (EVar "r")))) (arm (PCon "Eq") () (EVar "m")))))) (EApp (EVar "go") (EVar "m0"))))
(DTypeSig false "unionSplit" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))))))
(DFunDef false "unionSplit" ((PCon "Tip") (PVar "b")) (EVar "b"))
(DFunDef false "unionSplit" ((PVar "a") (PCon "Tip")) (EVar "a"))
(DFunDef false "unionSplit" ((PCon "Bin" PWild (PVar "k") (PVar "v") (PVar "l") (PVar "r")) (PVar "b")) (EBlock (DoLet false false (PTuple (PVar "bl") (PVar "br")) (EApp (EApp (EVar "splitAt") (EVar "k")) (EVar "b"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "link") (EVar "k")) (EVar "v")) (EApp (EApp (EVar "unionSplit") (EVar "l")) (EVar "bl"))) (EApp (EApp (EVar "unionSplit") (EVar "r")) (EVar "br"))))))
(DTypeSig true "unions" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")))))
(DFunDef false "unions" ((PVar "ms")) (EApp (EApp (EVar "unionsFrom") (EVar "Tip")) (EVar "ms")))
(DTypeSig false "unionsFrom" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))))))
(DFunDef false "unionsFrom" ((PVar "acc") (PList)) (EVar "acc"))
(DFunDef false "unionsFrom" ((PVar "acc") (PVar "ms")) (EMatch (EApp (EApp (EApp (EVar "unionsChunk") (ELit (LInt 1024))) (EVar "acc")) (EVar "ms")) (arm (PTuple (PVar "acc2") (PVar "rest")) () (EApp (EApp (EVar "unionsFrom") (EVar "acc2")) (EVar "rest")))))
(DTypeSig false "unionsChunk" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))) (TyTuple (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")))))))))
(DFunDef false "unionsChunk" (PWild (PVar "acc") (PList)) (ETuple (EVar "acc") (EListLit)))
(DFunDef false "unionsChunk" ((PLit (LInt 0)) (PVar "acc") (PVar "ms")) (ETuple (EVar "acc") (EVar "ms")))
(DFunDef false "unionsChunk" ((PVar "k") (PVar "acc") (PCons (PVar "m") (PVar "rest"))) (EApp (EApp (EApp (EVar "unionsChunk") (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EApp (EApp (EVar "union") (EVar "acc")) (EVar "m"))) (EVar "rest")))
(DTypeSig true "unionWith" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyFun (TyVar "v") (TyFun (TyVar "v") (TyEffect () (Some "e") (TyVar "v")))) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))))))))
(DFunDef false "unionWith" ((PVar "_f") (PCon "Tip") (PVar "b")) (EVar "b"))
(DFunDef false "unionWith" ((PVar "_f") (PVar "a") (PCon "Tip")) (EVar "a"))
(DFunDef false "unionWith" ((PVar "f") (PVar "a") (PVar "b")) (EIf (EBinOp "<=" (EBinOp "*" (EApp (EVar "size") (EVar "b")) (ELit (LInt 16))) (EApp (EVar "size") (EVar "a"))) (EApp (EApp (EApp (EVar "foldWithKey") (ELam ((PVar "acc") (PVar "k") (PVar "w")) (EApp (EApp (EApp (EApp (EVar "insertWith") (ELam ((PVar "x") (PVar "y")) (EApp (EApp (EVar "f") (EVar "y")) (EVar "x")))) (EVar "k")) (EVar "w")) (EVar "acc")))) (EVar "a")) (EVar "b")) (EIf (EBinOp "<=" (EBinOp "*" (EApp (EVar "size") (EVar "a")) (ELit (LInt 16))) (EApp (EVar "size") (EVar "b"))) (EApp (EApp (EApp (EVar "foldWithKey") (ELam ((PVar "acc") (PVar "k") (PVar "v")) (EApp (EApp (EApp (EApp (EVar "setWith") (EVar "f")) (EVar "k")) (EVar "v")) (EVar "acc")))) (EVar "b")) (EVar "a")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "unionWithSplit") (EVar "f")) (EVar "a")) (EVar "b")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "setWith" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyFun (TyVar "v") (TyFun (TyVar "v") (TyEffect () (Some "e") (TyVar "v")))) (TyFun (TyVar "k") (TyFun (TyVar "v") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")))))))))
(DFunDef false "setWith" ((PVar "f") (PVar "k") (PVar "v") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PCon "Tip")) (EApp (EApp (EVar "singleton") (EVar "k")) (EVar "v"))) (clause ((PCon "Bin" (PVar "s") (PVar "k2") (PVar "v2") (PVar "l") (PVar "r"))) (EMatch (EApp (EApp (EVar "compare") (EVar "k")) (EVar "k2")) (arm (PCon "Lt") () (EApp (EApp (EApp (EApp (EVar "balanceL") (EVar "k2")) (EVar "v2")) (EApp (EVar "go") (EVar "l"))) (EVar "r"))) (arm (PCon "Gt") () (EApp (EApp (EApp (EApp (EVar "balanceR") (EVar "k2")) (EVar "v2")) (EVar "l")) (EApp (EVar "go") (EVar "r")))) (arm (PCon "Eq") () (EApp (EApp (EApp (EApp (EApp (EVar "Bin") (EVar "s")) (EVar "k")) (EApp (EApp (EVar "f") (EVar "v")) (EVar "v2"))) (EVar "l")) (EVar "r"))))))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "unionWithSplit" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyFun (TyVar "v") (TyFun (TyVar "v") (TyEffect () (Some "e") (TyVar "v")))) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))))))))
(DFunDef false "unionWithSplit" ((PVar "_f") (PCon "Tip") (PVar "b")) (EVar "b"))
(DFunDef false "unionWithSplit" ((PVar "_f") (PVar "a") (PCon "Tip")) (EVar "a"))
(DFunDef false "unionWithSplit" ((PVar "f") (PCon "Bin" PWild (PVar "k") (PVar "v") (PVar "l") (PVar "r")) (PVar "b")) (EBlock (DoLet false false (PTuple (PVar "bl") (PVar "found") (PVar "br")) (EApp (EApp (EVar "split") (EVar "k")) (EVar "b"))) (DoLet false false (PVar "l2") (EApp (EApp (EApp (EVar "unionWithSplit") (EVar "f")) (EVar "l")) (EVar "bl"))) (DoLet false false (PVar "v2") (EMatch (EVar "found") (arm (PCon "None") () (EVar "v")) (arm (PCon "Some" (PVar "w")) () (EApp (EApp (EVar "f") (EVar "v")) (EVar "w"))))) (DoLet false false (PVar "r2") (EApp (EApp (EApp (EVar "unionWithSplit") (EVar "f")) (EVar "r")) (EVar "br"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "link") (EVar "k")) (EVar "v2")) (EVar "l2")) (EVar "r2")))))
(DTypeSig true "difference" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "w")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))))))
(DFunDef false "difference" ((PCon "Tip") (PVar "_b")) (EVar "Tip"))
(DFunDef false "difference" ((PVar "a") (PCon "Tip")) (EVar "a"))
(DFunDef false "difference" ((PVar "a") (PCon "Bin" PWild (PVar "k") PWild (PVar "l") (PVar "r"))) (EBlock (DoLet false false (PTuple (PVar "al") (PVar "ar")) (EApp (EApp (EVar "splitAt") (EVar "k")) (EVar "a"))) (DoExpr (EApp (EApp (EVar "link2") (EApp (EApp (EVar "difference") (EVar "al")) (EVar "l"))) (EApp (EApp (EVar "difference") (EVar "ar")) (EVar "r"))))))
(DTypeSig true "intersectionWith" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyFun (TyVar "v") (TyFun (TyVar "w") (TyEffect () (Some "e") (TyVar "x")))) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "w")) (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "x"))))))))
(DFunDef false "intersectionWith" ((PVar "_f") (PCon "Tip") (PVar "_b")) (EVar "Tip"))
(DFunDef false "intersectionWith" ((PVar "_f") (PVar "_a") (PCon "Tip")) (EVar "Tip"))
(DFunDef false "intersectionWith" ((PVar "f") (PCon "Bin" PWild (PVar "k") (PVar "v") (PVar "l") (PVar "r")) (PVar "b")) (EBlock (DoLet false false (PTuple (PVar "bl") (PVar "found") (PVar "br")) (EApp (EApp (EVar "split") (EVar "k")) (EVar "b"))) (DoLet false false (PVar "l2") (EApp (EApp (EApp (EVar "intersectionWith") (EVar "f")) (EVar "l")) (EVar "bl"))) (DoExpr (EMatch (EVar "found") (arm (PCon "None") () (EApp (EApp (EVar "link2") (EVar "l2")) (EApp (EApp (EApp (EVar "intersectionWith") (EVar "f")) (EVar "r")) (EVar "br")))) (arm (PCon "Some" (PVar "w")) () (EBlock (DoLet false false (PVar "x") (EApp (EApp (EVar "f") (EVar "v")) (EVar "w"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "link") (EVar "k")) (EVar "x")) (EVar "l2")) (EApp (EApp (EApp (EVar "intersectionWith") (EVar "f")) (EVar "r")) (EVar "br"))))))))))
(DTypeSig true "intersection" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "w")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))))))
(DFunDef false "intersection" ((PVar "a") (PVar "b")) (EApp (EApp (EApp (EVar "intersectionWith") (ELam ((PVar "x") PWild) (EVar "x"))) (EVar "a")) (EVar "b")))
(DImpl true "Mappable" ((TyApp (TyCon "Map") (TyVar "k"))) () ((im "map" ((PVar "_f") (PCon "Tip")) (EVar "Tip")) (im "map" ((PVar "f") (PCon "Bin" (PVar "s") (PVar "k") (PVar "v") (PVar "l") (PVar "r"))) (EBlock (DoLet false false (PVar "l2") (EApp (EApp (EVar "map") (EVar "f")) (EVar "l"))) (DoLet false false (PVar "v2") (EApp (EVar "f") (EVar "v"))) (DoLet false false (PVar "r2") (EApp (EApp (EVar "map") (EVar "f")) (EVar "r"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "Bin") (EVar "s")) (EVar "k")) (EVar "v2")) (EVar "l2")) (EVar "r2")))))))
(DImpl true "Filterable" ((TyApp (TyCon "Map") (TyVar "k"))) () ((im "filterMap" ((PVar "_f") (PCon "Tip")) (EVar "Tip")) (im "filterMap" ((PVar "f") (PCon "Bin" PWild (PVar "k") (PVar "v") (PVar "l") (PVar "r"))) (EBlock (DoLet false false (PVar "l2") (EApp (EApp (EVar "filterMap") (EVar "f")) (EVar "l"))) (DoLet false false (PVar "kept") (EApp (EVar "f") (EVar "v"))) (DoLet false false (PVar "r2") (EApp (EApp (EVar "filterMap") (EVar "f")) (EVar "r"))) (DoExpr (EMatch (EVar "kept") (arm (PCon "Some" (PVar "w")) () (EApp (EApp (EApp (EApp (EVar "link") (EVar "k")) (EVar "w")) (EVar "l2")) (EVar "r2"))) (arm (PCon "None") () (EApp (EApp (EVar "link2") (EVar "l2")) (EVar "r2")))))))))
(DTypeSig false "foldUntilTree" (TyFun (TyFun (TyVar "b") (TyFun (TyVar "v") (TyEffect () (Some "e") (TyApp (TyCon "ControlFlow") (TyVar "b"))))) (TyFun (TyVar "b") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyEffect () (Some "e") (TyApp (TyCon "ControlFlow") (TyVar "b")))))))
(DFunDef false "foldUntilTree" ((PVar "f") (PVar "z0") (PVar "t0")) (ELetGroup ((lgb "go" (clause ((PVar "z") (PCon "Tip")) (EApp (EVar "Continue") (EVar "z"))) (clause ((PVar "z") (PCon "Bin" PWild PWild (PVar "v") (PVar "l") (PVar "r"))) (EMatch (EVar "l") (arm (PCon "Tip") () (EApp (EApp (EApp (EVar "visit") (EVar "z")) (EVar "v")) (EVar "r"))) (arm PWild () (EBlock (DoLet false false (PVar "left") (EApp (EApp (EVar "go") (EVar "z")) (EVar "l"))) (DoExpr (EMatch (EVar "left") (arm (PCon "Break" PWild) () (EVar "left")) (arm (PCon "Continue" (PVar "z'")) () (EApp (EApp (EApp (EVar "visit") (EVar "z'")) (EVar "v")) (EVar "r")))))))))) (lgb "visit" (clause ((PVar "z") (PVar "v") (PVar "r")) (EBlock (DoLet false false (PVar "step") (EApp (EApp (EVar "f") (EVar "z")) (EVar "v"))) (DoExpr (EMatch (EVar "step") (arm (PCon "Break" PWild) () (EVar "step")) (arm (PCon "Continue" (PVar "z'")) () (EMatch (EVar "r") (arm (PCon "Tip") () (EVar "step")) (arm PWild () (EApp (EApp (EVar "go") (EVar "z'")) (EVar "r"))))))))))) (EApp (EApp (EVar "go") (EVar "z0")) (EVar "t0"))))
(DImpl true "Foldable" ((TyApp (TyCon "Map") (TyVar "k"))) () ((im "fold" ((PVar "f") (PVar "z") (PVar "m")) (EApp (EApp (EApp (EVar "foldWithKey") (ELam ((PVar "acc") PWild (PVar "v")) (EApp (EApp (EVar "f") (EVar "acc")) (EVar "v")))) (EVar "z")) (EVar "m"))) (im "foldRight" ((PVar "f") (PVar "z") (PVar "m")) (EApp (EApp (EApp (EVar "foldRightWithKey") (ELam (PWild (PVar "v") (PVar "acc")) (EApp (EApp (EVar "f") (EVar "v")) (EVar "acc")))) (EVar "z")) (EVar "m"))) (im "foldUntil" ((PVar "f") (PVar "z") (PVar "m")) (EMatch (EApp (EApp (EApp (EVar "foldUntilTree") (EVar "f")) (EVar "z")) (EVar "m")) (arm (PCon "Continue" (PVar "r")) () (EVar "r")) (arm (PCon "Break" (PVar "r")) () (EVar "r")))) (im "toList" ((PVar "m")) (EApp (EVar "values") (EVar "m"))) (im "isEmpty" ((PCon "Tip")) (EVar "True")) (im "isEmpty" (PWild) (EVar "False")) (im "length" ((PVar "m")) (EApp (EVar "size") (EVar "m")))))
(DImpl true "Eq" ((TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))) ((req "Eq" ((TyVar "k"))) (req "Eq" ((TyVar "v")))) ((im "eq" ((PVar "a") (PVar "b")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "size") (EVar "a")) (EApp (EVar "size") (EVar "b"))) (EApp (EApp (EApp (EVar "walkEnums") (EVar "eqLeaf")) (EApp (EVar "enumAll") (EVar "a"))) (EApp (EVar "enumAll") (EVar "b")))))))
(DImpl true "Ord" ((TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))) ((req "Ord" ((TyVar "k"))) (req "Ord" ((TyVar "v")))) ((im "compare" ((PVar "a") (PVar "b")) (EApp (EApp (EApp (EVar "walkEnums") (EVar "compareLeaf")) (EApp (EVar "enumAll") (EVar "a"))) (EApp (EVar "enumAll") (EVar "b"))))))
(DImpl true "Hashable" ((TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))) ((req "Hashable" ((TyVar "k"))) (req "Hashable" ((TyVar "v")))) ((im "hash" ((PVar "m")) (EApp (EVar "hash") (EApp (EVar "entries") (EVar "m"))))))
(DImpl true "Debug" ((TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))) ((req "Debug" ((TyVar "k"))) (req "Debug" ((TyVar "v")))) ((im "debug" ((PVar "m")) (EBinOp "++" (EBinOp "++" (ELit (LString "fromList ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EApp (EVar "entries") (EVar "m"))))) (ELit (LString ""))))))
(DTypeSig false "displayMapEntries" (TyConstrained ((cstr "Display" (TyVar "k")) (cstr "Display" (TyVar "v"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "v"))) (TyCon "String"))))
(DFunDef false "displayMapEntries" ((PVar "es")) (EApp (EVar "stringConcat") (EApp (EApp (EVar "intersperse") (ELit (LString ", "))) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "k") (PVar "v"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString " => "))) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString ""))))) (EVar "es")))))
(DImpl true "Display" ((TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))) ((req "Display" ((TyVar "k"))) (req "Display" ((TyVar "v")))) ((im "display" ((PVar "m")) (EMatch (EApp (EVar "entries") (EVar "m")) (arm (PList) () (ELit (LString "Map {}"))) (arm (PVar "es") () (EBinOp "++" (EBinOp "++" (ELit (LString "Map { ")) (EApp (EVar "$core.display") (EApp (EVar "displayMapEntries") (EVar "es")))) (ELit (LString " }"))))))))
(DImpl true "Semigroup" ((TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))) ((req "Ord" ((TyVar "k")))) ((im "append" ((PVar "a") (PVar "b")) (EApp (EApp (EVar "union") (EVar "a")) (EVar "b")))))
(DImpl true "FromEntries" ((TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyTuple (TyVar "k") (TyVar "v"))) ((req "Ord" ((TyVar "k")))) ((im "fromEntries" ((PVar "es")) (EApp (EVar "fromList") (EVar "es")))))
(DImpl true "Monoid" ((TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))) ((req "Ord" ((TyVar "k")))) ((im "empty" () (EVar "Tip"))))
(DTypeSig true "countOn" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "k"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyCon "Int")))))))
(DFunDef false "countOn" ((PVar "key") (PVar "xs")) (EApp (EApp (EVar "map") (ELam ((PVar "cell")) (EUnOp "!" (EVar "cell")))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PVar "x")) (EApp (EApp (EVar "countKey") (EApp (EVar "key") (EVar "x"))) (EVar "m")))) (EVar "Tip")) (EVar "xs"))))
(DTypeSig false "countKey" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyVar "k") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyApp (TyCon "Ref") (TyCon "Int"))) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyApp (TyCon "Ref") (TyCon "Int")))))))
(DFunDef false "countKey" ((PVar "k") (PVar "cells")) (EMatch (EApp (EApp (EVar "get") (EVar "k")) (EVar "cells")) (arm (PCon "Some" (PVar "cell")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "cell")) (EBinOp "+" (EUnOp "!" (EVar "cell")) (ELit (LInt 1))))) (DoExpr (EVar "cells")))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "insert") (EVar "k")) (EApp (EVar "Ref") (ELit (LInt 1)))) (EVar "cells")))))
(DTypeSig false "collectAt" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyVar "k") (TyFun (TyVar "a") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyVar "a")))) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyVar "a")))))))))
(DFunDef false "collectAt" ((PVar "k") (PVar "x") (PVar "cells")) (EMatch (EApp (EApp (EVar "get") (EVar "k")) (EVar "cells")) (arm (PCon "Some" (PVar "cell")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "cell")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "cell"))))) (DoExpr (EVar "cells")))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "insert") (EVar "k")) (EApp (EVar "Ref") (EListLit (EVar "x")))) (EVar "cells")))))
(DTypeSig true "groupOn" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "k"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyApp (TyCon "List") (TyVar "a"))))))))
(DFunDef false "groupOn" ((PVar "key") (PVar "xs")) (EApp (EApp (EVar "map") (ELam ((PVar "cell")) (EApp (EVar "reverse") (EUnOp "!" (EVar "cell"))))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PVar "x")) (EApp (EApp (EApp (EVar "collectAt") (EApp (EVar "key") (EVar "x"))) (EVar "x")) (EVar "m")))) (EVar "Tip")) (EVar "xs"))))
(DTypeSig true "wellFormed" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyCon "Bool"))))
(DFunDef false "wellFormed" ((PCon "Tip")) (EVar "True"))
(DFunDef false "wellFormed" ((PCon "Bin" (PVar "s") (PVar "k") (PVar "_v") (PVar "l") (PVar "r"))) (EBlock (DoLet false false (PVar "sizeOk") (EBinOp "==" (EBinOp "+" (EBinOp "+" (EApp (EVar "size") (EVar "l")) (EApp (EVar "size") (EVar "r"))) (ELit (LInt 1))) (EVar "s"))) (DoLet false false (PVar "orderOk") (EBinOp "&&" (EApp (EApp (EVar "allKeys") (ELam ((PVar "lk")) (EApp (EApp (EVar "lt") (EVar "lk")) (EVar "k")))) (EVar "l")) (EApp (EApp (EVar "allKeys") (ELam ((PVar "gk")) (EApp (EApp (EVar "gt") (EVar "gk")) (EVar "k")))) (EVar "r")))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EVar "sizeOk") (EApp (EApp (EVar "balancedAt") (EVar "l")) (EVar "r"))) (EVar "orderOk")) (EApp (EVar "wellFormed") (EVar "l"))) (EApp (EVar "wellFormed") (EVar "r"))))))
(DTypeSig false "allKeys" (TyFun (TyFun (TyVar "k") (TyCon "Bool")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyCon "Bool"))))
(DFunDef false "allKeys" ((PVar "_p") (PCon "Tip")) (EVar "True"))
(DFunDef false "allKeys" ((PVar "p") (PCon "Bin" PWild (PVar "k") PWild (PVar "l") (PVar "r"))) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "p") (EVar "k")) (EApp (EApp (EVar "allKeys") (EVar "p")) (EVar "l"))) (EApp (EApp (EVar "allKeys") (EVar "p")) (EVar "r"))))
(DTypeSig false "balancedAt" (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyCon "Bool"))))
(DFunDef false "balancedAt" ((PVar "l") (PVar "r")) (EBlock (DoLet false false (PVar "sl") (EApp (EVar "size") (EVar "l"))) (DoLet false false (PVar "sr") (EApp (EVar "size") (EVar "r"))) (DoExpr (EIf (EBinOp "<=" (EBinOp "+" (EVar "sl") (EVar "sr")) (ELit (LInt 1))) (EVar "True") (EBinOp "&&" (EBinOp "<=" (EVar "sl") (EBinOp "*" (ELit (LInt 3)) (EVar "sr"))) (EBinOp "<=" (EVar "sr") (EBinOp "*" (ELit (LInt 3)) (EVar "sl"))))))))
(DTypeSig false "enumAll" (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Enum") (TyVar "k")) (TyVar "v"))))
(DFunDef false "enumAll" ((PVar "m")) (EApp (EApp (EVar "consEnum") (EVar "m")) (EVar "End")))
(DData Private "Walk" ("k" "v" "r") ((variant "Decided" (ConPos (TyVar "r"))) (variant "Resume" (ConPos (TyApp (TyApp (TyCon "Enum") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Enum") (TyVar "k")) (TyVar "v"))))) ())
(DTypeSig false "walkEnums" (TyFun (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "Enum") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Enum") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyApp (TyCon "Walk") (TyVar "k")) (TyVar "v")) (TyVar "r"))))) (TyFun (TyApp (TyApp (TyCon "Enum") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Enum") (TyVar "k")) (TyVar "v")) (TyVar "r")))))
(DFunDef false "walkEnums" ((PVar "leaf") (PVar "x0") (PVar "y0")) (ELetGroup ((lgb "more" (clause ((PVar "size") (PVar "x") (PVar "y")) (EMatch (EApp (EApp (EApp (EApp (EVar "walkChunk") (EVar "leaf")) (EVar "size")) (EVar "x")) (EVar "y")) (arm (PCon "Decided" (PVar "result")) () (EVar "result")) (arm (PCon "Resume" (PVar "x1") (PVar "y1")) () (EApp (EApp (EApp (EVar "more") (EApp (EVar "walkNextSize") (EVar "size"))) (EVar "x1")) (EVar "y1"))))))) (EApp (EApp (EApp (EVar "more") (ELit (LInt 16))) (EVar "x0")) (EVar "y0"))))
(DTypeSig false "walkNextSize" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "walkNextSize" ((PVar "size")) (EIf (EBinOp "<" (EVar "size") (ELit (LInt 1073741824))) (EBinOp "*" (EVar "size") (ELit (LInt 2))) (EVar "size")))
(DTypeSig false "walkChunk" (TyFun (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "Enum") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Enum") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyApp (TyCon "Walk") (TyVar "k")) (TyVar "v")) (TyVar "r"))))) (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "Enum") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Enum") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyApp (TyCon "Walk") (TyVar "k")) (TyVar "v")) (TyVar "r")))))))
(DFunDef false "walkChunk" ((PVar "leaf") (PVar "size") (PVar "x") (PVar "y")) (EIf (EBinOp "<=" (EVar "size") (ELit (LInt 16))) (EApp (EApp (EApp (EVar "leaf") (EVar "size")) (EVar "x")) (EVar "y")) (EBlock (DoLet false false (PVar "left") (EBinOp "/" (EVar "size") (ELit (LInt 2)))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "walkChunk") (EVar "leaf")) (EVar "left")) (EVar "x")) (EVar "y")) (arm (PCon "Resume" (PVar "x1") (PVar "y1")) () (EApp (EApp (EApp (EApp (EVar "walkChunk") (EVar "leaf")) (EBinOp "-" (EVar "size") (EVar "left"))) (EVar "x1")) (EVar "y1"))) (arm (PVar "done") () (EVar "done")))))))
(DTypeSig false "eqLeaf" (TyConstrained ((cstr "Eq" (TyVar "k")) (cstr "Eq" (TyVar "v"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "Enum") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Enum") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyApp (TyCon "Walk") (TyVar "k")) (TyVar "v")) (TyCon "Bool")))))))
(DFunDef false "eqLeaf" ((PLit (LInt 0)) (PVar "x") (PVar "y")) (EApp (EApp (EVar "Resume") (EVar "x")) (EVar "y")))
(DFunDef false "eqLeaf" (PWild (PCon "End") (PCon "End")) (EApp (EVar "Decided") (EVar "True")))
(DFunDef false "eqLeaf" ((PVar "count") (PCon "More" (PVar "k1") (PVar "v1") (PVar "r1") (PVar "e1")) (PCon "More" (PVar "k2") (PVar "v2") (PVar "r2") (PVar "e2"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "k1") (EVar "k2")) (EBinOp "==" (EVar "v1") (EVar "v2"))) (EApp (EApp (EApp (EVar "eqLeaf") (EBinOp "-" (EVar "count") (ELit (LInt 1)))) (EApp (EApp (EVar "consEnum") (EVar "r1")) (EVar "e1"))) (EApp (EApp (EVar "consEnum") (EVar "r2")) (EVar "e2"))) (EApp (EVar "Decided") (EVar "False"))))
(DFunDef false "eqLeaf" (PWild PWild PWild) (EApp (EVar "Decided") (EVar "False")))
(DTypeSig false "compareLeaf" (TyConstrained ((cstr "Ord" (TyVar "k")) (cstr "Ord" (TyVar "v"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "Enum") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Enum") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyApp (TyCon "Walk") (TyVar "k")) (TyVar "v")) (TyCon "Ordering")))))))
(DFunDef false "compareLeaf" ((PLit (LInt 0)) (PVar "x") (PVar "y")) (EApp (EApp (EVar "Resume") (EVar "x")) (EVar "y")))
(DFunDef false "compareLeaf" (PWild (PCon "End") (PCon "End")) (EApp (EVar "Decided") (EVar "Eq")))
(DFunDef false "compareLeaf" (PWild (PCon "End") PWild) (EApp (EVar "Decided") (EVar "Lt")))
(DFunDef false "compareLeaf" (PWild PWild (PCon "End")) (EApp (EVar "Decided") (EVar "Gt")))
(DFunDef false "compareLeaf" ((PVar "count") (PCon "More" (PVar "k1") (PVar "v1") (PVar "r1") (PVar "e1")) (PCon "More" (PVar "k2") (PVar "v2") (PVar "r2") (PVar "e2"))) (EMatch (EApp (EApp (EVar "compare") (EVar "k1")) (EVar "k2")) (arm (PCon "Eq") () (EMatch (EApp (EApp (EVar "compare") (EVar "v1")) (EVar "v2")) (arm (PCon "Eq") () (EApp (EApp (EApp (EVar "compareLeaf") (EBinOp "-" (EVar "count") (ELit (LInt 1)))) (EApp (EApp (EVar "consEnum") (EVar "r1")) (EVar "e1"))) (EApp (EApp (EVar "consEnum") (EVar "r2")) (EVar "e2")))) (arm (PVar "other") () (EApp (EVar "Decided") (EVar "other"))))) (arm (PVar "other") () (EApp (EVar "Decided") (EVar "other")))))
(DProp false "fromList builds a well-formed tree" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EApp (EVar "wellFormed") (EApp (EVar "fromList") (EVar "xs"))))
(DProp false "keys come out strictly ascending" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EApp (EApp (EVar "isSortedBy") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "<" (EVar "$sec$a") (EVar "$sec$b")))) (EApp (EVar "keys") (EApp (EVar "fromList") (EVar "xs")))))
(DProp false "insert then lookup returns the inserted value" ((pp "k" (TyCon "Int")) (pp "v" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EApp (EApp (EVar "eq") (EApp (EApp (EVar "get") (EVar "k")) (EApp (EApp (EApp (EVar "insert") (EVar "k")) (EVar "v")) (EApp (EVar "fromList") (EVar "xs"))))) (EApp (EVar "Some") (EVar "v"))))
(DProp false "insert preserves well-formedness" ((pp "k" (TyCon "Int")) (pp "v" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EApp (EVar "wellFormed") (EApp (EApp (EApp (EVar "insert") (EVar "k")) (EVar "v")) (EApp (EVar "fromList") (EVar "xs")))))
(DProp false "delete removes the key and preserves well-formedness" ((pp "k" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "m") (EApp (EApp (EVar "delete") (EVar "k")) (EApp (EVar "fromList") (EVar "xs")))) (DoExpr (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "has") (EVar "k")) (EVar "m"))) (EApp (EVar "wellFormed") (EVar "m"))))))
(DProp false "union preserves well-formedness" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))) (pp "ys" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EApp (EVar "wellFormed") (EApp (EApp (EVar "union") (EApp (EVar "fromList") (EVar "xs"))) (EApp (EVar "fromList") (EVar "ys")))))
(DProp false "union is left-biased on shared keys" ((pp "k" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "l") (EApp (EApp (EApp (EVar "insert") (EVar "k")) (ELit (LInt 1))) (EApp (EVar "fromList") (EVar "xs")))) (DoLet false false (PVar "r") (EApp (EApp (EApp (EVar "insert") (EVar "k")) (ELit (LInt 2))) (EApp (EVar "fromList") (EVar "xs")))) (DoExpr (EApp (EApp (EVar "eq") (EApp (EApp (EVar "get") (EVar "k")) (EApp (EApp (EVar "union") (EVar "l")) (EVar "r")))) (EApp (EVar "Some") (ELit (LInt 1)))))))
(DTypeSig false "naiveUnion" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))))))
(DFunDef false "naiveUnion" ((PVar "a") (PVar "b")) (EApp (EApp (EApp (EVar "foldRightWithKey") (ELam ((PVar "k") (PVar "v") (PVar "acc")) (EApp (EApp (EApp (EVar "insert") (EVar "k")) (EVar "v")) (EVar "acc")))) (EVar "b")) (EVar "a")))
(DTypeSig false "naiveUnionWith" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyFun (TyVar "v") (TyFun (TyVar "v") (TyVar "v"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")))))))
(DFunDef false "naiveUnionWith" ((PVar "f") (PVar "a") (PVar "b")) (EApp (EApp (EApp (EVar "foldRightWithKey") (ELam ((PVar "k") (PVar "v") (PVar "acc")) (EApp (EApp (EApp (EApp (EVar "insertWith") (EVar "f")) (EVar "k")) (EVar "v")) (EVar "acc")))) (EVar "b")) (EVar "a")))
(DTypeSig false "naiveDifference" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "w")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))))))
(DFunDef false "naiveDifference" ((PVar "a") (PVar "b")) (EApp (EApp (EApp (EVar "foldRightWithKey") (ELam ((PVar "k") PWild (PVar "acc")) (EApp (EApp (EVar "delete") (EVar "k")) (EVar "acc")))) (EVar "a")) (EVar "b")))
(DTypeSig false "naiveIntersectionWith" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyFun (TyVar "v") (TyFun (TyVar "w") (TyVar "x"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "w")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "x")))))))
(DFunDef false "naiveIntersectionWith" ((PVar "f") (PVar "a") (PVar "b")) (EApp (EApp (EApp (EVar "foldRightWithKey") (EApp (EApp (EVar "naiveIntersectStep") (EVar "f")) (EVar "b"))) (EVar "Tip")) (EVar "a")))
(DTypeSig false "naiveIntersectStep" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyFun (TyVar "v") (TyFun (TyVar "w") (TyVar "x"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "w")) (TyFun (TyVar "k") (TyFun (TyVar "v") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "x")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "x")))))))))
(DFunDef false "naiveIntersectStep" ((PVar "f") (PVar "b") (PVar "k") (PVar "v") (PVar "acc")) (EMatch (EApp (EApp (EVar "get") (EVar "k")) (EVar "b")) (arm (PCon "None") () (EVar "acc")) (arm (PCon "Some" (PVar "w")) () (EApp (EApp (EApp (EVar "insert") (EVar "k")) (EApp (EApp (EVar "f") (EVar "v")) (EVar "w"))) (EVar "acc")))))
(DTypeSig false "naiveFilterWithKey" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyFun (TyVar "k") (TyFun (TyVar "v") (TyCon "Bool"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))))))
(DFunDef false "naiveFilterWithKey" ((PVar "p") (PVar "m")) (EApp (EApp (EApp (EVar "foldRightWithKey") (EApp (EVar "naiveFilterStep") (EVar "p"))) (EVar "Tip")) (EVar "m")))
(DTypeSig false "naiveFilterStep" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyFun (TyVar "k") (TyFun (TyVar "v") (TyCon "Bool"))) (TyFun (TyVar "k") (TyFun (TyVar "v") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))))))))
(DFunDef false "naiveFilterStep" ((PVar "p") (PVar "k") (PVar "v") (PVar "acc")) (EIf (EApp (EApp (EVar "p") (EVar "k")) (EVar "v")) (EApp (EApp (EApp (EVar "insert") (EVar "k")) (EVar "v")) (EVar "acc")) (EVar "acc")))
(DTypeSig false "setOld" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyVar "k") (TyFun (TyVar "v") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")))))))
(DFunDef false "setOld" ((PVar "k") (PVar "v") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PCon "Tip")) (EApp (EApp (EVar "singleton") (EVar "k")) (EVar "v"))) (clause ((PCon "Bin" (PVar "s") (PVar "k2") (PVar "v2") (PVar "l") (PVar "r"))) (EMatch (EApp (EApp (EVar "compare") (EVar "k")) (EVar "k2")) (arm (PCon "Lt") () (EApp (EApp (EApp (EApp (EVar "balance") (EVar "k2")) (EVar "v2")) (EApp (EVar "go") (EVar "l"))) (EVar "r"))) (arm (PCon "Gt") () (EApp (EApp (EApp (EApp (EVar "balance") (EVar "k2")) (EVar "v2")) (EVar "l")) (EApp (EVar "go") (EVar "r")))) (arm (PCon "Eq") () (EApp (EApp (EApp (EApp (EApp (EVar "Bin") (EVar "s")) (EVar "k")) (EVar "v")) (EVar "l")) (EVar "r"))))))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "insertWithOld" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyFun (TyVar "v") (TyFun (TyVar "v") (TyVar "v"))) (TyFun (TyVar "k") (TyFun (TyVar "v") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))))))))
(DFunDef false "insertWithOld" ((PVar "f") (PVar "k") (PVar "v") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PCon "Tip")) (EApp (EApp (EVar "singleton") (EVar "k")) (EVar "v"))) (clause ((PCon "Bin" (PVar "s") (PVar "k2") (PVar "v2") (PVar "l") (PVar "r"))) (EMatch (EApp (EApp (EVar "compare") (EVar "k")) (EVar "k2")) (arm (PCon "Lt") () (EApp (EApp (EApp (EApp (EVar "balance") (EVar "k2")) (EVar "v2")) (EApp (EVar "go") (EVar "l"))) (EVar "r"))) (arm (PCon "Gt") () (EApp (EApp (EApp (EApp (EVar "balance") (EVar "k2")) (EVar "v2")) (EVar "l")) (EApp (EVar "go") (EVar "r")))) (arm (PCon "Eq") () (EApp (EApp (EApp (EApp (EApp (EVar "Bin") (EVar "s")) (EVar "k2")) (EApp (EApp (EVar "f") (EVar "v")) (EVar "v2"))) (EVar "l")) (EVar "r"))))))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "deleteOld" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyVar "k") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))))))
(DFunDef false "deleteOld" ((PVar "_k") (PCon "Tip")) (EVar "Tip"))
(DFunDef false "deleteOld" ((PVar "k") (PCon "Bin" PWild (PVar "k2") (PVar "v2") (PVar "l") (PVar "r"))) (EMatch (EApp (EApp (EVar "compare") (EVar "k")) (EVar "k2")) (arm (PCon "Lt") () (EApp (EApp (EApp (EApp (EVar "balance") (EVar "k2")) (EVar "v2")) (EApp (EApp (EVar "deleteOld") (EVar "k")) (EVar "l"))) (EVar "r"))) (arm (PCon "Gt") () (EApp (EApp (EApp (EApp (EVar "balance") (EVar "k2")) (EVar "v2")) (EVar "l")) (EApp (EApp (EVar "deleteOld") (EVar "k")) (EVar "r")))) (arm (PCon "Eq") () (EApp (EApp (EVar "glueOld") (EVar "l")) (EVar "r")))))
(DTypeSig false "insertMinOld" (TyFun (TyVar "k") (TyFun (TyVar "v") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))))))
(DFunDef false "insertMinOld" ((PVar "k") (PVar "v") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PCon "Tip")) (EApp (EApp (EVar "singleton") (EVar "k")) (EVar "v"))) (clause ((PCon "Bin" PWild (PVar "k2") (PVar "v2") (PVar "l") (PVar "r"))) (EApp (EApp (EApp (EApp (EVar "balance") (EVar "k2")) (EVar "v2")) (EApp (EVar "go") (EVar "l"))) (EVar "r"))))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "insertMaxOld" (TyFun (TyVar "k") (TyFun (TyVar "v") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))))))
(DFunDef false "insertMaxOld" ((PVar "k") (PVar "v") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PCon "Tip")) (EApp (EApp (EVar "singleton") (EVar "k")) (EVar "v"))) (clause ((PCon "Bin" PWild (PVar "k2") (PVar "v2") (PVar "l") (PVar "r"))) (EApp (EApp (EApp (EApp (EVar "balance") (EVar "k2")) (EVar "v2")) (EVar "l")) (EApp (EVar "go") (EVar "r")))))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "glueOld" (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")))))
(DFunDef false "glueOld" ((PCon "Tip") (PVar "r")) (EVar "r"))
(DFunDef false "glueOld" ((PVar "l") (PCon "Tip")) (EVar "l"))
(DFunDef false "glueOld" ((PVar "l") (PVar "r")) (EIf (EBinOp ">" (EApp (EVar "size") (EVar "l")) (EApp (EVar "size") (EVar "r"))) (EApp (EApp (EVar "glueMaxOld") (EVar "l")) (EVar "r")) (EIf (EVar "otherwise") (EApp (EApp (EVar "glueMinOld") (EVar "l")) (EVar "r")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "glueMaxOld" (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")))))
(DFunDef false "glueMaxOld" ((PVar "l") (PVar "r")) (EMatch (EApp (EVar "maxViewOld") (EVar "l")) (arm (PCon "None") () (EVar "r")) (arm (PCon "Some" (PTuple (PVar "k") (PVar "v") (PVar "l'"))) () (EApp (EApp (EApp (EApp (EVar "balance") (EVar "k")) (EVar "v")) (EVar "l'")) (EVar "r")))))
(DTypeSig false "glueMinOld" (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")))))
(DFunDef false "glueMinOld" ((PVar "l") (PVar "r")) (EMatch (EApp (EVar "minViewOld") (EVar "r")) (arm (PCon "None") () (EVar "l")) (arm (PCon "Some" (PTuple (PVar "k") (PVar "v") (PVar "r'"))) () (EApp (EApp (EApp (EApp (EVar "balance") (EVar "k")) (EVar "v")) (EVar "l")) (EVar "r'")))))
(DTypeSig false "minViewOld" (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyCon "Option") (TyTuple (TyVar "k") (TyVar "v") (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))))))
(DFunDef false "minViewOld" ((PCon "Tip")) (EVar "None"))
(DFunDef false "minViewOld" ((PCon "Bin" PWild (PVar "k") (PVar "v") (PVar "l") (PVar "r"))) (EMatch (EApp (EVar "minViewOld") (EVar "l")) (arm (PCon "None") () (EApp (EVar "Some") (ETuple (EVar "k") (EVar "v") (EVar "r")))) (arm (PCon "Some" (PTuple (PVar "km") (PVar "vm") (PVar "l'"))) () (EApp (EVar "Some") (ETuple (EVar "km") (EVar "vm") (EApp (EApp (EApp (EApp (EVar "balance") (EVar "k")) (EVar "v")) (EVar "l'")) (EVar "r")))))))
(DTypeSig false "maxViewOld" (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyCon "Option") (TyTuple (TyVar "k") (TyVar "v") (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))))))
(DFunDef false "maxViewOld" ((PCon "Tip")) (EVar "None"))
(DFunDef false "maxViewOld" ((PCon "Bin" PWild (PVar "k") (PVar "v") (PVar "l") (PVar "r"))) (EMatch (EApp (EVar "maxViewOld") (EVar "r")) (arm (PCon "None") () (EApp (EVar "Some") (ETuple (EVar "k") (EVar "v") (EVar "l")))) (arm (PCon "Some" (PTuple (PVar "km") (PVar "vm") (PVar "r'"))) () (EApp (EVar "Some") (ETuple (EVar "km") (EVar "vm") (EApp (EApp (EApp (EApp (EVar "balance") (EVar "k")) (EVar "v")) (EVar "l")) (EVar "r'")))))))
(DTypeSig false "getMinOld" (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyCon "Option") (TyTuple (TyVar "k") (TyVar "v")))))
(DFunDef false "getMinOld" ((PVar "m")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "k") (PVar "v") PWild)) (ETuple (EVar "k") (EVar "v")))) (EApp (EVar "minViewOld") (EVar "m"))))
(DTypeSig false "getMaxOld" (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyCon "Option") (TyTuple (TyVar "k") (TyVar "v")))))
(DFunDef false "getMaxOld" ((PVar "m")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "k") (PVar "v") PWild)) (ETuple (EVar "k") (EVar "v")))) (EApp (EVar "maxViewOld") (EVar "m"))))
(DTypeSig false "deleteMinOld" (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))))
(DFunDef false "deleteMinOld" ((PVar "m")) (EMatch (EApp (EVar "minViewOld") (EVar "m")) (arm (PCon "None") () (EVar "Tip")) (arm (PCon "Some" (PTuple PWild PWild (PVar "m'"))) () (EVar "m'"))))
(DTypeSig false "deleteMaxOld" (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))))
(DFunDef false "deleteMaxOld" ((PVar "m")) (EMatch (EApp (EVar "maxViewOld") (EVar "m")) (arm (PCon "None") () (EVar "Tip")) (arm (PCon "Some" (PTuple PWild PWild (PVar "m'"))) () (EVar "m'"))))
(DTypeSig false "sameShape" (TyConstrained ((cstr "Eq" (TyVar "k")) (cstr "Eq" (TyVar "v"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyCon "Bool")))))
(DFunDef false "sameShape" ((PCon "Tip") (PCon "Tip")) (EVar "True"))
(DFunDef false "sameShape" ((PCon "Bin" (PVar "s1") (PVar "k1") (PVar "v1") (PVar "l1") (PVar "r1")) (PCon "Bin" (PVar "s2") (PVar "k2") (PVar "v2") (PVar "l2") (PVar "r2"))) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "s1") (EVar "s2")) (EApp (EApp (EVar "eq") (EVar "k1")) (EVar "k2"))) (EApp (EApp (EVar "eq") (EVar "v1")) (EVar "v2"))) (EApp (EApp (EVar "sameShape") (EVar "l1")) (EVar "l2"))) (EApp (EApp (EVar "sameShape") (EVar "r1")) (EVar "r2"))))
(DFunDef false "sameShape" (PWild PWild) (EVar "False"))
(DTypeSig false "foldInserts" (TyFun (TyFun (TyVar "k") (TyFun (TyVar "v") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))))) (TyFun (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "v"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))))))
(DFunDef false "foldInserts" ((PVar "_step") (PList) (PVar "m")) (EVar "m"))
(DFunDef false "foldInserts" ((PVar "step") (PCons (PTuple (PVar "k") (PVar "v")) (PVar "rest")) (PVar "m")) (EApp (EApp (EApp (EVar "foldInserts") (EVar "step")) (EVar "rest")) (EApp (EApp (EApp (EVar "step") (EVar "k")) (EVar "v")) (EVar "m"))))
(DTypeSig false "foldDeletes" (TyFun (TyFun (TyVar "k") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")))) (TyFun (TyApp (TyCon "List") (TyVar "k")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))))))
(DFunDef false "foldDeletes" ((PVar "_step") (PList) (PVar "m")) (EVar "m"))
(DFunDef false "foldDeletes" ((PVar "step") (PCons (PVar "k") (PVar "rest")) (PVar "m")) (EApp (EApp (EApp (EVar "foldDeletes") (EVar "step")) (EVar "rest")) (EApp (EApp (EVar "step") (EVar "k")) (EVar "m"))))
(DTypeSig false "modKeys" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "modKeys" ((PList)) (EListLit))
(DFunDef false "modKeys" ((PCons (PTuple (PVar "k") (PVar "v")) (PVar "rest"))) (EBinOp "::" (ETuple (EBinOp "%" (EVar "k") (ELit (LInt 8))) (EVar "v")) (EApp (EVar "modKeys") (EVar "rest"))))
(DTypeSig false "fstKeys" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "fstKeys" ((PList)) (EListLit))
(DFunDef false "fstKeys" ((PCons (PTuple (PVar "k") PWild) (PVar "rest"))) (EBinOp "::" (EVar "k") (EApp (EVar "fstKeys") (EVar "rest"))))
(DProp false "insert builds the same tree shape as the balance-only body" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "got") (EApp (EApp (EApp (EVar "foldInserts") (EVar "insert")) (EVar "xs")) (EVar "Tip"))) (DoExpr (EBinOp "&&" (EApp (EApp (EVar "sameShape") (EVar "got")) (EApp (EApp (EApp (EVar "foldInserts") (EVar "setOld")) (EVar "xs")) (EVar "Tip"))) (EApp (EVar "wellFormed") (EVar "got"))))))
(DProp false "insert on duplicate keys builds the same tree shape as the balance-only body" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "ys") (EApp (EVar "modKeys") (EVar "xs"))) (DoLet false false (PVar "got") (EApp (EApp (EApp (EVar "foldInserts") (EVar "insert")) (EVar "ys")) (EVar "Tip"))) (DoExpr (EBinOp "&&" (EApp (EApp (EVar "sameShape") (EVar "got")) (EApp (EApp (EApp (EVar "foldInserts") (EVar "setOld")) (EVar "ys")) (EVar "Tip"))) (EApp (EVar "wellFormed") (EVar "got"))))))
(DProp false "insertWith builds the same tree shape as the balance-only body" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "ys") (EApp (EVar "modKeys") (EVar "xs"))) (DoLet false false (PVar "got") (EApp (EApp (EApp (EVar "foldInserts") (ELam ((PVar "k") (PVar "v") (PVar "m")) (EApp (EApp (EApp (EApp (EVar "insertWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))) (EVar "k")) (EVar "v")) (EVar "m")))) (EVar "ys")) (EVar "Tip"))) (DoExpr (EBinOp "&&" (EApp (EApp (EVar "sameShape") (EVar "got")) (EApp (EApp (EApp (EVar "foldInserts") (ELam ((PVar "k") (PVar "v") (PVar "m")) (EApp (EApp (EApp (EApp (EVar "insertWithOld") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))) (EVar "k")) (EVar "v")) (EVar "m")))) (EVar "ys")) (EVar "Tip"))) (EApp (EVar "wellFormed") (EVar "got"))))))
(DProp false "insertMin and insertMax match the balance-only body shape" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "got") (EApp (EApp (EApp (EVar "foldInserts") (ELam ((PVar "k") (PVar "v") (PVar "m")) (EApp (EApp (EApp (EVar "insertMin") (EVar "k")) (EVar "v")) (EVar "m")))) (EVar "xs")) (EVar "Tip"))) (DoLet false false (PVar "gotMax") (EApp (EApp (EApp (EVar "foldInserts") (ELam ((PVar "k") (PVar "v") (PVar "m")) (EApp (EApp (EApp (EVar "insertMax") (EVar "k")) (EVar "v")) (EVar "m")))) (EVar "xs")) (EVar "Tip"))) (DoExpr (EBinOp "&&" (EApp (EApp (EVar "sameShape") (EVar "got")) (EApp (EApp (EApp (EVar "foldInserts") (ELam ((PVar "k") (PVar "v") (PVar "m")) (EApp (EApp (EApp (EVar "insertMinOld") (EVar "k")) (EVar "v")) (EVar "m")))) (EVar "xs")) (EVar "Tip"))) (EApp (EApp (EVar "sameShape") (EVar "gotMax")) (EApp (EApp (EApp (EVar "foldInserts") (ELam ((PVar "k") (PVar "v") (PVar "m")) (EApp (EApp (EApp (EVar "insertMaxOld") (EVar "k")) (EVar "v")) (EVar "m")))) (EVar "xs")) (EVar "Tip")))))))
(DProp false "delete matches the balance-only body shape" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))) (pp "ks" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "ys") (EApp (EVar "modKeys") (EVar "xs"))) (DoLet false false (PVar "base") (EApp (EApp (EApp (EVar "foldInserts") (EVar "insert")) (EVar "ys")) (EVar "Tip"))) (DoLet false false (PVar "got") (EApp (EApp (EApp (EVar "foldDeletes") (EVar "delete")) (EVar "ks")) (EApp (EApp (EApp (EVar "foldDeletes") (EVar "delete")) (EApp (EVar "fstKeys") (EVar "ys"))) (EVar "base")))) (DoExpr (EBinOp "&&" (EApp (EApp (EVar "sameShape") (EVar "got")) (EApp (EApp (EApp (EVar "foldDeletes") (EVar "deleteOld")) (EVar "ks")) (EApp (EApp (EApp (EVar "foldDeletes") (EVar "deleteOld")) (EApp (EVar "fstKeys") (EVar "ys"))) (EVar "base")))) (EApp (EVar "wellFormed") (EVar "got"))))))
(DTypeSig false "minChainOk" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Int")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Int")) (TyCon "Bool"))))
(DFunDef false "minChainOk" ((PVar "got") (PVar "old")) (EIf (EApp (EVar "isEmpty") (EVar "old")) (EApp (EVar "isEmpty") (EVar "got")) (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "sameShape") (EVar "got")) (EVar "old")) (EApp (EVar "wellFormed") (EVar "got"))) (EApp (EApp (EVar "minChainOk") (EApp (EVar "deleteMin") (EVar "got"))) (EApp (EVar "deleteMinOld") (EVar "old"))))))
(DTypeSig false "maxChainOk" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Int")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Int")) (TyCon "Bool"))))
(DFunDef false "maxChainOk" ((PVar "got") (PVar "old")) (EIf (EApp (EVar "isEmpty") (EVar "old")) (EApp (EVar "isEmpty") (EVar "got")) (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "sameShape") (EVar "got")) (EVar "old")) (EApp (EVar "wellFormed") (EVar "got"))) (EApp (EApp (EVar "maxChainOk") (EApp (EVar "deleteMax") (EVar "got"))) (EApp (EVar "deleteMaxOld") (EVar "old"))))))
(DTypeSig false "glueAgrees" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Int")) (TyCon "Bool")))
(DFunDef false "glueAgrees" ((PCon "Tip")) (EVar "True"))
(DFunDef false "glueAgrees" ((PCon "Bin" PWild PWild PWild (PVar "l") (PVar "r"))) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "sameShape") (EApp (EApp (EVar "glue") (EVar "l")) (EVar "r"))) (EApp (EApp (EVar "glueOld") (EVar "l")) (EVar "r"))) (EApp (EVar "wellFormed") (EApp (EApp (EVar "glue") (EVar "l")) (EVar "r")))) (EApp (EVar "glueAgrees") (EVar "l"))) (EApp (EVar "glueAgrees") (EVar "r"))))
(DTypeSig false "minViewAgrees" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Int")) (TyCon "Bool")))
(DFunDef false "minViewAgrees" ((PVar "m")) (EMatch (EApp (EVar "minView") (EVar "m")) (arm (PCon "None") () (EApp (EVar "isEmpty") (EVar "m"))) (arm (PCon "Some" (PTuple (PVar "k") (PVar "v") (PVar "rest"))) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "eq") (EApp (EVar "getMinOld") (EVar "m"))) (EApp (EVar "Some") (ETuple (EVar "k") (EVar "v")))) (EApp (EApp (EVar "sameShape") (EVar "rest")) (EApp (EVar "deleteMinOld") (EVar "m")))) (EApp (EVar "wellFormed") (EVar "rest"))))))
(DTypeSig false "maxViewAgrees" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Int")) (TyCon "Bool")))
(DFunDef false "maxViewAgrees" ((PVar "m")) (EMatch (EApp (EVar "maxView") (EVar "m")) (arm (PCon "None") () (EApp (EVar "isEmpty") (EVar "m"))) (arm (PCon "Some" (PTuple (PVar "k") (PVar "v") (PVar "rest"))) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "eq") (EApp (EVar "getMaxOld") (EVar "m"))) (EApp (EVar "Some") (ETuple (EVar "k") (EVar "v")))) (EApp (EApp (EVar "sameShape") (EVar "rest")) (EApp (EVar "deleteMaxOld") (EVar "m")))) (EApp (EVar "wellFormed") (EVar "rest"))))))
(DProp false "deleteMin matches the balance-only body shape at every step" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "m") (EApp (EApp (EApp (EVar "foldInserts") (EVar "insert")) (EVar "xs")) (EVar "Tip"))) (DoExpr (EApp (EApp (EVar "minChainOk") (EVar "m")) (EVar "m")))))
(DProp false "deleteMax matches the balance-only body shape at every step" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "m") (EApp (EApp (EApp (EVar "foldInserts") (EVar "insert")) (EVar "xs")) (EVar "Tip"))) (DoExpr (EApp (EApp (EVar "maxChainOk") (EVar "m")) (EVar "m")))))
(DProp false "getMin, getMax, minView and maxView agree with the balance-only bodies" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "m") (EApp (EApp (EApp (EVar "foldInserts") (EVar "insert")) (EVar "xs")) (EVar "Tip"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "eq") (EApp (EVar "getMin") (EVar "m"))) (EApp (EVar "getMinOld") (EVar "m"))) (EApp (EApp (EVar "eq") (EApp (EVar "getMax") (EVar "m"))) (EApp (EVar "getMaxOld") (EVar "m")))) (EApp (EVar "minViewAgrees") (EVar "m"))) (EApp (EVar "maxViewAgrees") (EVar "m"))))))
(DProp false "glue matches the balance-only body shape at every node" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBinOp "&&" (EApp (EVar "glueAgrees") (EApp (EApp (EApp (EVar "foldInserts") (EVar "insert")) (EVar "xs")) (EVar "Tip"))) (EApp (EVar "glueAgrees") (EApp (EVar "fromList") (EVar "xs")))))
(DProp false "glue on duplicate-heavy inserts matches the balance-only body shape" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EApp (EVar "glueAgrees") (EApp (EApp (EApp (EVar "foldInserts") (EVar "insert")) (EApp (EVar "modKeys") (EVar "xs"))) (EVar "Tip"))))
(DTypeSig false "naiveFromList" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "v"))) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")))))
(DFunDef false "naiveFromList" ((PVar "xs")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PTuple (PVar "k") (PVar "v"))) (EApp (EApp (EApp (EVar "insert") (EVar "k")) (EVar "v")) (EVar "m")))) (EVar "Tip")) (EVar "xs")))
(DProp false "fromList agrees with naive fold-insert" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBinOp "&&" (EApp (EApp (EVar "eq") (EApp (EVar "entries") (EApp (EVar "fromList") (EVar "xs")))) (EApp (EVar "entries") (EApp (EVar "naiveFromList") (EVar "xs")))) (EApp (EVar "wellFormed") (EApp (EVar "fromList") (EVar "xs")))))
(DProp false "fromList agrees with naive on sorted input" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "ys") (EApp (EVar "sort") (EVar "xs"))) (DoExpr (EBinOp "&&" (EApp (EApp (EVar "eq") (EApp (EVar "entries") (EApp (EVar "fromList") (EVar "ys")))) (EApp (EVar "entries") (EApp (EVar "naiveFromList") (EVar "ys")))) (EApp (EVar "wellFormed") (EApp (EVar "fromList") (EVar "ys")))))))
(DProp false "fromList agrees with naive on sorted duplicate-heavy input" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "ys") (EApp (EVar "sort") (EApp (EApp (EVar "map") (ELam ((PVar "p")) (ETuple (EBinOp "%" (EApp (EVar "fst") (EVar "p")) (ELit (LInt 50))) (EApp (EVar "snd") (EVar "p"))))) (EVar "xs")))) (DoExpr (EBinOp "&&" (EApp (EApp (EVar "eq") (EApp (EVar "entries") (EApp (EVar "fromList") (EVar "ys")))) (EApp (EVar "entries") (EApp (EVar "naiveFromList") (EVar "ys")))) (EApp (EVar "wellFormed") (EApp (EVar "fromList") (EVar "ys")))))))
(DProp false "fromList agrees with naive on sorted prefix then unsorted tail" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "ys") (EBinOp "++" (EApp (EVar "sort") (EVar "xs")) (EVar "xs"))) (DoExpr (EBinOp "&&" (EApp (EApp (EVar "eq") (EApp (EVar "entries") (EApp (EVar "fromList") (EVar "ys")))) (EApp (EVar "entries") (EApp (EVar "naiveFromList") (EVar "ys")))) (EApp (EVar "wellFormed") (EApp (EVar "fromList") (EVar "ys")))))))
(DProp false "fromList agrees with naive on sorted prefix then duplicate-heavy tail" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "ys") (EBinOp "++" (EApp (EVar "sort") (EVar "xs")) (EApp (EApp (EVar "map") (ELam ((PVar "p")) (ETuple (EBinOp "%" (EApp (EVar "fst") (EVar "p")) (ELit (LInt 50))) (EApp (EVar "snd") (EVar "p"))))) (EVar "xs")))) (DoExpr (EBinOp "&&" (EApp (EApp (EVar "eq") (EApp (EVar "entries") (EApp (EVar "fromList") (EVar "ys")))) (EApp (EVar "entries") (EApp (EVar "naiveFromList") (EVar "ys")))) (EApp (EVar "wellFormed") (EApp (EVar "fromList") (EVar "ys")))))))
(DProp false "a later pair overrides an entry from the ascending prefix" ((pp "k" (TyCon "Int")) (pp "v" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "ys") (EBinOp "++" (EApp (EVar "sort") (EVar "xs")) (EListLit (ETuple (EVar "k") (EVar "v"))))) (DoExpr (EBinOp "&&" (EApp (EApp (EVar "eq") (EApp (EApp (EVar "get") (EVar "k")) (EApp (EVar "fromList") (EVar "ys")))) (EApp (EVar "Some") (EVar "v"))) (EApp (EVar "wellFormed") (EApp (EVar "fromList") (EVar "ys")))))))
(DProp false "union agrees with naive fold-insert" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))) (pp "ys" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "a") (EApp (EVar "fromList") (EVar "xs"))) (DoLet false false (PVar "b") (EApp (EVar "fromList") (EVar "ys"))) (DoExpr (EApp (EApp (EVar "eq") (EApp (EVar "entries") (EApp (EApp (EVar "union") (EVar "a")) (EVar "b")))) (EApp (EVar "entries") (EApp (EApp (EVar "naiveUnion") (EVar "a")) (EVar "b")))))))
(DProp false "union with a tiny side agrees with naive in both orders" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))) (pp "ys" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "big") (EApp (EVar "fromList") (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "i")) (ETuple (EVar "i") (EVar "i")))) (ERangeList (ELit (LInt 0)) (ELit (LInt 63)) true)) (EVar "xs")))) (DoLet false false (PVar "small") (EApp (EVar "fromList") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "k") (PVar "v"))) (ETuple (EBinOp "%" (EVar "k") (ELit (LInt 64))) (EVar "v")))) (EApp (EApp (EVar "take") (ELit (LInt 2))) (EVar "ys"))))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "eq") (EApp (EVar "entries") (EApp (EApp (EVar "union") (EVar "big")) (EVar "small")))) (EApp (EVar "entries") (EApp (EApp (EVar "naiveUnion") (EVar "big")) (EVar "small")))) (EApp (EApp (EVar "eq") (EApp (EVar "entries") (EApp (EApp (EVar "union") (EVar "small")) (EVar "big")))) (EApp (EVar "entries") (EApp (EApp (EVar "naiveUnion") (EVar "small")) (EVar "big"))))) (EApp (EVar "wellFormed") (EApp (EApp (EVar "union") (EVar "big")) (EVar "small")))) (EApp (EVar "wellFormed") (EApp (EApp (EVar "union") (EVar "small")) (EVar "big")))))))
(DProp false "unionWith with a tiny side agrees with naive in both orders" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))) (pp "ys" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "big") (EApp (EVar "fromList") (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "i")) (ETuple (EVar "i") (EVar "i")))) (ERangeList (ELit (LInt 0)) (ELit (LInt 63)) true)) (EVar "xs")))) (DoLet false false (PVar "small") (EApp (EVar "fromList") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "k") (PVar "v"))) (ETuple (EBinOp "%" (EVar "k") (ELit (LInt 64))) (EVar "v")))) (EApp (EApp (EVar "take") (ELit (LInt 2))) (EVar "ys"))))) (DoLet false false (PVar "f") (ELam ((PVar "x") (PVar "y")) (EBinOp "+" (EBinOp "*" (ELit (LInt 2)) (EVar "x")) (EVar "y")))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "eq") (EApp (EVar "entries") (EApp (EApp (EApp (EVar "unionWith") (EVar "f")) (EVar "big")) (EVar "small")))) (EApp (EVar "entries") (EApp (EApp (EApp (EVar "naiveUnionWith") (EVar "f")) (EVar "big")) (EVar "small")))) (EApp (EApp (EVar "eq") (EApp (EVar "entries") (EApp (EApp (EApp (EVar "unionWith") (EVar "f")) (EVar "small")) (EVar "big")))) (EApp (EVar "entries") (EApp (EApp (EApp (EVar "naiveUnionWith") (EVar "f")) (EVar "small")) (EVar "big"))))) (EApp (EVar "wellFormed") (EApp (EApp (EApp (EVar "unionWith") (EVar "f")) (EVar "big")) (EVar "small")))) (EApp (EVar "wellFormed") (EApp (EApp (EApp (EVar "unionWith") (EVar "f")) (EVar "small")) (EVar "big")))))))
(DData Private "Tagged" () ((variant "Tagged" (ConPos (TyCon "Int") (TyCon "Int")))) ())
(DImpl false "Eq" ((TyCon "Tagged")) () ((im "eq" ((PCon "Tagged" (PVar "a") PWild) (PCon "Tagged" (PVar "b") PWild)) (EBinOp "==" (EVar "a") (EVar "b")))))
(DImpl false "Ord" ((TyCon "Tagged")) () ((im "compare" ((PCon "Tagged" (PVar "a") PWild) (PCon "Tagged" (PVar "b") PWild)) (EApp (EApp (EVar "compare") (EVar "a")) (EVar "b")))))
(DTypeSig false "taggedAt" (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Tagged")) (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "taggedAt" ((PVar "n") (PVar "m")) (EApp (EApp (EVar "filterMap") (EApp (EVar "tagIfAt") (EVar "n"))) (EApp (EVar "keys") (EVar "m"))))
(DTypeSig false "tagIfAt" (TyFun (TyCon "Int") (TyFun (TyCon "Tagged") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "tagIfAt" ((PVar "n") (PCon "Tagged" (PVar "i") (PVar "t"))) (EIf (EBinOp "==" (EVar "i") (EVar "n")) (EApp (EVar "Some") (EVar "t")) (EVar "None")))
(DProp false "union and unionWith keep the first map's key on a shared key" ((pp "j" (TyCon "Int"))) (EBlock (DoLet false false (PVar "n") (EApp (EApp (EVar "bitAnd") (EVar "j")) (ELit (LInt 63)))) (DoLet false false (PVar "big") (EApp (EVar "fromList") (EApp (EApp (EVar "map") (ELam ((PVar "i")) (ETuple (EApp (EApp (EVar "Tagged") (EVar "i")) (ELit (LInt 0))) (EVar "i")))) (ERangeList (ELit (LInt 0)) (ELit (LInt 63)) true)))) (DoLet false false (PVar "small") (EApp (EVar "fromList") (EListLit (ETuple (EApp (EApp (EVar "Tagged") (EVar "n")) (ELit (LInt 1))) (ELit (LInt 7)))))) (DoLet false false (PVar "sameSize") (EApp (EVar "fromList") (EApp (EApp (EVar "map") (ELam ((PVar "i")) (ETuple (EApp (EApp (EVar "Tagged") (EVar "i")) (ELit (LInt 1))) (EVar "i")))) (ERangeList (ELit (LInt 0)) (ELit (LInt 63)) true)))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "eq") (EApp (EApp (EVar "taggedAt") (EVar "n")) (EApp (EApp (EVar "union") (EVar "small")) (EVar "big")))) (EListLit (ELit (LInt 1)))) (EApp (EApp (EVar "eq") (EApp (EApp (EVar "taggedAt") (EVar "n")) (EApp (EApp (EVar "union") (EVar "big")) (EVar "small")))) (EListLit (ELit (LInt 0))))) (EApp (EApp (EVar "eq") (EApp (EApp (EVar "taggedAt") (EVar "n")) (EApp (EApp (EApp (EVar "unionWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))) (EVar "small")) (EVar "big")))) (EListLit (ELit (LInt 1))))) (EApp (EApp (EVar "eq") (EApp (EApp (EVar "taggedAt") (EVar "n")) (EApp (EApp (EApp (EVar "unionWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))) (EVar "big")) (EVar "small")))) (EListLit (ELit (LInt 0))))) (EApp (EApp (EVar "eq") (EApp (EApp (EVar "taggedAt") (EVar "n")) (EApp (EApp (EVar "union") (EVar "sameSize")) (EVar "big")))) (EListLit (ELit (LInt 1))))) (EApp (EApp (EVar "eq") (EApp (EApp (EVar "taggedAt") (EVar "n")) (EApp (EApp (EApp (EVar "unionWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))) (EVar "sameSize")) (EVar "big")))) (EListLit (ELit (LInt 1))))))))
(DProp false "union keys stay strictly ascending" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))) (pp "ys" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EApp (EApp (EVar "isSortedBy") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "<" (EVar "$sec$a") (EVar "$sec$b")))) (EApp (EVar "keys") (EApp (EApp (EVar "union") (EApp (EVar "fromList") (EVar "xs"))) (EApp (EVar "fromList") (EVar "ys"))))))
(DProp false "unionWith agrees with naive and stays well-formed" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))) (pp "ys" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "a") (EApp (EVar "fromList") (EVar "xs"))) (DoLet false false (PVar "b") (EApp (EVar "fromList") (EVar "ys"))) (DoLet false false (PVar "got") (EApp (EApp (EApp (EVar "unionWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))) (EVar "a")) (EVar "b"))) (DoExpr (EBinOp "&&" (EApp (EApp (EVar "eq") (EApp (EVar "entries") (EVar "got"))) (EApp (EVar "entries") (EApp (EApp (EApp (EVar "naiveUnionWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))) (EVar "a")) (EVar "b")))) (EApp (EVar "wellFormed") (EVar "got"))))))
(DProp false "difference agrees with naive and stays well-formed" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))) (pp "ys" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "a") (EApp (EVar "fromList") (EVar "xs"))) (DoLet false false (PVar "b") (EApp (EVar "fromList") (EVar "ys"))) (DoLet false false (PVar "got") (EApp (EApp (EVar "difference") (EVar "a")) (EVar "b"))) (DoExpr (EBinOp "&&" (EApp (EApp (EVar "eq") (EApp (EVar "entries") (EVar "got"))) (EApp (EVar "entries") (EApp (EApp (EVar "naiveDifference") (EVar "a")) (EVar "b")))) (EApp (EVar "wellFormed") (EVar "got"))))))
(DProp false "intersectionWith agrees with naive and stays well-formed" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))) (pp "ys" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "a") (EApp (EVar "fromList") (EVar "xs"))) (DoLet false false (PVar "b") (EApp (EVar "fromList") (EVar "ys"))) (DoLet false false (PVar "got") (EApp (EApp (EApp (EVar "intersectionWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))) (EVar "a")) (EVar "b"))) (DoExpr (EBinOp "&&" (EApp (EApp (EVar "eq") (EApp (EVar "entries") (EVar "got"))) (EApp (EVar "entries") (EApp (EApp (EApp (EVar "naiveIntersectionWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))) (EVar "a")) (EVar "b")))) (EApp (EVar "wellFormed") (EVar "got"))))))
(DProp false "intersection is the left-biased intersectionWith" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))) (pp "ys" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "a") (EApp (EVar "fromList") (EVar "xs"))) (DoLet false false (PVar "b") (EApp (EVar "fromList") (EVar "ys"))) (DoLet false false (PVar "got") (EApp (EApp (EVar "intersection") (EVar "a")) (EVar "b"))) (DoExpr (EBinOp "&&" (EApp (EApp (EVar "eq") (EApp (EVar "entries") (EVar "got"))) (EApp (EVar "entries") (EApp (EApp (EApp (EVar "intersectionWith") (ELam ((PVar "x") PWild) (EVar "x"))) (EVar "a")) (EVar "b")))) (EApp (EVar "wellFormed") (EVar "got"))))))
(DProp false "intersection keeps exactly the shared keys, with the left value" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))) (pp "ys" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "a") (EApp (EVar "fromList") (EVar "xs"))) (DoLet false false (PVar "b") (EApp (EVar "fromList") (EVar "ys"))) (DoLet false false (PVar "got") (EApp (EApp (EVar "intersection") (EVar "a")) (EVar "b"))) (DoExpr (EBinOp "&&" (EApp (EApp (EVar "all") (ELam ((PVar "k")) (EBinOp "&&" (EApp (EVar "isSome") (EApp (EApp (EVar "get") (EVar "k")) (EVar "b"))) (EBinOp "==" (EApp (EApp (EVar "get") (EVar "k")) (EVar "got")) (EApp (EApp (EVar "get") (EVar "k")) (EVar "a")))))) (EApp (EVar "keys") (EVar "got"))) (EApp (EApp (EVar "all") (ELam ((PVar "k")) (EBinOp "||" (EApp (EVar "isNone") (EApp (EApp (EVar "get") (EVar "k")) (EVar "b"))) (EApp (EVar "isSome") (EApp (EApp (EVar "get") (EVar "k")) (EVar "got")))))) (EApp (EVar "keys") (EVar "a")))))))
(DProp false "Filterable: filterMap Some is the identity" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "m") (EApp (EVar "fromList") (EVar "xs"))) (DoLet false false (PVar "got") (EApp (EApp (EVar "filterMap") (ELam ((PVar "v")) (EApp (EVar "Some") (EVar "v")))) (EVar "m"))) (DoExpr (EBinOp "&&" (EApp (EApp (EVar "eq") (EApp (EVar "entries") (EVar "got"))) (EApp (EVar "entries") (EVar "m"))) (EApp (EVar "wellFormed") (EVar "got"))))))
(DProp false "Filterable: filter agrees with filterWithKey ignoring the key" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "m") (EApp (EVar "fromList") (EVar "xs"))) (DoLet false false (PVar "got") (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 0))))) (EVar "m"))) (DoExpr (EBinOp "&&" (EApp (EApp (EVar "eq") (EApp (EVar "entries") (EVar "got"))) (EApp (EVar "entries") (EApp (EApp (EVar "filterWithKey") (ELam (PWild (PVar "v")) (EBinOp ">" (EVar "v") (ELit (LInt 0))))) (EVar "m")))) (EApp (EVar "wellFormed") (EVar "got"))))))
(DProp false "filterWithKey agrees with naive and stays well-formed" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "m") (EApp (EVar "fromList") (EVar "xs"))) (DoLet false false (PVar "got") (EApp (EApp (EVar "filterWithKey") (ELam ((PVar "k") (PVar "v")) (EBinOp ">" (EVar "v") (ELit (LInt 0))))) (EVar "m"))) (DoExpr (EBinOp "&&" (EApp (EApp (EVar "eq") (EApp (EVar "entries") (EVar "got"))) (EApp (EVar "entries") (EApp (EApp (EVar "naiveFilterWithKey") (ELam ((PVar "k") (PVar "v")) (EBinOp ">" (EVar "v") (ELit (LInt 0))))) (EVar "m")))) (EApp (EVar "wellFormed") (EVar "got"))))))
(DProp false "splitAt partitions around the key and both halves stay well-formed" ((pp "k" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PTuple (PVar "below") (PVar "above")) (EApp (EApp (EVar "splitAt") (EVar "k")) (EApp (EVar "fromList") (EVar "xs")))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "wellFormed") (EVar "below")) (EApp (EVar "wellFormed") (EVar "above"))) (EApp (EApp (EVar "allKeys") (ELam ((PVar "bk")) (EApp (EApp (EVar "lt") (EVar "bk")) (EVar "k")))) (EVar "below"))) (EApp (EApp (EVar "allKeys") (ELam ((PVar "ak")) (EApp (EApp (EVar "gt") (EVar "ak")) (EVar "k")))) (EVar "above"))))))
(DProp false "link rebuilds a well-formed map from a split" ((pp "k" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PTuple (PVar "below") (PVar "above")) (EApp (EApp (EVar "splitAt") (EVar "k")) (EApp (EVar "fromList") (EVar "xs")))) (DoLet false false (PVar "rebuilt") (EApp (EApp (EApp (EApp (EVar "link") (EVar "k")) (ELit (LInt 0))) (EVar "below")) (EVar "above"))) (DoExpr (EBinOp "&&" (EApp (EVar "wellFormed") (EVar "rebuilt")) (EApp (EApp (EVar "eq") (EApp (EApp (EVar "get") (EVar "k")) (EVar "rebuilt"))) (EApp (EVar "Some") (ELit (LInt 0))))))))
(DProp false "link2 rejoins a split without its key" ((pp "k" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PTuple (PVar "below") (PVar "above")) (EApp (EApp (EVar "splitAt") (EVar "k")) (EApp (EVar "fromList") (EVar "xs")))) (DoLet false false (PVar "rebuilt") (EApp (EApp (EVar "link2") (EVar "below")) (EVar "above"))) (DoExpr (EBinOp "&&" (EApp (EVar "wellFormed") (EVar "rebuilt")) (EApp (EApp (EVar "eq") (EApp (EVar "entries") (EVar "rebuilt"))) (EApp (EVar "entries") (EApp (EApp (EVar "delete") (EVar "k")) (EApp (EVar "fromList") (EVar "xs")))))))))
(DProp false "entriesFrom is the limited run of entries from the start key" ((pp "k" (TyCon "Int")) (pp "n" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "m") (EApp (EVar "fromList") (EVar "xs"))) (DoExpr (EApp (EApp (EVar "eq") (EApp (EApp (EApp (EVar "entriesFrom") (EApp (EVar "Some") (EVar "k"))) (EApp (EVar "Some") (EVar "n"))) (EVar "m"))) (EApp (EApp (EVar "take") (EVar "n")) (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "key") PWild)) (EApp (EApp (EVar "gte") (EVar "key")) (EVar "k")))) (EApp (EVar "entries") (EVar "m"))))))))
(DProp false "entriesFrom bounded on one side only still agrees with entries" ((pp "k" (TyCon "Int")) (pp "n" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "m") (EApp (EVar "fromList") (EVar "xs"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "eq") (EApp (EApp (EApp (EVar "entriesFrom") (EVar "None")) (EVar "None")) (EVar "m"))) (EApp (EVar "entries") (EVar "m"))) (EApp (EApp (EVar "eq") (EApp (EApp (EApp (EVar "entriesFrom") (EVar "None")) (EApp (EVar "Some") (EVar "n"))) (EVar "m"))) (EApp (EApp (EVar "take") (EVar "n")) (EApp (EVar "entries") (EVar "m"))))) (EApp (EApp (EVar "eq") (EApp (EApp (EApp (EVar "entriesFrom") (EApp (EVar "Some") (EVar "k"))) (EVar "None")) (EVar "m"))) (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "key") PWild)) (EApp (EApp (EVar "gte") (EVar "key")) (EVar "k")))) (EApp (EVar "entries") (EVar "m"))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("core") ((mem "Ordering" true) (mem "Ord" false) (mem "Debug" false) (mem "Display" false) (mem "Mappable" false) (mem "Filterable" false) (mem "Semigroup" false) (mem "Monoid" false) (mem "Option" false) (mem "FromEntries" false) (mem "Index" false))))
(DUse false (UseGroup ("list") ((mem "intersperse" false) (mem "isSortedBy" false) (mem "reverse" false) (mem "take" false) (mem "sort" false))))
(DUse false (UseGroup ("seq") ((mem "Seq" false) (mem "unfold" false))))
(DData Abstract "Map" ("k" "v") ((variant "Tip" (ConPos)) (variant "Bin" (ConPos (TyCon "Int") (TyVar "k") (TyVar "v") (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))))) ())
(DTypeSig false "bin" (TyFun (TyVar "k") (TyFun (TyVar "v") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")))))))
(DFunDef false "bin" ((PVar "k") (PVar "v") (PVar "l") (PVar "r")) (EApp (EApp (EApp (EApp (EApp (EVar "Bin") (EBinOp "+" (EBinOp "+" (EApp (EVar "size") (EVar "l")) (EApp (EVar "size") (EVar "r"))) (ELit (LInt 1)))) (EVar "k")) (EVar "v")) (EVar "l")) (EVar "r")))
(DTypeSig false "balance" (TyFun (TyVar "k") (TyFun (TyVar "v") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")))))))
(DFunDef false "balance" ((PVar "k") (PVar "v") (PVar "l") (PVar "r")) (EIf (EBinOp "<=" (EBinOp "+" (EApp (EVar "size") (EVar "l")) (EApp (EVar "size") (EVar "r"))) (ELit (LInt 1))) (EApp (EApp (EApp (EApp (EVar "bin") (EVar "k")) (EVar "v")) (EVar "l")) (EVar "r")) (EIf (EBinOp ">" (EApp (EVar "size") (EVar "r")) (EBinOp "*" (ELit (LInt 3)) (EApp (EVar "size") (EVar "l")))) (EApp (EApp (EApp (EApp (EVar "rotateL") (EVar "k")) (EVar "v")) (EVar "l")) (EVar "r")) (EIf (EBinOp ">" (EApp (EVar "size") (EVar "l")) (EBinOp "*" (ELit (LInt 3)) (EApp (EVar "size") (EVar "r")))) (EApp (EApp (EApp (EApp (EVar "rotateR") (EVar "k")) (EVar "v")) (EVar "l")) (EVar "r")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "bin") (EVar "k")) (EVar "v")) (EVar "l")) (EVar "r")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "balanceL" (TyFun (TyVar "k") (TyFun (TyVar "v") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")))))))
(DFunDef false "balanceL" ((PVar "k") (PVar "v") (PCon "Tip") (PVar "r")) (EApp (EApp (EApp (EApp (EApp (EVar "Bin") (EBinOp "+" (EApp (EVar "size") (EVar "r")) (ELit (LInt 1)))) (EVar "k")) (EVar "v")) (EVar "Tip")) (EVar "r")))
(DFunDef false "balanceL" ((PVar "k") (PVar "v") (PAs "l" (PCon "Bin" (PVar "sl") PWild PWild PWild PWild)) (PCon "Tip")) (EIf (EBinOp "<=" (EVar "sl") (ELit (LInt 1))) (EApp (EApp (EApp (EApp (EApp (EVar "Bin") (EBinOp "+" (EVar "sl") (ELit (LInt 1)))) (EVar "k")) (EVar "v")) (EVar "l")) (EVar "Tip")) (EApp (EApp (EApp (EApp (EVar "rotateR") (EVar "k")) (EVar "v")) (EVar "l")) (EVar "Tip"))))
(DFunDef false "balanceL" ((PVar "k") (PVar "v") (PAs "l" (PCon "Bin" (PVar "sl") PWild PWild PWild PWild)) (PAs "r" (PCon "Bin" (PVar "sr") PWild PWild PWild PWild))) (EIf (EBinOp "&&" (EBinOp ">" (EVar "sl") (EBinOp "*" (ELit (LInt 3)) (EVar "sr"))) (EBinOp ">" (EBinOp "+" (EVar "sl") (EVar "sr")) (ELit (LInt 1)))) (EApp (EApp (EApp (EApp (EVar "rotateR") (EVar "k")) (EVar "v")) (EVar "l")) (EVar "r")) (EApp (EApp (EApp (EApp (EApp (EVar "Bin") (EBinOp "+" (EBinOp "+" (EVar "sl") (EVar "sr")) (ELit (LInt 1)))) (EVar "k")) (EVar "v")) (EVar "l")) (EVar "r"))))
(DTypeSig false "balanceR" (TyFun (TyVar "k") (TyFun (TyVar "v") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")))))))
(DFunDef false "balanceR" ((PVar "k") (PVar "v") (PVar "l") (PCon "Tip")) (EApp (EApp (EApp (EApp (EApp (EVar "Bin") (EBinOp "+" (EApp (EVar "size") (EVar "l")) (ELit (LInt 1)))) (EVar "k")) (EVar "v")) (EVar "l")) (EVar "Tip")))
(DFunDef false "balanceR" ((PVar "k") (PVar "v") (PCon "Tip") (PAs "r" (PCon "Bin" (PVar "sr") PWild PWild PWild PWild))) (EIf (EBinOp "<=" (EVar "sr") (ELit (LInt 1))) (EApp (EApp (EApp (EApp (EApp (EVar "Bin") (EBinOp "+" (EVar "sr") (ELit (LInt 1)))) (EVar "k")) (EVar "v")) (EVar "Tip")) (EVar "r")) (EApp (EApp (EApp (EApp (EVar "rotateL") (EVar "k")) (EVar "v")) (EVar "Tip")) (EVar "r"))))
(DFunDef false "balanceR" ((PVar "k") (PVar "v") (PAs "l" (PCon "Bin" (PVar "sl") PWild PWild PWild PWild)) (PAs "r" (PCon "Bin" (PVar "sr") PWild PWild PWild PWild))) (EIf (EBinOp "&&" (EBinOp ">" (EVar "sr") (EBinOp "*" (ELit (LInt 3)) (EVar "sl"))) (EBinOp ">" (EBinOp "+" (EVar "sl") (EVar "sr")) (ELit (LInt 1)))) (EApp (EApp (EApp (EApp (EVar "rotateL") (EVar "k")) (EVar "v")) (EVar "l")) (EVar "r")) (EApp (EApp (EApp (EApp (EApp (EVar "Bin") (EBinOp "+" (EBinOp "+" (EVar "sl") (EVar "sr")) (ELit (LInt 1)))) (EVar "k")) (EVar "v")) (EVar "l")) (EVar "r"))))
(DTypeSig false "rotateL" (TyFun (TyVar "k") (TyFun (TyVar "v") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")))))))
(DFunDef false "rotateL" ((PVar "k") (PVar "v") (PVar "l") (PAs "r" (PCon "Bin" PWild PWild PWild (PVar "rl") (PVar "rr")))) (EIf (EBinOp "<" (EApp (EVar "size") (EVar "rl")) (EBinOp "*" (ELit (LInt 2)) (EApp (EVar "size") (EVar "rr")))) (EApp (EApp (EApp (EApp (EVar "singleL") (EVar "k")) (EVar "v")) (EVar "l")) (EVar "r")) (EApp (EApp (EApp (EApp (EVar "doubleL") (EVar "k")) (EVar "v")) (EVar "l")) (EVar "r"))))
(DFunDef false "rotateL" ((PVar "_k") (PVar "_v") (PVar "_l") (PCon "Tip")) (EApp (EVar "panic") (ELit (LString "Map.rotateL: empty right subtree"))))
(DTypeSig false "rotateR" (TyFun (TyVar "k") (TyFun (TyVar "v") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")))))))
(DFunDef false "rotateR" ((PVar "k") (PVar "v") (PAs "l" (PCon "Bin" PWild PWild PWild (PVar "ll") (PVar "lr"))) (PVar "r")) (EIf (EBinOp "<" (EApp (EVar "size") (EVar "lr")) (EBinOp "*" (ELit (LInt 2)) (EApp (EVar "size") (EVar "ll")))) (EApp (EApp (EApp (EApp (EVar "singleR") (EVar "k")) (EVar "v")) (EVar "l")) (EVar "r")) (EApp (EApp (EApp (EApp (EVar "doubleR") (EVar "k")) (EVar "v")) (EVar "l")) (EVar "r"))))
(DFunDef false "rotateR" ((PVar "_k") (PVar "_v") (PCon "Tip") (PVar "_r")) (EApp (EVar "panic") (ELit (LString "Map.rotateR: empty left subtree"))))
(DTypeSig false "singleL" (TyFun (TyVar "k") (TyFun (TyVar "v") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")))))))
(DFunDef false "singleL" ((PVar "k1") (PVar "v1") (PVar "t1") (PCon "Bin" PWild (PVar "k2") (PVar "v2") (PVar "t2") (PVar "t3"))) (EApp (EApp (EApp (EApp (EVar "bin") (EVar "k2")) (EVar "v2")) (EApp (EApp (EApp (EApp (EVar "bin") (EVar "k1")) (EVar "v1")) (EVar "t1")) (EVar "t2"))) (EVar "t3")))
(DFunDef false "singleL" ((PVar "_k1") (PVar "_v1") (PVar "_t1") (PCon "Tip")) (EApp (EVar "panic") (ELit (LString "Map.singleL: empty right subtree"))))
(DTypeSig false "singleR" (TyFun (TyVar "k") (TyFun (TyVar "v") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")))))))
(DFunDef false "singleR" ((PVar "k1") (PVar "v1") (PCon "Bin" PWild (PVar "k2") (PVar "v2") (PVar "t1") (PVar "t2")) (PVar "t3")) (EApp (EApp (EApp (EApp (EVar "bin") (EVar "k2")) (EVar "v2")) (EVar "t1")) (EApp (EApp (EApp (EApp (EVar "bin") (EVar "k1")) (EVar "v1")) (EVar "t2")) (EVar "t3"))))
(DFunDef false "singleR" ((PVar "_k1") (PVar "_v1") (PCon "Tip") (PVar "_t3")) (EApp (EVar "panic") (ELit (LString "Map.singleR: empty left subtree"))))
(DTypeSig false "doubleL" (TyFun (TyVar "k") (TyFun (TyVar "v") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")))))))
(DFunDef false "doubleL" ((PVar "k1") (PVar "v1") (PVar "t1") (PCon "Bin" PWild (PVar "k2") (PVar "v2") (PCon "Bin" PWild (PVar "k3") (PVar "v3") (PVar "t2") (PVar "t3")) (PVar "t4"))) (EApp (EApp (EApp (EApp (EVar "bin") (EVar "k3")) (EVar "v3")) (EApp (EApp (EApp (EApp (EVar "bin") (EVar "k1")) (EVar "v1")) (EVar "t1")) (EVar "t2"))) (EApp (EApp (EApp (EApp (EVar "bin") (EVar "k2")) (EVar "v2")) (EVar "t3")) (EVar "t4"))))
(DFunDef false "doubleL" ((PVar "_k1") (PVar "_v1") (PVar "_t1") PWild) (EApp (EVar "panic") (ELit (LString "Map.doubleL: malformed right subtree"))))
(DTypeSig false "doubleR" (TyFun (TyVar "k") (TyFun (TyVar "v") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")))))))
(DFunDef false "doubleR" ((PVar "k1") (PVar "v1") (PCon "Bin" PWild (PVar "k2") (PVar "v2") (PVar "t1") (PCon "Bin" PWild (PVar "k3") (PVar "v3") (PVar "t2") (PVar "t3"))) (PVar "t4")) (EApp (EApp (EApp (EApp (EVar "bin") (EVar "k3")) (EVar "v3")) (EApp (EApp (EApp (EApp (EVar "bin") (EVar "k2")) (EVar "v2")) (EVar "t1")) (EVar "t2"))) (EApp (EApp (EApp (EApp (EVar "bin") (EVar "k1")) (EVar "v1")) (EVar "t3")) (EVar "t4"))))
(DFunDef false "doubleR" ((PVar "_k1") (PVar "_v1") PWild (PVar "_t4")) (EApp (EVar "panic") (ELit (LString "Map.doubleR: malformed left subtree"))))
(DTypeSig true "empty#shadow" (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")))
(DFunDef false "empty#shadow" () (EVar "Tip"))
(DTypeSig true "singleton" (TyFun (TyVar "k") (TyFun (TyVar "v") (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")))))
(DFunDef false "singleton" ((PVar "k") (PVar "v")) (EApp (EApp (EApp (EApp (EApp (EVar "Bin") (ELit (LInt 1))) (EVar "k")) (EVar "v")) (EVar "Tip")) (EVar "Tip")))
(DTypeSig true "fromList" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "v"))) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")))))
(DFunDef false "fromList" ((PVar "xs")) (EBlock (DoLet false false (PVar "n") (EApp (EDictApp "ascendingRunLength") (EVar "xs"))) (DoExpr (EIf (EBinOp "==" (EVar "n") (EApp (EMethodRef "length") (EVar "xs"))) (EApp (EVar "fst") (EApp (EApp (EVar "buildAscending") (EVar "n")) (EVar "xs"))) (EApp (EDictApp "fromUnsorted") (EVar "xs"))))))
(DTypeSig true "fromListWith" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyFun (TyVar "v") (TyFun (TyVar "v") (TyEffect () (Some "e") (TyVar "v")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "v"))) (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")))))))
(DFunDef false "fromListWith" ((PVar "f") (PVar "xs")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PTuple (PVar "k") (PVar "v"))) (EApp (EApp (EApp (EApp (EDictApp "insertWith") (EVar "f")) (EVar "k")) (EVar "v")) (EVar "m")))) (EVar "Tip")) (EVar "xs")))
(DTypeSig false "fromUnsorted" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "v"))) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")))))
(DFunDef false "fromUnsorted" ((PVar "xs")) (EBlock (DoLet false false (PVar "src") (EApp (EVar "arrayFromList") (EVar "xs"))) (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "src"))) (DoExpr (EApp (EApp (EApp (EDictApp "sortRunsByKey") (EVar "src")) (EVar "n")) (ELit (LInt 0)))) (DoLet false false (PVar "sorted") (EIf (EBinOp "<=" (EVar "n") (EVar "sortRunWidth")) (EVar "src") (EApp (EApp (EApp (EApp (EDictApp "mergePassesByKey") (EVar "src")) (EApp (EApp (EVar "arrayMake") (EVar "n")) (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "src")))) (EVar "n")) (EVar "sortRunWidth")))) (DoExpr (EApp (EApp (EApp (EVar "buildRange") (EVar "sorted")) (ELit (LInt 0))) (EApp (EApp (EApp (EApp (EDictApp "keepLastOfEachKey") (EVar "sorted")) (EVar "n")) (ELit (LInt 0))) (ELit (LInt 0)))))))
(DTypeSig false "sortRunWidth" (TyCon "Int"))
(DFunDef false "sortRunWidth" () (ELit (LInt 8)))
(DTypeSig false "keyGt" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyTuple (TyVar "k") (TyVar "v")) (TyFun (TyTuple (TyVar "k") (TyVar "v")) (TyCon "Bool")))))
(DFunDef false "keyGt" ((PTuple (PVar "a") PWild) (PTuple (PVar "b") PWild)) (EMatch (EApp (EApp (EMethodRef "compare") (EVar "a")) (EVar "b")) (arm (PCon "Gt") () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "keyEq" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyTuple (TyVar "k") (TyVar "v")) (TyFun (TyTuple (TyVar "k") (TyVar "v")) (TyCon "Bool")))))
(DFunDef false "keyEq" ((PTuple (PVar "a") PWild) (PTuple (PVar "b") PWild)) (EMatch (EApp (EApp (EMethodRef "compare") (EVar "a")) (EVar "b")) (arm (PCon "Eq") () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "sortRunsByKey" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyCon "Array") (TyTuple (TyVar "k") (TyVar "v"))) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit"))))))
(DFunDef false "sortRunsByKey" ((PVar "a") (PVar "n") (PVar "lo")) (EIf (EBinOp ">=" (EVar "lo") (EVar "n")) (ELit LUnit) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "hi") (EApp (EApp (EMethodRef "min") (EBinOp "+" (EVar "lo") (EVar "sortRunWidth"))) (EVar "n"))) (DoExpr (EApp (EApp (EApp (EApp (EDictApp "insertionRunByKey") (EVar "a")) (EVar "lo")) (EVar "hi")) (EBinOp "+" (EVar "lo") (ELit (LInt 1))))) (DoExpr (EApp (EApp (EApp (EDictApp "sortRunsByKey") (EVar "a")) (EVar "n")) (EVar "hi")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "insertionRunByKey" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyCon "Array") (TyTuple (TyVar "k") (TyVar "v"))) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit")))))))
(DFunDef false "insertionRunByKey" ((PVar "a") (PVar "lo") (PVar "hi") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "hi")) (ELit LUnit) (EIf (EVar "otherwise") (EBlock (DoExpr (EApp (EApp (EApp (EApp (EDictApp "insertionShiftByKey") (EVar "a")) (EVar "lo")) (EVar "i")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "a")))) (DoExpr (EApp (EApp (EApp (EApp (EDictApp "insertionRunByKey") (EVar "a")) (EVar "lo")) (EVar "hi")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "insertionShiftByKey" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyCon "Array") (TyTuple (TyVar "k") (TyVar "v"))) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyTuple (TyVar "k") (TyVar "v")) (TyCon "Unit")))))))
(DFunDef false "insertionShiftByKey" ((PVar "a") (PVar "lo") (PVar "j") (PVar "x")) (EIf (EBinOp "<=" (EVar "j") (EVar "lo")) (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "j")) (EVar "x")) (EVar "a")) (EIf (EApp (EApp (EDictApp "keyGt") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "j") (ELit (LInt 1)))) (EVar "a"))) (EVar "x")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "j")) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "j") (ELit (LInt 1)))) (EVar "a"))) (EVar "a"))) (DoExpr (EApp (EApp (EApp (EApp (EDictApp "insertionShiftByKey") (EVar "a")) (EVar "lo")) (EBinOp "-" (EVar "j") (ELit (LInt 1)))) (EVar "x")))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "j")) (EVar "x")) (EVar "a")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "mergePassesByKey" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyCon "Array") (TyTuple (TyVar "k") (TyVar "v"))) (TyFun (TyApp (TyCon "Array") (TyTuple (TyVar "k") (TyVar "v"))) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Array") (TyTuple (TyVar "k") (TyVar "v")))))))))
(DFunDef false "mergePassesByKey" ((PVar "src") (PVar "dst") (PVar "n") (PVar "width")) (EIf (EBinOp ">=" (EVar "width") (EVar "n")) (EVar "src") (EIf (EVar "otherwise") (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EDictApp "mergeRunsByKey") (EVar "src")) (EVar "dst")) (EVar "n")) (EVar "width")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EApp (EApp (EDictApp "mergePassesByKey") (EVar "dst")) (EVar "src")) (EVar "n")) (EBinOp "*" (EVar "width") (ELit (LInt 2)))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "mergeRunsByKey" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyCon "Array") (TyTuple (TyVar "k") (TyVar "v"))) (TyFun (TyApp (TyCon "Array") (TyTuple (TyVar "k") (TyVar "v"))) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit"))))))))
(DFunDef false "mergeRunsByKey" ((PVar "src") (PVar "dst") (PVar "n") (PVar "width") (PVar "lo")) (EIf (EBinOp ">=" (EVar "lo") (EVar "n")) (ELit LUnit) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "mid") (EApp (EApp (EMethodRef "min") (EBinOp "+" (EVar "lo") (EVar "width"))) (EVar "n"))) (DoLet false false (PVar "hi") (EApp (EApp (EMethodRef "min") (EBinOp "+" (EBinOp "+" (EVar "lo") (EVar "width")) (EVar "width"))) (EVar "n"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EDictApp "mergePairByKey") (EVar "src")) (EVar "dst")) (EVar "lo")) (EVar "mid")) (EVar "hi"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EDictApp "mergeRunsByKey") (EVar "src")) (EVar "dst")) (EVar "n")) (EVar "width")) (EVar "hi")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "mergePairByKey" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyCon "Array") (TyTuple (TyVar "k") (TyVar "v"))) (TyFun (TyApp (TyCon "Array") (TyTuple (TyVar "k") (TyVar "v"))) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit"))))))))
(DFunDef false "mergePairByKey" ((PVar "src") (PVar "dst") (PVar "lo") (PVar "mid") (PVar "hi")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "mid") (EVar "hi")) (EApp (EApp (EDictApp "keyGt") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "mid") (ELit (LInt 1)))) (EVar "src"))) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "mid")) (EVar "src")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EDictApp "mergeByKey") (EVar "src")) (EVar "dst")) (EVar "lo")) (EVar "mid")) (EVar "mid")) (EVar "hi")) (EVar "lo")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EVar "arrayBlit") (EVar "src")) (EVar "lo")) (EVar "dst")) (EVar "lo")) (EBinOp "-" (EVar "hi") (EVar "lo"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "mergeByKey" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyCon "Array") (TyTuple (TyVar "k") (TyVar "v"))) (TyFun (TyApp (TyCon "Array") (TyTuple (TyVar "k") (TyVar "v"))) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit"))))))))))
(DFunDef false "mergeByKey" ((PVar "src") (PVar "dst") (PVar "i") (PVar "iEnd") (PVar "j") (PVar "jEnd") (PVar "k")) (EIf (EBinOp ">=" (EVar "i") (EVar "iEnd")) (EApp (EApp (EApp (EApp (EApp (EVar "arrayBlit") (EVar "src")) (EVar "j")) (EVar "dst")) (EVar "k")) (EBinOp "-" (EVar "jEnd") (EVar "j"))) (EIf (EBinOp ">=" (EVar "j") (EVar "jEnd")) (EApp (EApp (EApp (EApp (EApp (EVar "arrayBlit") (EVar "src")) (EVar "i")) (EVar "dst")) (EVar "k")) (EBinOp "-" (EVar "iEnd") (EVar "i"))) (EIf (EApp (EApp (EDictApp "keyGt") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "src"))) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "j")) (EVar "src"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "k")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "j")) (EVar "src"))) (EVar "dst"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EDictApp "mergeByKey") (EVar "src")) (EVar "dst")) (EVar "i")) (EVar "iEnd")) (EBinOp "+" (EVar "j") (ELit (LInt 1)))) (EVar "jEnd")) (EBinOp "+" (EVar "k") (ELit (LInt 1)))))) (EIf (EVar "otherwise") (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "k")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "src"))) (EVar "dst"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EDictApp "mergeByKey") (EVar "src")) (EVar "dst")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "iEnd")) (EVar "j")) (EVar "jEnd")) (EBinOp "+" (EVar "k") (ELit (LInt 1)))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "keepLastOfEachKey" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyCon "Array") (TyTuple (TyVar "k") (TyVar "v"))) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))))
(DFunDef false "keepLastOfEachKey" ((PVar "a") (PVar "n") (PVar "i") (PVar "w")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "w") (EIf (EBinOp "&&" (EBinOp "<" (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EVar "n")) (EApp (EApp (EDictApp "keyEq") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "a"))) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "a")))) (EApp (EApp (EApp (EApp (EDictApp "keepLastOfEachKey") (EVar "a")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "w")) (EIf (EVar "otherwise") (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "w")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "a"))) (EVar "a"))) (DoExpr (EApp (EApp (EApp (EApp (EDictApp "keepLastOfEachKey") (EVar "a")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "w") (ELit (LInt 1)))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "buildRange" (TyFun (TyApp (TyCon "Array") (TyTuple (TyVar "k") (TyVar "v"))) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))))))
(DFunDef false "buildRange" ((PVar "a") (PVar "lo") (PVar "hi")) (EIf (EBinOp ">=" (EVar "lo") (EVar "hi")) (EVar "Tip") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "mid") (EBinOp "+" (EVar "lo") (EBinOp "/" (EBinOp "-" (EBinOp "-" (EVar "hi") (EVar "lo")) (ELit (LInt 1))) (ELit (LInt 2))))) (DoLet false false (PTuple (PVar "k") (PVar "v")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "mid")) (EVar "a"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "Bin") (EBinOp "-" (EVar "hi") (EVar "lo"))) (EVar "k")) (EVar "v")) (EApp (EApp (EApp (EVar "buildRange") (EVar "a")) (EVar "lo")) (EVar "mid"))) (EApp (EApp (EApp (EVar "buildRange") (EVar "a")) (EBinOp "+" (EVar "mid") (ELit (LInt 1)))) (EVar "hi"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "ascendingRunLength" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "v"))) (TyCon "Int"))))
(DFunDef false "ascendingRunLength" ((PList)) (ELit (LInt 0)))
(DFunDef false "ascendingRunLength" ((PCons (PTuple (PVar "k") PWild) (PVar "rest"))) (EApp (EApp (EApp (EDictApp "ascendingRunFrom") (EVar "k")) (ELit (LInt 1))) (EVar "rest")))
(DTypeSig false "ascendingRunFrom" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyVar "k") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "v"))) (TyCon "Int"))))))
(DFunDef false "ascendingRunFrom" (PWild (PVar "n") (PList)) (EVar "n"))
(DFunDef false "ascendingRunFrom" ((PVar "prev") (PVar "n") (PCons (PTuple (PVar "k") PWild) (PVar "rest"))) (EIf (EApp (EApp (EMethodRef "lt") (EVar "prev")) (EVar "k")) (EApp (EApp (EApp (EDictApp "ascendingRunFrom") (EVar "k")) (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "rest")) (EVar "n")))
(DTypeSig false "buildAscending" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "v"))) (TyTuple (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "v")))))))
(DFunDef false "buildAscending" ((PVar "n") (PVar "xs")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (ETuple (EVar "Tip") (EVar "xs")) (EIf (EVar "otherwise") (EApp (EApp (EVar "buildNode") (EVar "n")) (EVar "xs")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "buildNode" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "v"))) (TyTuple (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "v")))))))
(DFunDef false "buildNode" ((PVar "n") (PVar "xs")) (EBlock (DoLet false false (PVar "nl") (EBinOp "/" (EBinOp "-" (EVar "n") (ELit (LInt 1))) (ELit (LInt 2)))) (DoLet false false (PVar "nr") (EBinOp "-" (EBinOp "-" (EVar "n") (ELit (LInt 1))) (EVar "nl"))) (DoLet false false (PTuple (PVar "l") (PVar "rest")) (EApp (EApp (EVar "buildAscending") (EVar "nl")) (EVar "xs"))) (DoExpr (EMatch (EVar "rest") (arm (PCons (PTuple (PVar "k") (PVar "v")) (PVar "rest2")) () (EBlock (DoLet false false (PTuple (PVar "r") (PVar "rest3")) (EApp (EApp (EVar "buildAscending") (EVar "nr")) (EVar "rest2"))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EApp (EVar "Bin") (EVar "n")) (EVar "k")) (EVar "v")) (EVar "l")) (EVar "r")) (EVar "rest3"))))) (arm (PList) () (EApp (EVar "panic") (ELit (LString "Map.buildNode: fewer pairs than the run length"))))))))
(DTypeSig true "size" (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyCon "Int")))
(DFunDef false "size" ((PCon "Tip")) (ELit (LInt 0)))
(DFunDef false "size" ((PCon "Bin" (PVar "s") PWild PWild PWild PWild)) (EVar "s"))
(DTypeSig true "isEmpty#shadow" (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyCon "Bool")))
(DFunDef false "isEmpty#shadow" ((PCon "Tip")) (EVar "True"))
(DFunDef false "isEmpty#shadow" (PWild) (EVar "False"))
(DTypeSig true "get" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyVar "k") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyCon "Option") (TyVar "v"))))))
(DFunDef false "get" ((PVar "_k") (PCon "Tip")) (EVar "None"))
(DFunDef false "get" ((PVar "k") (PCon "Bin" PWild (PVar "k2") (PVar "v") (PVar "l") (PVar "r"))) (EMatch (EApp (EApp (EMethodRef "compare") (EVar "k")) (EVar "k2")) (arm (PCon "Lt") () (EApp (EApp (EDictApp "get") (EVar "k")) (EVar "l"))) (arm (PCon "Gt") () (EApp (EApp (EDictApp "get") (EVar "k")) (EVar "r"))) (arm (PCon "Eq") () (EApp (EVar "Some") (EVar "v")))))
(DImpl true "Index" ((TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyVar "k") (TyVar "v")) ((req "Ord" ((TyVar "k"))) (req "Debug" ((TyVar "k")))) ((im "index" ((PVar "m") (PVar "k")) (EMatch (EApp (EApp (EDictApp "get") (EVar "k")) (EVar "m")) (arm (PCon "Some" (PVar "v")) () (EVar "v")) (arm (PCon "None") () (EApp (EVar "indexError") (EBinOp "++" (EBinOp "++" (ELit (LString "key not found: ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "k")))) (ELit (LString "")))))))))
(DTypeSig true "has" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyVar "k") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyCon "Bool")))))
(DFunDef false "has" ((PVar "_k") (PCon "Tip")) (EVar "False"))
(DFunDef false "has" ((PVar "k") (PCon "Bin" PWild (PVar "k2") PWild (PVar "l") (PVar "r"))) (EMatch (EApp (EApp (EMethodRef "compare") (EVar "k")) (EVar "k2")) (arm (PCon "Lt") () (EApp (EApp (EDictApp "has") (EVar "k")) (EVar "l"))) (arm (PCon "Gt") () (EApp (EApp (EDictApp "has") (EVar "k")) (EVar "r"))) (arm (PCon "Eq") () (EVar "True"))))
(DTypeSig true "getOr" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyVar "v") (TyFun (TyVar "k") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyVar "v"))))))
(DFunDef false "getOr" ((PVar "d") (PVar "k") (PVar "m")) (ELetGroup ((lgb "go" (clause ((PCon "Tip")) (EVar "d")) (clause ((PCon "Bin" PWild (PVar "k2") (PVar "v") (PVar "l") (PVar "r"))) (EMatch (EApp (EApp (EMethodRef "compare") (EVar "k")) (EVar "k2")) (arm (PCon "Lt") () (EApp (EVar "go") (EVar "l"))) (arm (PCon "Gt") () (EApp (EVar "go") (EVar "r"))) (arm (PCon "Eq") () (EVar "v")))))) (EApp (EVar "go") (EVar "m"))))
(DTypeSig true "insert" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyVar "k") (TyFun (TyVar "v") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")))))))
(DFunDef false "insert" ((PVar "k") (PVar "v") (PCon "Tip")) (EApp (EApp (EVar "singleton") (EVar "k")) (EVar "v")))
(DFunDef false "insert" ((PVar "k") (PVar "v") (PCon "Bin" (PVar "s") (PVar "k2") (PVar "v2") (PVar "l") (PVar "r"))) (EMatch (EApp (EApp (EMethodRef "compare") (EVar "k")) (EVar "k2")) (arm (PCon "Lt") () (EApp (EApp (EApp (EApp (EVar "balanceL") (EVar "k2")) (EVar "v2")) (EApp (EApp (EApp (EDictApp "insert") (EVar "k")) (EVar "v")) (EVar "l"))) (EVar "r"))) (arm (PCon "Gt") () (EApp (EApp (EApp (EApp (EVar "balanceR") (EVar "k2")) (EVar "v2")) (EVar "l")) (EApp (EApp (EApp (EDictApp "insert") (EVar "k")) (EVar "v")) (EVar "r")))) (arm (PCon "Eq") () (EApp (EApp (EApp (EApp (EApp (EVar "Bin") (EVar "s")) (EVar "k")) (EVar "v")) (EVar "l")) (EVar "r")))))
(DTypeSig true "insertWith" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyFun (TyVar "v") (TyFun (TyVar "v") (TyEffect () (Some "e") (TyVar "v")))) (TyFun (TyVar "k") (TyFun (TyVar "v") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")))))))))
(DFunDef false "insertWith" ((PVar "_f") (PVar "k") (PVar "v") (PCon "Tip")) (EApp (EApp (EVar "singleton") (EVar "k")) (EVar "v")))
(DFunDef false "insertWith" ((PVar "f") (PVar "k") (PVar "v") (PCon "Bin" (PVar "s") (PVar "k2") (PVar "v2") (PVar "l") (PVar "r"))) (EMatch (EApp (EApp (EMethodRef "compare") (EVar "k")) (EVar "k2")) (arm (PCon "Lt") () (EApp (EApp (EApp (EApp (EVar "balanceL") (EVar "k2")) (EVar "v2")) (EApp (EApp (EApp (EApp (EDictApp "insertWith") (EVar "f")) (EVar "k")) (EVar "v")) (EVar "l"))) (EVar "r"))) (arm (PCon "Gt") () (EApp (EApp (EApp (EApp (EVar "balanceR") (EVar "k2")) (EVar "v2")) (EVar "l")) (EApp (EApp (EApp (EApp (EDictApp "insertWith") (EVar "f")) (EVar "k")) (EVar "v")) (EVar "r")))) (arm (PCon "Eq") () (EApp (EApp (EApp (EApp (EApp (EVar "Bin") (EVar "s")) (EVar "k2")) (EApp (EApp (EVar "f") (EVar "v")) (EVar "v2"))) (EVar "l")) (EVar "r")))))
(DTypeSig true "adjust" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyFun (TyVar "v") (TyEffect () (Some "e") (TyVar "v"))) (TyFun (TyVar "k") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))))))))
(DFunDef false "adjust" ((PVar "f") (PVar "k") (PVar "m")) (ELetGroup ((lgb "go" (clause ((PCon "Tip")) (EVar "Tip")) (clause ((PCon "Bin" (PVar "s") (PVar "k2") (PVar "v2") (PVar "l") (PVar "r"))) (EMatch (EApp (EApp (EMethodRef "compare") (EVar "k")) (EVar "k2")) (arm (PCon "Lt") () (EApp (EApp (EApp (EApp (EApp (EVar "Bin") (EVar "s")) (EVar "k2")) (EVar "v2")) (EApp (EVar "go") (EVar "l"))) (EVar "r"))) (arm (PCon "Gt") () (EApp (EApp (EApp (EApp (EApp (EVar "Bin") (EVar "s")) (EVar "k2")) (EVar "v2")) (EVar "l")) (EApp (EVar "go") (EVar "r")))) (arm (PCon "Eq") () (EApp (EApp (EApp (EApp (EApp (EVar "Bin") (EVar "s")) (EVar "k2")) (EApp (EVar "f") (EVar "v2"))) (EVar "l")) (EVar "r"))))))) (EApp (EVar "go") (EVar "m"))))
(DTypeSig true "alter" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyFun (TyApp (TyCon "Option") (TyVar "v")) (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyVar "v")))) (TyFun (TyVar "k") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))))))))
(DFunDef false "alter" ((PVar "f") (PVar "k") (PVar "m")) (ELetGroup ((lgb "go" (clause ((PCon "Tip")) (EMatch (EApp (EVar "f") (EVar "None")) (arm (PCon "None") () (EVar "Tip")) (arm (PCon "Some" (PVar "v")) () (EApp (EApp (EVar "singleton") (EVar "k")) (EVar "v"))))) (clause ((PCon "Bin" (PVar "s") (PVar "k2") (PVar "v2") (PVar "l") (PVar "r"))) (EMatch (EApp (EApp (EMethodRef "compare") (EVar "k")) (EVar "k2")) (arm (PCon "Lt") () (EApp (EApp (EApp (EApp (EVar "balance") (EVar "k2")) (EVar "v2")) (EApp (EVar "go") (EVar "l"))) (EVar "r"))) (arm (PCon "Gt") () (EApp (EApp (EApp (EApp (EVar "balance") (EVar "k2")) (EVar "v2")) (EVar "l")) (EApp (EVar "go") (EVar "r")))) (arm (PCon "Eq") () (EMatch (EApp (EVar "f") (EApp (EVar "Some") (EVar "v2"))) (arm (PCon "None") () (EApp (EApp (EVar "glue") (EVar "l")) (EVar "r"))) (arm (PCon "Some" (PVar "v")) () (EApp (EApp (EApp (EApp (EApp (EVar "Bin") (EVar "s")) (EVar "k2")) (EVar "v")) (EVar "l")) (EVar "r"))))))))) (EApp (EVar "go") (EVar "m"))))
(DTypeSig true "delete" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyVar "k") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))))))
(DFunDef false "delete" ((PVar "_k") (PCon "Tip")) (EVar "Tip"))
(DFunDef false "delete" ((PVar "k") (PCon "Bin" PWild (PVar "k2") (PVar "v2") (PVar "l") (PVar "r"))) (EMatch (EApp (EApp (EMethodRef "compare") (EVar "k")) (EVar "k2")) (arm (PCon "Lt") () (EApp (EApp (EApp (EApp (EVar "balanceR") (EVar "k2")) (EVar "v2")) (EApp (EApp (EDictApp "delete") (EVar "k")) (EVar "l"))) (EVar "r"))) (arm (PCon "Gt") () (EApp (EApp (EApp (EApp (EVar "balanceL") (EVar "k2")) (EVar "v2")) (EVar "l")) (EApp (EApp (EDictApp "delete") (EVar "k")) (EVar "r")))) (arm (PCon "Eq") () (EApp (EApp (EVar "glue") (EVar "l")) (EVar "r")))))
(DTypeSig false "glue" (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")))))
(DFunDef false "glue" ((PCon "Tip") (PVar "r")) (EVar "r"))
(DFunDef false "glue" ((PVar "l") (PCon "Tip")) (EVar "l"))
(DFunDef false "glue" ((PVar "l") (PVar "r")) (EIf (EBinOp ">" (EApp (EVar "size") (EVar "l")) (EApp (EVar "size") (EVar "r"))) (EApp (EApp (EVar "glueMax") (EVar "l")) (EVar "r")) (EIf (EVar "otherwise") (EApp (EApp (EVar "glueMin") (EVar "l")) (EVar "r")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "glueMax" (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")))))
(DFunDef false "glueMax" ((PVar "l") (PVar "r")) (EMatch (EApp (EVar "getMax") (EVar "l")) (arm (PCon "None") () (EVar "r")) (arm (PCon "Some" (PTuple (PVar "k") (PVar "v"))) () (EApp (EApp (EApp (EApp (EVar "balanceR") (EVar "k")) (EVar "v")) (EApp (EVar "deleteMax") (EVar "l"))) (EVar "r")))))
(DTypeSig false "glueMin" (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")))))
(DFunDef false "glueMin" ((PVar "l") (PVar "r")) (EMatch (EApp (EVar "getMin") (EVar "r")) (arm (PCon "None") () (EVar "l")) (arm (PCon "Some" (PTuple (PVar "k") (PVar "v"))) () (EApp (EApp (EApp (EApp (EVar "balanceL") (EVar "k")) (EVar "v")) (EVar "l")) (EApp (EVar "deleteMin") (EVar "r"))))))
(DTypeSig true "minView" (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyCon "Option") (TyTuple (TyVar "k") (TyVar "v") (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))))))
(DFunDef false "minView" ((PCon "Tip")) (EVar "None"))
(DFunDef false "minView" ((PVar "m")) (EMatch (EApp (EVar "getMin") (EVar "m")) (arm (PCon "None") () (EVar "None")) (arm (PCon "Some" (PTuple (PVar "k") (PVar "v"))) () (EApp (EVar "Some") (ETuple (EVar "k") (EVar "v") (EApp (EVar "deleteMin") (EVar "m")))))))
(DTypeSig true "maxView" (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyCon "Option") (TyTuple (TyVar "k") (TyVar "v") (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))))))
(DFunDef false "maxView" ((PCon "Tip")) (EVar "None"))
(DFunDef false "maxView" ((PVar "m")) (EMatch (EApp (EVar "getMax") (EVar "m")) (arm (PCon "None") () (EVar "None")) (arm (PCon "Some" (PTuple (PVar "k") (PVar "v"))) () (EApp (EVar "Some") (ETuple (EVar "k") (EVar "v") (EApp (EVar "deleteMax") (EVar "m")))))))
(DTypeSig true "getMin" (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyCon "Option") (TyTuple (TyVar "k") (TyVar "v")))))
(DFunDef false "getMin" ((PCon "Tip")) (EVar "None"))
(DFunDef false "getMin" ((PCon "Bin" PWild (PVar "k") (PVar "v") (PCon "Tip") PWild)) (EApp (EVar "Some") (ETuple (EVar "k") (EVar "v"))))
(DFunDef false "getMin" ((PCon "Bin" PWild PWild PWild (PVar "l") PWild)) (EApp (EVar "getMin") (EVar "l")))
(DTypeSig true "getMax" (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyCon "Option") (TyTuple (TyVar "k") (TyVar "v")))))
(DFunDef false "getMax" ((PCon "Tip")) (EVar "None"))
(DFunDef false "getMax" ((PCon "Bin" PWild (PVar "k") (PVar "v") PWild (PCon "Tip"))) (EApp (EVar "Some") (ETuple (EVar "k") (EVar "v"))))
(DFunDef false "getMax" ((PCon "Bin" PWild PWild PWild PWild (PVar "r"))) (EApp (EVar "getMax") (EVar "r")))
(DTypeSig true "deleteMin" (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))))
(DFunDef false "deleteMin" ((PCon "Tip")) (EVar "Tip"))
(DFunDef false "deleteMin" ((PCon "Bin" PWild PWild PWild (PCon "Tip") (PVar "r"))) (EVar "r"))
(DFunDef false "deleteMin" ((PCon "Bin" PWild (PVar "k") (PVar "v") (PVar "l") (PVar "r"))) (EApp (EApp (EApp (EApp (EVar "balanceR") (EVar "k")) (EVar "v")) (EApp (EVar "deleteMin") (EVar "l"))) (EVar "r")))
(DTypeSig true "deleteMax" (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))))
(DFunDef false "deleteMax" ((PCon "Tip")) (EVar "Tip"))
(DFunDef false "deleteMax" ((PCon "Bin" PWild PWild PWild (PVar "l") (PCon "Tip"))) (EVar "l"))
(DFunDef false "deleteMax" ((PCon "Bin" PWild (PVar "k") (PVar "v") (PVar "l") (PVar "r"))) (EApp (EApp (EApp (EApp (EVar "balanceL") (EVar "k")) (EVar "v")) (EVar "l")) (EApp (EVar "deleteMax") (EVar "r"))))
(DTypeSig true "foldRightWithKey" (TyFun (TyFun (TyVar "k") (TyFun (TyVar "v") (TyFun (TyVar "b") (TyEffect () (Some "e") (TyVar "b"))))) (TyFun (TyVar "b") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyEffect () (Some "e") (TyVar "b"))))))
(DFunDef false "foldRightWithKey" ((PVar "_f") (PVar "z") (PCon "Tip")) (EVar "z"))
(DFunDef false "foldRightWithKey" ((PVar "f") (PVar "z") (PCon "Bin" PWild (PVar "k") (PVar "v") (PVar "l") (PVar "r"))) (EApp (EApp (EApp (EVar "foldRightWithKey") (EVar "f")) (EApp (EApp (EApp (EVar "f") (EVar "k")) (EVar "v")) (EApp (EApp (EApp (EVar "foldRightWithKey") (EVar "f")) (EVar "z")) (EVar "r")))) (EVar "l")))
(DTypeSig true "foldWithKey" (TyFun (TyFun (TyVar "b") (TyFun (TyVar "k") (TyFun (TyVar "v") (TyEffect () (Some "e") (TyVar "b"))))) (TyFun (TyVar "b") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyEffect () (Some "e") (TyVar "b"))))))
(DFunDef false "foldWithKey" ((PVar "_f") (PVar "z") (PCon "Tip")) (EVar "z"))
(DFunDef false "foldWithKey" ((PVar "f") (PVar "z") (PCon "Bin" PWild (PVar "k") (PVar "v") (PVar "l") (PVar "r"))) (EApp (EApp (EApp (EVar "foldWithKey") (EVar "f")) (EApp (EApp (EApp (EVar "f") (EApp (EApp (EApp (EVar "foldWithKey") (EVar "f")) (EVar "z")) (EVar "l"))) (EVar "k")) (EVar "v"))) (EVar "r")))
(DTypeSig true "entries" (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "v")))))
(DFunDef false "entries" ((PVar "m")) (EApp (EApp (EVar "entriesOnto") (EVar "m")) (EListLit)))
(DTypeSig false "entriesOnto" (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "v"))) (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "v"))))))
(DFunDef false "entriesOnto" ((PCon "Tip") (PVar "acc")) (EVar "acc"))
(DFunDef false "entriesOnto" ((PCon "Bin" PWild (PVar "k") (PVar "v") (PVar "l") (PVar "r")) (PVar "acc")) (EApp (EApp (EVar "entriesOnto") (EVar "l")) (EBinOp "::" (ETuple (EVar "k") (EVar "v")) (EApp (EApp (EVar "entriesOnto") (EVar "r")) (EVar "acc")))))
(DTypeSig true "entriesFrom" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyCon "Option") (TyVar "k")) (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "v"))))))))
(DFunDef false "entriesFrom" ((PVar "start") (PVar "limit") (PVar "m")) (EBlock (DoLet false false (PCon "Scan" (PVar "taken") PWild PWild) (EApp (EApp (EApp (EDictApp "scanFrom") (EVar "start")) (EVar "m")) (EApp (EVar "scanStart") (EVar "limit")))) (DoExpr (EApp (EVar "reverse") (EVar "taken")))))
(DData Private "Enum" ("k" "v") ((variant "End" (ConPos)) (variant "More" (ConPos (TyVar "k") (TyVar "v") (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Enum") (TyVar "k")) (TyVar "v"))))) ())
(DTypeSig false "consEnum" (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Enum") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Enum") (TyVar "k")) (TyVar "v")))))
(DFunDef false "consEnum" ((PCon "Tip") (PVar "e")) (EVar "e"))
(DFunDef false "consEnum" ((PCon "Bin" PWild (PVar "k") (PVar "v") (PVar "l") (PVar "r")) (PVar "e")) (EApp (EApp (EVar "consEnum") (EVar "l")) (EApp (EApp (EApp (EApp (EVar "More") (EVar "k")) (EVar "v")) (EVar "r")) (EVar "e"))))
(DTypeSig false "consEnumFrom" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyVar "k") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Enum") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Enum") (TyVar "k")) (TyVar "v")))))))
(DFunDef false "consEnumFrom" (PWild (PCon "Tip") (PVar "e")) (EVar "e"))
(DFunDef false "consEnumFrom" ((PVar "from") (PCon "Bin" PWild (PVar "k") (PVar "v") (PVar "l") (PVar "r")) (PVar "e")) (EIf (EBinOp "<" (EVar "k") (EVar "from")) (EApp (EApp (EApp (EDictApp "consEnumFrom") (EVar "from")) (EVar "r")) (EVar "e")) (EApp (EApp (EApp (EDictApp "consEnumFrom") (EVar "from")) (EVar "l")) (EApp (EApp (EApp (EApp (EVar "More") (EVar "k")) (EVar "v")) (EVar "r")) (EVar "e")))))
(DTypeSig false "stepEnum" (TyFun (TyFun (TyCon "Unit") (TyApp (TyApp (TyCon "Enum") (TyVar "k")) (TyVar "v"))) (TyApp (TyCon "Option") (TyTuple (TyTuple (TyVar "k") (TyVar "v")) (TyFun (TyCon "Unit") (TyApp (TyApp (TyCon "Enum") (TyVar "k")) (TyVar "v")))))))
(DFunDef false "stepEnum" ((PVar "pending")) (EMatch (EApp (EVar "pending") (ELit LUnit)) (arm (PCon "End") () (EVar "None")) (arm (PCon "More" (PVar "k") (PVar "v") (PVar "r") (PVar "e")) () (EApp (EVar "Some") (ETuple (ETuple (EVar "k") (EVar "v")) (ELam (PWild) (EApp (EApp (EVar "consEnum") (EVar "r")) (EVar "e"))))))))
(DTypeSig true "toSeq" (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyCon "Seq") (TyTuple (TyVar "k") (TyVar "v")))))
(DFunDef false "toSeq" ((PVar "m")) (EApp (EApp (EVar "unfold") (EVar "stepEnum")) (ELam (PWild) (EApp (EApp (EVar "consEnum") (EVar "m")) (EVar "End")))))
(DTypeSig true "toSeqFrom" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyVar "k") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyCon "Seq") (TyTuple (TyVar "k") (TyVar "v")))))))
(DFunDef false "toSeqFrom" ((PVar "from") (PVar "m")) (EApp (EApp (EVar "unfold") (EVar "stepEnum")) (ELam (PWild) (EApp (EApp (EApp (EDictApp "consEnumFrom") (EVar "from")) (EVar "m")) (EVar "End")))))
(DData Private "Scan" ("k" "v") ((variant "Scan" (ConPos (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "v"))) (TyApp (TyCon "Option") (TyCon "Int")) (TyCon "Bool")))) ())
(DTypeSig false "scanDone" (TyFun (TyApp (TyApp (TyCon "Scan") (TyVar "k")) (TyVar "v")) (TyCon "Bool")))
(DFunDef false "scanDone" ((PCon "Scan" PWild PWild (PVar "done"))) (EVar "done"))
(DTypeSig false "scanStart" (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyApp (TyApp (TyCon "Scan") (TyVar "k")) (TyVar "v"))))
(DFunDef false "scanStart" ((PCon "None")) (EApp (EApp (EApp (EVar "Scan") (EListLit)) (EVar "None")) (EVar "False")))
(DFunDef false "scanStart" ((PCon "Some" (PVar "limit"))) (EApp (EApp (EApp (EVar "Scan") (EListLit)) (EApp (EVar "Some") (EVar "limit"))) (EBinOp "<=" (EVar "limit") (ELit (LInt 0)))))
(DTypeSig false "takeEntry" (TyFun (TyVar "k") (TyFun (TyVar "v") (TyFun (TyApp (TyApp (TyCon "Scan") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Scan") (TyVar "k")) (TyVar "v"))))))
(DFunDef false "takeEntry" ((PVar "k") (PVar "v") (PCon "Scan" (PVar "taken") (PVar "remaining") PWild)) (EBlock (DoLet false false (PVar "kept") (EBinOp "::" (ETuple (EVar "k") (EVar "v")) (EVar "taken"))) (DoExpr (EMatch (EVar "remaining") (arm (PCon "None") () (EApp (EApp (EApp (EVar "Scan") (EVar "kept")) (EVar "None")) (EVar "False"))) (arm (PCon "Some" (PVar "left")) () (EApp (EApp (EApp (EVar "Scan") (EVar "kept")) (EApp (EVar "Some") (EBinOp "-" (EVar "left") (ELit (LInt 1))))) (EBinOp "<=" (EVar "left") (ELit (LInt 1)))))))))
(DTypeSig false "belowBound" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyVar "k") (TyFun (TyApp (TyCon "Option") (TyVar "k")) (TyCon "Bool")))))
(DFunDef false "belowBound" (PWild (PCon "None")) (EVar "False"))
(DFunDef false "belowBound" ((PVar "k") (PCon "Some" (PVar "bound"))) (EApp (EApp (EMethodRef "lt") (EVar "k")) (EVar "bound")))
(DTypeSig false "scanFrom" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyCon "Option") (TyVar "k")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Scan") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Scan") (TyVar "k")) (TyVar "v")))))))
(DFunDef false "scanFrom" (PWild (PCon "Tip") (PVar "scan")) (EVar "scan"))
(DFunDef false "scanFrom" ((PVar "lo") (PCon "Bin" PWild (PVar "k") (PVar "v") (PVar "l") (PVar "r")) (PVar "scan")) (EIf (EApp (EVar "scanDone") (EVar "scan")) (EVar "scan") (EIf (EApp (EApp (EDictApp "belowBound") (EVar "k")) (EVar "lo")) (EApp (EApp (EApp (EDictApp "scanFrom") (EVar "lo")) (EVar "r")) (EVar "scan")) (EBlock (DoLet false false (PVar "afterLeft") (EApp (EApp (EApp (EDictApp "scanFrom") (EVar "lo")) (EVar "l")) (EVar "scan"))) (DoExpr (EIf (EApp (EVar "scanDone") (EVar "afterLeft")) (EVar "afterLeft") (EApp (EApp (EApp (EDictApp "scanFrom") (EVar "None")) (EVar "r")) (EApp (EApp (EApp (EVar "takeEntry") (EVar "k")) (EVar "v")) (EVar "afterLeft")))))))))
(DTypeSig true "keys" (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyCon "List") (TyVar "k"))))
(DFunDef false "keys" ((PVar "m")) (EApp (EApp (EVar "keysOnto") (EVar "m")) (EListLit)))
(DTypeSig false "keysOnto" (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyCon "List") (TyVar "k")) (TyApp (TyCon "List") (TyVar "k")))))
(DFunDef false "keysOnto" ((PCon "Tip") (PVar "acc")) (EVar "acc"))
(DFunDef false "keysOnto" ((PCon "Bin" PWild (PVar "k") PWild (PVar "l") (PVar "r")) (PVar "acc")) (EApp (EApp (EVar "keysOnto") (EVar "l")) (EBinOp "::" (EVar "k") (EApp (EApp (EVar "keysOnto") (EVar "r")) (EVar "acc")))))
(DTypeSig true "values" (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyCon "List") (TyVar "v"))))
(DFunDef false "values" ((PVar "m")) (EApp (EApp (EVar "valuesOnto") (EVar "m")) (EListLit)))
(DTypeSig false "valuesOnto" (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyCon "List") (TyVar "v")) (TyApp (TyCon "List") (TyVar "v")))))
(DFunDef false "valuesOnto" ((PCon "Tip") (PVar "acc")) (EVar "acc"))
(DFunDef false "valuesOnto" ((PCon "Bin" PWild PWild (PVar "v") (PVar "l") (PVar "r")) (PVar "acc")) (EApp (EApp (EVar "valuesOnto") (EVar "l")) (EBinOp "::" (EVar "v") (EApp (EApp (EVar "valuesOnto") (EVar "r")) (EVar "acc")))))
(DTypeSig true "mapWithKey" (TyFun (TyFun (TyVar "k") (TyFun (TyVar "v") (TyEffect () (Some "e") (TyVar "w")))) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "w"))))))
(DFunDef false "mapWithKey" ((PVar "_f") (PCon "Tip")) (EVar "Tip"))
(DFunDef false "mapWithKey" ((PVar "f") (PCon "Bin" (PVar "s") (PVar "k") (PVar "v") (PVar "l") (PVar "r"))) (EBlock (DoLet false false (PVar "l2") (EApp (EApp (EVar "mapWithKey") (EVar "f")) (EVar "l"))) (DoLet false false (PVar "w") (EApp (EApp (EVar "f") (EVar "k")) (EVar "v"))) (DoLet false false (PVar "r2") (EApp (EApp (EVar "mapWithKey") (EVar "f")) (EVar "r"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "Bin") (EVar "s")) (EVar "k")) (EVar "w")) (EVar "l2")) (EVar "r2")))))
(DTypeSig true "mapKeys" (TyConstrained ((cstr "Ord" (TyVar "j"))) (TyFun (TyFun (TyVar "k") (TyEffect () (Some "e") (TyVar "j"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Map") (TyVar "j")) (TyVar "v")))))))
(DFunDef false "mapKeys" ((PVar "f") (PVar "m")) (EApp (EDictApp "fromList") (EApp (EVar "reverse") (EApp (EApp (EApp (EVar "foldWithKey") (ELam ((PVar "acc") (PVar "k") (PVar "v")) (EBinOp "::" (ETuple (EApp (EVar "f") (EVar "k")) (EVar "v")) (EVar "acc")))) (EListLit)) (EVar "m")))))
(DTypeSig false "insertMin" (TyFun (TyVar "k") (TyFun (TyVar "v") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))))))
(DFunDef false "insertMin" ((PVar "k") (PVar "v") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PCon "Tip")) (EApp (EApp (EVar "singleton") (EVar "k")) (EVar "v"))) (clause ((PCon "Bin" PWild (PVar "k2") (PVar "v2") (PVar "l") (PVar "r"))) (EApp (EApp (EApp (EApp (EVar "balanceL") (EVar "k2")) (EVar "v2")) (EApp (EVar "go") (EVar "l"))) (EVar "r"))))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "insertMax" (TyFun (TyVar "k") (TyFun (TyVar "v") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))))))
(DFunDef false "insertMax" ((PVar "k") (PVar "v") (PVar "m0")) (ELetGroup ((lgb "go" (clause ((PCon "Tip")) (EApp (EApp (EVar "singleton") (EVar "k")) (EVar "v"))) (clause ((PCon "Bin" PWild (PVar "k2") (PVar "v2") (PVar "l") (PVar "r"))) (EApp (EApp (EApp (EApp (EVar "balanceR") (EVar "k2")) (EVar "v2")) (EVar "l")) (EApp (EVar "go") (EVar "r")))))) (EApp (EVar "go") (EVar "m0"))))
(DTypeSig false "link" (TyFun (TyVar "k") (TyFun (TyVar "v") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")))))))
(DFunDef false "link" ((PVar "k") (PVar "v") (PVar "m0") (PVar "r0")) (ELetGroup ((lgb "go" (clause ((PCon "Tip") (PVar "r")) (EApp (EApp (EApp (EVar "insertMin") (EVar "k")) (EVar "v")) (EVar "r"))) (clause ((PVar "l") (PCon "Tip")) (EApp (EApp (EApp (EVar "insertMax") (EVar "k")) (EVar "v")) (EVar "l"))) (clause ((PAs "l" (PCon "Bin" (PVar "sl") (PVar "kl") (PVar "vl") (PVar "ll") (PVar "rl"))) (PAs "r" (PCon "Bin" (PVar "sr") (PVar "kr") (PVar "vr") (PVar "lr") (PVar "rr")))) (EIf (EBinOp "<" (EBinOp "*" (ELit (LInt 3)) (EVar "sl")) (EVar "sr")) (EApp (EApp (EApp (EApp (EVar "balance") (EVar "kr")) (EVar "vr")) (EApp (EApp (EVar "go") (EVar "l")) (EVar "lr"))) (EVar "rr")) (EIf (EBinOp "<" (EBinOp "*" (ELit (LInt 3)) (EVar "sr")) (EVar "sl")) (EApp (EApp (EApp (EApp (EVar "balance") (EVar "kl")) (EVar "vl")) (EVar "ll")) (EApp (EApp (EVar "go") (EVar "rl")) (EVar "r"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "bin") (EVar "k")) (EVar "v")) (EVar "l")) (EVar "r")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EApp (EVar "go") (EVar "m0")) (EVar "r0"))))
(DTypeSig false "link2" (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")))))
(DFunDef false "link2" ((PCon "Tip") (PVar "r")) (EVar "r"))
(DFunDef false "link2" ((PVar "l") (PCon "Tip")) (EVar "l"))
(DFunDef false "link2" ((PAs "l" (PCon "Bin" (PVar "sl") (PVar "kl") (PVar "vl") (PVar "ll") (PVar "rl"))) (PAs "r" (PCon "Bin" (PVar "sr") (PVar "kr") (PVar "vr") (PVar "lr") (PVar "rr")))) (EIf (EBinOp "<" (EBinOp "*" (ELit (LInt 3)) (EVar "sl")) (EVar "sr")) (EApp (EApp (EApp (EApp (EVar "balance") (EVar "kr")) (EVar "vr")) (EApp (EApp (EVar "link2") (EVar "l")) (EVar "lr"))) (EVar "rr")) (EIf (EBinOp "<" (EBinOp "*" (ELit (LInt 3)) (EVar "sr")) (EVar "sl")) (EApp (EApp (EApp (EApp (EVar "balance") (EVar "kl")) (EVar "vl")) (EVar "ll")) (EApp (EApp (EVar "link2") (EVar "rl")) (EVar "r"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "glue") (EVar "l")) (EVar "r")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "splitAt" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyVar "k") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyTuple (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")))))))
(DFunDef false "splitAt" ((PVar "_k") (PCon "Tip")) (ETuple (EVar "Tip") (EVar "Tip")))
(DFunDef false "splitAt" ((PVar "k") (PCon "Bin" PWild (PVar "k2") (PVar "v2") (PVar "l") (PVar "r"))) (EMatch (EApp (EApp (EMethodRef "compare") (EVar "k")) (EVar "k2")) (arm (PCon "Lt") () (EBlock (DoLet false false (PTuple (PVar "below") (PVar "above")) (EApp (EApp (EDictApp "splitAt") (EVar "k")) (EVar "l"))) (DoExpr (ETuple (EVar "below") (EApp (EApp (EApp (EApp (EVar "link") (EVar "k2")) (EVar "v2")) (EVar "above")) (EVar "r")))))) (arm (PCon "Gt") () (EBlock (DoLet false false (PTuple (PVar "below") (PVar "above")) (EApp (EApp (EDictApp "splitAt") (EVar "k")) (EVar "r"))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EVar "link") (EVar "k2")) (EVar "v2")) (EVar "l")) (EVar "below")) (EVar "above"))))) (arm (PCon "Eq") () (ETuple (EVar "l") (EVar "r")))))
(DTypeSig true "split" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyVar "k") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyTuple (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyCon "Option") (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")))))))
(DFunDef false "split" ((PVar "_k") (PCon "Tip")) (ETuple (EVar "Tip") (EVar "None") (EVar "Tip")))
(DFunDef false "split" ((PVar "k") (PCon "Bin" PWild (PVar "k2") (PVar "v2") (PVar "l") (PVar "r"))) (EMatch (EApp (EApp (EMethodRef "compare") (EVar "k")) (EVar "k2")) (arm (PCon "Lt") () (EBlock (DoLet false false (PTuple (PVar "below") (PVar "found") (PVar "above")) (EApp (EApp (EDictApp "split") (EVar "k")) (EVar "l"))) (DoExpr (ETuple (EVar "below") (EVar "found") (EApp (EApp (EApp (EApp (EVar "link") (EVar "k2")) (EVar "v2")) (EVar "above")) (EVar "r")))))) (arm (PCon "Gt") () (EBlock (DoLet false false (PTuple (PVar "below") (PVar "found") (PVar "above")) (EApp (EApp (EDictApp "split") (EVar "k")) (EVar "r"))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EVar "link") (EVar "k2")) (EVar "v2")) (EVar "l")) (EVar "below")) (EVar "found") (EVar "above"))))) (arm (PCon "Eq") () (ETuple (EVar "l") (EApp (EVar "Some") (EVar "v2")) (EVar "r")))))
(DTypeSig true "filterWithKey" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyFun (TyVar "k") (TyFun (TyVar "v") (TyEffect () (Some "e") (TyCon "Bool")))) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")))))))
(DFunDef false "filterWithKey" ((PVar "_p") (PCon "Tip")) (EVar "Tip"))
(DFunDef false "filterWithKey" ((PVar "p") (PCon "Bin" PWild (PVar "k") (PVar "v") (PVar "l") (PVar "r"))) (EBlock (DoLet false false (PVar "l2") (EApp (EApp (EDictApp "filterWithKey") (EVar "p")) (EVar "l"))) (DoLet false false (PVar "keep") (EApp (EApp (EVar "p") (EVar "k")) (EVar "v"))) (DoLet false false (PVar "r2") (EApp (EApp (EDictApp "filterWithKey") (EVar "p")) (EVar "r"))) (DoExpr (EIf (EVar "keep") (EApp (EApp (EApp (EApp (EVar "link") (EVar "k")) (EVar "v")) (EVar "l2")) (EVar "r2")) (EApp (EApp (EVar "link2") (EVar "l2")) (EVar "r2"))))))
(DTypeSig true "partition" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyFun (TyVar "v") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyEffect () (Some "e") (TyTuple (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))))))))
(DFunDef false "partition" ((PVar "p") (PVar "m")) (EApp (EApp (EDictApp "partitionWithKey") (ELam (PWild (PVar "v")) (EApp (EVar "p") (EVar "v")))) (EVar "m")))
(DTypeSig true "partitionWithKey" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyFun (TyVar "k") (TyFun (TyVar "v") (TyEffect () (Some "e") (TyCon "Bool")))) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyEffect () (Some "e") (TyTuple (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))))))))
(DFunDef false "partitionWithKey" ((PVar "_p") (PCon "Tip")) (ETuple (EVar "Tip") (EVar "Tip")))
(DFunDef false "partitionWithKey" ((PVar "p") (PCon "Bin" PWild (PVar "k") (PVar "v") (PVar "l") (PVar "r"))) (EBlock (DoLet false false (PTuple (PVar "lyes") (PVar "lno")) (EApp (EApp (EDictApp "partitionWithKey") (EVar "p")) (EVar "l"))) (DoLet false false (PVar "keep") (EApp (EApp (EVar "p") (EVar "k")) (EVar "v"))) (DoLet false false (PTuple (PVar "ryes") (PVar "rno")) (EApp (EApp (EDictApp "partitionWithKey") (EVar "p")) (EVar "r"))) (DoExpr (EIf (EVar "keep") (ETuple (EApp (EApp (EApp (EApp (EVar "link") (EVar "k")) (EVar "v")) (EVar "lyes")) (EVar "ryes")) (EApp (EApp (EVar "link2") (EVar "lno")) (EVar "rno"))) (ETuple (EApp (EApp (EVar "link2") (EVar "lyes")) (EVar "ryes")) (EApp (EApp (EApp (EApp (EVar "link") (EVar "k")) (EVar "v")) (EVar "lno")) (EVar "rno")))))))
(DTypeSig true "restrictKeys" (TyConstrained ((cstr "Foldable" (TyVar "t")) (cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyVar "t") (TyVar "k")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))))))
(DFunDef false "restrictKeys" ((PVar "keys") (PVar "m")) (ELetGroup ((lgb "keep" (clause ((PVar "acc") (PVar "k")) (EMatch (EApp (EApp (EDictApp "get") (EVar "k")) (EVar "m")) (arm (PCon "Some" (PVar "v")) () (EApp (EApp (EApp (EDictApp "insert") (EVar "k")) (EVar "v")) (EVar "acc"))) (arm (PCon "None") () (EVar "acc")))))) (EApp (EApp (EApp (EMethodRef "fold") (EVar "keep")) (EVar "Tip")) (EVar "keys"))))
(DTypeSig true "withoutKeys" (TyConstrained ((cstr "Foldable" (TyVar "t")) (cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyVar "t") (TyVar "k")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))))))
(DFunDef false "withoutKeys" ((PVar "keys") (PVar "m")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "k")) (EApp (EApp (EDictApp "delete") (EVar "k")) (EVar "acc")))) (EVar "m")) (EVar "keys")))
(DTypeSig true "getBelow" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyVar "k") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyCon "Option") (TyTuple (TyVar "k") (TyVar "v")))))))
(DFunDef false "getBelow" ((PVar "k") (PVar "m")) (ELetGroup ((lgb "go" (clause ((PVar "best") (PCon "Tip")) (EVar "best")) (clause ((PVar "best") (PCon "Bin" PWild (PVar "k2") (PVar "v") (PVar "l") (PVar "r"))) (EMatch (EApp (EApp (EMethodRef "compare") (EVar "k")) (EVar "k2")) (arm (PCon "Gt") () (EApp (EApp (EVar "go") (EApp (EVar "Some") (ETuple (EVar "k2") (EVar "v")))) (EVar "r"))) (arm PWild () (EApp (EApp (EVar "go") (EVar "best")) (EVar "l"))))))) (EApp (EApp (EVar "go") (EVar "None")) (EVar "m"))))
(DTypeSig true "getAtMost" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyVar "k") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyCon "Option") (TyTuple (TyVar "k") (TyVar "v")))))))
(DFunDef false "getAtMost" ((PVar "k") (PVar "m")) (ELetGroup ((lgb "go" (clause ((PVar "best") (PCon "Tip")) (EVar "best")) (clause ((PVar "best") (PCon "Bin" PWild (PVar "k2") (PVar "v") (PVar "l") (PVar "r"))) (EMatch (EApp (EApp (EMethodRef "compare") (EVar "k")) (EVar "k2")) (arm (PCon "Lt") () (EApp (EApp (EVar "go") (EVar "best")) (EVar "l"))) (arm (PCon "Eq") () (EApp (EVar "Some") (ETuple (EVar "k2") (EVar "v")))) (arm (PCon "Gt") () (EApp (EApp (EVar "go") (EApp (EVar "Some") (ETuple (EVar "k2") (EVar "v")))) (EVar "r"))))))) (EApp (EApp (EVar "go") (EVar "None")) (EVar "m"))))
(DTypeSig true "getAtLeast" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyVar "k") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyCon "Option") (TyTuple (TyVar "k") (TyVar "v")))))))
(DFunDef false "getAtLeast" ((PVar "k") (PVar "m")) (ELetGroup ((lgb "go" (clause ((PVar "best") (PCon "Tip")) (EVar "best")) (clause ((PVar "best") (PCon "Bin" PWild (PVar "k2") (PVar "v") (PVar "l") (PVar "r"))) (EMatch (EApp (EApp (EMethodRef "compare") (EVar "k")) (EVar "k2")) (arm (PCon "Lt") () (EApp (EApp (EVar "go") (EApp (EVar "Some") (ETuple (EVar "k2") (EVar "v")))) (EVar "l"))) (arm (PCon "Eq") () (EApp (EVar "Some") (ETuple (EVar "k2") (EVar "v")))) (arm (PCon "Gt") () (EApp (EApp (EVar "go") (EVar "best")) (EVar "r"))))))) (EApp (EApp (EVar "go") (EVar "None")) (EVar "m"))))
(DTypeSig true "getAbove" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyVar "k") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyCon "Option") (TyTuple (TyVar "k") (TyVar "v")))))))
(DFunDef false "getAbove" ((PVar "k") (PVar "m")) (ELetGroup ((lgb "go" (clause ((PVar "best") (PCon "Tip")) (EVar "best")) (clause ((PVar "best") (PCon "Bin" PWild (PVar "k2") (PVar "v") (PVar "l") (PVar "r"))) (EMatch (EApp (EApp (EMethodRef "compare") (EVar "k")) (EVar "k2")) (arm (PCon "Lt") () (EApp (EApp (EVar "go") (EApp (EVar "Some") (ETuple (EVar "k2") (EVar "v")))) (EVar "l"))) (arm PWild () (EApp (EApp (EVar "go") (EVar "best")) (EVar "r"))))))) (EApp (EApp (EVar "go") (EVar "None")) (EVar "m"))))
(DTypeSig true "union" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))))))
(DFunDef false "union" ((PCon "Tip") (PVar "b")) (EVar "b"))
(DFunDef false "union" ((PVar "a") (PCon "Tip")) (EVar "a"))
(DFunDef false "union" ((PVar "a") (PVar "b")) (EIf (EBinOp "<=" (EBinOp "*" (EApp (EVar "size") (EVar "b")) (ELit (LInt 16))) (EApp (EVar "size") (EVar "a"))) (EApp (EApp (EApp (EVar "foldWithKey") (ELam ((PVar "acc") (PVar "k") (PVar "v")) (EApp (EApp (EApp (EDictApp "insertAbsent") (EVar "k")) (EVar "v")) (EVar "acc")))) (EVar "a")) (EVar "b")) (EIf (EBinOp "<=" (EBinOp "*" (EApp (EVar "size") (EVar "a")) (ELit (LInt 16))) (EApp (EVar "size") (EVar "b"))) (EApp (EApp (EApp (EVar "foldWithKey") (ELam ((PVar "acc") (PVar "k") (PVar "v")) (EApp (EApp (EApp (EDictApp "insert") (EVar "k")) (EVar "v")) (EVar "acc")))) (EVar "b")) (EVar "a")) (EIf (EVar "otherwise") (EApp (EApp (EDictApp "unionSplit") (EVar "a")) (EVar "b")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "insertAbsent" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyVar "k") (TyFun (TyVar "v") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")))))))
(DFunDef false "insertAbsent" ((PVar "k") (PVar "v") (PVar "m0")) (ELetGroup ((lgb "go" (clause ((PCon "Tip")) (EApp (EApp (EVar "singleton") (EVar "k")) (EVar "v"))) (clause ((PAs "m" (PCon "Bin" PWild (PVar "k2") (PVar "v2") (PVar "l") (PVar "r")))) (EMatch (EApp (EApp (EMethodRef "compare") (EVar "k")) (EVar "k2")) (arm (PCon "Lt") () (EApp (EApp (EApp (EApp (EVar "balanceL") (EVar "k2")) (EVar "v2")) (EApp (EVar "go") (EVar "l"))) (EVar "r"))) (arm (PCon "Gt") () (EApp (EApp (EApp (EApp (EVar "balanceR") (EVar "k2")) (EVar "v2")) (EVar "l")) (EApp (EVar "go") (EVar "r")))) (arm (PCon "Eq") () (EVar "m")))))) (EApp (EVar "go") (EVar "m0"))))
(DTypeSig false "unionSplit" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))))))
(DFunDef false "unionSplit" ((PCon "Tip") (PVar "b")) (EVar "b"))
(DFunDef false "unionSplit" ((PVar "a") (PCon "Tip")) (EVar "a"))
(DFunDef false "unionSplit" ((PCon "Bin" PWild (PVar "k") (PVar "v") (PVar "l") (PVar "r")) (PVar "b")) (EBlock (DoLet false false (PTuple (PVar "bl") (PVar "br")) (EApp (EApp (EDictApp "splitAt") (EVar "k")) (EVar "b"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "link") (EVar "k")) (EVar "v")) (EApp (EApp (EDictApp "unionSplit") (EVar "l")) (EVar "bl"))) (EApp (EApp (EDictApp "unionSplit") (EVar "r")) (EVar "br"))))))
(DTypeSig true "unions" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")))))
(DFunDef false "unions" ((PVar "ms")) (EApp (EApp (EDictApp "unionsFrom") (EVar "Tip")) (EVar "ms")))
(DTypeSig false "unionsFrom" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))))))
(DFunDef false "unionsFrom" ((PVar "acc") (PList)) (EVar "acc"))
(DFunDef false "unionsFrom" ((PVar "acc") (PVar "ms")) (EMatch (EApp (EApp (EApp (EDictApp "unionsChunk") (ELit (LInt 1024))) (EVar "acc")) (EVar "ms")) (arm (PTuple (PVar "acc2") (PVar "rest")) () (EApp (EApp (EDictApp "unionsFrom") (EVar "acc2")) (EVar "rest")))))
(DTypeSig false "unionsChunk" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))) (TyTuple (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")))))))))
(DFunDef false "unionsChunk" (PWild (PVar "acc") (PList)) (ETuple (EVar "acc") (EListLit)))
(DFunDef false "unionsChunk" ((PLit (LInt 0)) (PVar "acc") (PVar "ms")) (ETuple (EVar "acc") (EVar "ms")))
(DFunDef false "unionsChunk" ((PVar "k") (PVar "acc") (PCons (PVar "m") (PVar "rest"))) (EApp (EApp (EApp (EDictApp "unionsChunk") (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EApp (EApp (EDictApp "union") (EVar "acc")) (EVar "m"))) (EVar "rest")))
(DTypeSig true "unionWith" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyFun (TyVar "v") (TyFun (TyVar "v") (TyEffect () (Some "e") (TyVar "v")))) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))))))))
(DFunDef false "unionWith" ((PVar "_f") (PCon "Tip") (PVar "b")) (EVar "b"))
(DFunDef false "unionWith" ((PVar "_f") (PVar "a") (PCon "Tip")) (EVar "a"))
(DFunDef false "unionWith" ((PVar "f") (PVar "a") (PVar "b")) (EIf (EBinOp "<=" (EBinOp "*" (EApp (EVar "size") (EVar "b")) (ELit (LInt 16))) (EApp (EVar "size") (EVar "a"))) (EApp (EApp (EApp (EVar "foldWithKey") (ELam ((PVar "acc") (PVar "k") (PVar "w")) (EApp (EApp (EApp (EApp (EDictApp "insertWith") (ELam ((PVar "x") (PVar "y")) (EApp (EApp (EVar "f") (EVar "y")) (EVar "x")))) (EVar "k")) (EVar "w")) (EVar "acc")))) (EVar "a")) (EVar "b")) (EIf (EBinOp "<=" (EBinOp "*" (EApp (EVar "size") (EVar "a")) (ELit (LInt 16))) (EApp (EVar "size") (EVar "b"))) (EApp (EApp (EApp (EVar "foldWithKey") (ELam ((PVar "acc") (PVar "k") (PVar "v")) (EApp (EApp (EApp (EApp (EDictApp "setWith") (EVar "f")) (EVar "k")) (EVar "v")) (EVar "acc")))) (EVar "b")) (EVar "a")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EDictApp "unionWithSplit") (EVar "f")) (EVar "a")) (EVar "b")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "setWith" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyFun (TyVar "v") (TyFun (TyVar "v") (TyEffect () (Some "e") (TyVar "v")))) (TyFun (TyVar "k") (TyFun (TyVar "v") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")))))))))
(DFunDef false "setWith" ((PVar "f") (PVar "k") (PVar "v") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PCon "Tip")) (EApp (EApp (EVar "singleton") (EVar "k")) (EVar "v"))) (clause ((PCon "Bin" (PVar "s") (PVar "k2") (PVar "v2") (PVar "l") (PVar "r"))) (EMatch (EApp (EApp (EMethodRef "compare") (EVar "k")) (EVar "k2")) (arm (PCon "Lt") () (EApp (EApp (EApp (EApp (EVar "balanceL") (EVar "k2")) (EVar "v2")) (EApp (EVar "go") (EVar "l"))) (EVar "r"))) (arm (PCon "Gt") () (EApp (EApp (EApp (EApp (EVar "balanceR") (EVar "k2")) (EVar "v2")) (EVar "l")) (EApp (EVar "go") (EVar "r")))) (arm (PCon "Eq") () (EApp (EApp (EApp (EApp (EApp (EVar "Bin") (EVar "s")) (EVar "k")) (EApp (EApp (EVar "f") (EVar "v")) (EVar "v2"))) (EVar "l")) (EVar "r"))))))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "unionWithSplit" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyFun (TyVar "v") (TyFun (TyVar "v") (TyEffect () (Some "e") (TyVar "v")))) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))))))))
(DFunDef false "unionWithSplit" ((PVar "_f") (PCon "Tip") (PVar "b")) (EVar "b"))
(DFunDef false "unionWithSplit" ((PVar "_f") (PVar "a") (PCon "Tip")) (EVar "a"))
(DFunDef false "unionWithSplit" ((PVar "f") (PCon "Bin" PWild (PVar "k") (PVar "v") (PVar "l") (PVar "r")) (PVar "b")) (EBlock (DoLet false false (PTuple (PVar "bl") (PVar "found") (PVar "br")) (EApp (EApp (EDictApp "split") (EVar "k")) (EVar "b"))) (DoLet false false (PVar "l2") (EApp (EApp (EApp (EDictApp "unionWithSplit") (EVar "f")) (EVar "l")) (EVar "bl"))) (DoLet false false (PVar "v2") (EMatch (EVar "found") (arm (PCon "None") () (EVar "v")) (arm (PCon "Some" (PVar "w")) () (EApp (EApp (EVar "f") (EVar "v")) (EVar "w"))))) (DoLet false false (PVar "r2") (EApp (EApp (EApp (EDictApp "unionWithSplit") (EVar "f")) (EVar "r")) (EVar "br"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "link") (EVar "k")) (EVar "v2")) (EVar "l2")) (EVar "r2")))))
(DTypeSig true "difference" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "w")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))))))
(DFunDef false "difference" ((PCon "Tip") (PVar "_b")) (EVar "Tip"))
(DFunDef false "difference" ((PVar "a") (PCon "Tip")) (EVar "a"))
(DFunDef false "difference" ((PVar "a") (PCon "Bin" PWild (PVar "k") PWild (PVar "l") (PVar "r"))) (EBlock (DoLet false false (PTuple (PVar "al") (PVar "ar")) (EApp (EApp (EDictApp "splitAt") (EVar "k")) (EVar "a"))) (DoExpr (EApp (EApp (EVar "link2") (EApp (EApp (EDictApp "difference") (EVar "al")) (EVar "l"))) (EApp (EApp (EDictApp "difference") (EVar "ar")) (EVar "r"))))))
(DTypeSig true "intersectionWith" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyFun (TyVar "v") (TyFun (TyVar "w") (TyEffect () (Some "e") (TyVar "x")))) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "w")) (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "x"))))))))
(DFunDef false "intersectionWith" ((PVar "_f") (PCon "Tip") (PVar "_b")) (EVar "Tip"))
(DFunDef false "intersectionWith" ((PVar "_f") (PVar "_a") (PCon "Tip")) (EVar "Tip"))
(DFunDef false "intersectionWith" ((PVar "f") (PCon "Bin" PWild (PVar "k") (PVar "v") (PVar "l") (PVar "r")) (PVar "b")) (EBlock (DoLet false false (PTuple (PVar "bl") (PVar "found") (PVar "br")) (EApp (EApp (EDictApp "split") (EVar "k")) (EVar "b"))) (DoLet false false (PVar "l2") (EApp (EApp (EApp (EDictApp "intersectionWith") (EVar "f")) (EVar "l")) (EVar "bl"))) (DoExpr (EMatch (EVar "found") (arm (PCon "None") () (EApp (EApp (EVar "link2") (EVar "l2")) (EApp (EApp (EApp (EDictApp "intersectionWith") (EVar "f")) (EVar "r")) (EVar "br")))) (arm (PCon "Some" (PVar "w")) () (EBlock (DoLet false false (PVar "x") (EApp (EApp (EVar "f") (EVar "v")) (EVar "w"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "link") (EVar "k")) (EVar "x")) (EVar "l2")) (EApp (EApp (EApp (EDictApp "intersectionWith") (EVar "f")) (EVar "r")) (EVar "br"))))))))))
(DTypeSig true "intersection" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "w")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))))))
(DFunDef false "intersection" ((PVar "a") (PVar "b")) (EApp (EApp (EApp (EDictApp "intersectionWith") (ELam ((PVar "x") PWild) (EVar "x"))) (EVar "a")) (EVar "b")))
(DImpl true "Mappable" ((TyApp (TyCon "Map") (TyVar "k"))) () ((im "map" ((PVar "_f") (PCon "Tip")) (EVar "Tip")) (im "map" ((PVar "f") (PCon "Bin" (PVar "s") (PVar "k") (PVar "v") (PVar "l") (PVar "r"))) (EBlock (DoLet false false (PVar "l2") (EApp (EApp (EMethodRef "map") (EVar "f")) (EVar "l"))) (DoLet false false (PVar "v2") (EApp (EVar "f") (EVar "v"))) (DoLet false false (PVar "r2") (EApp (EApp (EMethodRef "map") (EVar "f")) (EVar "r"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "Bin") (EVar "s")) (EVar "k")) (EVar "v2")) (EVar "l2")) (EVar "r2")))))))
(DImpl true "Filterable" ((TyApp (TyCon "Map") (TyVar "k"))) () ((im "filterMap" ((PVar "_f") (PCon "Tip")) (EVar "Tip")) (im "filterMap" ((PVar "f") (PCon "Bin" PWild (PVar "k") (PVar "v") (PVar "l") (PVar "r"))) (EBlock (DoLet false false (PVar "l2") (EApp (EApp (EMethodRef "filterMap") (EVar "f")) (EVar "l"))) (DoLet false false (PVar "kept") (EApp (EVar "f") (EVar "v"))) (DoLet false false (PVar "r2") (EApp (EApp (EMethodRef "filterMap") (EVar "f")) (EVar "r"))) (DoExpr (EMatch (EVar "kept") (arm (PCon "Some" (PVar "w")) () (EApp (EApp (EApp (EApp (EVar "link") (EVar "k")) (EVar "w")) (EVar "l2")) (EVar "r2"))) (arm (PCon "None") () (EApp (EApp (EVar "link2") (EVar "l2")) (EVar "r2")))))))))
(DTypeSig false "foldUntilTree" (TyFun (TyFun (TyVar "b") (TyFun (TyVar "v") (TyEffect () (Some "e") (TyApp (TyCon "ControlFlow") (TyVar "b"))))) (TyFun (TyVar "b") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyEffect () (Some "e") (TyApp (TyCon "ControlFlow") (TyVar "b")))))))
(DFunDef false "foldUntilTree" ((PVar "f") (PVar "z0") (PVar "t0")) (ELetGroup ((lgb "go" (clause ((PVar "z") (PCon "Tip")) (EApp (EVar "Continue") (EVar "z"))) (clause ((PVar "z") (PCon "Bin" PWild PWild (PVar "v") (PVar "l") (PVar "r"))) (EMatch (EVar "l") (arm (PCon "Tip") () (EApp (EApp (EApp (EVar "visit") (EVar "z")) (EVar "v")) (EVar "r"))) (arm PWild () (EBlock (DoLet false false (PVar "left") (EApp (EApp (EVar "go") (EVar "z")) (EVar "l"))) (DoExpr (EMatch (EVar "left") (arm (PCon "Break" PWild) () (EVar "left")) (arm (PCon "Continue" (PVar "z'")) () (EApp (EApp (EApp (EVar "visit") (EVar "z'")) (EVar "v")) (EVar "r")))))))))) (lgb "visit" (clause ((PVar "z") (PVar "v") (PVar "r")) (EBlock (DoLet false false (PVar "step") (EApp (EApp (EVar "f") (EVar "z")) (EVar "v"))) (DoExpr (EMatch (EVar "step") (arm (PCon "Break" PWild) () (EVar "step")) (arm (PCon "Continue" (PVar "z'")) () (EMatch (EVar "r") (arm (PCon "Tip") () (EVar "step")) (arm PWild () (EApp (EApp (EVar "go") (EVar "z'")) (EVar "r"))))))))))) (EApp (EApp (EVar "go") (EVar "z0")) (EVar "t0"))))
(DImpl true "Foldable" ((TyApp (TyCon "Map") (TyVar "k"))) () ((im "fold" ((PVar "f") (PVar "z") (PVar "m")) (EApp (EApp (EApp (EVar "foldWithKey") (ELam ((PVar "acc") PWild (PVar "v")) (EApp (EApp (EVar "f") (EVar "acc")) (EVar "v")))) (EVar "z")) (EVar "m"))) (im "foldRight" ((PVar "f") (PVar "z") (PVar "m")) (EApp (EApp (EApp (EVar "foldRightWithKey") (ELam (PWild (PVar "v") (PVar "acc")) (EApp (EApp (EVar "f") (EVar "v")) (EVar "acc")))) (EVar "z")) (EVar "m"))) (im "foldUntil" ((PVar "f") (PVar "z") (PVar "m")) (EMatch (EApp (EApp (EApp (EVar "foldUntilTree") (EVar "f")) (EVar "z")) (EVar "m")) (arm (PCon "Continue" (PVar "r")) () (EVar "r")) (arm (PCon "Break" (PVar "r")) () (EVar "r")))) (im "toList" ((PVar "m")) (EApp (EVar "values") (EVar "m"))) (im "isEmpty" ((PCon "Tip")) (EVar "True")) (im "isEmpty" (PWild) (EVar "False")) (im "length" ((PVar "m")) (EApp (EVar "size") (EVar "m")))))
(DImpl true "Eq" ((TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))) ((req "Eq" ((TyVar "k"))) (req "Eq" ((TyVar "v")))) ((im "eq" ((PVar "a") (PVar "b")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "size") (EVar "a")) (EApp (EVar "size") (EVar "b"))) (EApp (EApp (EApp (EVar "walkEnums") (EDictApp "eqLeaf")) (EApp (EVar "enumAll") (EVar "a"))) (EApp (EVar "enumAll") (EVar "b")))))))
(DImpl true "Ord" ((TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))) ((req "Ord" ((TyVar "k"))) (req "Ord" ((TyVar "v")))) ((im "compare" ((PVar "a") (PVar "b")) (EApp (EApp (EApp (EVar "walkEnums") (EDictApp "compareLeaf")) (EApp (EVar "enumAll") (EVar "a"))) (EApp (EVar "enumAll") (EVar "b"))))))
(DImpl true "Hashable" ((TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))) ((req "Hashable" ((TyVar "k"))) (req "Hashable" ((TyVar "v")))) ((im "hash" ((PVar "m")) (EApp (EMethodRef "hash") (EApp (EVar "entries") (EVar "m"))))))
(DImpl true "Debug" ((TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))) ((req "Debug" ((TyVar "k"))) (req "Debug" ((TyVar "v")))) ((im "debug" ((PVar "m")) (EBinOp "++" (EBinOp "++" (ELit (LString "fromList ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EApp (EVar "entries") (EVar "m"))))) (ELit (LString ""))))))
(DTypeSig false "displayMapEntries" (TyConstrained ((cstr "Display" (TyVar "k")) (cstr "Display" (TyVar "v"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "v"))) (TyCon "String"))))
(DFunDef false "displayMapEntries" ((PVar "es")) (EApp (EVar "stringConcat") (EApp (EApp (EVar "intersperse") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "k") (PVar "v"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString " => "))) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString ""))))) (EVar "es")))))
(DImpl true "Display" ((TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))) ((req "Display" ((TyVar "k"))) (req "Display" ((TyVar "v")))) ((im "display" ((PVar "m")) (EMatch (EApp (EVar "entries") (EVar "m")) (arm (PList) () (ELit (LString "Map {}"))) (arm (PVar "es") () (EBinOp "++" (EBinOp "++" (ELit (LString "Map { ")) (EApp (EVar "$core.display") (EApp (EDictApp "displayMapEntries") (EVar "es")))) (ELit (LString " }"))))))))
(DImpl true "Semigroup" ((TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))) ((req "Ord" ((TyVar "k")))) ((im "append" ((PVar "a") (PVar "b")) (EApp (EApp (EDictApp "union") (EVar "a")) (EVar "b")))))
(DImpl true "FromEntries" ((TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyTuple (TyVar "k") (TyVar "v"))) ((req "Ord" ((TyVar "k")))) ((im "fromEntries" ((PVar "es")) (EApp (EDictApp "fromList") (EVar "es")))))
(DImpl true "Monoid" ((TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))) ((req "Ord" ((TyVar "k")))) ((im "empty" () (EVar "Tip"))))
(DTypeSig true "countOn" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "k"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyCon "Int")))))))
(DFunDef false "countOn" ((PVar "key") (PVar "xs")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "cell")) (EUnOp "!" (EVar "cell")))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PVar "x")) (EApp (EApp (EDictApp "countKey") (EApp (EVar "key") (EVar "x"))) (EVar "m")))) (EVar "Tip")) (EVar "xs"))))
(DTypeSig false "countKey" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyVar "k") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyApp (TyCon "Ref") (TyCon "Int"))) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyApp (TyCon "Ref") (TyCon "Int")))))))
(DFunDef false "countKey" ((PVar "k") (PVar "cells")) (EMatch (EApp (EApp (EDictApp "get") (EVar "k")) (EVar "cells")) (arm (PCon "Some" (PVar "cell")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "cell")) (EBinOp "+" (EUnOp "!" (EVar "cell")) (ELit (LInt 1))))) (DoExpr (EVar "cells")))) (arm (PCon "None") () (EApp (EApp (EApp (EDictApp "insert") (EVar "k")) (EApp (EVar "Ref") (ELit (LInt 1)))) (EVar "cells")))))
(DTypeSig false "collectAt" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyVar "k") (TyFun (TyVar "a") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyVar "a")))) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyVar "a")))))))))
(DFunDef false "collectAt" ((PVar "k") (PVar "x") (PVar "cells")) (EMatch (EApp (EApp (EDictApp "get") (EVar "k")) (EVar "cells")) (arm (PCon "Some" (PVar "cell")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "cell")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "cell"))))) (DoExpr (EVar "cells")))) (arm (PCon "None") () (EApp (EApp (EApp (EDictApp "insert") (EVar "k")) (EApp (EVar "Ref") (EListLit (EVar "x")))) (EVar "cells")))))
(DTypeSig true "groupOn" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "k"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyApp (TyCon "List") (TyVar "a"))))))))
(DFunDef false "groupOn" ((PVar "key") (PVar "xs")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "cell")) (EApp (EVar "reverse") (EUnOp "!" (EVar "cell"))))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PVar "x")) (EApp (EApp (EApp (EDictApp "collectAt") (EApp (EVar "key") (EVar "x"))) (EVar "x")) (EVar "m")))) (EVar "Tip")) (EVar "xs"))))
(DTypeSig true "wellFormed" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyCon "Bool"))))
(DFunDef false "wellFormed" ((PCon "Tip")) (EVar "True"))
(DFunDef false "wellFormed" ((PCon "Bin" (PVar "s") (PVar "k") (PVar "_v") (PVar "l") (PVar "r"))) (EBlock (DoLet false false (PVar "sizeOk") (EBinOp "==" (EBinOp "+" (EBinOp "+" (EApp (EVar "size") (EVar "l")) (EApp (EVar "size") (EVar "r"))) (ELit (LInt 1))) (EVar "s"))) (DoLet false false (PVar "orderOk") (EBinOp "&&" (EApp (EApp (EVar "allKeys") (ELam ((PVar "lk")) (EApp (EApp (EMethodRef "lt") (EVar "lk")) (EVar "k")))) (EVar "l")) (EApp (EApp (EVar "allKeys") (ELam ((PVar "gk")) (EApp (EApp (EMethodRef "gt") (EVar "gk")) (EVar "k")))) (EVar "r")))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EVar "sizeOk") (EApp (EApp (EVar "balancedAt") (EVar "l")) (EVar "r"))) (EVar "orderOk")) (EApp (EDictApp "wellFormed") (EVar "l"))) (EApp (EDictApp "wellFormed") (EVar "r"))))))
(DTypeSig false "allKeys" (TyFun (TyFun (TyVar "k") (TyCon "Bool")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyCon "Bool"))))
(DFunDef false "allKeys" ((PVar "_p") (PCon "Tip")) (EVar "True"))
(DFunDef false "allKeys" ((PVar "p") (PCon "Bin" PWild (PVar "k") PWild (PVar "l") (PVar "r"))) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "p") (EVar "k")) (EApp (EApp (EVar "allKeys") (EVar "p")) (EVar "l"))) (EApp (EApp (EVar "allKeys") (EVar "p")) (EVar "r"))))
(DTypeSig false "balancedAt" (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyCon "Bool"))))
(DFunDef false "balancedAt" ((PVar "l") (PVar "r")) (EBlock (DoLet false false (PVar "sl") (EApp (EVar "size") (EVar "l"))) (DoLet false false (PVar "sr") (EApp (EVar "size") (EVar "r"))) (DoExpr (EIf (EBinOp "<=" (EBinOp "+" (EVar "sl") (EVar "sr")) (ELit (LInt 1))) (EVar "True") (EBinOp "&&" (EBinOp "<=" (EVar "sl") (EBinOp "*" (ELit (LInt 3)) (EVar "sr"))) (EBinOp "<=" (EVar "sr") (EBinOp "*" (ELit (LInt 3)) (EVar "sl"))))))))
(DTypeSig false "enumAll" (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Enum") (TyVar "k")) (TyVar "v"))))
(DFunDef false "enumAll" ((PVar "m")) (EApp (EApp (EVar "consEnum") (EVar "m")) (EVar "End")))
(DData Private "Walk" ("k" "v" "r") ((variant "Decided" (ConPos (TyVar "r"))) (variant "Resume" (ConPos (TyApp (TyApp (TyCon "Enum") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Enum") (TyVar "k")) (TyVar "v"))))) ())
(DTypeSig false "walkEnums" (TyFun (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "Enum") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Enum") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyApp (TyCon "Walk") (TyVar "k")) (TyVar "v")) (TyVar "r"))))) (TyFun (TyApp (TyApp (TyCon "Enum") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Enum") (TyVar "k")) (TyVar "v")) (TyVar "r")))))
(DFunDef false "walkEnums" ((PVar "leaf") (PVar "x0") (PVar "y0")) (ELetGroup ((lgb "more" (clause ((PVar "size") (PVar "x") (PVar "y")) (EMatch (EApp (EApp (EApp (EApp (EVar "walkChunk") (EVar "leaf")) (EVar "size")) (EVar "x")) (EVar "y")) (arm (PCon "Decided" (PVar "result")) () (EVar "result")) (arm (PCon "Resume" (PVar "x1") (PVar "y1")) () (EApp (EApp (EApp (EVar "more") (EApp (EVar "walkNextSize") (EVar "size"))) (EVar "x1")) (EVar "y1"))))))) (EApp (EApp (EApp (EVar "more") (ELit (LInt 16))) (EVar "x0")) (EVar "y0"))))
(DTypeSig false "walkNextSize" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "walkNextSize" ((PVar "size")) (EIf (EBinOp "<" (EVar "size") (ELit (LInt 1073741824))) (EBinOp "*" (EVar "size") (ELit (LInt 2))) (EVar "size")))
(DTypeSig false "walkChunk" (TyFun (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "Enum") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Enum") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyApp (TyCon "Walk") (TyVar "k")) (TyVar "v")) (TyVar "r"))))) (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "Enum") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Enum") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyApp (TyCon "Walk") (TyVar "k")) (TyVar "v")) (TyVar "r")))))))
(DFunDef false "walkChunk" ((PVar "leaf") (PVar "size") (PVar "x") (PVar "y")) (EIf (EBinOp "<=" (EVar "size") (ELit (LInt 16))) (EApp (EApp (EApp (EVar "leaf") (EVar "size")) (EVar "x")) (EVar "y")) (EBlock (DoLet false false (PVar "left") (EBinOp "/" (EVar "size") (ELit (LInt 2)))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "walkChunk") (EVar "leaf")) (EVar "left")) (EVar "x")) (EVar "y")) (arm (PCon "Resume" (PVar "x1") (PVar "y1")) () (EApp (EApp (EApp (EApp (EVar "walkChunk") (EVar "leaf")) (EBinOp "-" (EVar "size") (EVar "left"))) (EVar "x1")) (EVar "y1"))) (arm (PVar "done") () (EVar "done")))))))
(DTypeSig false "eqLeaf" (TyConstrained ((cstr "Eq" (TyVar "k")) (cstr "Eq" (TyVar "v"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "Enum") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Enum") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyApp (TyCon "Walk") (TyVar "k")) (TyVar "v")) (TyCon "Bool")))))))
(DFunDef false "eqLeaf" ((PLit (LInt 0)) (PVar "x") (PVar "y")) (EApp (EApp (EVar "Resume") (EVar "x")) (EVar "y")))
(DFunDef false "eqLeaf" (PWild (PCon "End") (PCon "End")) (EApp (EVar "Decided") (EVar "True")))
(DFunDef false "eqLeaf" ((PVar "count") (PCon "More" (PVar "k1") (PVar "v1") (PVar "r1") (PVar "e1")) (PCon "More" (PVar "k2") (PVar "v2") (PVar "r2") (PVar "e2"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "k1") (EVar "k2")) (EBinOp "==" (EVar "v1") (EVar "v2"))) (EApp (EApp (EApp (EDictApp "eqLeaf") (EBinOp "-" (EDictApp "count") (ELit (LInt 1)))) (EApp (EApp (EVar "consEnum") (EVar "r1")) (EVar "e1"))) (EApp (EApp (EVar "consEnum") (EVar "r2")) (EVar "e2"))) (EApp (EVar "Decided") (EVar "False"))))
(DFunDef false "eqLeaf" (PWild PWild PWild) (EApp (EVar "Decided") (EVar "False")))
(DTypeSig false "compareLeaf" (TyConstrained ((cstr "Ord" (TyVar "k")) (cstr "Ord" (TyVar "v"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "Enum") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Enum") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyApp (TyCon "Walk") (TyVar "k")) (TyVar "v")) (TyCon "Ordering")))))))
(DFunDef false "compareLeaf" ((PLit (LInt 0)) (PVar "x") (PVar "y")) (EApp (EApp (EVar "Resume") (EVar "x")) (EVar "y")))
(DFunDef false "compareLeaf" (PWild (PCon "End") (PCon "End")) (EApp (EVar "Decided") (EVar "Eq")))
(DFunDef false "compareLeaf" (PWild (PCon "End") PWild) (EApp (EVar "Decided") (EVar "Lt")))
(DFunDef false "compareLeaf" (PWild PWild (PCon "End")) (EApp (EVar "Decided") (EVar "Gt")))
(DFunDef false "compareLeaf" ((PVar "count") (PCon "More" (PVar "k1") (PVar "v1") (PVar "r1") (PVar "e1")) (PCon "More" (PVar "k2") (PVar "v2") (PVar "r2") (PVar "e2"))) (EMatch (EApp (EApp (EMethodRef "compare") (EVar "k1")) (EVar "k2")) (arm (PCon "Eq") () (EMatch (EApp (EApp (EMethodRef "compare") (EVar "v1")) (EVar "v2")) (arm (PCon "Eq") () (EApp (EApp (EApp (EDictApp "compareLeaf") (EBinOp "-" (EDictApp "count") (ELit (LInt 1)))) (EApp (EApp (EVar "consEnum") (EVar "r1")) (EVar "e1"))) (EApp (EApp (EVar "consEnum") (EVar "r2")) (EVar "e2")))) (arm (PVar "other") () (EApp (EVar "Decided") (EVar "other"))))) (arm (PVar "other") () (EApp (EVar "Decided") (EVar "other")))))
(DProp false "fromList builds a well-formed tree" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EApp (EDictApp "wellFormed") (EApp (EDictApp "fromList") (EVar "xs"))))
(DProp false "keys come out strictly ascending" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EApp (EApp (EVar "isSortedBy") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "<" (EVar "$sec$a") (EVar "$sec$b")))) (EApp (EVar "keys") (EApp (EDictApp "fromList") (EVar "xs")))))
(DProp false "insert then lookup returns the inserted value" ((pp "k" (TyCon "Int")) (pp "v" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EApp (EApp (EMethodRef "eq") (EApp (EApp (EDictApp "get") (EVar "k")) (EApp (EApp (EApp (EDictApp "insert") (EVar "k")) (EVar "v")) (EApp (EDictApp "fromList") (EVar "xs"))))) (EApp (EVar "Some") (EVar "v"))))
(DProp false "insert preserves well-formedness" ((pp "k" (TyCon "Int")) (pp "v" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EApp (EDictApp "wellFormed") (EApp (EApp (EApp (EDictApp "insert") (EVar "k")) (EVar "v")) (EApp (EDictApp "fromList") (EVar "xs")))))
(DProp false "delete removes the key and preserves well-formedness" ((pp "k" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "m") (EApp (EApp (EDictApp "delete") (EVar "k")) (EApp (EDictApp "fromList") (EVar "xs")))) (DoExpr (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EDictApp "has") (EVar "k")) (EVar "m"))) (EApp (EDictApp "wellFormed") (EVar "m"))))))
(DProp false "union preserves well-formedness" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))) (pp "ys" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EApp (EDictApp "wellFormed") (EApp (EApp (EDictApp "union") (EApp (EDictApp "fromList") (EVar "xs"))) (EApp (EDictApp "fromList") (EVar "ys")))))
(DProp false "union is left-biased on shared keys" ((pp "k" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "l") (EApp (EApp (EApp (EDictApp "insert") (EVar "k")) (ELit (LInt 1))) (EApp (EDictApp "fromList") (EVar "xs")))) (DoLet false false (PVar "r") (EApp (EApp (EApp (EDictApp "insert") (EVar "k")) (ELit (LInt 2))) (EApp (EDictApp "fromList") (EVar "xs")))) (DoExpr (EApp (EApp (EMethodRef "eq") (EApp (EApp (EDictApp "get") (EVar "k")) (EApp (EApp (EDictApp "union") (EVar "l")) (EVar "r")))) (EApp (EVar "Some") (ELit (LInt 1)))))))
(DTypeSig false "naiveUnion" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))))))
(DFunDef false "naiveUnion" ((PVar "a") (PVar "b")) (EApp (EApp (EApp (EVar "foldRightWithKey") (ELam ((PVar "k") (PVar "v") (PVar "acc")) (EApp (EApp (EApp (EDictApp "insert") (EVar "k")) (EVar "v")) (EVar "acc")))) (EVar "b")) (EVar "a")))
(DTypeSig false "naiveUnionWith" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyFun (TyVar "v") (TyFun (TyVar "v") (TyVar "v"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")))))))
(DFunDef false "naiveUnionWith" ((PVar "f") (PVar "a") (PVar "b")) (EApp (EApp (EApp (EVar "foldRightWithKey") (ELam ((PVar "k") (PVar "v") (PVar "acc")) (EApp (EApp (EApp (EApp (EDictApp "insertWith") (EVar "f")) (EVar "k")) (EVar "v")) (EVar "acc")))) (EVar "b")) (EVar "a")))
(DTypeSig false "naiveDifference" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "w")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))))))
(DFunDef false "naiveDifference" ((PVar "a") (PVar "b")) (EApp (EApp (EApp (EVar "foldRightWithKey") (ELam ((PVar "k") PWild (PVar "acc")) (EApp (EApp (EDictApp "delete") (EVar "k")) (EVar "acc")))) (EVar "a")) (EVar "b")))
(DTypeSig false "naiveIntersectionWith" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyFun (TyVar "v") (TyFun (TyVar "w") (TyVar "x"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "w")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "x")))))))
(DFunDef false "naiveIntersectionWith" ((PVar "f") (PVar "a") (PVar "b")) (EApp (EApp (EApp (EVar "foldRightWithKey") (EApp (EApp (EDictApp "naiveIntersectStep") (EVar "f")) (EVar "b"))) (EVar "Tip")) (EVar "a")))
(DTypeSig false "naiveIntersectStep" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyFun (TyVar "v") (TyFun (TyVar "w") (TyVar "x"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "w")) (TyFun (TyVar "k") (TyFun (TyVar "v") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "x")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "x")))))))))
(DFunDef false "naiveIntersectStep" ((PVar "f") (PVar "b") (PVar "k") (PVar "v") (PVar "acc")) (EMatch (EApp (EApp (EDictApp "get") (EVar "k")) (EVar "b")) (arm (PCon "None") () (EVar "acc")) (arm (PCon "Some" (PVar "w")) () (EApp (EApp (EApp (EDictApp "insert") (EVar "k")) (EApp (EApp (EVar "f") (EVar "v")) (EVar "w"))) (EVar "acc")))))
(DTypeSig false "naiveFilterWithKey" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyFun (TyVar "k") (TyFun (TyVar "v") (TyCon "Bool"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))))))
(DFunDef false "naiveFilterWithKey" ((PVar "p") (PVar "m")) (EApp (EApp (EApp (EVar "foldRightWithKey") (EApp (EDictApp "naiveFilterStep") (EVar "p"))) (EVar "Tip")) (EVar "m")))
(DTypeSig false "naiveFilterStep" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyFun (TyVar "k") (TyFun (TyVar "v") (TyCon "Bool"))) (TyFun (TyVar "k") (TyFun (TyVar "v") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))))))))
(DFunDef false "naiveFilterStep" ((PVar "p") (PVar "k") (PVar "v") (PVar "acc")) (EIf (EApp (EApp (EVar "p") (EVar "k")) (EVar "v")) (EApp (EApp (EApp (EDictApp "insert") (EVar "k")) (EVar "v")) (EVar "acc")) (EVar "acc")))
(DTypeSig false "setOld" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyVar "k") (TyFun (TyVar "v") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")))))))
(DFunDef false "setOld" ((PVar "k") (PVar "v") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PCon "Tip")) (EApp (EApp (EVar "singleton") (EVar "k")) (EVar "v"))) (clause ((PCon "Bin" (PVar "s") (PVar "k2") (PVar "v2") (PVar "l") (PVar "r"))) (EMatch (EApp (EApp (EMethodRef "compare") (EVar "k")) (EVar "k2")) (arm (PCon "Lt") () (EApp (EApp (EApp (EApp (EVar "balance") (EVar "k2")) (EVar "v2")) (EApp (EVar "go") (EVar "l"))) (EVar "r"))) (arm (PCon "Gt") () (EApp (EApp (EApp (EApp (EVar "balance") (EVar "k2")) (EVar "v2")) (EVar "l")) (EApp (EVar "go") (EVar "r")))) (arm (PCon "Eq") () (EApp (EApp (EApp (EApp (EApp (EVar "Bin") (EVar "s")) (EVar "k")) (EVar "v")) (EVar "l")) (EVar "r"))))))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "insertWithOld" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyFun (TyVar "v") (TyFun (TyVar "v") (TyVar "v"))) (TyFun (TyVar "k") (TyFun (TyVar "v") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))))))))
(DFunDef false "insertWithOld" ((PVar "f") (PVar "k") (PVar "v") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PCon "Tip")) (EApp (EApp (EVar "singleton") (EVar "k")) (EVar "v"))) (clause ((PCon "Bin" (PVar "s") (PVar "k2") (PVar "v2") (PVar "l") (PVar "r"))) (EMatch (EApp (EApp (EMethodRef "compare") (EVar "k")) (EVar "k2")) (arm (PCon "Lt") () (EApp (EApp (EApp (EApp (EVar "balance") (EVar "k2")) (EVar "v2")) (EApp (EVar "go") (EVar "l"))) (EVar "r"))) (arm (PCon "Gt") () (EApp (EApp (EApp (EApp (EVar "balance") (EVar "k2")) (EVar "v2")) (EVar "l")) (EApp (EVar "go") (EVar "r")))) (arm (PCon "Eq") () (EApp (EApp (EApp (EApp (EApp (EVar "Bin") (EVar "s")) (EVar "k2")) (EApp (EApp (EVar "f") (EVar "v")) (EVar "v2"))) (EVar "l")) (EVar "r"))))))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "deleteOld" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyVar "k") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))))))
(DFunDef false "deleteOld" ((PVar "_k") (PCon "Tip")) (EVar "Tip"))
(DFunDef false "deleteOld" ((PVar "k") (PCon "Bin" PWild (PVar "k2") (PVar "v2") (PVar "l") (PVar "r"))) (EMatch (EApp (EApp (EMethodRef "compare") (EVar "k")) (EVar "k2")) (arm (PCon "Lt") () (EApp (EApp (EApp (EApp (EVar "balance") (EVar "k2")) (EVar "v2")) (EApp (EApp (EDictApp "deleteOld") (EVar "k")) (EVar "l"))) (EVar "r"))) (arm (PCon "Gt") () (EApp (EApp (EApp (EApp (EVar "balance") (EVar "k2")) (EVar "v2")) (EVar "l")) (EApp (EApp (EDictApp "deleteOld") (EVar "k")) (EVar "r")))) (arm (PCon "Eq") () (EApp (EApp (EVar "glueOld") (EVar "l")) (EVar "r")))))
(DTypeSig false "insertMinOld" (TyFun (TyVar "k") (TyFun (TyVar "v") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))))))
(DFunDef false "insertMinOld" ((PVar "k") (PVar "v") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PCon "Tip")) (EApp (EApp (EVar "singleton") (EVar "k")) (EVar "v"))) (clause ((PCon "Bin" PWild (PVar "k2") (PVar "v2") (PVar "l") (PVar "r"))) (EApp (EApp (EApp (EApp (EVar "balance") (EVar "k2")) (EVar "v2")) (EApp (EVar "go") (EVar "l"))) (EVar "r"))))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "insertMaxOld" (TyFun (TyVar "k") (TyFun (TyVar "v") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))))))
(DFunDef false "insertMaxOld" ((PVar "k") (PVar "v") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PCon "Tip")) (EApp (EApp (EVar "singleton") (EVar "k")) (EVar "v"))) (clause ((PCon "Bin" PWild (PVar "k2") (PVar "v2") (PVar "l") (PVar "r"))) (EApp (EApp (EApp (EApp (EVar "balance") (EVar "k2")) (EVar "v2")) (EVar "l")) (EApp (EVar "go") (EVar "r")))))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "glueOld" (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")))))
(DFunDef false "glueOld" ((PCon "Tip") (PVar "r")) (EVar "r"))
(DFunDef false "glueOld" ((PVar "l") (PCon "Tip")) (EVar "l"))
(DFunDef false "glueOld" ((PVar "l") (PVar "r")) (EIf (EBinOp ">" (EApp (EVar "size") (EVar "l")) (EApp (EVar "size") (EVar "r"))) (EApp (EApp (EVar "glueMaxOld") (EVar "l")) (EVar "r")) (EIf (EVar "otherwise") (EApp (EApp (EVar "glueMinOld") (EVar "l")) (EVar "r")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "glueMaxOld" (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")))))
(DFunDef false "glueMaxOld" ((PVar "l") (PVar "r")) (EMatch (EApp (EVar "maxViewOld") (EVar "l")) (arm (PCon "None") () (EVar "r")) (arm (PCon "Some" (PTuple (PVar "k") (PVar "v") (PVar "l'"))) () (EApp (EApp (EApp (EApp (EVar "balance") (EVar "k")) (EVar "v")) (EVar "l'")) (EVar "r")))))
(DTypeSig false "glueMinOld" (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")))))
(DFunDef false "glueMinOld" ((PVar "l") (PVar "r")) (EMatch (EApp (EVar "minViewOld") (EVar "r")) (arm (PCon "None") () (EVar "l")) (arm (PCon "Some" (PTuple (PVar "k") (PVar "v") (PVar "r'"))) () (EApp (EApp (EApp (EApp (EVar "balance") (EVar "k")) (EVar "v")) (EVar "l")) (EVar "r'")))))
(DTypeSig false "minViewOld" (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyCon "Option") (TyTuple (TyVar "k") (TyVar "v") (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))))))
(DFunDef false "minViewOld" ((PCon "Tip")) (EVar "None"))
(DFunDef false "minViewOld" ((PCon "Bin" PWild (PVar "k") (PVar "v") (PVar "l") (PVar "r"))) (EMatch (EApp (EVar "minViewOld") (EVar "l")) (arm (PCon "None") () (EApp (EVar "Some") (ETuple (EVar "k") (EVar "v") (EVar "r")))) (arm (PCon "Some" (PTuple (PVar "km") (PVar "vm") (PVar "l'"))) () (EApp (EVar "Some") (ETuple (EVar "km") (EVar "vm") (EApp (EApp (EApp (EApp (EVar "balance") (EVar "k")) (EVar "v")) (EVar "l'")) (EVar "r")))))))
(DTypeSig false "maxViewOld" (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyCon "Option") (TyTuple (TyVar "k") (TyVar "v") (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))))))
(DFunDef false "maxViewOld" ((PCon "Tip")) (EVar "None"))
(DFunDef false "maxViewOld" ((PCon "Bin" PWild (PVar "k") (PVar "v") (PVar "l") (PVar "r"))) (EMatch (EApp (EVar "maxViewOld") (EVar "r")) (arm (PCon "None") () (EApp (EVar "Some") (ETuple (EVar "k") (EVar "v") (EVar "l")))) (arm (PCon "Some" (PTuple (PVar "km") (PVar "vm") (PVar "r'"))) () (EApp (EVar "Some") (ETuple (EVar "km") (EVar "vm") (EApp (EApp (EApp (EApp (EVar "balance") (EVar "k")) (EVar "v")) (EVar "l")) (EVar "r'")))))))
(DTypeSig false "getMinOld" (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyCon "Option") (TyTuple (TyVar "k") (TyVar "v")))))
(DFunDef false "getMinOld" ((PVar "m")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "k") (PVar "v") PWild)) (ETuple (EVar "k") (EVar "v")))) (EApp (EVar "minViewOld") (EVar "m"))))
(DTypeSig false "getMaxOld" (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyCon "Option") (TyTuple (TyVar "k") (TyVar "v")))))
(DFunDef false "getMaxOld" ((PVar "m")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "k") (PVar "v") PWild)) (ETuple (EVar "k") (EVar "v")))) (EApp (EVar "maxViewOld") (EVar "m"))))
(DTypeSig false "deleteMinOld" (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))))
(DFunDef false "deleteMinOld" ((PVar "m")) (EMatch (EApp (EVar "minViewOld") (EVar "m")) (arm (PCon "None") () (EVar "Tip")) (arm (PCon "Some" (PTuple PWild PWild (PVar "m'"))) () (EVar "m'"))))
(DTypeSig false "deleteMaxOld" (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))))
(DFunDef false "deleteMaxOld" ((PVar "m")) (EMatch (EApp (EVar "maxViewOld") (EVar "m")) (arm (PCon "None") () (EVar "Tip")) (arm (PCon "Some" (PTuple PWild PWild (PVar "m'"))) () (EVar "m'"))))
(DTypeSig false "sameShape" (TyConstrained ((cstr "Eq" (TyVar "k")) (cstr "Eq" (TyVar "v"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyCon "Bool")))))
(DFunDef false "sameShape" ((PCon "Tip") (PCon "Tip")) (EVar "True"))
(DFunDef false "sameShape" ((PCon "Bin" (PVar "s1") (PVar "k1") (PVar "v1") (PVar "l1") (PVar "r1")) (PCon "Bin" (PVar "s2") (PVar "k2") (PVar "v2") (PVar "l2") (PVar "r2"))) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "s1") (EVar "s2")) (EApp (EApp (EMethodRef "eq") (EVar "k1")) (EVar "k2"))) (EApp (EApp (EMethodRef "eq") (EVar "v1")) (EVar "v2"))) (EApp (EApp (EDictApp "sameShape") (EVar "l1")) (EVar "l2"))) (EApp (EApp (EDictApp "sameShape") (EVar "r1")) (EVar "r2"))))
(DFunDef false "sameShape" (PWild PWild) (EVar "False"))
(DTypeSig false "foldInserts" (TyFun (TyFun (TyVar "k") (TyFun (TyVar "v") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))))) (TyFun (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "v"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))))))
(DFunDef false "foldInserts" ((PVar "_step") (PList) (PVar "m")) (EVar "m"))
(DFunDef false "foldInserts" ((PVar "step") (PCons (PTuple (PVar "k") (PVar "v")) (PVar "rest")) (PVar "m")) (EApp (EApp (EApp (EVar "foldInserts") (EVar "step")) (EVar "rest")) (EApp (EApp (EApp (EVar "step") (EVar "k")) (EVar "v")) (EVar "m"))))
(DTypeSig false "foldDeletes" (TyFun (TyFun (TyVar "k") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")))) (TyFun (TyApp (TyCon "List") (TyVar "k")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v"))))))
(DFunDef false "foldDeletes" ((PVar "_step") (PList) (PVar "m")) (EVar "m"))
(DFunDef false "foldDeletes" ((PVar "step") (PCons (PVar "k") (PVar "rest")) (PVar "m")) (EApp (EApp (EApp (EVar "foldDeletes") (EVar "step")) (EVar "rest")) (EApp (EApp (EVar "step") (EVar "k")) (EVar "m"))))
(DTypeSig false "modKeys" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "modKeys" ((PList)) (EListLit))
(DFunDef false "modKeys" ((PCons (PTuple (PVar "k") (PVar "v")) (PVar "rest"))) (EBinOp "::" (ETuple (EBinOp "%" (EVar "k") (ELit (LInt 8))) (EVar "v")) (EApp (EVar "modKeys") (EVar "rest"))))
(DTypeSig false "fstKeys" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "fstKeys" ((PList)) (EListLit))
(DFunDef false "fstKeys" ((PCons (PTuple (PVar "k") PWild) (PVar "rest"))) (EBinOp "::" (EVar "k") (EApp (EVar "fstKeys") (EVar "rest"))))
(DProp false "insert builds the same tree shape as the balance-only body" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "got") (EApp (EApp (EApp (EVar "foldInserts") (EDictApp "insert")) (EVar "xs")) (EVar "Tip"))) (DoExpr (EBinOp "&&" (EApp (EApp (EDictApp "sameShape") (EVar "got")) (EApp (EApp (EApp (EVar "foldInserts") (EDictApp "setOld")) (EVar "xs")) (EVar "Tip"))) (EApp (EDictApp "wellFormed") (EVar "got"))))))
(DProp false "insert on duplicate keys builds the same tree shape as the balance-only body" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "ys") (EApp (EVar "modKeys") (EVar "xs"))) (DoLet false false (PVar "got") (EApp (EApp (EApp (EVar "foldInserts") (EDictApp "insert")) (EVar "ys")) (EVar "Tip"))) (DoExpr (EBinOp "&&" (EApp (EApp (EDictApp "sameShape") (EVar "got")) (EApp (EApp (EApp (EVar "foldInserts") (EDictApp "setOld")) (EVar "ys")) (EVar "Tip"))) (EApp (EDictApp "wellFormed") (EVar "got"))))))
(DProp false "insertWith builds the same tree shape as the balance-only body" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "ys") (EApp (EVar "modKeys") (EVar "xs"))) (DoLet false false (PVar "got") (EApp (EApp (EApp (EVar "foldInserts") (ELam ((PVar "k") (PVar "v") (PVar "m")) (EApp (EApp (EApp (EApp (EDictApp "insertWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))) (EVar "k")) (EVar "v")) (EVar "m")))) (EVar "ys")) (EVar "Tip"))) (DoExpr (EBinOp "&&" (EApp (EApp (EDictApp "sameShape") (EVar "got")) (EApp (EApp (EApp (EVar "foldInserts") (ELam ((PVar "k") (PVar "v") (PVar "m")) (EApp (EApp (EApp (EApp (EDictApp "insertWithOld") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))) (EVar "k")) (EVar "v")) (EVar "m")))) (EVar "ys")) (EVar "Tip"))) (EApp (EDictApp "wellFormed") (EVar "got"))))))
(DProp false "insertMin and insertMax match the balance-only body shape" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "got") (EApp (EApp (EApp (EVar "foldInserts") (ELam ((PVar "k") (PVar "v") (PVar "m")) (EApp (EApp (EApp (EVar "insertMin") (EVar "k")) (EVar "v")) (EVar "m")))) (EVar "xs")) (EVar "Tip"))) (DoLet false false (PVar "gotMax") (EApp (EApp (EApp (EVar "foldInserts") (ELam ((PVar "k") (PVar "v") (PVar "m")) (EApp (EApp (EApp (EVar "insertMax") (EVar "k")) (EVar "v")) (EVar "m")))) (EVar "xs")) (EVar "Tip"))) (DoExpr (EBinOp "&&" (EApp (EApp (EDictApp "sameShape") (EVar "got")) (EApp (EApp (EApp (EVar "foldInserts") (ELam ((PVar "k") (PVar "v") (PVar "m")) (EApp (EApp (EApp (EVar "insertMinOld") (EVar "k")) (EVar "v")) (EVar "m")))) (EVar "xs")) (EVar "Tip"))) (EApp (EApp (EDictApp "sameShape") (EVar "gotMax")) (EApp (EApp (EApp (EVar "foldInserts") (ELam ((PVar "k") (PVar "v") (PVar "m")) (EApp (EApp (EApp (EVar "insertMaxOld") (EVar "k")) (EVar "v")) (EVar "m")))) (EVar "xs")) (EVar "Tip")))))))
(DProp false "delete matches the balance-only body shape" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))) (pp "ks" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "ys") (EApp (EVar "modKeys") (EVar "xs"))) (DoLet false false (PVar "base") (EApp (EApp (EApp (EVar "foldInserts") (EDictApp "insert")) (EVar "ys")) (EVar "Tip"))) (DoLet false false (PVar "got") (EApp (EApp (EApp (EVar "foldDeletes") (EDictApp "delete")) (EVar "ks")) (EApp (EApp (EApp (EVar "foldDeletes") (EDictApp "delete")) (EApp (EVar "fstKeys") (EVar "ys"))) (EVar "base")))) (DoExpr (EBinOp "&&" (EApp (EApp (EDictApp "sameShape") (EVar "got")) (EApp (EApp (EApp (EVar "foldDeletes") (EDictApp "deleteOld")) (EVar "ks")) (EApp (EApp (EApp (EVar "foldDeletes") (EDictApp "deleteOld")) (EApp (EVar "fstKeys") (EVar "ys"))) (EVar "base")))) (EApp (EDictApp "wellFormed") (EVar "got"))))))
(DTypeSig false "minChainOk" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Int")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Int")) (TyCon "Bool"))))
(DFunDef false "minChainOk" ((PVar "got") (PVar "old")) (EIf (EApp (EVar "isEmpty#shadow") (EVar "old")) (EApp (EVar "isEmpty#shadow") (EVar "got")) (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EDictApp "sameShape") (EVar "got")) (EVar "old")) (EApp (EDictApp "wellFormed") (EVar "got"))) (EApp (EApp (EVar "minChainOk") (EApp (EVar "deleteMin") (EVar "got"))) (EApp (EVar "deleteMinOld") (EVar "old"))))))
(DTypeSig false "maxChainOk" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Int")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Int")) (TyCon "Bool"))))
(DFunDef false "maxChainOk" ((PVar "got") (PVar "old")) (EIf (EApp (EVar "isEmpty#shadow") (EVar "old")) (EApp (EVar "isEmpty#shadow") (EVar "got")) (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EDictApp "sameShape") (EVar "got")) (EVar "old")) (EApp (EDictApp "wellFormed") (EVar "got"))) (EApp (EApp (EVar "maxChainOk") (EApp (EVar "deleteMax") (EVar "got"))) (EApp (EVar "deleteMaxOld") (EVar "old"))))))
(DTypeSig false "glueAgrees" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Int")) (TyCon "Bool")))
(DFunDef false "glueAgrees" ((PCon "Tip")) (EVar "True"))
(DFunDef false "glueAgrees" ((PCon "Bin" PWild PWild PWild (PVar "l") (PVar "r"))) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EDictApp "sameShape") (EApp (EApp (EVar "glue") (EVar "l")) (EVar "r"))) (EApp (EApp (EVar "glueOld") (EVar "l")) (EVar "r"))) (EApp (EDictApp "wellFormed") (EApp (EApp (EVar "glue") (EVar "l")) (EVar "r")))) (EApp (EVar "glueAgrees") (EVar "l"))) (EApp (EVar "glueAgrees") (EVar "r"))))
(DTypeSig false "minViewAgrees" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Int")) (TyCon "Bool")))
(DFunDef false "minViewAgrees" ((PVar "m")) (EMatch (EApp (EVar "minView") (EVar "m")) (arm (PCon "None") () (EApp (EVar "isEmpty#shadow") (EVar "m"))) (arm (PCon "Some" (PTuple (PVar "k") (PVar "v") (PVar "rest"))) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EMethodRef "eq") (EApp (EVar "getMinOld") (EVar "m"))) (EApp (EVar "Some") (ETuple (EVar "k") (EVar "v")))) (EApp (EApp (EDictApp "sameShape") (EVar "rest")) (EApp (EVar "deleteMinOld") (EVar "m")))) (EApp (EDictApp "wellFormed") (EVar "rest"))))))
(DTypeSig false "maxViewAgrees" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Int")) (TyCon "Bool")))
(DFunDef false "maxViewAgrees" ((PVar "m")) (EMatch (EApp (EVar "maxView") (EVar "m")) (arm (PCon "None") () (EApp (EVar "isEmpty#shadow") (EVar "m"))) (arm (PCon "Some" (PTuple (PVar "k") (PVar "v") (PVar "rest"))) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EMethodRef "eq") (EApp (EVar "getMaxOld") (EVar "m"))) (EApp (EVar "Some") (ETuple (EVar "k") (EVar "v")))) (EApp (EApp (EDictApp "sameShape") (EVar "rest")) (EApp (EVar "deleteMaxOld") (EVar "m")))) (EApp (EDictApp "wellFormed") (EVar "rest"))))))
(DProp false "deleteMin matches the balance-only body shape at every step" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "m") (EApp (EApp (EApp (EVar "foldInserts") (EDictApp "insert")) (EVar "xs")) (EVar "Tip"))) (DoExpr (EApp (EApp (EVar "minChainOk") (EVar "m")) (EVar "m")))))
(DProp false "deleteMax matches the balance-only body shape at every step" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "m") (EApp (EApp (EApp (EVar "foldInserts") (EDictApp "insert")) (EVar "xs")) (EVar "Tip"))) (DoExpr (EApp (EApp (EVar "maxChainOk") (EVar "m")) (EVar "m")))))
(DProp false "getMin, getMax, minView and maxView agree with the balance-only bodies" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "m") (EApp (EApp (EApp (EVar "foldInserts") (EDictApp "insert")) (EVar "xs")) (EVar "Tip"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EMethodRef "eq") (EApp (EVar "getMin") (EVar "m"))) (EApp (EVar "getMinOld") (EVar "m"))) (EApp (EApp (EMethodRef "eq") (EApp (EVar "getMax") (EVar "m"))) (EApp (EVar "getMaxOld") (EVar "m")))) (EApp (EVar "minViewAgrees") (EVar "m"))) (EApp (EVar "maxViewAgrees") (EVar "m"))))))
(DProp false "glue matches the balance-only body shape at every node" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBinOp "&&" (EApp (EVar "glueAgrees") (EApp (EApp (EApp (EVar "foldInserts") (EDictApp "insert")) (EVar "xs")) (EVar "Tip"))) (EApp (EVar "glueAgrees") (EApp (EDictApp "fromList") (EVar "xs")))))
(DProp false "glue on duplicate-heavy inserts matches the balance-only body shape" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EApp (EVar "glueAgrees") (EApp (EApp (EApp (EVar "foldInserts") (EDictApp "insert")) (EApp (EVar "modKeys") (EVar "xs"))) (EVar "Tip"))))
(DTypeSig false "naiveFromList" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "v"))) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "v")))))
(DFunDef false "naiveFromList" ((PVar "xs")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PTuple (PVar "k") (PVar "v"))) (EApp (EApp (EApp (EDictApp "insert") (EVar "k")) (EVar "v")) (EVar "m")))) (EVar "Tip")) (EVar "xs")))
(DProp false "fromList agrees with naive fold-insert" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBinOp "&&" (EApp (EApp (EMethodRef "eq") (EApp (EVar "entries") (EApp (EDictApp "fromList") (EVar "xs")))) (EApp (EVar "entries") (EApp (EDictApp "naiveFromList") (EVar "xs")))) (EApp (EDictApp "wellFormed") (EApp (EDictApp "fromList") (EVar "xs")))))
(DProp false "fromList agrees with naive on sorted input" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "ys") (EApp (EVar "sort") (EVar "xs"))) (DoExpr (EBinOp "&&" (EApp (EApp (EMethodRef "eq") (EApp (EVar "entries") (EApp (EDictApp "fromList") (EVar "ys")))) (EApp (EVar "entries") (EApp (EDictApp "naiveFromList") (EVar "ys")))) (EApp (EDictApp "wellFormed") (EApp (EDictApp "fromList") (EVar "ys")))))))
(DProp false "fromList agrees with naive on sorted duplicate-heavy input" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "ys") (EApp (EVar "sort") (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (ETuple (EBinOp "%" (EApp (EVar "fst") (EVar "p")) (ELit (LInt 50))) (EApp (EVar "snd") (EVar "p"))))) (EVar "xs")))) (DoExpr (EBinOp "&&" (EApp (EApp (EMethodRef "eq") (EApp (EVar "entries") (EApp (EDictApp "fromList") (EVar "ys")))) (EApp (EVar "entries") (EApp (EDictApp "naiveFromList") (EVar "ys")))) (EApp (EDictApp "wellFormed") (EApp (EDictApp "fromList") (EVar "ys")))))))
(DProp false "fromList agrees with naive on sorted prefix then unsorted tail" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "ys") (EBinOp "++" (EApp (EVar "sort") (EVar "xs")) (EVar "xs"))) (DoExpr (EBinOp "&&" (EApp (EApp (EMethodRef "eq") (EApp (EVar "entries") (EApp (EDictApp "fromList") (EVar "ys")))) (EApp (EVar "entries") (EApp (EDictApp "naiveFromList") (EVar "ys")))) (EApp (EDictApp "wellFormed") (EApp (EDictApp "fromList") (EVar "ys")))))))
(DProp false "fromList agrees with naive on sorted prefix then duplicate-heavy tail" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "ys") (EBinOp "++" (EApp (EVar "sort") (EVar "xs")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (ETuple (EBinOp "%" (EApp (EVar "fst") (EVar "p")) (ELit (LInt 50))) (EApp (EVar "snd") (EVar "p"))))) (EVar "xs")))) (DoExpr (EBinOp "&&" (EApp (EApp (EMethodRef "eq") (EApp (EVar "entries") (EApp (EDictApp "fromList") (EVar "ys")))) (EApp (EVar "entries") (EApp (EDictApp "naiveFromList") (EVar "ys")))) (EApp (EDictApp "wellFormed") (EApp (EDictApp "fromList") (EVar "ys")))))))
(DProp false "a later pair overrides an entry from the ascending prefix" ((pp "k" (TyCon "Int")) (pp "v" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "ys") (EBinOp "++" (EApp (EVar "sort") (EVar "xs")) (EListLit (ETuple (EVar "k") (EVar "v"))))) (DoExpr (EBinOp "&&" (EApp (EApp (EMethodRef "eq") (EApp (EApp (EDictApp "get") (EVar "k")) (EApp (EDictApp "fromList") (EVar "ys")))) (EApp (EVar "Some") (EVar "v"))) (EApp (EDictApp "wellFormed") (EApp (EDictApp "fromList") (EVar "ys")))))))
(DProp false "union agrees with naive fold-insert" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))) (pp "ys" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "a") (EApp (EDictApp "fromList") (EVar "xs"))) (DoLet false false (PVar "b") (EApp (EDictApp "fromList") (EVar "ys"))) (DoExpr (EApp (EApp (EMethodRef "eq") (EApp (EVar "entries") (EApp (EApp (EDictApp "union") (EVar "a")) (EVar "b")))) (EApp (EVar "entries") (EApp (EApp (EDictApp "naiveUnion") (EVar "a")) (EVar "b")))))))
(DProp false "union with a tiny side agrees with naive in both orders" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))) (pp "ys" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "big") (EApp (EDictApp "fromList") (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (ETuple (EVar "i") (EVar "i")))) (ERangeList (ELit (LInt 0)) (ELit (LInt 63)) true)) (EVar "xs")))) (DoLet false false (PVar "small") (EApp (EDictApp "fromList") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "k") (PVar "v"))) (ETuple (EBinOp "%" (EVar "k") (ELit (LInt 64))) (EVar "v")))) (EApp (EApp (EVar "take") (ELit (LInt 2))) (EVar "ys"))))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EMethodRef "eq") (EApp (EVar "entries") (EApp (EApp (EDictApp "union") (EVar "big")) (EVar "small")))) (EApp (EVar "entries") (EApp (EApp (EDictApp "naiveUnion") (EVar "big")) (EVar "small")))) (EApp (EApp (EMethodRef "eq") (EApp (EVar "entries") (EApp (EApp (EDictApp "union") (EVar "small")) (EVar "big")))) (EApp (EVar "entries") (EApp (EApp (EDictApp "naiveUnion") (EVar "small")) (EVar "big"))))) (EApp (EDictApp "wellFormed") (EApp (EApp (EDictApp "union") (EVar "big")) (EVar "small")))) (EApp (EDictApp "wellFormed") (EApp (EApp (EDictApp "union") (EVar "small")) (EVar "big")))))))
(DProp false "unionWith with a tiny side agrees with naive in both orders" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))) (pp "ys" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "big") (EApp (EDictApp "fromList") (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (ETuple (EVar "i") (EVar "i")))) (ERangeList (ELit (LInt 0)) (ELit (LInt 63)) true)) (EVar "xs")))) (DoLet false false (PVar "small") (EApp (EDictApp "fromList") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "k") (PVar "v"))) (ETuple (EBinOp "%" (EVar "k") (ELit (LInt 64))) (EVar "v")))) (EApp (EApp (EVar "take") (ELit (LInt 2))) (EVar "ys"))))) (DoLet false false (PVar "f") (ELam ((PVar "x") (PVar "y")) (EBinOp "+" (EBinOp "*" (ELit (LInt 2)) (EVar "x")) (EVar "y")))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EMethodRef "eq") (EApp (EVar "entries") (EApp (EApp (EApp (EDictApp "unionWith") (EVar "f")) (EVar "big")) (EVar "small")))) (EApp (EVar "entries") (EApp (EApp (EApp (EDictApp "naiveUnionWith") (EVar "f")) (EVar "big")) (EVar "small")))) (EApp (EApp (EMethodRef "eq") (EApp (EVar "entries") (EApp (EApp (EApp (EDictApp "unionWith") (EVar "f")) (EVar "small")) (EVar "big")))) (EApp (EVar "entries") (EApp (EApp (EApp (EDictApp "naiveUnionWith") (EVar "f")) (EVar "small")) (EVar "big"))))) (EApp (EDictApp "wellFormed") (EApp (EApp (EApp (EDictApp "unionWith") (EVar "f")) (EVar "big")) (EVar "small")))) (EApp (EDictApp "wellFormed") (EApp (EApp (EApp (EDictApp "unionWith") (EVar "f")) (EVar "small")) (EVar "big")))))))
(DData Private "Tagged" () ((variant "Tagged" (ConPos (TyCon "Int") (TyCon "Int")))) ())
(DImpl false "Eq" ((TyCon "Tagged")) () ((im "eq" ((PCon "Tagged" (PVar "a") PWild) (PCon "Tagged" (PVar "b") PWild)) (EBinOp "==" (EVar "a") (EVar "b")))))
(DImpl false "Ord" ((TyCon "Tagged")) () ((im "compare" ((PCon "Tagged" (PVar "a") PWild) (PCon "Tagged" (PVar "b") PWild)) (EApp (EApp (EMethodRef "compare") (EVar "a")) (EVar "b")))))
(DTypeSig false "taggedAt" (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Tagged")) (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "taggedAt" ((PVar "n") (PVar "m")) (EApp (EApp (EMethodRef "filterMap") (EApp (EVar "tagIfAt") (EVar "n"))) (EApp (EVar "keys") (EVar "m"))))
(DTypeSig false "tagIfAt" (TyFun (TyCon "Int") (TyFun (TyCon "Tagged") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "tagIfAt" ((PVar "n") (PCon "Tagged" (PVar "i") (PVar "t"))) (EIf (EBinOp "==" (EVar "i") (EVar "n")) (EApp (EVar "Some") (EVar "t")) (EVar "None")))
(DProp false "union and unionWith keep the first map's key on a shared key" ((pp "j" (TyCon "Int"))) (EBlock (DoLet false false (PVar "n") (EApp (EApp (EVar "bitAnd") (EVar "j")) (ELit (LInt 63)))) (DoLet false false (PVar "big") (EApp (EDictApp "fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (ETuple (EApp (EApp (EVar "Tagged") (EVar "i")) (ELit (LInt 0))) (EVar "i")))) (ERangeList (ELit (LInt 0)) (ELit (LInt 63)) true)))) (DoLet false false (PVar "small") (EApp (EDictApp "fromList") (EListLit (ETuple (EApp (EApp (EVar "Tagged") (EVar "n")) (ELit (LInt 1))) (ELit (LInt 7)))))) (DoLet false false (PVar "sameSize") (EApp (EDictApp "fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (ETuple (EApp (EApp (EVar "Tagged") (EVar "i")) (ELit (LInt 1))) (EVar "i")))) (ERangeList (ELit (LInt 0)) (ELit (LInt 63)) true)))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EMethodRef "eq") (EApp (EApp (EVar "taggedAt") (EVar "n")) (EApp (EApp (EDictApp "union") (EVar "small")) (EVar "big")))) (EListLit (ELit (LInt 1)))) (EApp (EApp (EMethodRef "eq") (EApp (EApp (EVar "taggedAt") (EVar "n")) (EApp (EApp (EDictApp "union") (EVar "big")) (EVar "small")))) (EListLit (ELit (LInt 0))))) (EApp (EApp (EMethodRef "eq") (EApp (EApp (EVar "taggedAt") (EVar "n")) (EApp (EApp (EApp (EDictApp "unionWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))) (EVar "small")) (EVar "big")))) (EListLit (ELit (LInt 1))))) (EApp (EApp (EMethodRef "eq") (EApp (EApp (EVar "taggedAt") (EVar "n")) (EApp (EApp (EApp (EDictApp "unionWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))) (EVar "big")) (EVar "small")))) (EListLit (ELit (LInt 0))))) (EApp (EApp (EMethodRef "eq") (EApp (EApp (EVar "taggedAt") (EVar "n")) (EApp (EApp (EDictApp "union") (EVar "sameSize")) (EVar "big")))) (EListLit (ELit (LInt 1))))) (EApp (EApp (EMethodRef "eq") (EApp (EApp (EVar "taggedAt") (EVar "n")) (EApp (EApp (EApp (EDictApp "unionWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))) (EVar "sameSize")) (EVar "big")))) (EListLit (ELit (LInt 1))))))))
(DProp false "union keys stay strictly ascending" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))) (pp "ys" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EApp (EApp (EVar "isSortedBy") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "<" (EVar "$sec$a") (EVar "$sec$b")))) (EApp (EVar "keys") (EApp (EApp (EDictApp "union") (EApp (EDictApp "fromList") (EVar "xs"))) (EApp (EDictApp "fromList") (EVar "ys"))))))
(DProp false "unionWith agrees with naive and stays well-formed" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))) (pp "ys" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "a") (EApp (EDictApp "fromList") (EVar "xs"))) (DoLet false false (PVar "b") (EApp (EDictApp "fromList") (EVar "ys"))) (DoLet false false (PVar "got") (EApp (EApp (EApp (EDictApp "unionWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))) (EVar "a")) (EVar "b"))) (DoExpr (EBinOp "&&" (EApp (EApp (EMethodRef "eq") (EApp (EVar "entries") (EVar "got"))) (EApp (EVar "entries") (EApp (EApp (EApp (EDictApp "naiveUnionWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))) (EVar "a")) (EVar "b")))) (EApp (EDictApp "wellFormed") (EVar "got"))))))
(DProp false "difference agrees with naive and stays well-formed" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))) (pp "ys" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "a") (EApp (EDictApp "fromList") (EVar "xs"))) (DoLet false false (PVar "b") (EApp (EDictApp "fromList") (EVar "ys"))) (DoLet false false (PVar "got") (EApp (EApp (EDictApp "difference") (EVar "a")) (EVar "b"))) (DoExpr (EBinOp "&&" (EApp (EApp (EMethodRef "eq") (EApp (EVar "entries") (EVar "got"))) (EApp (EVar "entries") (EApp (EApp (EDictApp "naiveDifference") (EVar "a")) (EVar "b")))) (EApp (EDictApp "wellFormed") (EVar "got"))))))
(DProp false "intersectionWith agrees with naive and stays well-formed" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))) (pp "ys" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "a") (EApp (EDictApp "fromList") (EVar "xs"))) (DoLet false false (PVar "b") (EApp (EDictApp "fromList") (EVar "ys"))) (DoLet false false (PVar "got") (EApp (EApp (EApp (EDictApp "intersectionWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))) (EVar "a")) (EVar "b"))) (DoExpr (EBinOp "&&" (EApp (EApp (EMethodRef "eq") (EApp (EVar "entries") (EVar "got"))) (EApp (EVar "entries") (EApp (EApp (EApp (EDictApp "naiveIntersectionWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))) (EVar "a")) (EVar "b")))) (EApp (EDictApp "wellFormed") (EVar "got"))))))
(DProp false "intersection is the left-biased intersectionWith" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))) (pp "ys" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "a") (EApp (EDictApp "fromList") (EVar "xs"))) (DoLet false false (PVar "b") (EApp (EDictApp "fromList") (EVar "ys"))) (DoLet false false (PVar "got") (EApp (EApp (EDictApp "intersection") (EVar "a")) (EVar "b"))) (DoExpr (EBinOp "&&" (EApp (EApp (EMethodRef "eq") (EApp (EVar "entries") (EVar "got"))) (EApp (EVar "entries") (EApp (EApp (EApp (EDictApp "intersectionWith") (ELam ((PVar "x") PWild) (EVar "x"))) (EVar "a")) (EVar "b")))) (EApp (EDictApp "wellFormed") (EVar "got"))))))
(DProp false "intersection keeps exactly the shared keys, with the left value" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))) (pp "ys" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "a") (EApp (EDictApp "fromList") (EVar "xs"))) (DoLet false false (PVar "b") (EApp (EDictApp "fromList") (EVar "ys"))) (DoLet false false (PVar "got") (EApp (EApp (EDictApp "intersection") (EVar "a")) (EVar "b"))) (DoExpr (EBinOp "&&" (EApp (EApp (EDictApp "all") (ELam ((PVar "k")) (EBinOp "&&" (EApp (EVar "isSome") (EApp (EApp (EDictApp "get") (EVar "k")) (EVar "b"))) (EBinOp "==" (EApp (EApp (EDictApp "get") (EVar "k")) (EVar "got")) (EApp (EApp (EDictApp "get") (EVar "k")) (EVar "a")))))) (EApp (EVar "keys") (EVar "got"))) (EApp (EApp (EDictApp "all") (ELam ((PVar "k")) (EBinOp "||" (EApp (EVar "isNone") (EApp (EApp (EDictApp "get") (EVar "k")) (EVar "b"))) (EApp (EVar "isSome") (EApp (EApp (EDictApp "get") (EVar "k")) (EVar "got")))))) (EApp (EVar "keys") (EVar "a")))))))
(DProp false "Filterable: filterMap Some is the identity" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "m") (EApp (EDictApp "fromList") (EVar "xs"))) (DoLet false false (PVar "got") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "v")) (EApp (EVar "Some") (EVar "v")))) (EVar "m"))) (DoExpr (EBinOp "&&" (EApp (EApp (EMethodRef "eq") (EApp (EVar "entries") (EVar "got"))) (EApp (EVar "entries") (EVar "m"))) (EApp (EDictApp "wellFormed") (EVar "got"))))))
(DProp false "Filterable: filter agrees with filterWithKey ignoring the key" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "m") (EApp (EDictApp "fromList") (EVar "xs"))) (DoLet false false (PVar "got") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 0))))) (EVar "m"))) (DoExpr (EBinOp "&&" (EApp (EApp (EMethodRef "eq") (EApp (EVar "entries") (EVar "got"))) (EApp (EVar "entries") (EApp (EApp (EDictApp "filterWithKey") (ELam (PWild (PVar "v")) (EBinOp ">" (EVar "v") (ELit (LInt 0))))) (EVar "m")))) (EApp (EDictApp "wellFormed") (EVar "got"))))))
(DProp false "filterWithKey agrees with naive and stays well-formed" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "m") (EApp (EDictApp "fromList") (EVar "xs"))) (DoLet false false (PVar "got") (EApp (EApp (EDictApp "filterWithKey") (ELam ((PVar "k") (PVar "v")) (EBinOp ">" (EVar "v") (ELit (LInt 0))))) (EVar "m"))) (DoExpr (EBinOp "&&" (EApp (EApp (EMethodRef "eq") (EApp (EVar "entries") (EVar "got"))) (EApp (EVar "entries") (EApp (EApp (EDictApp "naiveFilterWithKey") (ELam ((PVar "k") (PVar "v")) (EBinOp ">" (EVar "v") (ELit (LInt 0))))) (EVar "m")))) (EApp (EDictApp "wellFormed") (EVar "got"))))))
(DProp false "splitAt partitions around the key and both halves stay well-formed" ((pp "k" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PTuple (PVar "below") (PVar "above")) (EApp (EApp (EDictApp "splitAt") (EVar "k")) (EApp (EDictApp "fromList") (EVar "xs")))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EDictApp "wellFormed") (EVar "below")) (EApp (EDictApp "wellFormed") (EVar "above"))) (EApp (EApp (EVar "allKeys") (ELam ((PVar "bk")) (EApp (EApp (EMethodRef "lt") (EVar "bk")) (EVar "k")))) (EVar "below"))) (EApp (EApp (EVar "allKeys") (ELam ((PVar "ak")) (EApp (EApp (EMethodRef "gt") (EVar "ak")) (EVar "k")))) (EVar "above"))))))
(DProp false "link rebuilds a well-formed map from a split" ((pp "k" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PTuple (PVar "below") (PVar "above")) (EApp (EApp (EDictApp "splitAt") (EVar "k")) (EApp (EDictApp "fromList") (EVar "xs")))) (DoLet false false (PVar "rebuilt") (EApp (EApp (EApp (EApp (EVar "link") (EVar "k")) (ELit (LInt 0))) (EVar "below")) (EVar "above"))) (DoExpr (EBinOp "&&" (EApp (EDictApp "wellFormed") (EVar "rebuilt")) (EApp (EApp (EMethodRef "eq") (EApp (EApp (EDictApp "get") (EVar "k")) (EVar "rebuilt"))) (EApp (EVar "Some") (ELit (LInt 0))))))))
(DProp false "link2 rejoins a split without its key" ((pp "k" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PTuple (PVar "below") (PVar "above")) (EApp (EApp (EDictApp "splitAt") (EVar "k")) (EApp (EDictApp "fromList") (EVar "xs")))) (DoLet false false (PVar "rebuilt") (EApp (EApp (EVar "link2") (EVar "below")) (EVar "above"))) (DoExpr (EBinOp "&&" (EApp (EDictApp "wellFormed") (EVar "rebuilt")) (EApp (EApp (EMethodRef "eq") (EApp (EVar "entries") (EVar "rebuilt"))) (EApp (EVar "entries") (EApp (EApp (EDictApp "delete") (EVar "k")) (EApp (EDictApp "fromList") (EVar "xs")))))))))
(DProp false "entriesFrom is the limited run of entries from the start key" ((pp "k" (TyCon "Int")) (pp "n" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "m") (EApp (EDictApp "fromList") (EVar "xs"))) (DoExpr (EApp (EApp (EMethodRef "eq") (EApp (EApp (EApp (EDictApp "entriesFrom") (EApp (EVar "Some") (EVar "k"))) (EApp (EVar "Some") (EVar "n"))) (EVar "m"))) (EApp (EApp (EVar "take") (EVar "n")) (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "key") PWild)) (EApp (EApp (EMethodRef "gte") (EVar "key")) (EVar "k")))) (EApp (EVar "entries") (EVar "m"))))))))
(DProp false "entriesFrom bounded on one side only still agrees with entries" ((pp "k" (TyCon "Int")) (pp "n" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "m") (EApp (EDictApp "fromList") (EVar "xs"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EMethodRef "eq") (EApp (EApp (EApp (EDictApp "entriesFrom") (EVar "None")) (EVar "None")) (EVar "m"))) (EApp (EVar "entries") (EVar "m"))) (EApp (EApp (EMethodRef "eq") (EApp (EApp (EApp (EDictApp "entriesFrom") (EVar "None")) (EApp (EVar "Some") (EVar "n"))) (EVar "m"))) (EApp (EApp (EVar "take") (EVar "n")) (EApp (EVar "entries") (EVar "m"))))) (EApp (EApp (EMethodRef "eq") (EApp (EApp (EApp (EDictApp "entriesFrom") (EApp (EVar "Some") (EVar "k"))) (EVar "None")) (EVar "m"))) (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "key") PWild)) (EApp (EApp (EMethodRef "gte") (EVar "key")) (EVar "k")))) (EApp (EVar "entries") (EVar "m"))))))))
