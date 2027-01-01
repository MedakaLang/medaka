# META
source_lines=752
stages=DESUGAR,MARK
# SOURCE
{- | A growable, mutable array.

   `Vector a` holds its elements in an array with spare capacity, so `pushInPlace`
   costs amortized `O(1)` and indexing is `O(1)`. The writing operations
   change the vector in place and return `Unit`. Use `array` when the length
   is known up front, and `Vector` when elements accumulate.

   `length` is the number of elements; `capacity` is the size of the backing
   store, which doubles when it fills. The `Foldable` instance makes
   `toList`, `sum`, `elem`, and `any` work on a vector. -}

-- Representation: `Vector backing len` where `!backing` is the backing array
-- (its `arrayLength` is the capacity) and `!len` is the number of live
-- elements (`0 <= len <= capacity`).  Both are `Ref`s, mutated in place.
-- Slots `[len, capacity)` are scratch, never read; they hold whatever value
-- last filled them (the most recent `pushInPlace`'s element on a grow).  Iteration
-- and instances only ever touch the live range `[0, len)`.  `new` starts at
-- capacity 0 and allocates on first `pushInPlace`, using the pushed element as the
-- fill, so no dummy value is needed to construct one.

import core.{
  Ordering(..),
  Ord,
  Debug,
  Display,
  Foldable,
  Option,
  Index,
  IndexMut,
}

-- `sortInPlaceBy` sorts through `array.sortBy` on a copy of the live range,
-- so the mutators work on the backing array directly rather than round-tripping
-- through a list.
import array as A

{- | A growable array.

   The type is abstract: a vector is made by `new`, `fromList` or `fromArray`
   and read and changed through this module's functions. -}
export data Vector a = Vector (Ref (Array a)) (Ref Int)

-- Live element count (internal; the public name is `Foldable.length`).
count : Vector a -> Int
count (Vector _ len) = !len

-- # Construction

{- | A new, empty vector.

   Each call allocates its own vector, which is why it takes `Unit`. The
   backing store is allocated on the first `pushInPlace`.

   > length (new () : Vector Int)
   0 -}
export
new : Unit -> Vector a
new _ = Vector (Ref [||]) (Ref 0)

{- | A vector holding the elements of a list, in order.

   The capacity equals the length, so the next `pushInPlace` grows the store.

   > length (fromList [1, 2, 3])
   3 -}
export
fromList : List a -> Vector a
fromList xs =
  let arr = arrayFromList xs
  Vector (Ref arr) (Ref (arrayLength arr))

{- | A vector holding a copy of an array's elements.

   Later changes to the vector do not affect the array.

   > toList (fromArray [|1, 2|])
   [1, 2] -}
export
fromArray : Array a -> Vector a
fromArray arr =
  let c = arrayCopy arr
  Vector (Ref c) (Ref (arrayLength c))

{- | A new vector with the same elements.

   Later changes to either vector do not affect the other.

   > let v = fromList [1, 2, 3] in let w = copy v in let _ = pushInPlace 4 w in (toList v, toList w)
   ([1, 2, 3], [1, 2, 3, 4]) -}
export
copy : Vector a -> Vector a
copy v =
  let arr = toArray v
  Vector (Ref arr) (Ref (arrayLength arr))

-- > toList (copy (new () : Vector Int))
-- []

-- # Reading

{- | The size of the backing store, which is at least `length`.

   > capacity (fromList [1, 2, 3])
   3 -}
export
capacity : Vector a -> Int
capacity (Vector backing _) = arrayLength !backing

{- | The element at index `i`, or `None` when `i` is out of range.

   > get 1 (fromList [10, 20, 30])
   Some 20
   > get 5 (fromList [10, 20, 30])
   None -}
export
get : Int -> Vector a -> Option a
get i (Vector backing len)
  | i >= 0 && i < !len = Some (arrayGetUnsafe i !backing)
  | otherwise = None

{- | `v[i]` is the element at index `i`, in `O(1)`.

   Panics with an index error when `i` is out of range; `get` is the
   `Option`-returning form. -}
export impl Index (Vector a) Int a where
  index (Vector backing len) i =
    if i >= 0 && i < !len then arrayGetUnsafe i !backing else indexErrorAt i

{- | The first element, or `None` when the vector is empty.

   > first (fromList [10, 20, 30])
   Some 10 -}
export
first : Vector a -> Option a
first ma = get 0 ma

{- | The last element, or `None` when the vector is empty.

   > last (fromList [10, 20, 30])
   Some 30 -}
export
last : Vector a -> Option a
last ma = get (count ma - 1) ma

-- # Conversion

elemsGo : Array a -> Int -> List a -> List a
elemsGo arr i acc
  | i < 0 = acc
  | otherwise = elemsGo arr (i - 1) (arrayGetUnsafe i arr :: acc)

-- The live elements as a list, in order (used by `Foldable.toList`).
elems : Vector a -> List a
elems (Vector backing len) = elemsGo !backing (!len - 1) []

{- | A new array holding the vector's elements.

   > arrayLength (toArray (fromList [1, 2, 3]))
   3 -}
export
toArray : Vector a -> Array a
toArray (Vector backing len) =
  let arr = !backing
  arrayMakeWith !len (i => arrayGetUnsafe i arr)

-- # Mutation

{- | Appends `x` to the end of the vector.

   Amortized `O(1)`: the backing store doubles when it is full.

   > let v = fromList [1, 2] in let _ = pushInPlace 3 v in toList v
   [1, 2, 3] -}
export
pushInPlace : a -> Vector a -> Unit
pushInPlace x (Vector backing len)
  | !len < arrayLength !backing =
    arraySetUnsafe !len x !backing
    len := !len + 1
  | otherwise =
    let oldArr = !backing
    let oldLen = !len
    let newCap = if oldLen == 0 then 1 else oldLen * 2
    let newArr = arrayMake newCap x
    arrayBlit oldArr 0 newArr 0 oldLen
    backing := newArr
    len := oldLen + 1

{- | Removes and returns the last element, or `None` when the vector is
   empty.

   The capacity is kept.

   > popInPlace (fromList [1, 2, 3])
   Some 3 -}
export
popInPlace : Vector a -> Option a
popInPlace (Vector backing len)
  | !len == 0 = None
  | otherwise =
    let i = !len - 1
    let x = arrayGetUnsafe i !backing
    len := i
    Some x

{- | Replaces the element at index `i` with `x`.

   Panics when `i` is out of range; `pushInPlace` extends the vector.

   > let v = fromList [1, 2, 3] in let _ = setInPlace 1 9 v in toList v
   [1, 9, 3] -}
export
setInPlace : Int -> a -> Vector a -> Unit
setInPlace i x (Vector backing len)
  | i >= 0 && i < !len = arraySetUnsafe i x !backing
  | otherwise = indexErrorAt i

{- | `v[i] := x` replaces the element at index `i` in place, in `O(1)`.

   Panics with an index error when `i` is out of range. -}
export impl IndexMut (Vector a) Int a where
  setIndex (Vector backing len) i v =
    if i >= 0 && i < !len then
      arraySetUnsafe i v !backing
      Vector backing len
    else
      indexErrorAt i

{- | Exchanges the elements at indices `i` and `j`.

   Panics when either is out of range.

   > let v = fromList [1, 2, 3] in let _ = swapInPlace 0 2 v in toList v
   [3, 2, 1] -}
export
swapInPlace : Int -> Int -> Vector a -> Unit
swapInPlace i j (Vector backing len)
  | i < 0 || i >= !len = indexErrorAt i
  | j < 0 || j >= !len = indexErrorAt j
  | otherwise =
    let arr = !backing
    let xi = arrayGetUnsafe i arr
    arraySetUnsafe i (arrayGetUnsafe j arr) arr
    arraySetUnsafe j xi arr

{- | Removes every element.

   The capacity is kept.

   > let v = fromList [1, 2, 3] in let _ = clearInPlace v in length v
   0 -}
export
clearInPlace : Vector a -> Unit
clearInPlace (Vector _ len) = len := 0

{- | Keeps the first `n` elements and removes the rest.

   Nothing happens when `n` is at least the length, and `n <= 0` removes every
   element. The capacity is kept.

   > let v = fromList [1, 2, 3, 4] in let _ = truncateInPlace 2 v in toList v
   [1, 2] -}
export
truncateInPlace : Int -> Vector a -> Unit
truncateInPlace n (Vector _ len)
  | n >= !len = ()
  | n <= 0 = len := 0
  | otherwise = len := n

-- > let v = fromList [1, 2] in let _ = truncateInPlace 9 v in toList v
-- [1, 2]
-- > let v = fromList [1, 2] in let _ = truncateInPlace (-3) v in toList v
-- []

-- Runs [body] on the storage and length [v] has now. [body] rewrites the storage and
-- answers the new length, at most the one it was given. A callback it runs may change
-- [v], and so replace its storage or length: both are put back.
rebuildInPlace : Vector a -> (Array a -> Int -> <e> Int) -> <e> Unit
rebuildInPlace (Vector backing len) body =
  let arr = !backing
  let kept = body arr !len
  backing := arr
  len := kept

mapInPlaceGo : (a -> <e> a) -> Array a -> Int -> Int -> <e> Unit
mapInPlaceGo f arr i0 n = go i0
  where
    go i
      | i >= n = ()
      | otherwise =
        arraySetUnsafe i (f (arrayGetUnsafe i arr)) arr
        go (i + 1)

{- | Replaces every element with `f` applied to it.

   A change that `f` makes to the vector itself is lost.

   > let v = fromList [1, 2, 3] in let _ = mapInPlace (x => x * 10) v in toList v
   [10, 20, 30] -}
export
mapInPlace : (a -> <e> a) -> Vector a -> <e> Unit
mapInPlace f v = rebuildInPlace v (arr n =>
  mapInPlaceGo f arr 0 n
  n)

filterInPlaceGo : (a -> <e> Bool) -> Array a -> Int -> <e> Int
filterInPlaceGo p arr n = go 0 0
  where
    go i k =
      if i >= n then
        k
      else
        let x = arrayGetUnsafe i arr
        if p x then
          arraySetUnsafe k x arr
          go (i + 1) (k + 1)
        else
          go (i + 1) k

{- | Removes every element the predicate rejects, keeping the others in order.

   The capacity is kept. A change that the predicate makes to the vector itself
   is lost.

   > let v = fromList [1, 2, 3, 4] in let _ = filterInPlace isEven v in toList v
   [2, 4] -}
export
filterInPlace : (a -> <e> Bool) -> Vector a -> <e> Unit
filterInPlace p v = rebuildInPlace v (filterInPlaceGo p)

-- > let v = fromList ([] : List Int) in let _ = filterInPlace isEven v in toList v
-- []
-- > let v = fromList [1, 3] in let _ = filterInPlace isEven v in toList v
-- []

{- | Replaces the element at index `i` with `f` applied to it.

   Panics when `i` is out of range, as `setInPlace` does.

   > let v = fromList [1, 2, 3] in let _ = adjustInPlace (x => x * 10) 1 v in toList v
   [1, 20, 3] -}
export
adjustInPlace : (a -> <e> a) -> Int -> Vector a -> <e> Unit
adjustInPlace f i (Vector backing len)
  | i >= 0 && i < !len =
    arraySetUnsafe i (f (arrayGetUnsafe i !backing)) !backing
  | otherwise = indexErrorAt i

{- | Reverses the order of the elements in place.

   > let v = fromList [1, 2, 3] in let _ = reverseInPlace v in toList v
   [3, 2, 1] -}
export
reverseInPlace : Vector a -> Unit
reverseInPlace (Vector backing len) = go 0 (!len - 1)
  where
    go i j =
      if i >= j then
        ()
      else
        swapInPlace i j (Vector backing len)
        go (i + 1) (j - 1)

-- > let v = fromList ([] : List Int) in let _ = reverseInPlace v in toList v
-- []
-- > let v = fromList [1, 2, 3, 4] in let _ = reverseInPlace v in toList v
-- [4, 3, 2, 1]

-- # Editing and sorting

-- All four mutate and return `Unit`, which is `vector`'s half of the mutation
-- contract (`map`/`set`/`list` return the container; `hash_map`/`hash_set`/
-- `array`/`vector` return `Unit`).  Index handling matches `list.insertAt`/
-- `list.removeAt` exactly: both clamp rather than panic.
--
-- `isEmpty` is deliberately not added here: `impl Foldable Vector` below
-- already defines it, so a module-level one would shadow the method.

-- Moves `arr[k - 1]` to `arr[k]` for k from `hi` down to `lo + 1`, opening
-- slot `lo`. Walks downward so no element is read after it is overwritten.
shiftUpGo : Array a -> Int -> Int -> Unit
shiftUpGo arr hi0 lo = go hi0
  where
    go hi =
      if hi <= lo then
        ()
      else
        arraySetUnsafe hi (arrayGetUnsafe (hi - 1) arr) arr
        go (hi - 1)

-- Moves `arr[k + 1]` to `arr[k]` for k from `lo` up to `hi - 1`, closing the
-- gap left by the removed element.
shiftDownGo : Array a -> Int -> Int -> Unit
shiftDownGo arr lo0 hi = go lo0
  where
    go lo =
      if lo >= hi then
        ()
      else
        arraySetUnsafe lo (arrayGetUnsafe (lo + 1) arr) arr
        go (lo + 1)

{- | Inserts `x` at index `i`, shifting the following elements right.

   An index at or below `0` prepends; an index at or beyond the length
   appends.

   > let v = fromList [1, 2, 3] in let _ = insertAtInPlace 1 9 v in toList v
   [1, 9, 2, 3] -}
export
insertAtInPlace : Int -> a -> Vector a -> Unit
insertAtInPlace i x (Vector backing len) =
  let n = !len
  let j = if i < 0 then 0 else min i n
  pushInPlace x (Vector backing len)
  let arr = !backing
  shiftUpGo arr n j
  arraySetUnsafe j x arr

-- > let v = fromList [1, 2] in let _ = insertAtInPlace 7 9 v in toList v
-- [1, 2, 9]

{- | Removes the element at index `i`.

   Nothing happens when `i` is out of range.

   > let v = fromList [1, 2, 3] in let _ = removeAtInPlace 1 v in toList v
   [1, 3] -}
export
removeAtInPlace : Int -> Vector a -> Unit
removeAtInPlace i (Vector backing len)
  | i < 0 || i >= !len = ()
  | otherwise =
    shiftDownGo !backing i (!len - 1)
    len := !len - 1

-- > let v = fromList [1, 2] in let _ = removeAtInPlace 7 v in toList v
-- [1, 2]

{- | Sorts the elements in place by `cmp`.

   The sort is stable: elements that compare equal keep their original
   order. A change that `cmp` makes to the vector itself is lost.

   > let v = fromList [3, 1, 4, 1, 5] in let _ = sortInPlaceBy compare v in toList v
   [1, 1, 3, 4, 5] -}
export
sortInPlaceBy : (a -> a -> <e> Ordering) -> Vector a -> <e> Unit
sortInPlaceBy cmp v = rebuildInPlace v (arr n =>
  let sorted = A.sortBy cmp (toArray v)
  arrayBlit sorted 0 arr 0 n
  n)

{- | Sorts the elements in place in ascending order.

   The sort is stable.

   > let v = fromList [3, 1, 2] in let _ = sortInPlace v in toList v
   [1, 2, 3] -}
export
sortInPlace : Ord a => Vector a -> Unit
sortInPlace ma = sortInPlaceBy compare ma

-- ── Folds (index-based; never allocate a list) ──────────────────────────

foldGo : (b -> a -> <e> b) -> b -> Array a -> Int -> Int -> <e> b
foldGo f z0 arr i0 n = go z0 i0
  where
    go z i
      | i >= n = z
      | otherwise = go (f z (arrayGetUnsafe i arr)) (i + 1)

foldRightGo : (a -> b -> <e> b) -> b -> Array a -> Int -> <e> b
foldRightGo f z0 arr i0 = go z0 i0
  where
    go z i
      | i < 0 = z
      | otherwise = go (f (arrayGetUnsafe i arr) z) (i - 1)

foldUntilGo : (b -> a -> <e> ControlFlow b) -> b -> Array a -> Int -> <e> b
foldUntilGo f z0 arr n = go z0 0
  where
    go z i
      | i >= n = z
      | otherwise = match f z (arrayGetUnsafe i arr)
        Continue z' => go z' (i + 1)
        Break r => r

-- ── Instances ───────────────────────────────────────────────────────────

{- | The `Foldable` methods visit the elements in order, so `toList`,
   `length`, `sum`, `elem`, and `any` work on a vector. `foldRight` combines
   from the last element back. A step that changes the vector while
   `foldUntil` runs sees the change.

   > sum (fromList [1, 2, 3, 4])
   10 -}
export impl Foldable Vector where
  fold f z (Vector backing len) = foldGo f z !backing 0 !len
  foldRight f z (Vector backing len) = foldRightGo f z !backing (!len - 1)
  foldUntil f z (Vector backing len) = foldUntilGo f z !backing !len
  toList ma = elems ma
  isEmpty (Vector _ len) = !len == 0
  length (Vector _ len) = !len

-- > length (fromList [9, 8, 7])
-- 3

{- | Two vectors are equal when they hold equal elements in the same order.
   Capacity does not matter.

   > eq (fromList [1, 2, 3]) (fromList [1, 2, 3])
   True -}
export impl Eq (Vector a) requires Eq a where
  eq a b = if count a /= count b then False else eq (elems a) (elems b)

{- | Vectors compare lexicographically over their elements, and a strict
   prefix sorts first. Capacity does not matter, so this agrees with `Eq`:
   `compare a b` is `Eq` exactly when `a == b`, for an element type whose
   `Ord` agrees with its `Eq` (`Float` NaN does not, as for `List` and
   `Array`).

   A vector used as a Map key (or Set element) and then mutated in place
   breaks that container's order.

   > compare (fromList [1, 2]) (fromList [1, 2, 0])
   Lt -}
export impl Ord (Vector a) requires Ord a where
  compare (Vector ba la) (Vector bb lb) =
    compareFrom !ba !bb (min !la !lb) (compare !la !lb)

-- Both walks below run in chunks of `chunkLen` elements: the outer loop
-- recurses once per chunk and the inner loop once per element of a chunk, so
-- `medaka run` (no tail-call optimisation) never recurses once per element.
chunkLen : Int
chunkLen = 1024

-- The state after `block lo hi` has run over each chunk `[lo, hi)` of `[0, n)`
-- in order, starting from `start` and stopping early once `finished` holds.
chunkedWalk : Int -> s -> (Int -> Int -> s -> s) -> (s -> Bool) -> s
chunkedWalk n start block finished = outer 0 start
  where
    outer lo state =
      if lo >= n || finished state then
        state
      else
        outer (lo + chunkLen) (block lo (min n (lo + chunkLen)) state)

-- `tie` is the answer when the shared prefix `[0, n)` compares equal.
compareFrom : Ord a => Array a -> Array a -> Int -> Ordering -> Ordering
compareFrom xs ys n tie = settle (chunkedWalk n Eq (lo hi _ => inner lo hi) differs)
  where
    differs r = r /= Eq
    settle Eq = tie
    settle r = r
    inner i hi =
      if i >= hi then
        Eq
      else match compare (arrayGetUnsafe i xs) (arrayGetUnsafe i ys)
        Eq => inner (i + 1) hi
        r => r

{- | A vector hashes as the list of its elements does: `0`, then
   `derivedHashStep acc (hash x)` for each element in index order. A vector,
   an array and a list of the same elements hash equally, and capacity does
   not matter, so equal vectors hash equally.

   A vector used as a HashMap key (or HashSet element) and then mutated
   is lost in its bucket.

   > hash (fromList [1, 2, 3]) == hash [1, 2, 3]
   True -}
export impl Hashable (Vector a) requires Hashable a where
  hash (Vector backing len) = hashFrom !backing !len

hashFrom : Hashable a => Array a -> Int -> Int
hashFrom arr n = chunkedWalk n 0 inner (_ => False)
  where
    inner lo hi acc =
      if lo >= hi then
        acc
      else
        inner (lo + 1) hi (derivedHashStep acc (hash (arrayGetUnsafe lo arr)))

{- | `debug` renders a vector as `fromList [x, ...]`.

   > debug (fromList [1, 2, 3])
   "fromList [1, 2, 3]" -}
export impl Debug (Vector a) requires Debug a where
  debug ma = "fromList \{debug (elems ma)}"

{- | `display` renders a vector as `fromList [x, ...]`, with the elements
   in their own `display` form.

   > display (fromList ["a", "b"])
   "fromList [a, b]" -}
export impl Display (Vector a) requires Display a where
  display ma = "fromList \{display (elems ma)}"

-- # Bulk operations

-- The smallest doubling of `cap` that is at least `needed`, starting from 1
-- when `cap` is 0. `pushInPlace` only ever needs one `* 2` step because it adds one
-- element at a time; `pushArrayInPlace` can jump several capacity classes in a
-- single call, so this loops the same way `pushInPlace`'s own doubling would if it
-- had to. `byte_builder` runs the same arithmetic over a byte block's
-- capacity and keeps its own copy: this one is module-private, and an import
-- of this module there would put `Vector` and its instances into dispatch
-- scope for every module that imports `byte_builder`.
growTo : Int -> Int -> Int
-- lint-disable-next-line rule-duplicate-body
growTo cap needed =
  if cap >= needed then cap else growTo (if cap == 0 then 1 else cap * 2) needed

{- | Appends every element of `xs`, in order, in one bulk copy.

   Amortized `O(1)` per element. The backing store grows at most once, to
   the smallest doubling that holds the result, so appending many elements
   costs one copy of the live prefix (when it grows) and one copy of `xs`,
   not one grow per element.

   > let v = fromList [1, 2] in let _ = pushArrayInPlace [|3, 4|] v in toList v
   [1, 2, 3, 4] -}
export
pushArrayInPlace : Array a -> Vector a -> Unit
pushArrayInPlace xs (Vector backing len) =
  let n = arrayLength xs
  let needed = !len + n
  let () =
    if needed > arrayLength !backing then
      let newArr =
        arrayMake (growTo (arrayLength !backing) needed) (arrayGetUnsafe 0 xs)
      arrayBlit !backing 0 newArr 0 !len
      backing := newArr
  let () = arrayBlit xs 0 !backing !len n
  len := needed

{- | The live backing array and its length, with no copy.

   For a caller that scans elements in place and would rather not pay
   `toArray`'s allocation. The array is the vector's own backing store: a
   write through it is visible in the vector, and slots at or past the
   returned length are spare capacity, not live elements. -}
export
partsUnsafe : Vector a -> (Array a, Int)
partsUnsafe (Vector backing len) = (!backing, !len)

-- ── Property tests ──────────────────────────────────────────────────────

-- An INDEPENDENT sortInPlace oracle (insertion sortInPlace, not a mergesort) so the laws
-- below cross-check `sortInPlaceBy` against a different algorithm rather than
-- against a rearrangement of itself.
-- lint-disable-next-line rule-stdlib-reimpl
naiveInsert : Ord a => a -> List a -> List a
naiveInsert x [] = [x]
naiveInsert x (y :: ys) =
  if lte x y then x :: y :: ys else y :: naiveInsert x ys

naiveSort : Ord a => List a -> List a
-- Same independent-oracle purpose as `naiveInsert` above, built on it directly.
-- lint-disable-next-line rule-stdlib-reimpl
naiveSort [] = []
naiveSort (x :: xs) = naiveInsert x (naiveSort xs)

-- `list.insertAt`'s clamp, restated so the laws can name the landing index.
clampIdx : Int -> Int -> Int
clampIdx i n
  | i < 0 = 0
  | i > n = n
  | otherwise = i

-- Pair each element with its input position, for the stability law.
tagFrom : Int -> List a -> List (Int, a)
tagFrom _ [] = []
tagFrom i (x :: xs) = (i, x) :: tagFrom (i + 1) xs

-- A deliberately COARSE sortInPlace key, so ties are common.
coarseKey : (Int, Int) -> Int
coarseKey (_, x) = if x < 0 then (0 - x) % 3 else x % 3

posOf : (Int, Int) -> Int
posOf (i, _) = i

{- Sorted by `coarseKey`, and STABLE: within a run of equal keys the original
   positions must still ascend.  Checked pairwise over the output. -}
sortedAndStable : List (Int, Int) -> Bool
sortedAndStable [] = True
sortedAndStable (_ :: []) = True
sortedAndStable (a :: b :: rest) =
  coarseKey a <= coarseKey b
    && (coarseKey a < coarseKey b || posOf a < posOf b)
    && sortedAndStable (b :: rest)

-- LAW: `sortInPlace` agrees with an independent sortInPlace oracle, so it is both
-- ascending AND a permutation of the input -- either property alone is
-- satisfiable by a wrong implementation (`[]` is ascending; the identity is a
-- permutation).
prop "sortInPlace agrees with an independent insertion sortInPlace" (xs : List Int) =
  let ma = fromList xs
  sortInPlace ma
  eq (toList ma) (naiveSort xs)

-- LAW: sorting an already-sorted vector changes nothing.
prop "sortInPlace is idempotent" (xs : List Int) =
  let ma = fromList xs
  sortInPlace ma
  let once = toList ma
  sortInPlace ma
  eq (toList ma) once

-- LAW: `sortInPlaceBy` is STABLE -- sorting on a coarse key must leave tied
-- elements in their original relative order.  A total-order oracle cannot see
-- this, which is why it gets its own law.
prop "sortInPlaceBy is stable on ties" (xs : List Int) =
  let ma = fromList (tagFrom 0 xs)
  sortInPlaceBy (a b => compare (coarseKey a) (coarseKey b)) ma
  sortedAndStable (toList ma) && length ma == length (fromList xs)

-- LAW: `insertAtInPlace` grows the vector by one and lands `x` at the CLAMPED
-- index; `removeAtInPlace` at that same index undoes it exactly.  Stating them as a
-- round trip pins both functions' index conventions at once.
prop "insertAtInPlace lands at the clamped index and removeAtInPlace undoes it" (xs : List Int) (n : Int) (x : Int) =
  let ma = fromList xs
  let i = clampIdx n (length ma)
  insertAtInPlace n x ma
  let grew = length ma == length (fromList xs) + 1
  let landed = eq (get i ma) (Some x)
  removeAtInPlace i ma
  grew && landed && eq (toList ma) xs

-- LAW: `removeAtInPlace` out of range is a NO-OP -- not a panic, and not a silent
-- edit of the nearest element (`list.removeAt`'s behavior).
prop "removeAtInPlace out of range is a no-op" (xs : List Int) =
  let ma = fromList xs
  removeAtInPlace (length ma) ma
  removeAtInPlace (0 - 1) ma
  eq (toList ma) xs

-- LAW: `Display (Vector a)` renders the LIVE range in the same
-- `fromList [...]` shape as `Debug`, and agrees with `Eq` -- equal vectors
-- render identically, unequal ones do not.  The `pushInPlace`-then-`popInPlace` clause is
-- what proves the scratch tail past `len` stays invisible.
prop "Display Vector shows only the live range and agrees with Eq" (xs : List Int) (y : Int) =
  let a = fromList xs
  let b = fromList xs
  pushInPlace y b
  let differs = not (eq (display a) (display b))
  let popped = popInPlace b
  differs
    && popped == Some y
    && eq (display a) (display b)
    && eq (display a) "fromList \{display xs}"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("core") ((mem "Ordering" true) (mem "Ord" false) (mem "Debug" false) (mem "Display" false) (mem "Foldable" false) (mem "Option" false) (mem "Index" false) (mem "IndexMut" false))))
(DUse false (UseAlias ("array") "A"))
(DData Abstract "Vector" ("a") ((variant "Vector" (ConPos (TyApp (TyCon "Ref") (TyApp (TyCon "Array") (TyVar "a"))) (TyApp (TyCon "Ref") (TyCon "Int"))))) ())
(DTypeSig false "count" (TyFun (TyApp (TyCon "Vector") (TyVar "a")) (TyCon "Int")))
(DFunDef false "count" ((PCon "Vector" PWild (PVar "len"))) (EUnOp "!" (EVar "len")))
(DTypeSig true "new" (TyFun (TyCon "Unit") (TyApp (TyCon "Vector") (TyVar "a"))))
(DFunDef false "new" (PWild) (EApp (EApp (EVar "Vector") (EApp (EVar "Ref") (EArrayLit))) (EApp (EVar "Ref") (ELit (LInt 0)))))
(DTypeSig true "fromList" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "Vector") (TyVar "a"))))
(DFunDef false "fromList" ((PVar "xs")) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "arrayFromList") (EVar "xs"))) (DoExpr (EApp (EApp (EVar "Vector") (EApp (EVar "Ref") (EVar "arr"))) (EApp (EVar "Ref") (EApp (EVar "arrayLength") (EVar "arr")))))))
(DTypeSig true "fromArray" (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyApp (TyCon "Vector") (TyVar "a"))))
(DFunDef false "fromArray" ((PVar "arr")) (EBlock (DoLet false false (PVar "c") (EApp (EVar "arrayCopy") (EVar "arr"))) (DoExpr (EApp (EApp (EVar "Vector") (EApp (EVar "Ref") (EVar "c"))) (EApp (EVar "Ref") (EApp (EVar "arrayLength") (EVar "c")))))))
(DTypeSig true "copy" (TyFun (TyApp (TyCon "Vector") (TyVar "a")) (TyApp (TyCon "Vector") (TyVar "a"))))
(DFunDef false "copy" ((PVar "v")) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "toArray") (EVar "v"))) (DoExpr (EApp (EApp (EVar "Vector") (EApp (EVar "Ref") (EVar "arr"))) (EApp (EVar "Ref") (EApp (EVar "arrayLength") (EVar "arr")))))))
(DTypeSig true "capacity" (TyFun (TyApp (TyCon "Vector") (TyVar "a")) (TyCon "Int")))
(DFunDef false "capacity" ((PCon "Vector" (PVar "backing") PWild)) (EApp (EVar "arrayLength") (EUnOp "!" (EVar "backing"))))
(DTypeSig true "get" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Vector") (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a")))))
(DFunDef false "get" ((PVar "i") (PCon "Vector" (PVar "backing") (PVar "len"))) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "i") (ELit (LInt 0))) (EBinOp "<" (EVar "i") (EUnOp "!" (EVar "len")))) (EApp (EVar "Some") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EUnOp "!" (EVar "backing")))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DImpl true "Index" ((TyApp (TyCon "Vector") (TyVar "a")) (TyCon "Int") (TyVar "a")) () ((im "index" ((PCon "Vector" (PVar "backing") (PVar "len")) (PVar "i")) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "i") (ELit (LInt 0))) (EBinOp "<" (EVar "i") (EUnOp "!" (EVar "len")))) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EUnOp "!" (EVar "backing"))) (EApp (EVar "indexErrorAt") (EVar "i"))))))
(DTypeSig true "first" (TyFun (TyApp (TyCon "Vector") (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a"))))
(DFunDef false "first" ((PVar "ma")) (EApp (EApp (EVar "get") (ELit (LInt 0))) (EVar "ma")))
(DTypeSig true "last" (TyFun (TyApp (TyCon "Vector") (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a"))))
(DFunDef false "last" ((PVar "ma")) (EApp (EApp (EVar "get") (EBinOp "-" (EApp (EVar "count") (EVar "ma")) (ELit (LInt 1)))) (EVar "ma")))
(DTypeSig false "elemsGo" (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "elemsGo" ((PVar "arr") (PVar "i") (PVar "acc")) (EIf (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EVar "acc") (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "elemsGo") (EVar "arr")) (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EBinOp "::" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (EVar "acc"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "elems" (TyFun (TyApp (TyCon "Vector") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "elems" ((PCon "Vector" (PVar "backing") (PVar "len"))) (EApp (EApp (EApp (EVar "elemsGo") (EUnOp "!" (EVar "backing"))) (EBinOp "-" (EUnOp "!" (EVar "len")) (ELit (LInt 1)))) (EListLit)))
(DTypeSig true "toArray" (TyFun (TyApp (TyCon "Vector") (TyVar "a")) (TyApp (TyCon "Array") (TyVar "a"))))
(DFunDef false "toArray" ((PCon "Vector" (PVar "backing") (PVar "len"))) (EBlock (DoLet false false (PVar "arr") (EUnOp "!" (EVar "backing"))) (DoExpr (EApp (EApp (EVar "arrayMakeWith") (EUnOp "!" (EVar "len"))) (ELam ((PVar "i")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")))))))
(DTypeSig true "pushInPlace" (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Vector") (TyVar "a")) (TyCon "Unit"))))
(DFunDef false "pushInPlace" ((PVar "x") (PCon "Vector" (PVar "backing") (PVar "len"))) (EIf (EBinOp "<" (EUnOp "!" (EVar "len")) (EApp (EVar "arrayLength") (EUnOp "!" (EVar "backing")))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EUnOp "!" (EVar "len"))) (EVar "x")) (EUnOp "!" (EVar "backing")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "len")) (EBinOp "+" (EUnOp "!" (EVar "len")) (ELit (LInt 1)))))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "oldArr") (EUnOp "!" (EVar "backing"))) (DoLet false false (PVar "oldLen") (EUnOp "!" (EVar "len"))) (DoLet false false (PVar "newCap") (EIf (EBinOp "==" (EVar "oldLen") (ELit (LInt 0))) (ELit (LInt 1)) (EBinOp "*" (EVar "oldLen") (ELit (LInt 2))))) (DoLet false false (PVar "newArr") (EApp (EApp (EVar "arrayMake") (EVar "newCap")) (EVar "x"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "arrayBlit") (EVar "oldArr")) (ELit (LInt 0))) (EVar "newArr")) (ELit (LInt 0))) (EVar "oldLen"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "backing")) (EVar "newArr"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "len")) (EBinOp "+" (EVar "oldLen") (ELit (LInt 1)))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "popInPlace" (TyFun (TyApp (TyCon "Vector") (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a"))))
(DFunDef false "popInPlace" ((PCon "Vector" (PVar "backing") (PVar "len"))) (EIf (EBinOp "==" (EUnOp "!" (EVar "len")) (ELit (LInt 0))) (EVar "None") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "i") (EBinOp "-" (EUnOp "!" (EVar "len")) (ELit (LInt 1)))) (DoLet false false (PVar "x") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EUnOp "!" (EVar "backing")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "len")) (EVar "i"))) (DoExpr (EApp (EVar "Some") (EVar "x")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "setInPlace" (TyFun (TyCon "Int") (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Vector") (TyVar "a")) (TyCon "Unit")))))
(DFunDef false "setInPlace" ((PVar "i") (PVar "x") (PCon "Vector" (PVar "backing") (PVar "len"))) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "i") (ELit (LInt 0))) (EBinOp "<" (EVar "i") (EUnOp "!" (EVar "len")))) (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "i")) (EVar "x")) (EUnOp "!" (EVar "backing"))) (EIf (EVar "otherwise") (EApp (EVar "indexErrorAt") (EVar "i")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DImpl true "IndexMut" ((TyApp (TyCon "Vector") (TyVar "a")) (TyCon "Int") (TyVar "a")) () ((im "setIndex" ((PCon "Vector" (PVar "backing") (PVar "len")) (PVar "i") (PVar "v")) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "i") (ELit (LInt 0))) (EBinOp "<" (EVar "i") (EUnOp "!" (EVar "len")))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "i")) (EVar "v")) (EUnOp "!" (EVar "backing")))) (DoExpr (EApp (EApp (EVar "Vector") (EVar "backing")) (EVar "len")))) (EApp (EVar "indexErrorAt") (EVar "i"))))))
(DTypeSig true "swapInPlace" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Vector") (TyVar "a")) (TyCon "Unit")))))
(DFunDef false "swapInPlace" ((PVar "i") (PVar "j") (PCon "Vector" (PVar "backing") (PVar "len"))) (EIf (EBinOp "||" (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EBinOp ">=" (EVar "i") (EUnOp "!" (EVar "len")))) (EApp (EVar "indexErrorAt") (EVar "i")) (EIf (EBinOp "||" (EBinOp "<" (EVar "j") (ELit (LInt 0))) (EBinOp ">=" (EVar "j") (EUnOp "!" (EVar "len")))) (EApp (EVar "indexErrorAt") (EVar "j")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "arr") (EUnOp "!" (EVar "backing"))) (DoLet false false (PVar "xi") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "i")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "j")) (EVar "arr"))) (EVar "arr"))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "j")) (EVar "xi")) (EVar "arr")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "clearInPlace" (TyFun (TyApp (TyCon "Vector") (TyVar "a")) (TyCon "Unit")))
(DFunDef false "clearInPlace" ((PCon "Vector" PWild (PVar "len"))) (EApp (EApp (EVar "$setRef") (EVar "len")) (ELit (LInt 0))))
(DTypeSig true "truncateInPlace" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Vector") (TyVar "a")) (TyCon "Unit"))))
(DFunDef false "truncateInPlace" ((PVar "n") (PCon "Vector" PWild (PVar "len"))) (EIf (EBinOp ">=" (EVar "n") (EUnOp "!" (EVar "len"))) (ELit LUnit) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EApp (EApp (EVar "$setRef") (EVar "len")) (ELit (LInt 0))) (EIf (EVar "otherwise") (EApp (EApp (EVar "$setRef") (EVar "len")) (EVar "n")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "rebuildInPlace" (TyFun (TyApp (TyCon "Vector") (TyVar "a")) (TyFun (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyCon "Int")))) (TyEffect () (Some "e") (TyCon "Unit")))))
(DFunDef false "rebuildInPlace" ((PCon "Vector" (PVar "backing") (PVar "len")) (PVar "body")) (EBlock (DoLet false false (PVar "arr") (EUnOp "!" (EVar "backing"))) (DoLet false false (PVar "kept") (EApp (EApp (EVar "body") (EVar "arr")) (EUnOp "!" (EVar "len")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "backing")) (EVar "arr"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "len")) (EVar "kept")))))
(DTypeSig false "mapInPlaceGo" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "a"))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyCon "Unit")))))))
(DFunDef false "mapInPlaceGo" ((PVar "f") (PVar "arr") (PVar "i0") (PVar "n")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (ELit LUnit) (EIf (EVar "otherwise") (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "i")) (EApp (EVar "f") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")))) (EVar "arr"))) (DoExpr (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig true "mapInPlace" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "a"))) (TyFun (TyApp (TyCon "Vector") (TyVar "a")) (TyEffect () (Some "e") (TyCon "Unit")))))
(DFunDef false "mapInPlace" ((PVar "f") (PVar "v")) (EApp (EApp (EVar "rebuildInPlace") (EVar "v")) (ELam ((PVar "arr") (PVar "n")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "mapInPlaceGo") (EVar "f")) (EVar "arr")) (ELit (LInt 0))) (EVar "n"))) (DoExpr (EVar "n"))))))
(DTypeSig false "filterInPlaceGo" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyCon "Int"))))))
(DFunDef false "filterInPlaceGo" ((PVar "p") (PVar "arr") (PVar "n")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "k")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "k") (EBlock (DoLet false false (PVar "x") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (DoExpr (EIf (EApp (EVar "p") (EVar "x")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "k")) (EVar "x")) (EVar "arr"))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "k") (ELit (LInt 1)))))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "k"))))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (ELit (LInt 0)))))
(DTypeSig true "filterInPlace" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyApp (TyCon "Vector") (TyVar "a")) (TyEffect () (Some "e") (TyCon "Unit")))))
(DFunDef false "filterInPlace" ((PVar "p") (PVar "v")) (EApp (EApp (EVar "rebuildInPlace") (EVar "v")) (EApp (EVar "filterInPlaceGo") (EVar "p"))))
(DTypeSig true "adjustInPlace" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "a"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Vector") (TyVar "a")) (TyEffect () (Some "e") (TyCon "Unit"))))))
(DFunDef false "adjustInPlace" ((PVar "f") (PVar "i") (PCon "Vector" (PVar "backing") (PVar "len"))) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "i") (ELit (LInt 0))) (EBinOp "<" (EVar "i") (EUnOp "!" (EVar "len")))) (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "i")) (EApp (EVar "f") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EUnOp "!" (EVar "backing"))))) (EUnOp "!" (EVar "backing"))) (EIf (EVar "otherwise") (EApp (EVar "indexErrorAt") (EVar "i")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "reverseInPlace" (TyFun (TyApp (TyCon "Vector") (TyVar "a")) (TyCon "Unit")))
(DFunDef false "reverseInPlace" ((PCon "Vector" (PVar "backing") (PVar "len"))) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "j")) (EIf (EBinOp ">=" (EVar "i") (EVar "j")) (ELit LUnit) (EBlock (DoExpr (EApp (EApp (EApp (EVar "swapInPlace") (EVar "i")) (EVar "j")) (EApp (EApp (EVar "Vector") (EVar "backing")) (EVar "len")))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "j") (ELit (LInt 1)))))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EBinOp "-" (EUnOp "!" (EVar "len")) (ELit (LInt 1))))))
(DTypeSig false "shiftUpGo" (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit")))))
(DFunDef false "shiftUpGo" ((PVar "arr") (PVar "hi0") (PVar "lo")) (ELetGroup ((lgb "go" (clause ((PVar "hi")) (EIf (EBinOp "<=" (EVar "hi") (EVar "lo")) (ELit LUnit) (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "hi")) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "hi") (ELit (LInt 1)))) (EVar "arr"))) (EVar "arr"))) (DoExpr (EApp (EVar "go") (EBinOp "-" (EVar "hi") (ELit (LInt 1)))))))))) (EApp (EVar "go") (EVar "hi0"))))
(DTypeSig false "shiftDownGo" (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit")))))
(DFunDef false "shiftDownGo" ((PVar "arr") (PVar "lo0") (PVar "hi")) (ELetGroup ((lgb "go" (clause ((PVar "lo")) (EIf (EBinOp ">=" (EVar "lo") (EVar "hi")) (ELit LUnit) (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "lo")) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "lo") (ELit (LInt 1)))) (EVar "arr"))) (EVar "arr"))) (DoExpr (EApp (EVar "go") (EBinOp "+" (EVar "lo") (ELit (LInt 1)))))))))) (EApp (EVar "go") (EVar "lo0"))))
(DTypeSig true "insertAtInPlace" (TyFun (TyCon "Int") (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Vector") (TyVar "a")) (TyCon "Unit")))))
(DFunDef false "insertAtInPlace" ((PVar "i") (PVar "x") (PCon "Vector" (PVar "backing") (PVar "len"))) (EBlock (DoLet false false (PVar "n") (EUnOp "!" (EVar "len"))) (DoLet false false (PVar "j") (EIf (EBinOp "<" (EVar "i") (ELit (LInt 0))) (ELit (LInt 0)) (EApp (EApp (EVar "min") (EVar "i")) (EVar "n")))) (DoExpr (EApp (EApp (EVar "pushInPlace") (EVar "x")) (EApp (EApp (EVar "Vector") (EVar "backing")) (EVar "len")))) (DoLet false false (PVar "arr") (EUnOp "!" (EVar "backing"))) (DoExpr (EApp (EApp (EApp (EVar "shiftUpGo") (EVar "arr")) (EVar "n")) (EVar "j"))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "j")) (EVar "x")) (EVar "arr")))))
(DTypeSig true "removeAtInPlace" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Vector") (TyVar "a")) (TyCon "Unit"))))
(DFunDef false "removeAtInPlace" ((PVar "i") (PCon "Vector" (PVar "backing") (PVar "len"))) (EIf (EBinOp "||" (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EBinOp ">=" (EVar "i") (EUnOp "!" (EVar "len")))) (ELit LUnit) (EIf (EVar "otherwise") (EBlock (DoExpr (EApp (EApp (EApp (EVar "shiftDownGo") (EUnOp "!" (EVar "backing"))) (EVar "i")) (EBinOp "-" (EUnOp "!" (EVar "len")) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "len")) (EBinOp "-" (EUnOp "!" (EVar "len")) (ELit (LInt 1)))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "sortInPlaceBy" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Ordering")))) (TyFun (TyApp (TyCon "Vector") (TyVar "a")) (TyEffect () (Some "e") (TyCon "Unit")))))
(DFunDef false "sortInPlaceBy" ((PVar "cmp") (PVar "v")) (EApp (EApp (EVar "rebuildInPlace") (EVar "v")) (ELam ((PVar "arr") (PVar "n")) (EBlock (DoLet false false (PVar "sorted") (EApp (EApp (EVar "A.sortBy") (EVar "cmp")) (EApp (EVar "toArray") (EVar "v")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "arrayBlit") (EVar "sorted")) (ELit (LInt 0))) (EVar "arr")) (ELit (LInt 0))) (EVar "n"))) (DoExpr (EVar "n"))))))
(DTypeSig true "sortInPlace" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyApp (TyCon "Vector") (TyVar "a")) (TyCon "Unit"))))
(DFunDef false "sortInPlace" ((PVar "ma")) (EApp (EApp (EVar "sortInPlaceBy") (EVar "compare")) (EVar "ma")))
(DTypeSig false "foldGo" (TyFun (TyFun (TyVar "b") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "b")))) (TyFun (TyVar "b") (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyVar "b"))))))))
(DFunDef false "foldGo" ((PVar "f") (PVar "z0") (PVar "arr") (PVar "i0") (PVar "n")) (ELetGroup ((lgb "go" (clause ((PVar "z") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "z") (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EApp (EApp (EVar "f") (EVar "z")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")))) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "z0")) (EVar "i0"))))
(DTypeSig false "foldRightGo" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "b") (TyEffect () (Some "e") (TyVar "b")))) (TyFun (TyVar "b") (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyVar "b")))))))
(DFunDef false "foldRightGo" ((PVar "f") (PVar "z0") (PVar "arr") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "z") (PVar "i")) (EIf (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EVar "z") (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EApp (EApp (EVar "f") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (EVar "z"))) (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "z0")) (EVar "i0"))))
(DTypeSig false "foldUntilGo" (TyFun (TyFun (TyVar "b") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyApp (TyCon "ControlFlow") (TyVar "b"))))) (TyFun (TyVar "b") (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyVar "b")))))))
(DFunDef false "foldUntilGo" ((PVar "f") (PVar "z0") (PVar "arr") (PVar "n")) (ELetGroup ((lgb "go" (clause ((PVar "z") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "z") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "f") (EVar "z")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (arm (PCon "Continue" (PVar "z'")) () (EApp (EApp (EVar "go") (EVar "z'")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (arm (PCon "Break" (PVar "r")) () (EVar "r"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "z0")) (ELit (LInt 0)))))
(DImpl true "Foldable" ((TyCon "Vector")) () ((im "fold" ((PVar "f") (PVar "z") (PCon "Vector" (PVar "backing") (PVar "len"))) (EApp (EApp (EApp (EApp (EApp (EVar "foldGo") (EVar "f")) (EVar "z")) (EUnOp "!" (EVar "backing"))) (ELit (LInt 0))) (EUnOp "!" (EVar "len")))) (im "foldRight" ((PVar "f") (PVar "z") (PCon "Vector" (PVar "backing") (PVar "len"))) (EApp (EApp (EApp (EApp (EVar "foldRightGo") (EVar "f")) (EVar "z")) (EUnOp "!" (EVar "backing"))) (EBinOp "-" (EUnOp "!" (EVar "len")) (ELit (LInt 1))))) (im "foldUntil" ((PVar "f") (PVar "z") (PCon "Vector" (PVar "backing") (PVar "len"))) (EApp (EApp (EApp (EApp (EVar "foldUntilGo") (EVar "f")) (EVar "z")) (EUnOp "!" (EVar "backing"))) (EUnOp "!" (EVar "len")))) (im "toList" ((PVar "ma")) (EApp (EVar "elems") (EVar "ma"))) (im "isEmpty" ((PCon "Vector" PWild (PVar "len"))) (EBinOp "==" (EUnOp "!" (EVar "len")) (ELit (LInt 0)))) (im "length" ((PCon "Vector" PWild (PVar "len"))) (EUnOp "!" (EVar "len")))))
(DImpl true "Eq" ((TyApp (TyCon "Vector") (TyVar "a"))) ((req "Eq" ((TyVar "a")))) ((im "eq" ((PVar "a") (PVar "b")) (EIf (EBinOp "/=" (EApp (EVar "count") (EVar "a")) (EApp (EVar "count") (EVar "b"))) (EVar "False") (EApp (EApp (EVar "eq") (EApp (EVar "elems") (EVar "a"))) (EApp (EVar "elems") (EVar "b")))))))
(DImpl true "Ord" ((TyApp (TyCon "Vector") (TyVar "a"))) ((req "Ord" ((TyVar "a")))) ((im "compare" ((PCon "Vector" (PVar "ba") (PVar "la")) (PCon "Vector" (PVar "bb") (PVar "lb"))) (EApp (EApp (EApp (EApp (EVar "compareFrom") (EUnOp "!" (EVar "ba"))) (EUnOp "!" (EVar "bb"))) (EApp (EApp (EVar "min") (EUnOp "!" (EVar "la"))) (EUnOp "!" (EVar "lb")))) (EApp (EApp (EVar "compare") (EUnOp "!" (EVar "la"))) (EUnOp "!" (EVar "lb")))))))
(DTypeSig false "chunkLen" (TyCon "Int"))
(DFunDef false "chunkLen" () (ELit (LInt 1024)))
(DTypeSig false "chunkedWalk" (TyFun (TyCon "Int") (TyFun (TyVar "s") (TyFun (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyVar "s") (TyVar "s")))) (TyFun (TyFun (TyVar "s") (TyCon "Bool")) (TyVar "s"))))))
(DFunDef false "chunkedWalk" ((PVar "n") (PVar "start") (PVar "block") (PVar "finished")) (ELetGroup ((lgb "outer" (clause ((PVar "lo") (PVar "state")) (EIf (EBinOp "||" (EBinOp ">=" (EVar "lo") (EVar "n")) (EApp (EVar "finished") (EVar "state"))) (EVar "state") (EApp (EApp (EVar "outer") (EBinOp "+" (EVar "lo") (EVar "chunkLen"))) (EApp (EApp (EApp (EVar "block") (EVar "lo")) (EApp (EApp (EVar "min") (EVar "n")) (EBinOp "+" (EVar "lo") (EVar "chunkLen")))) (EVar "state"))))))) (EApp (EApp (EVar "outer") (ELit (LInt 0))) (EVar "start"))))
(DTypeSig false "compareFrom" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Ordering") (TyCon "Ordering")))))))
(DFunDef false "compareFrom" ((PVar "xs") (PVar "ys") (PVar "n") (PVar "tie")) (ELetGroup ((lgb "differs" (clause ((PVar "r")) (EBinOp "/=" (EVar "r") (EVar "Eq")))) (lgb "settle" (clause ((PCon "Eq")) (EVar "tie")) (clause ((PVar "r")) (EVar "r"))) (lgb "inner" (clause ((PVar "i") (PVar "hi")) (EIf (EBinOp ">=" (EVar "i") (EVar "hi")) (EVar "Eq") (EMatch (EApp (EApp (EVar "compare") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "xs"))) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "ys"))) (arm (PCon "Eq") () (EApp (EApp (EVar "inner") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "hi"))) (arm (PVar "r") () (EVar "r"))))))) (EApp (EVar "settle") (EApp (EApp (EApp (EApp (EVar "chunkedWalk") (EVar "n")) (EVar "Eq")) (ELam ((PVar "lo") (PVar "hi") PWild) (EApp (EApp (EVar "inner") (EVar "lo")) (EVar "hi")))) (EVar "differs")))))
(DImpl true "Hashable" ((TyApp (TyCon "Vector") (TyVar "a"))) ((req "Hashable" ((TyVar "a")))) ((im "hash" ((PCon "Vector" (PVar "backing") (PVar "len"))) (EApp (EApp (EVar "hashFrom") (EUnOp "!" (EVar "backing"))) (EUnOp "!" (EVar "len"))))))
(DTypeSig false "hashFrom" (TyConstrained ((cstr "Hashable" (TyVar "a"))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "hashFrom" ((PVar "arr") (PVar "n")) (ELetGroup ((lgb "inner" (clause ((PVar "lo") (PVar "hi") (PVar "acc")) (EIf (EBinOp ">=" (EVar "lo") (EVar "hi")) (EVar "acc") (EApp (EApp (EApp (EVar "inner") (EBinOp "+" (EVar "lo") (ELit (LInt 1)))) (EVar "hi")) (EApp (EApp (EVar "derivedHashStep") (EVar "acc")) (EApp (EVar "hash") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "lo")) (EVar "arr"))))))))) (EApp (EApp (EApp (EApp (EVar "chunkedWalk") (EVar "n")) (ELit (LInt 0))) (EVar "inner")) (ELam (PWild) (EVar "False")))))
(DImpl true "Debug" ((TyApp (TyCon "Vector") (TyVar "a"))) ((req "Debug" ((TyVar "a")))) ((im "debug" ((PVar "ma")) (EBinOp "++" (EBinOp "++" (ELit (LString "fromList ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EApp (EVar "elems") (EVar "ma"))))) (ELit (LString ""))))))
(DImpl true "Display" ((TyApp (TyCon "Vector") (TyVar "a"))) ((req "Display" ((TyVar "a")))) ((im "display" ((PVar "ma")) (EBinOp "++" (EBinOp "++" (ELit (LString "fromList ")) (EApp (EVar "$core.display") (EApp (EVar "display") (EApp (EVar "elems") (EVar "ma"))))) (ELit (LString ""))))))
(DTypeSig false "growTo" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "growTo" ((PVar "cap") (PVar "needed")) (EIf (EBinOp ">=" (EVar "cap") (EVar "needed")) (EVar "cap") (EApp (EApp (EVar "growTo") (EIf (EBinOp "==" (EVar "cap") (ELit (LInt 0))) (ELit (LInt 1)) (EBinOp "*" (EVar "cap") (ELit (LInt 2))))) (EVar "needed"))))
(DTypeSig true "pushArrayInPlace" (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyApp (TyCon "Vector") (TyVar "a")) (TyCon "Unit"))))
(DFunDef false "pushArrayInPlace" ((PVar "xs") (PCon "Vector" (PVar "backing") (PVar "len"))) (EBlock (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "xs"))) (DoLet false false (PVar "needed") (EBinOp "+" (EUnOp "!" (EVar "len")) (EVar "n"))) (DoLet false false (PLit LUnit) (EIf (EBinOp ">" (EVar "needed") (EApp (EVar "arrayLength") (EUnOp "!" (EVar "backing")))) (EBlock (DoLet false false (PVar "newArr") (EApp (EApp (EVar "arrayMake") (EApp (EApp (EVar "growTo") (EApp (EVar "arrayLength") (EUnOp "!" (EVar "backing")))) (EVar "needed"))) (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "xs")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "arrayBlit") (EUnOp "!" (EVar "backing"))) (ELit (LInt 0))) (EVar "newArr")) (ELit (LInt 0))) (EUnOp "!" (EVar "len")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "backing")) (EVar "newArr")))) (ELit LUnit))) (DoLet false false (PLit LUnit) (EApp (EApp (EApp (EApp (EApp (EVar "arrayBlit") (EVar "xs")) (ELit (LInt 0))) (EUnOp "!" (EVar "backing"))) (EUnOp "!" (EVar "len"))) (EVar "n"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "len")) (EVar "needed")))))
(DTypeSig true "partsUnsafe" (TyFun (TyApp (TyCon "Vector") (TyVar "a")) (TyTuple (TyApp (TyCon "Array") (TyVar "a")) (TyCon "Int"))))
(DFunDef false "partsUnsafe" ((PCon "Vector" (PVar "backing") (PVar "len"))) (ETuple (EUnOp "!" (EVar "backing")) (EUnOp "!" (EVar "len"))))
(DTypeSig false "naiveInsert" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyVar "a") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "naiveInsert" ((PVar "x") (PList)) (EListLit (EVar "x")))
(DFunDef false "naiveInsert" ((PVar "x") (PCons (PVar "y") (PVar "ys"))) (EIf (EApp (EApp (EVar "lte") (EVar "x")) (EVar "y")) (EBinOp "::" (EVar "x") (EBinOp "::" (EVar "y") (EVar "ys"))) (EBinOp "::" (EVar "y") (EApp (EApp (EVar "naiveInsert") (EVar "x")) (EVar "ys")))))
(DTypeSig false "naiveSort" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "naiveSort" ((PList)) (EListLit))
(DFunDef false "naiveSort" ((PCons (PVar "x") (PVar "xs"))) (EApp (EApp (EVar "naiveInsert") (EVar "x")) (EApp (EVar "naiveSort") (EVar "xs"))))
(DTypeSig false "clampIdx" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "clampIdx" ((PVar "i") (PVar "n")) (EIf (EBinOp "<" (EVar "i") (ELit (LInt 0))) (ELit (LInt 0)) (EIf (EBinOp ">" (EVar "i") (EVar "n")) (EVar "n") (EIf (EVar "otherwise") (EVar "i") (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "tagFrom" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyVar "a"))))))
(DFunDef false "tagFrom" (PWild (PList)) (EListLit))
(DFunDef false "tagFrom" ((PVar "i") (PCons (PVar "x") (PVar "xs"))) (EBinOp "::" (ETuple (EVar "i") (EVar "x")) (EApp (EApp (EVar "tagFrom") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "xs"))))
(DTypeSig false "coarseKey" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyCon "Int")))
(DFunDef false "coarseKey" ((PTuple PWild (PVar "x"))) (EIf (EBinOp "<" (EVar "x") (ELit (LInt 0))) (EBinOp "%" (EBinOp "-" (ELit (LInt 0)) (EVar "x")) (ELit (LInt 3))) (EBinOp "%" (EVar "x") (ELit (LInt 3)))))
(DTypeSig false "posOf" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyCon "Int")))
(DFunDef false "posOf" ((PTuple (PVar "i") PWild)) (EVar "i"))
(DTypeSig false "sortedAndStable" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyCon "Bool")))
(DFunDef false "sortedAndStable" ((PList)) (EVar "True"))
(DFunDef false "sortedAndStable" ((PCons PWild (PList))) (EVar "True"))
(DFunDef false "sortedAndStable" ((PCons (PVar "a") (PCons (PVar "b") (PVar "rest")))) (EBinOp "&&" (EBinOp "&&" (EBinOp "<=" (EApp (EVar "coarseKey") (EVar "a")) (EApp (EVar "coarseKey") (EVar "b"))) (EBinOp "||" (EBinOp "<" (EApp (EVar "coarseKey") (EVar "a")) (EApp (EVar "coarseKey") (EVar "b"))) (EBinOp "<" (EApp (EVar "posOf") (EVar "a")) (EApp (EVar "posOf") (EVar "b"))))) (EApp (EVar "sortedAndStable") (EBinOp "::" (EVar "b") (EVar "rest")))))
(DProp false "sortInPlace agrees with an independent insertion sortInPlace" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "ma") (EApp (EVar "fromList") (EVar "xs"))) (DoExpr (EApp (EVar "sortInPlace") (EVar "ma"))) (DoExpr (EApp (EApp (EVar "eq") (EApp (EVar "toList") (EVar "ma"))) (EApp (EVar "naiveSort") (EVar "xs"))))))
(DProp false "sortInPlace is idempotent" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "ma") (EApp (EVar "fromList") (EVar "xs"))) (DoExpr (EApp (EVar "sortInPlace") (EVar "ma"))) (DoLet false false (PVar "once") (EApp (EVar "toList") (EVar "ma"))) (DoExpr (EApp (EVar "sortInPlace") (EVar "ma"))) (DoExpr (EApp (EApp (EVar "eq") (EApp (EVar "toList") (EVar "ma"))) (EVar "once")))))
(DProp false "sortInPlaceBy is stable on ties" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "ma") (EApp (EVar "fromList") (EApp (EApp (EVar "tagFrom") (ELit (LInt 0))) (EVar "xs")))) (DoExpr (EApp (EApp (EVar "sortInPlaceBy") (ELam ((PVar "a") (PVar "b")) (EApp (EApp (EVar "compare") (EApp (EVar "coarseKey") (EVar "a"))) (EApp (EVar "coarseKey") (EVar "b"))))) (EVar "ma"))) (DoExpr (EBinOp "&&" (EApp (EVar "sortedAndStable") (EApp (EVar "toList") (EVar "ma"))) (EBinOp "==" (EApp (EVar "length") (EVar "ma")) (EApp (EVar "length") (EApp (EVar "fromList") (EVar "xs"))))))))
(DProp false "insertAtInPlace lands at the clamped index and removeAtInPlace undoes it" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "n" (TyCon "Int")) (pp "x" (TyCon "Int"))) (EBlock (DoLet false false (PVar "ma") (EApp (EVar "fromList") (EVar "xs"))) (DoLet false false (PVar "i") (EApp (EApp (EVar "clampIdx") (EVar "n")) (EApp (EVar "length") (EVar "ma")))) (DoExpr (EApp (EApp (EApp (EVar "insertAtInPlace") (EVar "n")) (EVar "x")) (EVar "ma"))) (DoLet false false (PVar "grew") (EBinOp "==" (EApp (EVar "length") (EVar "ma")) (EBinOp "+" (EApp (EVar "length") (EApp (EVar "fromList") (EVar "xs"))) (ELit (LInt 1))))) (DoLet false false (PVar "landed") (EApp (EApp (EVar "eq") (EApp (EApp (EVar "get") (EVar "i")) (EVar "ma"))) (EApp (EVar "Some") (EVar "x")))) (DoExpr (EApp (EApp (EVar "removeAtInPlace") (EVar "i")) (EVar "ma"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EVar "grew") (EVar "landed")) (EApp (EApp (EVar "eq") (EApp (EVar "toList") (EVar "ma"))) (EVar "xs"))))))
(DProp false "removeAtInPlace out of range is a no-op" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "ma") (EApp (EVar "fromList") (EVar "xs"))) (DoExpr (EApp (EApp (EVar "removeAtInPlace") (EApp (EVar "length") (EVar "ma"))) (EVar "ma"))) (DoExpr (EApp (EApp (EVar "removeAtInPlace") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (EVar "ma"))) (DoExpr (EApp (EApp (EVar "eq") (EApp (EVar "toList") (EVar "ma"))) (EVar "xs")))))
(DProp false "Display Vector shows only the live range and agrees with Eq" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "y" (TyCon "Int"))) (EBlock (DoLet false false (PVar "a") (EApp (EVar "fromList") (EVar "xs"))) (DoLet false false (PVar "b") (EApp (EVar "fromList") (EVar "xs"))) (DoExpr (EApp (EApp (EVar "pushInPlace") (EVar "y")) (EVar "b"))) (DoLet false false (PVar "differs") (EApp (EVar "not") (EApp (EApp (EVar "eq") (EApp (EVar "display") (EVar "a"))) (EApp (EVar "display") (EVar "b"))))) (DoLet false false (PVar "popped") (EApp (EVar "popInPlace") (EVar "b"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EVar "differs") (EBinOp "==" (EVar "popped") (EApp (EVar "Some") (EVar "y")))) (EApp (EApp (EVar "eq") (EApp (EVar "display") (EVar "a"))) (EApp (EVar "display") (EVar "b")))) (EApp (EApp (EVar "eq") (EApp (EVar "display") (EVar "a"))) (EBinOp "++" (EBinOp "++" (ELit (LString "fromList ")) (EApp (EVar "$core.display") (EApp (EVar "display") (EVar "xs")))) (ELit (LString ""))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("core") ((mem "Ordering" true) (mem "Ord" false) (mem "Debug" false) (mem "Display" false) (mem "Foldable" false) (mem "Option" false) (mem "Index" false) (mem "IndexMut" false))))
(DUse false (UseAlias ("array") "A"))
(DData Abstract "Vector" ("a") ((variant "Vector" (ConPos (TyApp (TyCon "Ref") (TyApp (TyCon "Array") (TyVar "a"))) (TyApp (TyCon "Ref") (TyCon "Int"))))) ())
(DTypeSig false "count" (TyFun (TyApp (TyCon "Vector") (TyVar "a")) (TyCon "Int")))
(DFunDef false "count" ((PCon "Vector" PWild (PVar "len"))) (EUnOp "!" (EVar "len")))
(DTypeSig true "new" (TyFun (TyCon "Unit") (TyApp (TyCon "Vector") (TyVar "a"))))
(DFunDef false "new" (PWild) (EApp (EApp (EVar "Vector") (EApp (EVar "Ref") (EArrayLit))) (EApp (EVar "Ref") (ELit (LInt 0)))))
(DTypeSig true "fromList" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "Vector") (TyVar "a"))))
(DFunDef false "fromList" ((PVar "xs")) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "arrayFromList") (EVar "xs"))) (DoExpr (EApp (EApp (EVar "Vector") (EApp (EVar "Ref") (EVar "arr"))) (EApp (EVar "Ref") (EApp (EVar "arrayLength") (EVar "arr")))))))
(DTypeSig true "fromArray" (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyApp (TyCon "Vector") (TyVar "a"))))
(DFunDef false "fromArray" ((PVar "arr")) (EBlock (DoLet false false (PVar "c") (EApp (EVar "arrayCopy") (EVar "arr"))) (DoExpr (EApp (EApp (EVar "Vector") (EApp (EVar "Ref") (EVar "c"))) (EApp (EVar "Ref") (EApp (EVar "arrayLength") (EVar "c")))))))
(DTypeSig true "copy" (TyFun (TyApp (TyCon "Vector") (TyVar "a")) (TyApp (TyCon "Vector") (TyVar "a"))))
(DFunDef false "copy" ((PVar "v")) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "toArray") (EVar "v"))) (DoExpr (EApp (EApp (EVar "Vector") (EApp (EVar "Ref") (EVar "arr"))) (EApp (EVar "Ref") (EApp (EVar "arrayLength") (EVar "arr")))))))
(DTypeSig true "capacity" (TyFun (TyApp (TyCon "Vector") (TyVar "a")) (TyCon "Int")))
(DFunDef false "capacity" ((PCon "Vector" (PVar "backing") PWild)) (EApp (EVar "arrayLength") (EUnOp "!" (EVar "backing"))))
(DTypeSig true "get" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Vector") (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a")))))
(DFunDef false "get" ((PVar "i") (PCon "Vector" (PVar "backing") (PVar "len"))) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "i") (ELit (LInt 0))) (EBinOp "<" (EVar "i") (EUnOp "!" (EVar "len")))) (EApp (EVar "Some") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EUnOp "!" (EVar "backing")))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DImpl true "Index" ((TyApp (TyCon "Vector") (TyVar "a")) (TyCon "Int") (TyVar "a")) () ((im "index" ((PCon "Vector" (PVar "backing") (PVar "len")) (PVar "i")) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "i") (ELit (LInt 0))) (EBinOp "<" (EVar "i") (EUnOp "!" (EVar "len")))) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EUnOp "!" (EVar "backing"))) (EApp (EVar "indexErrorAt") (EVar "i"))))))
(DTypeSig true "first" (TyFun (TyApp (TyCon "Vector") (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a"))))
(DFunDef false "first" ((PVar "ma")) (EApp (EApp (EVar "get") (ELit (LInt 0))) (EVar "ma")))
(DTypeSig true "last" (TyFun (TyApp (TyCon "Vector") (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a"))))
(DFunDef false "last" ((PVar "ma")) (EApp (EApp (EVar "get") (EBinOp "-" (EApp (EVar "count") (EVar "ma")) (ELit (LInt 1)))) (EVar "ma")))
(DTypeSig false "elemsGo" (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "elemsGo" ((PVar "arr") (PVar "i") (PVar "acc")) (EIf (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EVar "acc") (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "elemsGo") (EVar "arr")) (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EBinOp "::" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (EVar "acc"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "elems" (TyFun (TyApp (TyCon "Vector") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "elems" ((PCon "Vector" (PVar "backing") (PVar "len"))) (EApp (EApp (EApp (EVar "elemsGo") (EUnOp "!" (EVar "backing"))) (EBinOp "-" (EUnOp "!" (EVar "len")) (ELit (LInt 1)))) (EListLit)))
(DTypeSig true "toArray" (TyFun (TyApp (TyCon "Vector") (TyVar "a")) (TyApp (TyCon "Array") (TyVar "a"))))
(DFunDef false "toArray" ((PCon "Vector" (PVar "backing") (PVar "len"))) (EBlock (DoLet false false (PVar "arr") (EUnOp "!" (EVar "backing"))) (DoExpr (EApp (EApp (EVar "arrayMakeWith") (EUnOp "!" (EVar "len"))) (ELam ((PVar "i")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")))))))
(DTypeSig true "pushInPlace" (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Vector") (TyVar "a")) (TyCon "Unit"))))
(DFunDef false "pushInPlace" ((PVar "x") (PCon "Vector" (PVar "backing") (PVar "len"))) (EIf (EBinOp "<" (EUnOp "!" (EVar "len")) (EApp (EVar "arrayLength") (EUnOp "!" (EVar "backing")))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EUnOp "!" (EVar "len"))) (EVar "x")) (EUnOp "!" (EVar "backing")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "len")) (EBinOp "+" (EUnOp "!" (EVar "len")) (ELit (LInt 1)))))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "oldArr") (EUnOp "!" (EVar "backing"))) (DoLet false false (PVar "oldLen") (EUnOp "!" (EVar "len"))) (DoLet false false (PVar "newCap") (EIf (EBinOp "==" (EVar "oldLen") (ELit (LInt 0))) (ELit (LInt 1)) (EBinOp "*" (EVar "oldLen") (ELit (LInt 2))))) (DoLet false false (PVar "newArr") (EApp (EApp (EVar "arrayMake") (EVar "newCap")) (EVar "x"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "arrayBlit") (EVar "oldArr")) (ELit (LInt 0))) (EVar "newArr")) (ELit (LInt 0))) (EVar "oldLen"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "backing")) (EVar "newArr"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "len")) (EBinOp "+" (EVar "oldLen") (ELit (LInt 1)))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "popInPlace" (TyFun (TyApp (TyCon "Vector") (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a"))))
(DFunDef false "popInPlace" ((PCon "Vector" (PVar "backing") (PVar "len"))) (EIf (EBinOp "==" (EUnOp "!" (EVar "len")) (ELit (LInt 0))) (EVar "None") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "i") (EBinOp "-" (EUnOp "!" (EVar "len")) (ELit (LInt 1)))) (DoLet false false (PVar "x") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EUnOp "!" (EVar "backing")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "len")) (EVar "i"))) (DoExpr (EApp (EVar "Some") (EVar "x")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "setInPlace" (TyFun (TyCon "Int") (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Vector") (TyVar "a")) (TyCon "Unit")))))
(DFunDef false "setInPlace" ((PVar "i") (PVar "x") (PCon "Vector" (PVar "backing") (PVar "len"))) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "i") (ELit (LInt 0))) (EBinOp "<" (EVar "i") (EUnOp "!" (EVar "len")))) (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "i")) (EVar "x")) (EUnOp "!" (EVar "backing"))) (EIf (EVar "otherwise") (EApp (EVar "indexErrorAt") (EVar "i")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DImpl true "IndexMut" ((TyApp (TyCon "Vector") (TyVar "a")) (TyCon "Int") (TyVar "a")) () ((im "setIndex" ((PCon "Vector" (PVar "backing") (PVar "len")) (PVar "i") (PVar "v")) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "i") (ELit (LInt 0))) (EBinOp "<" (EVar "i") (EUnOp "!" (EVar "len")))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "i")) (EVar "v")) (EUnOp "!" (EVar "backing")))) (DoExpr (EApp (EApp (EVar "Vector") (EVar "backing")) (EVar "len")))) (EApp (EVar "indexErrorAt") (EVar "i"))))))
(DTypeSig true "swapInPlace" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Vector") (TyVar "a")) (TyCon "Unit")))))
(DFunDef false "swapInPlace" ((PVar "i") (PVar "j") (PCon "Vector" (PVar "backing") (PVar "len"))) (EIf (EBinOp "||" (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EBinOp ">=" (EVar "i") (EUnOp "!" (EVar "len")))) (EApp (EVar "indexErrorAt") (EVar "i")) (EIf (EBinOp "||" (EBinOp "<" (EVar "j") (ELit (LInt 0))) (EBinOp ">=" (EVar "j") (EUnOp "!" (EVar "len")))) (EApp (EVar "indexErrorAt") (EVar "j")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "arr") (EUnOp "!" (EVar "backing"))) (DoLet false false (PVar "xi") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "i")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "j")) (EVar "arr"))) (EVar "arr"))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "j")) (EVar "xi")) (EVar "arr")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "clearInPlace" (TyFun (TyApp (TyCon "Vector") (TyVar "a")) (TyCon "Unit")))
(DFunDef false "clearInPlace" ((PCon "Vector" PWild (PVar "len"))) (EApp (EApp (EVar "$setRef") (EVar "len")) (ELit (LInt 0))))
(DTypeSig true "truncateInPlace" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Vector") (TyVar "a")) (TyCon "Unit"))))
(DFunDef false "truncateInPlace" ((PVar "n") (PCon "Vector" PWild (PVar "len"))) (EIf (EBinOp ">=" (EVar "n") (EUnOp "!" (EVar "len"))) (ELit LUnit) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EApp (EApp (EVar "$setRef") (EVar "len")) (ELit (LInt 0))) (EIf (EVar "otherwise") (EApp (EApp (EVar "$setRef") (EVar "len")) (EVar "n")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "rebuildInPlace" (TyFun (TyApp (TyCon "Vector") (TyVar "a")) (TyFun (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyCon "Int")))) (TyEffect () (Some "e") (TyCon "Unit")))))
(DFunDef false "rebuildInPlace" ((PCon "Vector" (PVar "backing") (PVar "len")) (PVar "body")) (EBlock (DoLet false false (PVar "arr") (EUnOp "!" (EVar "backing"))) (DoLet false false (PVar "kept") (EApp (EApp (EVar "body") (EVar "arr")) (EUnOp "!" (EVar "len")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "backing")) (EVar "arr"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "len")) (EVar "kept")))))
(DTypeSig false "mapInPlaceGo" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "a"))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyCon "Unit")))))))
(DFunDef false "mapInPlaceGo" ((PVar "f") (PVar "arr") (PVar "i0") (PVar "n")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (ELit LUnit) (EIf (EVar "otherwise") (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "i")) (EApp (EVar "f") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")))) (EVar "arr"))) (DoExpr (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig true "mapInPlace" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "a"))) (TyFun (TyApp (TyCon "Vector") (TyVar "a")) (TyEffect () (Some "e") (TyCon "Unit")))))
(DFunDef false "mapInPlace" ((PVar "f") (PVar "v")) (EApp (EApp (EVar "rebuildInPlace") (EVar "v")) (ELam ((PVar "arr") (PVar "n")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "mapInPlaceGo") (EVar "f")) (EVar "arr")) (ELit (LInt 0))) (EVar "n"))) (DoExpr (EVar "n"))))))
(DTypeSig false "filterInPlaceGo" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyCon "Int"))))))
(DFunDef false "filterInPlaceGo" ((PVar "p") (PVar "arr") (PVar "n")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "k")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "k") (EBlock (DoLet false false (PVar "x") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (DoExpr (EIf (EApp (EVar "p") (EVar "x")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "k")) (EVar "x")) (EVar "arr"))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "k") (ELit (LInt 1)))))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "k"))))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (ELit (LInt 0)))))
(DTypeSig true "filterInPlace" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyApp (TyCon "Vector") (TyVar "a")) (TyEffect () (Some "e") (TyCon "Unit")))))
(DFunDef false "filterInPlace" ((PVar "p") (PVar "v")) (EApp (EApp (EVar "rebuildInPlace") (EVar "v")) (EApp (EVar "filterInPlaceGo") (EVar "p"))))
(DTypeSig true "adjustInPlace" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "a"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Vector") (TyVar "a")) (TyEffect () (Some "e") (TyCon "Unit"))))))
(DFunDef false "adjustInPlace" ((PVar "f") (PVar "i") (PCon "Vector" (PVar "backing") (PVar "len"))) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "i") (ELit (LInt 0))) (EBinOp "<" (EVar "i") (EUnOp "!" (EVar "len")))) (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "i")) (EApp (EVar "f") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EUnOp "!" (EVar "backing"))))) (EUnOp "!" (EVar "backing"))) (EIf (EVar "otherwise") (EApp (EVar "indexErrorAt") (EVar "i")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "reverseInPlace" (TyFun (TyApp (TyCon "Vector") (TyVar "a")) (TyCon "Unit")))
(DFunDef false "reverseInPlace" ((PCon "Vector" (PVar "backing") (PVar "len"))) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "j")) (EIf (EBinOp ">=" (EVar "i") (EVar "j")) (ELit LUnit) (EBlock (DoExpr (EApp (EApp (EApp (EVar "swapInPlace") (EVar "i")) (EVar "j")) (EApp (EApp (EVar "Vector") (EVar "backing")) (EVar "len")))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "j") (ELit (LInt 1)))))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EBinOp "-" (EUnOp "!" (EVar "len")) (ELit (LInt 1))))))
(DTypeSig false "shiftUpGo" (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit")))))
(DFunDef false "shiftUpGo" ((PVar "arr") (PVar "hi0") (PVar "lo")) (ELetGroup ((lgb "go" (clause ((PVar "hi")) (EIf (EBinOp "<=" (EVar "hi") (EVar "lo")) (ELit LUnit) (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "hi")) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "hi") (ELit (LInt 1)))) (EVar "arr"))) (EVar "arr"))) (DoExpr (EApp (EVar "go") (EBinOp "-" (EVar "hi") (ELit (LInt 1)))))))))) (EApp (EVar "go") (EVar "hi0"))))
(DTypeSig false "shiftDownGo" (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit")))))
(DFunDef false "shiftDownGo" ((PVar "arr") (PVar "lo0") (PVar "hi")) (ELetGroup ((lgb "go" (clause ((PVar "lo")) (EIf (EBinOp ">=" (EVar "lo") (EVar "hi")) (ELit LUnit) (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "lo")) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "lo") (ELit (LInt 1)))) (EVar "arr"))) (EVar "arr"))) (DoExpr (EApp (EVar "go") (EBinOp "+" (EVar "lo") (ELit (LInt 1)))))))))) (EApp (EVar "go") (EVar "lo0"))))
(DTypeSig true "insertAtInPlace" (TyFun (TyCon "Int") (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Vector") (TyVar "a")) (TyCon "Unit")))))
(DFunDef false "insertAtInPlace" ((PVar "i") (PVar "x") (PCon "Vector" (PVar "backing") (PVar "len"))) (EBlock (DoLet false false (PVar "n") (EUnOp "!" (EVar "len"))) (DoLet false false (PVar "j") (EIf (EBinOp "<" (EVar "i") (ELit (LInt 0))) (ELit (LInt 0)) (EApp (EApp (EMethodRef "min") (EVar "i")) (EVar "n")))) (DoExpr (EApp (EApp (EVar "pushInPlace") (EVar "x")) (EApp (EApp (EVar "Vector") (EVar "backing")) (EVar "len")))) (DoLet false false (PVar "arr") (EUnOp "!" (EVar "backing"))) (DoExpr (EApp (EApp (EApp (EVar "shiftUpGo") (EVar "arr")) (EVar "n")) (EVar "j"))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "j")) (EVar "x")) (EVar "arr")))))
(DTypeSig true "removeAtInPlace" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Vector") (TyVar "a")) (TyCon "Unit"))))
(DFunDef false "removeAtInPlace" ((PVar "i") (PCon "Vector" (PVar "backing") (PVar "len"))) (EIf (EBinOp "||" (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EBinOp ">=" (EVar "i") (EUnOp "!" (EVar "len")))) (ELit LUnit) (EIf (EVar "otherwise") (EBlock (DoExpr (EApp (EApp (EApp (EVar "shiftDownGo") (EUnOp "!" (EVar "backing"))) (EVar "i")) (EBinOp "-" (EUnOp "!" (EVar "len")) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "len")) (EBinOp "-" (EUnOp "!" (EVar "len")) (ELit (LInt 1)))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "sortInPlaceBy" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Ordering")))) (TyFun (TyApp (TyCon "Vector") (TyVar "a")) (TyEffect () (Some "e") (TyCon "Unit")))))
(DFunDef false "sortInPlaceBy" ((PVar "cmp") (PVar "v")) (EApp (EApp (EVar "rebuildInPlace") (EVar "v")) (ELam ((PVar "arr") (PVar "n")) (EBlock (DoLet false false (PVar "sorted") (EApp (EApp (EVar "A.sortBy") (EVar "cmp")) (EApp (EVar "toArray") (EVar "v")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "arrayBlit") (EVar "sorted")) (ELit (LInt 0))) (EVar "arr")) (ELit (LInt 0))) (EVar "n"))) (DoExpr (EVar "n"))))))
(DTypeSig true "sortInPlace" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyApp (TyCon "Vector") (TyVar "a")) (TyCon "Unit"))))
(DFunDef false "sortInPlace" ((PVar "ma")) (EApp (EApp (EVar "sortInPlaceBy") (EMethodRef "compare")) (EVar "ma")))
(DTypeSig false "foldGo" (TyFun (TyFun (TyVar "b") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "b")))) (TyFun (TyVar "b") (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyVar "b"))))))))
(DFunDef false "foldGo" ((PVar "f") (PVar "z0") (PVar "arr") (PVar "i0") (PVar "n")) (ELetGroup ((lgb "go" (clause ((PVar "z") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "z") (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EApp (EApp (EVar "f") (EVar "z")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")))) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "z0")) (EVar "i0"))))
(DTypeSig false "foldRightGo" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "b") (TyEffect () (Some "e") (TyVar "b")))) (TyFun (TyVar "b") (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyVar "b")))))))
(DFunDef false "foldRightGo" ((PVar "f") (PVar "z0") (PVar "arr") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "z") (PVar "i")) (EIf (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EVar "z") (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EApp (EApp (EVar "f") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (EVar "z"))) (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "z0")) (EVar "i0"))))
(DTypeSig false "foldUntilGo" (TyFun (TyFun (TyVar "b") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyApp (TyCon "ControlFlow") (TyVar "b"))))) (TyFun (TyVar "b") (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyVar "b")))))))
(DFunDef false "foldUntilGo" ((PVar "f") (PVar "z0") (PVar "arr") (PVar "n")) (ELetGroup ((lgb "go" (clause ((PVar "z") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "z") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "f") (EVar "z")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (arm (PCon "Continue" (PVar "z'")) () (EApp (EApp (EVar "go") (EVar "z'")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (arm (PCon "Break" (PVar "r")) () (EVar "r"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "z0")) (ELit (LInt 0)))))
(DImpl true "Foldable" ((TyCon "Vector")) () ((im "fold" ((PVar "f") (PVar "z") (PCon "Vector" (PVar "backing") (PVar "len"))) (EApp (EApp (EApp (EApp (EApp (EVar "foldGo") (EVar "f")) (EVar "z")) (EUnOp "!" (EVar "backing"))) (ELit (LInt 0))) (EUnOp "!" (EVar "len")))) (im "foldRight" ((PVar "f") (PVar "z") (PCon "Vector" (PVar "backing") (PVar "len"))) (EApp (EApp (EApp (EApp (EVar "foldRightGo") (EVar "f")) (EVar "z")) (EUnOp "!" (EVar "backing"))) (EBinOp "-" (EUnOp "!" (EVar "len")) (ELit (LInt 1))))) (im "foldUntil" ((PVar "f") (PVar "z") (PCon "Vector" (PVar "backing") (PVar "len"))) (EApp (EApp (EApp (EApp (EVar "foldUntilGo") (EVar "f")) (EVar "z")) (EUnOp "!" (EVar "backing"))) (EUnOp "!" (EVar "len")))) (im "toList" ((PVar "ma")) (EApp (EVar "elems") (EVar "ma"))) (im "isEmpty" ((PCon "Vector" PWild (PVar "len"))) (EBinOp "==" (EUnOp "!" (EVar "len")) (ELit (LInt 0)))) (im "length" ((PCon "Vector" PWild (PVar "len"))) (EUnOp "!" (EVar "len")))))
(DImpl true "Eq" ((TyApp (TyCon "Vector") (TyVar "a"))) ((req "Eq" ((TyVar "a")))) ((im "eq" ((PVar "a") (PVar "b")) (EIf (EBinOp "/=" (EApp (EVar "count") (EVar "a")) (EApp (EVar "count") (EVar "b"))) (EVar "False") (EApp (EApp (EMethodRef "eq") (EApp (EVar "elems") (EVar "a"))) (EApp (EVar "elems") (EVar "b")))))))
(DImpl true "Ord" ((TyApp (TyCon "Vector") (TyVar "a"))) ((req "Ord" ((TyVar "a")))) ((im "compare" ((PCon "Vector" (PVar "ba") (PVar "la")) (PCon "Vector" (PVar "bb") (PVar "lb"))) (EApp (EApp (EApp (EApp (EDictApp "compareFrom") (EUnOp "!" (EVar "ba"))) (EUnOp "!" (EVar "bb"))) (EApp (EApp (EMethodRef "min") (EUnOp "!" (EVar "la"))) (EUnOp "!" (EVar "lb")))) (EApp (EApp (EMethodRef "compare") (EUnOp "!" (EVar "la"))) (EUnOp "!" (EVar "lb")))))))
(DTypeSig false "chunkLen" (TyCon "Int"))
(DFunDef false "chunkLen" () (ELit (LInt 1024)))
(DTypeSig false "chunkedWalk" (TyFun (TyCon "Int") (TyFun (TyVar "s") (TyFun (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyVar "s") (TyVar "s")))) (TyFun (TyFun (TyVar "s") (TyCon "Bool")) (TyVar "s"))))))
(DFunDef false "chunkedWalk" ((PVar "n") (PVar "start") (PVar "block") (PVar "finished")) (ELetGroup ((lgb "outer" (clause ((PVar "lo") (PVar "state")) (EIf (EBinOp "||" (EBinOp ">=" (EVar "lo") (EVar "n")) (EApp (EVar "finished") (EVar "state"))) (EVar "state") (EApp (EApp (EVar "outer") (EBinOp "+" (EVar "lo") (EVar "chunkLen"))) (EApp (EApp (EApp (EVar "block") (EVar "lo")) (EApp (EApp (EMethodRef "min") (EVar "n")) (EBinOp "+" (EVar "lo") (EVar "chunkLen")))) (EVar "state"))))))) (EApp (EApp (EVar "outer") (ELit (LInt 0))) (EVar "start"))))
(DTypeSig false "compareFrom" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Ordering") (TyCon "Ordering")))))))
(DFunDef false "compareFrom" ((PVar "xs") (PVar "ys") (PVar "n") (PVar "tie")) (ELetGroup ((lgb "differs" (clause ((PVar "r")) (EBinOp "/=" (EVar "r") (EVar "Eq")))) (lgb "settle" (clause ((PCon "Eq")) (EVar "tie")) (clause ((PVar "r")) (EVar "r"))) (lgb "inner" (clause ((PVar "i") (PVar "hi")) (EIf (EBinOp ">=" (EVar "i") (EVar "hi")) (EVar "Eq") (EMatch (EApp (EApp (EMethodRef "compare") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "xs"))) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "ys"))) (arm (PCon "Eq") () (EApp (EApp (EVar "inner") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "hi"))) (arm (PVar "r") () (EVar "r"))))))) (EApp (EVar "settle") (EApp (EApp (EApp (EApp (EVar "chunkedWalk") (EVar "n")) (EVar "Eq")) (ELam ((PVar "lo") (PVar "hi") PWild) (EApp (EApp (EVar "inner") (EVar "lo")) (EVar "hi")))) (EVar "differs")))))
(DImpl true "Hashable" ((TyApp (TyCon "Vector") (TyVar "a"))) ((req "Hashable" ((TyVar "a")))) ((im "hash" ((PCon "Vector" (PVar "backing") (PVar "len"))) (EApp (EApp (EDictApp "hashFrom") (EUnOp "!" (EVar "backing"))) (EUnOp "!" (EVar "len"))))))
(DTypeSig false "hashFrom" (TyConstrained ((cstr "Hashable" (TyVar "a"))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "hashFrom" ((PVar "arr") (PVar "n")) (ELetGroup ((lgb "inner" (clause ((PVar "lo") (PVar "hi") (PVar "acc")) (EIf (EBinOp ">=" (EVar "lo") (EVar "hi")) (EVar "acc") (EApp (EApp (EApp (EVar "inner") (EBinOp "+" (EVar "lo") (ELit (LInt 1)))) (EVar "hi")) (EApp (EApp (EVar "derivedHashStep") (EVar "acc")) (EApp (EMethodRef "hash") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "lo")) (EVar "arr"))))))))) (EApp (EApp (EApp (EApp (EVar "chunkedWalk") (EVar "n")) (ELit (LInt 0))) (EVar "inner")) (ELam (PWild) (EVar "False")))))
(DImpl true "Debug" ((TyApp (TyCon "Vector") (TyVar "a"))) ((req "Debug" ((TyVar "a")))) ((im "debug" ((PVar "ma")) (EBinOp "++" (EBinOp "++" (ELit (LString "fromList ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EApp (EVar "elems") (EVar "ma"))))) (ELit (LString ""))))))
(DImpl true "Display" ((TyApp (TyCon "Vector") (TyVar "a"))) ((req "Display" ((TyVar "a")))) ((im "display" ((PVar "ma")) (EBinOp "++" (EBinOp "++" (ELit (LString "fromList ")) (EApp (EVar "$core.display") (EApp (EMethodRef "display") (EApp (EVar "elems") (EVar "ma"))))) (ELit (LString ""))))))
(DTypeSig false "growTo" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "growTo" ((PVar "cap") (PVar "needed")) (EIf (EBinOp ">=" (EVar "cap") (EVar "needed")) (EVar "cap") (EApp (EApp (EVar "growTo") (EIf (EBinOp "==" (EVar "cap") (ELit (LInt 0))) (ELit (LInt 1)) (EBinOp "*" (EVar "cap") (ELit (LInt 2))))) (EVar "needed"))))
(DTypeSig true "pushArrayInPlace" (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyApp (TyCon "Vector") (TyVar "a")) (TyCon "Unit"))))
(DFunDef false "pushArrayInPlace" ((PVar "xs") (PCon "Vector" (PVar "backing") (PVar "len"))) (EBlock (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "xs"))) (DoLet false false (PVar "needed") (EBinOp "+" (EUnOp "!" (EVar "len")) (EVar "n"))) (DoLet false false (PLit LUnit) (EIf (EBinOp ">" (EVar "needed") (EApp (EVar "arrayLength") (EUnOp "!" (EVar "backing")))) (EBlock (DoLet false false (PVar "newArr") (EApp (EApp (EVar "arrayMake") (EApp (EApp (EVar "growTo") (EApp (EVar "arrayLength") (EUnOp "!" (EVar "backing")))) (EVar "needed"))) (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "xs")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "arrayBlit") (EUnOp "!" (EVar "backing"))) (ELit (LInt 0))) (EVar "newArr")) (ELit (LInt 0))) (EUnOp "!" (EVar "len")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "backing")) (EVar "newArr")))) (ELit LUnit))) (DoLet false false (PLit LUnit) (EApp (EApp (EApp (EApp (EApp (EVar "arrayBlit") (EVar "xs")) (ELit (LInt 0))) (EUnOp "!" (EVar "backing"))) (EUnOp "!" (EVar "len"))) (EVar "n"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "len")) (EVar "needed")))))
(DTypeSig true "partsUnsafe" (TyFun (TyApp (TyCon "Vector") (TyVar "a")) (TyTuple (TyApp (TyCon "Array") (TyVar "a")) (TyCon "Int"))))
(DFunDef false "partsUnsafe" ((PCon "Vector" (PVar "backing") (PVar "len"))) (ETuple (EUnOp "!" (EVar "backing")) (EUnOp "!" (EVar "len"))))
(DTypeSig false "naiveInsert" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyVar "a") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "naiveInsert" ((PVar "x") (PList)) (EListLit (EVar "x")))
(DFunDef false "naiveInsert" ((PVar "x") (PCons (PVar "y") (PVar "ys"))) (EIf (EApp (EApp (EMethodRef "lte") (EVar "x")) (EVar "y")) (EBinOp "::" (EVar "x") (EBinOp "::" (EVar "y") (EVar "ys"))) (EBinOp "::" (EVar "y") (EApp (EApp (EDictApp "naiveInsert") (EVar "x")) (EVar "ys")))))
(DTypeSig false "naiveSort" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "naiveSort" ((PList)) (EListLit))
(DFunDef false "naiveSort" ((PCons (PVar "x") (PVar "xs"))) (EApp (EApp (EDictApp "naiveInsert") (EVar "x")) (EApp (EDictApp "naiveSort") (EVar "xs"))))
(DTypeSig false "clampIdx" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "clampIdx" ((PVar "i") (PVar "n")) (EIf (EBinOp "<" (EVar "i") (ELit (LInt 0))) (ELit (LInt 0)) (EIf (EBinOp ">" (EVar "i") (EVar "n")) (EVar "n") (EIf (EVar "otherwise") (EVar "i") (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "tagFrom" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyVar "a"))))))
(DFunDef false "tagFrom" (PWild (PList)) (EListLit))
(DFunDef false "tagFrom" ((PVar "i") (PCons (PVar "x") (PVar "xs"))) (EBinOp "::" (ETuple (EVar "i") (EVar "x")) (EApp (EApp (EVar "tagFrom") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "xs"))))
(DTypeSig false "coarseKey" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyCon "Int")))
(DFunDef false "coarseKey" ((PTuple PWild (PVar "x"))) (EIf (EBinOp "<" (EVar "x") (ELit (LInt 0))) (EBinOp "%" (EBinOp "-" (ELit (LInt 0)) (EVar "x")) (ELit (LInt 3))) (EBinOp "%" (EVar "x") (ELit (LInt 3)))))
(DTypeSig false "posOf" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyCon "Int")))
(DFunDef false "posOf" ((PTuple (PVar "i") PWild)) (EVar "i"))
(DTypeSig false "sortedAndStable" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyCon "Bool")))
(DFunDef false "sortedAndStable" ((PList)) (EVar "True"))
(DFunDef false "sortedAndStable" ((PCons PWild (PList))) (EVar "True"))
(DFunDef false "sortedAndStable" ((PCons (PVar "a") (PCons (PVar "b") (PVar "rest")))) (EBinOp "&&" (EBinOp "&&" (EBinOp "<=" (EApp (EVar "coarseKey") (EVar "a")) (EApp (EVar "coarseKey") (EVar "b"))) (EBinOp "||" (EBinOp "<" (EApp (EVar "coarseKey") (EVar "a")) (EApp (EVar "coarseKey") (EVar "b"))) (EBinOp "<" (EApp (EVar "posOf") (EVar "a")) (EApp (EVar "posOf") (EVar "b"))))) (EApp (EVar "sortedAndStable") (EBinOp "::" (EVar "b") (EVar "rest")))))
(DProp false "sortInPlace agrees with an independent insertion sortInPlace" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "ma") (EApp (EVar "fromList") (EVar "xs"))) (DoExpr (EApp (EDictApp "sortInPlace") (EVar "ma"))) (DoExpr (EApp (EApp (EMethodRef "eq") (EApp (EMethodRef "toList") (EVar "ma"))) (EApp (EDictApp "naiveSort") (EVar "xs"))))))
(DProp false "sortInPlace is idempotent" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "ma") (EApp (EVar "fromList") (EVar "xs"))) (DoExpr (EApp (EDictApp "sortInPlace") (EVar "ma"))) (DoLet false false (PVar "once") (EApp (EMethodRef "toList") (EVar "ma"))) (DoExpr (EApp (EDictApp "sortInPlace") (EVar "ma"))) (DoExpr (EApp (EApp (EMethodRef "eq") (EApp (EMethodRef "toList") (EVar "ma"))) (EVar "once")))))
(DProp false "sortInPlaceBy is stable on ties" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "ma") (EApp (EVar "fromList") (EApp (EApp (EVar "tagFrom") (ELit (LInt 0))) (EVar "xs")))) (DoExpr (EApp (EApp (EVar "sortInPlaceBy") (ELam ((PVar "a") (PVar "b")) (EApp (EApp (EMethodRef "compare") (EApp (EVar "coarseKey") (EVar "a"))) (EApp (EVar "coarseKey") (EVar "b"))))) (EVar "ma"))) (DoExpr (EBinOp "&&" (EApp (EVar "sortedAndStable") (EApp (EMethodRef "toList") (EVar "ma"))) (EBinOp "==" (EApp (EMethodRef "length") (EVar "ma")) (EApp (EMethodRef "length") (EApp (EVar "fromList") (EVar "xs"))))))))
(DProp false "insertAtInPlace lands at the clamped index and removeAtInPlace undoes it" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "n" (TyCon "Int")) (pp "x" (TyCon "Int"))) (EBlock (DoLet false false (PVar "ma") (EApp (EVar "fromList") (EVar "xs"))) (DoLet false false (PVar "i") (EApp (EApp (EVar "clampIdx") (EVar "n")) (EApp (EMethodRef "length") (EVar "ma")))) (DoExpr (EApp (EApp (EApp (EVar "insertAtInPlace") (EVar "n")) (EVar "x")) (EVar "ma"))) (DoLet false false (PVar "grew") (EBinOp "==" (EApp (EMethodRef "length") (EVar "ma")) (EBinOp "+" (EApp (EMethodRef "length") (EApp (EVar "fromList") (EVar "xs"))) (ELit (LInt 1))))) (DoLet false false (PVar "landed") (EApp (EApp (EMethodRef "eq") (EApp (EApp (EVar "get") (EVar "i")) (EVar "ma"))) (EApp (EVar "Some") (EVar "x")))) (DoExpr (EApp (EApp (EVar "removeAtInPlace") (EVar "i")) (EVar "ma"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EVar "grew") (EVar "landed")) (EApp (EApp (EMethodRef "eq") (EApp (EMethodRef "toList") (EVar "ma"))) (EVar "xs"))))))
(DProp false "removeAtInPlace out of range is a no-op" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "ma") (EApp (EVar "fromList") (EVar "xs"))) (DoExpr (EApp (EApp (EVar "removeAtInPlace") (EApp (EMethodRef "length") (EVar "ma"))) (EVar "ma"))) (DoExpr (EApp (EApp (EVar "removeAtInPlace") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (EVar "ma"))) (DoExpr (EApp (EApp (EMethodRef "eq") (EApp (EMethodRef "toList") (EVar "ma"))) (EVar "xs")))))
(DProp false "Display Vector shows only the live range and agrees with Eq" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "y" (TyCon "Int"))) (EBlock (DoLet false false (PVar "a") (EApp (EVar "fromList") (EVar "xs"))) (DoLet false false (PVar "b") (EApp (EVar "fromList") (EVar "xs"))) (DoExpr (EApp (EApp (EVar "pushInPlace") (EVar "y")) (EVar "b"))) (DoLet false false (PVar "differs") (EApp (EVar "not") (EApp (EApp (EMethodRef "eq") (EApp (EMethodRef "display") (EVar "a"))) (EApp (EMethodRef "display") (EVar "b"))))) (DoLet false false (PVar "popped") (EApp (EVar "popInPlace") (EVar "b"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EVar "differs") (EBinOp "==" (EVar "popped") (EApp (EVar "Some") (EVar "y")))) (EApp (EApp (EMethodRef "eq") (EApp (EMethodRef "display") (EVar "a"))) (EApp (EMethodRef "display") (EVar "b")))) (EApp (EApp (EMethodRef "eq") (EApp (EMethodRef "display") (EVar "a"))) (EBinOp "++" (EBinOp "++" (ELit (LString "fromList ")) (EApp (EVar "$core.display") (EApp (EMethodRef "display") (EVar "xs")))) (ELit (LString ""))))))))
