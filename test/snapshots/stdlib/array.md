# META
source_lines=1243
stages=DESUGAR,MARK
# SOURCE
{- | Operations on `Array a`.

   An array is a fixed-size sequence with `O(1)` indexing, written
   `[|1, 2, 3|]`. The functions here return new arrays, except those whose
   names say they work in place (`setInPlace`, `swapInPlace`, `fillInPlace`, `blitInPlace`,
   `sortInPlace`), which change the array they are given and return `Unit`.
   For an array that grows, see `vector`.

   `length`, `isEmpty`, `toList`, `map`, `filter`, `fold`, `elem`, `sum`,
   `maximum`, and the other `Foldable` and `Mappable` operations work on
   arrays through the instances in this module and the prelude. `arr[i]`
   panics on an out-of-range index; `get` is the `Option`-returning form. -}

-- Two design tensions shape this module:
--
--   1. Performance vs. functional feel.  The public API is a pure facade
--      where it can be (`map`, `filter`, `sort`, etc. return fresh arrays)
--      and explicitly mutates in place where that's the whole point
--      (`setInPlace`, `swapInPlace`, `sortInPlace`), untracked, no effect in the
--      signature.
--
--   2. Opaque builtin vs. typeclass member.  `Array a` cannot be pattern-
--      matched like `List a`, so the impls below dispatch through the
--      `array*` primitives declared in stdlib/runtime.mdk.  We implement
--      `Mappable`, `Foldable`, `Eq`, `Debug`, `Semigroup`, `Monoid`, and
--      deliberately skip `Applicative` / `Thenable`, because the natural
--      definitions would encode cartesian-style allocation that's a
--      performance trap on bulk data.
--
-- Most operations here are one or two lines of Medaka built on
-- `arrayMakeWith` + `arrayGetUnsafe`, which compile to a tight loop in the
-- host runtime.

import core.{
  Ordering(..),
  Ord,
  Filterable,
  Option,
}

-- # Construction

-- The empty array is `Monoid.empty` (see `impl Monoid (Array a)` below); use
-- the `[||]` literal directly inside this module.

{- | An array holding one element.

   > toList (singleton 5)
   [5] -}
export
singleton : a -> Array a
singleton x = [|x|]

{- | An array of `n` copies of `x`.

   > toList (make 3 0)
   [0, 0, 0] -}
export
make : Int -> a -> Array a
make n x = arrayMake n x

{- | An array of length `n` whose element at each index `i` is `f i`.

   Empty when `n <= 0`.

   > toList (makeWith 3 (i => i * 2))
   [0, 2, 4] -}
export
makeWith : Int -> (Int -> <e> a) -> <e> Array a
makeWith n f = if n <= 0 then [||] else arrayMakeWith n f

-- > length (makeWith 0 (i => i))
-- 0

{- | An array holding the elements of a list, in order.

   > fromList [1, 2, 3]
   [|1, 2, 3|] -}
export
fromList : List a -> Array a
fromList xs = arrayFromList xs

{- | The integers from `lo` up to, but not including, `hi`.

   Empty when `hi <= lo`.

   > toList (range 0 4)
   [0, 1, 2, 3] -}
export
range : Int -> Int -> Array Int
range lo hi = arrayMakeWith (if hi > lo then hi - lo else 0) (lo + _)

{- | A new array with the same elements.

   Use it to keep the original before an in-place operation.

   > copy [|1, 2|]
   [|1, 2|] -}
export
copy : Array a -> Array a
copy arr = arrayCopy arr

-- # Reading

-- `length`, `isEmpty`, `toList` are provided by `impl Foldable Array` below;
-- they're not re-exported as standalone names because that would collide
-- with the polymorphic Foldable methods of the same name.

{- | The element at index `i`, or `None` when `i` is out of range.

   `arr[i]` is the panicking form.

   > get 0 (fromList [1, 2, 3])
   Some 1
   > get 5 (fromList [1, 2, 3])
   None -}
export
get : Int -> Array a -> Option a
get i arr =
  if i < 0 || i >= arrayLength arr then None else Some (arrayGetUnsafe i arr)

{- | The first element, or `None` when the array is empty.

   > first (fromList [1, 2, 3])
   Some 1 -}
export
first : Array a -> Option a
first arr = get 0 arr

{- | The last element, or `None` when the array is empty.

   > last (fromList [1, 2, 3])
   Some 3 -}
export
last : Array a -> Option a
last arr = get (arrayLength arr - 1) arr

-- # Transformation

-- `map` is provided by `impl Mappable Array` below; not re-exported as a
-- standalone name to avoid colliding with `Mappable.map`.

{- | A new array with the elements in reverse order.

   > toList (reverse (fromList [1, 2, 3]))
   [3, 2, 1] -}
export
reverse : Array a -> Array a
reverse arr =
  let n = arrayLength arr
  arrayMakeWith n (i => arrayGetUnsafe (n - 1 - i) arr)

{- | A new array of the elements at indices `[lo, hi)`.

   Indices are clamped to the array, so an out-of-range slice is shorter
   rather than a panic. `arr.[lo..hi]` is the panicking form.

   > toList (sliceClamped 1 3 (fromList [1, 2, 3, 4, 5]))
   [2, 3] -}
export
sliceClamped : Int -> Int -> Array a -> Array a
sliceClamped lo hi arr =
  let n = arrayLength arr
  let lo' = if lo < 0 then 0 else min lo n
  let hi' = if hi < lo' then lo' else min hi n
  let m = hi' - lo'
  if m <= 0 then
    [||]
  else
    let out = arrayMake m (arrayGetUnsafe lo' arr)
    arrayBlit arr lo' out 0 m
    out

{- | A new array of the first `n` elements, or of the whole array when it
   is shorter.

   > toList (take 2 (fromList [1, 2, 3, 4]))
   [1, 2] -}
export
take : Int -> Array a -> Array a
take n arr = sliceClamped 0 n arr

{- | A new array of everything after the first `n` elements.

   > toList (drop 2 (fromList [1, 2, 3, 4]))
   [3, 4] -}
export
drop : Int -> Array a -> Array a
drop n arr = sliceClamped n (arrayLength arr) arr

{- | The first `n` elements and the rest, as two new arrays.

   Clamps like `take` and `drop`: all of the array goes to the first part when
   `n` is at least the length, and to the second when `n <= 0`.

   > let (a, b) = splitAt 2 (fromList [1, 2, 3, 4]) in (toList a, toList b)
   ([1, 2], [3, 4]) -}
export
splitAt : Int -> Array a -> (Array a, Array a)
splitAt n arr = (take n arr, drop n arr)

-- > let (a, b) = splitAt 9 (fromList [1, 2]) in (toList a, toList b)
-- ([1, 2], [])
-- > let (a, b) = splitAt (-1) (fromList [1, 2]) in (toList a, toList b)
-- ([], [1, 2])

{- | A new array of the longest prefix whose elements all satisfy `p`.

   > toList (takeWhile (x => x < 3) (fromList [1, 2, 3, 1]))
   [1, 2] -}
export
takeWhile : (a -> <e> Bool) -> Array a -> <e> Array a
takeWhile p arr = match findIndex (x => not (p x)) arr
  Some i => take i arr
  None => copy arr

-- > toList (takeWhile (x => x < 9) (fromList [1, 2]))
-- [1, 2]
-- > toList (takeWhile (x => x < 0) (fromList [1, 2]))
-- []

{- | A new array without the longest prefix whose elements all satisfy `p`.

   > toList (dropWhile (x => x < 3) (fromList [1, 2, 3, 1]))
   [3, 1] -}
export
dropWhile : (a -> <e> Bool) -> Array a -> <e> Array a
dropWhile p arr = match findIndex (x => not (p x)) arr
  Some i => drop i arr
  None => [||]

-- > toList (dropWhile (x => x < 9) (fromList [1, 2]))
-- []
-- > toList (dropWhile (x => x < 0) (fromList [1, 2]))
-- [1, 2]

{- | The array split into consecutive arrays of `n` elements.

   The last one holds whatever remains, so it may be shorter. Empty when
   `n <= 0`.

   > toList (map toList (chunks 2 (fromList [1, 2, 3, 4, 5])))
   [[1, 2], [3, 4], [5]] -}
export
chunks : Int -> Array a -> Array (Array a)
chunks n arr =
  let len = arrayLength arr
  if n <= 0 || len == 0 then
    [||]
  else
    let count = len / n + (if len % n == 0 then 0 else 1)
    arrayMakeWith count (i => sliceClamped (i * n) (i * n + n) arr)

-- > length (chunks 0 (fromList [1, 2]))
-- 0
-- > length (chunks 3 (fromList ([] : List Int)))
-- 0
-- > toList (map toList (chunks 9 (fromList [1, 2])))
-- [[1, 2]]

{- | The elements satisfying `p` and the elements that do not, as two new
   arrays.

   Both keep the input's order, and `p` is called once per element.

   > let (a, b) = partition (x => x > 2) (fromList [1, 2, 3, 4]) in (toList a, toList b)
   ([3, 4], [1, 2]) -}
export
partition : (a -> <e> Bool) -> Array a -> <e> (Array a, Array a)
partition p arr =
  let n = arrayLength arr
  if n == 0 then
    ([||], [||])
  else
    let yes = arrayMake n (arrayGetUnsafe 0 arr)
    let no = arrayMake n (arrayGetUnsafe 0 arr)
    let k = partitionGo p arr yes no n
    (filterFinish yes k n, filterFinish no (n - k) n)

-- Writes each element into `yes` or `no`, front to back, and returns how many
-- went into `yes`.
partitionGo : (a -> <e> Bool) -> Array a -> Array a -> Array a -> Int -> <e> Int
partitionGo p arr yes no n = go 0 0
  where
    go i k =
      if i >= n then
        k
      else
        let x = arrayGetUnsafe i arr
        if p x then
          arraySetUnsafe k x yes
          go (i + 1) (k + 1)
        else
          arraySetUnsafe (i - k) x no
          go (i + 1) k

-- > let (a, b) = partition (x => x > 0) (fromList ([] : List Int)) in (toList a, toList b)
-- ([], [])
-- > let (a, b) = partition (x => x > 0) (fromList [1, 2]) in (toList a, toList b)
-- ([1, 2], [])
-- > let (a, b) = partition (x => x > 5) (fromList [1, 2]) in (toList a, toList b)
-- ([], [1, 2])

-- `append` comes from `impl Semigroup (Array a)` (also the `++` operator).

-- Two passes: sum the inner lengths, then bulk-copy each inner array into the
-- result with one `arrayBlit` per inner.
{- | The inner arrays joined into one.

   Costs `O(n)` in the total number of elements.

   > toList (concat (fromList [fromList [1, 2], fromList [3]]))
   [1, 2, 3] -}
export
concat : Array (Array a) -> Array a
concat arrs =
  let outer = arrayLength arrs
  let total = concatTotal arrs 0 0 outer
  if total <= 0 then
    [||]
  else
    let out = arrayMake total (concatLookup arrs 0 0)
    concatBlitAll arrs out 0 0 outer

concatBlitAll : Array (Array a) -> Array a -> Int -> Int -> Int -> Array a
concatBlitAll arrs out k0 dstOff0 outer = go k0 dstOff0
  where
    go k dstOff =
      if k >= outer then
        out
      else
        let inner = arrayGetUnsafe k arrs
        let len = arrayLength inner
        if len <= 0 then
          go (k + 1) dstOff
        else
          arrayBlit inner 0 out dstOff len
          go (k + 1) (dstOff + len)

concatTotal : Array (Array a) -> Int -> Int -> Int -> Int
concatTotal arrs i0 acc0 outer = go i0 acc0
  where
    go i acc =
      if i >= outer then
        acc
      else
        go (i + 1) (acc + arrayLength (arrayGetUnsafe i arrs))

{- Element `target` of the concatenation, found by walking the outer array
   and subtracting inner lengths.  O(outer).  `concat` calls this exactly ONCE,
   for `target = 0`, to obtain the allocation seed. -}
concatLookup : Array (Array a) -> Int -> Int -> a
concatLookup arrs target k =
  let inner = arrayGetUnsafe k arrs
  let len = arrayLength inner
  if target < len then
    arrayGetUnsafe target inner
  else
    concatLookup arrs (target - len) (k + 1)

{- | The elements of two arrays paired up by position.

   The result is as long as the shorter input.

   > toList (zip (fromList [1, 2, 3]) (fromList ["a", "b"]))
   [(1, "a"), (2, "b")] -}
export
zip : Array a -> Array b -> Array (a, b)
zip a b =
  let n = min (arrayLength a) (arrayLength b)
  arrayMakeWith n (i => (arrayGetUnsafe i a, arrayGetUnsafe i b))

{- | The elements of two arrays combined by position with `f`.

   The result is as long as the shorter input.

   > toList (zipWith (x y => x + y) (fromList [1, 2]) (fromList [10, 20]))
   [11, 22] -}
export
zipWith : (a -> b -> <e> c) -> Array a -> Array b -> <e> Array c
zipWith f a b =
  let n = min (arrayLength a) (arrayLength b)
  arrayMakeWith n (i => f (arrayGetUnsafe i a) (arrayGetUnsafe i b))

{- | An array of pairs separated into two arrays. The inverse of `zip`.

   > let (xs, ys) = unzip (fromList [(1, 2), (3, 4)]) in (toList xs, toList ys)
   ([1, 3], [2, 4]) -}
export
unzip : Array (a, b) -> (Array a, Array b)
unzip arr =
  let n = arrayLength arr
  (
    arrayMakeWith n (i => fst (arrayGetUnsafe i arr)),
    arrayMakeWith n (i => snd (arrayGetUnsafe i arr)),
  )

{- | `filter` and `filterMap` return a new array of the elements that
   survive.

   > toList (filter isEven (fromList [1, 2, 3, 4]))
   [2, 4] -}
export impl Filterable Array where
  filter p arr =
    let n = arrayLength arr
    if n == 0 then
      [||]
    else
      let buf = arrayMake n (arrayGetUnsafe 0 arr)
      filterFinish buf (filterGo p arr buf 0 0 n) n

  filterMap f arr = filterMapFrom f arr 0 (arrayLength arr)

-- Survivors are written into a scratch buffer of the input's length, and the
-- exact-size result is copied out once at the end.
filterGo : (a -> <e> Bool) -> Array a -> Array a -> Int -> Int -> Int -> <e> Int
filterGo p arr buf i0 k0 n = go i0 k0
  where
    go i k =
      if i >= n then
        k
      else
        let x = arrayGetUnsafe i arr
        if p x then
          arraySetUnsafe k x buf
          go (i + 1) (k + 1)
        else
          go (i + 1) k

-- The buffer's first `k` elements are the result. `buf` is non-empty.
filterFinish : Array a -> Int -> Int -> Array a
filterFinish buf k n =
  if k <= 0 then
    [||]
  else if k == n then
    buf
  else
    let out = arrayMake k (arrayGetUnsafe 0 buf)
    arrayBlit buf 0 out 0 k
    out

-- The buffer is created from the first survivor, which supplies the element
-- type's seed value; every slot is then overwritten or discarded by the
-- final copy.
filterMapFrom : (a -> <e> Option b) -> Array a -> Int -> Int -> <e> Array b
filterMapFrom f arr i0 n = go i0
  where
    go i =
      if i >= n then
        [||]
      else match f (arrayGetUnsafe i arr)
        None => go (i + 1)
        Some y =>
          let buf = arrayMake n y
          filterFinish buf (filterMapGo f arr buf (i + 1) n 1) n

filterMapGo : (a -> <e> Option b) ->
  Array a ->
  Array b ->
  Int ->
  Int ->
  Int ->
  <e> Int
filterMapGo f arr buf i0 n k0 = go i0 k0
  where
    go i k =
      if i >= n then
        k
      else match f (arrayGetUnsafe i arr)
        Some y =>
          arraySetUnsafe k y buf
          go (i + 1) (k + 1)
        None => go (i + 1) k

-- # Mutation

{- | Replaces the element at index `i` with `x`.

   Panics when `i` is out of range.

   > let arr = fromList [1, 2, 3] in let _ = setInPlace 1 9 arr in toList arr
   [1, 9, 3] -}
export
setInPlace : Int -> a -> Array a -> Unit
setInPlace i x arr =
  if i < 0 || i >= arrayLength arr then
    indexErrorAt i
  else
    arraySetUnsafe i x arr

{- | Exchanges the elements at indices `i` and `j`.

   Panics when either is out of range.

   > let arr = fromList [1, 2, 3] in let _ = swapInPlace 0 2 arr in toList arr
   [3, 2, 1] -}
export
swapInPlace : Int -> Int -> Array a -> Unit
swapInPlace i j arr
  | i < 0 || i >= arrayLength arr = indexErrorAt i
  | j < 0 || j >= arrayLength arr = indexErrorAt j
  | otherwise =
    let xi = arrayGetUnsafe i arr
    arraySetUnsafe i (arrayGetUnsafe j arr) arr
    arraySetUnsafe j xi arr

{- | Replaces every element with `x`.

   > let arr = fromList [1, 2, 3] in let _ = fillInPlace 0 arr in toList arr
   [0, 0, 0] -}
export
fillInPlace : a -> Array a -> Unit
fillInPlace x arr = arrayFill x arr

{- | Reverses the order of the elements in place.

   > let arr = fromList [1, 2, 3] in let _ = reverseInPlace arr in toList arr
   [3, 2, 1] -}
export
reverseInPlace : Array a -> Unit
reverseInPlace arr = go 0 (arrayLength arr - 1)
  where
    go i j =
      if i >= j then
        ()
      else
        swapInPlace i j arr
        go (i + 1) (j - 1)

-- > let arr = fromList ([] : List Int) in let _ = reverseInPlace arr in toList arr
-- []
-- > let arr = fromList [1, 2, 3, 4] in let _ = reverseInPlace arr in toList arr
-- [4, 3, 2, 1]

{- | Replaces every element with `f` applied to it.

   > let arr = fromList [1, 2, 3] in let _ = mapInPlace (x => x * 10) arr in toList arr
   [10, 20, 30] -}
export
mapInPlace : (a -> <e> a) -> Array a -> <e> Unit
mapInPlace f arr = go 0 (arrayLength arr)
  where
    go i n =
      if i >= n then
        ()
      else
        arraySetUnsafe i (f (arrayGetUnsafe i arr)) arr
        go (i + 1) n

-- > let arr = fromList ([] : List Int) in let _ = mapInPlace (x => x + 1) arr in toList arr
-- []

{- | Replaces the element at index `i` with `f` applied to it.

   Panics when `i` is out of range, as `setInPlace` does.

   > let arr = fromList [1, 2, 3] in let _ = adjustInPlace (x => x * 10) 1 arr in toList arr
   [1, 20, 3] -}
export
adjustInPlace : (a -> <e> a) -> Int -> Array a -> <e> Unit
adjustInPlace f i arr =
  if i < 0 || i >= arrayLength arr then
    indexErrorAt i
  else
    arraySetUnsafe i (f (arrayGetUnsafe i arr)) arr

{- | Copies `len` elements from `src`, starting at `srcOff`, into `dst`,
   starting at `dstOff`.

   Panics when any argument is negative or the copy would run past either
   array's end.

   > let dst = make 4 0 in let _ = blitInPlace (fromList [1, 2]) 0 dst 1 2 in toList dst
   [0, 1, 2, 0] -}
export
blitInPlace : Array a -> Int -> Array a -> Int -> Int -> Unit
blitInPlace src srcOff dst dstOff len =
  -- Each bound is `len > length - off` rather than `off + len > length`: the
  -- sum overflows for an `off` near `maxBound`. The negative-argument arms
  -- come first so the subtraction cannot itself overflow. `mut_bytes.blitInPlace`
  -- guards the same way.
  if len < 0 then
    panic "Array.blitInPlace: negative length"
  else if srcOff < 0 then
    panic "Array.blitInPlace: negative srcOff"
  else if dstOff < 0 then
    panic "Array.blitInPlace: negative dstOff"
  else if len > arrayLength src - srcOff then
    panic "Array.blitInPlace: source out of bounds"
  else if len > arrayLength dst - dstOff then
    panic "Array.blitInPlace: destination out of bounds"
  else
    arrayBlit src srcOff dst dstOff len

-- # Sorting

{- | Sorts the array in place by `cmp`.

   The sort is stable.

   > let arr = fromList [3, 1, 2] in let _ = sortInPlaceBy compare arr in toList arr
   [1, 2, 3] -}
export
sortInPlaceBy : (a -> a -> <e> Ordering) -> Array a -> <e> Unit
sortInPlaceBy cmp arr =
  let sorted = sortBy cmp arr
  arrayBlit sorted 0 arr 0 (arrayLength arr)

{- | Sorts the array in place in ascending order.

   The sort is stable.

   > let arr = fromList [3, 1, 2] in let _ = sortInPlace arr in toList arr
   [1, 2, 3] -}
export
sortInPlace : Ord a => Array a -> Unit
sortInPlace arr = sortInPlaceBy compare arr

{- | A new array of the elements sorted by `cmp`.

   The sort is stable: elements that compare equal keep their original
   order. It costs `O(n log n)`.

   > toList (sortBy (x y => compare y x) (fromList [3, 1, 2]))
   [3, 2, 1] -}
export
sortBy : (a -> a -> <e> Ordering) -> Array a -> <e> Array a
sortBy cmp arr =
  let n = arrayLength arr
  if n <= 1 then
    arrayCopy arr
  else
    let src = arrayCopy arr
    sortRuns cmp src n 8 0
    mergePasses cmp src (arrayMake n (arrayGetUnsafe 0 arr)) n 8

-- > toList (sortBy compare (fromList [3, 1, 4, 1, 5]))
-- [1, 1, 3, 4, 5]

{- | A new array of the elements in ascending order.

   The sort is stable.

   > toList (sort (fromList [3, 1, 4, 1, 5]))
   [1, 1, 3, 4, 5] -}
export
sort : Ord a => Array a -> Array a
sort arr = sortBy compare arr

{- | A new array of the elements in ascending order of `key`.

   `key` is computed once per element, so it may be expensive. The sort is
   stable.

   > toList (sortOn (x => 0 - x) (fromList [1, 3, 2]))
   [3, 2, 1] -}
export
sortOn : Ord b => (a -> <e> b) -> Array a -> <e> Array a
sortOn key arr =
  let n = arrayLength arr
  let keys = arrayMakeWith n (i => key (arrayGetUnsafe i arr))
  let order =
    sortBy
      (i j => compare (arrayGetUnsafe i keys) (arrayGetUnsafe j keys))
      (arrayMakeWith n (i => i))
  arrayMakeWith n (i => arrayGetUnsafe (arrayGetUnsafe i order) arr)

-- ── Merge helpers ─────────────────────────────────────────────────────

-- Insertion-sorts each run of `w` elements, from index `lo` on, in place.
-- Stable: an element moves left only past strictly greater elements.
sortRuns : (a -> a -> <e> Ordering) -> Array a -> Int -> Int -> Int -> <e> Unit
sortRuns cmp a n w lo0 = go lo0
  where
    go lo =
      if lo >= n then
        ()
      else
        let hi = min (lo + w) n
        insertionRun cmp a lo hi (lo + 1)
        go hi

insertionRun : (a -> a -> <e> Ordering) ->
  Array a ->
  Int ->
  Int ->
  Int ->
  <e> Unit
insertionRun cmp a lo hi i0 = go i0
  where
    go i =
      if i >= hi then
        ()
      else
        let x = arrayGetUnsafe i a
        insertionShift cmp a lo i x
        go (i + 1)

insertionShift : (a -> a -> <e> Ordering) ->
  Array a ->
  Int ->
  Int ->
  a ->
  <e> Unit
insertionShift cmp a lo j0 x = go j0
  where
    go j =
      if j <= lo then
        arraySetUnsafe j x a
      else if isNotGt cmp (arrayGetUnsafe (j - 1) a) x then
        arraySetUnsafe j x a
      else
        arraySetUnsafe j (arrayGetUnsafe (j - 1) a) a
        go (j - 1)

-- Bottom-up merge sort over two equal-length buffers, `src` and `dst`. Each
-- pass merges adjacent runs of `width` from `src` into `dst`, then the roles
-- swapInPlace and `width` doubles; the buffer that holds the sorted run is returned.
-- Stable: on ties the left run's element is taken first.
mergePasses : (a -> a -> <e> Ordering) ->
  Array a ->
  Array a ->
  Int ->
  Int ->
  <e> Array a
mergePasses cmp src0 dst0 n width0 = go src0 dst0 width0
  where
    go src dst width =
      if width >= n then
        src
      else
        mergeRuns cmp src dst n width 0
        go dst src (width * 2)

mergeRuns : (a -> a -> <e> Ordering) ->
  Array a ->
  Array a ->
  Int ->
  Int ->
  Int ->
  <e> Unit
mergeRuns cmp src dst n width lo0 = go lo0
  where
    go lo =
      if lo >= n then
        ()
      else
        let mid = min (lo + width) n
        let hi = min (lo + width + width) n
        mergePair cmp src dst lo mid hi
        go hi

-- Merges the adjacent runs `src[lo, mid)` and `src[mid, hi)` into `dst`. When
-- the left run's last element is not greater than the right run's first, the
-- runs are already in order and the merge is a plain copy.
mergePair : (a -> a -> <e> Ordering) ->
  Array a ->
  Array a ->
  Int ->
  Int ->
  Int ->
  <e> Unit
mergePair cmp src dst lo mid hi =
  if mid >= hi
    || isNotGt cmp (arrayGetUnsafe (mid - 1) src) (arrayGetUnsafe mid src) then
    arrayBlit src lo dst lo (hi - lo)
  else
    mergeRun cmp src dst lo mid mid hi lo

isNotGt : (a -> a -> <e> Ordering) -> a -> a -> <e> Bool
isNotGt cmp x y = match cmp x y
  Gt => False
  _ => True

-- Merges `src[i, iEnd)` and `src[j, jEnd)` into `dst` from index `k` on.
mergeRun : (a -> a -> <e> Ordering) ->
  Array a ->
  Array a ->
  Int ->
  Int ->
  Int ->
  Int ->
  Int ->
  <e> Unit
mergeRun cmp src dst i iEnd j jEnd k =
  if i >= iEnd then
    copyRun src dst j jEnd k
  else if j >= jEnd then
    copyRun src dst i iEnd k
  else
    mergeStep cmp src dst i iEnd j jEnd k

-- Dispatches on comparator result; separated out to avoid match-inside-else.
mergeStep : (a -> a -> <e> Ordering) ->
  Array a ->
  Array a ->
  Int ->
  Int ->
  Int ->
  Int ->
  Int ->
  <e> Unit
mergeStep cmp src dst i iEnd j jEnd k =
  match cmp (arrayGetUnsafe i src) (arrayGetUnsafe j src)
    Gt =>
      arraySetUnsafe k (arrayGetUnsafe j src) dst
      mergeRun cmp src dst i iEnd (j + 1) jEnd (k + 1)
    _ =>
      arraySetUnsafe k (arrayGetUnsafe i src) dst
      mergeRun cmp src dst (i + 1) iEnd j jEnd (k + 1)

-- Copies `src[i, iEnd)` into `dst` from index `k` on.
copyRun : Array a -> Array a -> Int -> Int -> Int -> Unit
copyRun src dst i0 iEnd k0 = go i0 k0
  where
    go i k =
      if i >= iEnd then
        ()
      else
        arraySetUnsafe k (arrayGetUnsafe i src) dst
        go (i + 1) (k + 1)

-- # Searching

-- `fold`, `foldRight`, `any`, `all` are reachable via the Foldable impl in
-- `stdlib/core.mdk`.

{- | The first element satisfying `pred`, or `None`.

   > find (x => x > 1) (fromList [1, 2, 3])
   Some 2 -}
export
find : (a -> <e> Bool) -> Array a -> <e> Option a
find pred arr = findGo pred arr 0 (arrayLength arr)

-- Not the prelude's `find`: through `foldUntil` an array miss costs about 52 Ir
-- per element against about 8 for this loop (native, 4000 scans of 10000
-- elements, whole-process callgrind).
findGo : (a -> <e> Bool) -> Array a -> Int -> Int -> <e> Option a
findGo pred arr i0 n = go i0
  where
    go i =
      if i >= n then
        None
      else if pred (arrayGetUnsafe i arr) then
        Some (arrayGetUnsafe i arr)
      else
        go (i + 1)

{- | The index of the first element satisfying `pred`, or `None`.

   > findIndex (x => x > 2) (fromList [1, 2, 3])
   Some 2 -}
export
findIndex : (a -> <e> Bool) -> Array a -> <e> Option Int
findIndex pred arr = findIndexGo pred arr 0 (arrayLength arr)

findIndexGo : (a -> <e> Bool) -> Array a -> Int -> Int -> <e> Option Int
findIndexGo pred arr i0 n = go i0
  where
    go i =
      if i >= n then
        None
      else if pred (arrayGetUnsafe i arr) then
        Some i
      else
        go (i + 1)

{- | The index of the first element equal to `x`, or `None`.

   > elemIndex 3 (fromList [1, 3, 2, 3])
   Some 1
   > elemIndex 9 (fromList [1, 3, 2, 3])
   None -}
export
elemIndex : Eq a => a -> Array a -> Option Int
elemIndex x arr = findIndex (== x) arr

{- | The index of the first element for which `pred` is false.

   When `pred` holds for a prefix of the array and fails for the rest, this is
   the length of that prefix: `length arr` when `pred` holds throughout, `0`
   for an empty array. So on a sorted array `partitionPoint (< x)` is the
   lower bound of `x` and `partitionPoint (<= x)` its upper bound. `pred` is
   called `O(log n)` times. When `pred` does not partition the array, the
   result is some index from `0` to `length arr`, and not a particular one.

   > partitionPoint (< 3) (fromList [1, 2, 3, 3, 5])
   2
   > partitionPoint (<= 3) (fromList [1, 2, 3, 3, 5])
   4 -}
export
partitionPoint : (a -> <e> Bool) -> Array a -> <e> Int
partitionPoint pred arr = partitionPointGo pred arr 0 (arrayLength arr)

partitionPointGo : (a -> <e> Bool) -> Array a -> Int -> Int -> <e> Int
partitionPointGo pred arr lo0 hi0 = go lo0 hi0
  where
    go lo hi =
      if lo >= hi then
        lo
      else
        let mid = lo + (hi - lo) / 2
        if pred (arrayGetUnsafe mid arr) then go (mid + 1) hi else go lo mid

{- | The index of an element equal to `x` in an array sorted in ascending
   order, or `None` when there is none.

   With several equal elements, the first of them is found. The array must
   already be sorted; on an unsorted array the answer is not defined.

   > binarySearch 3 (fromList [1, 3, 5, 7])
   Some 1
   > binarySearch 4 (fromList [1, 3, 5, 7])
   None -}
export
binarySearch : Ord a => a -> Array a -> Option Int
binarySearch x arr = binarySearchOn identity x arr

-- > binarySearch 1 (fromList ([] : List Int))
-- None
-- > binarySearch 2 (fromList [1, 2, 2, 2, 3])
-- Some 1

{- | The index of an element whose `key` equals `k` in an array sorted in
   ascending order of `key`, or `None` when there is none.

   With several such elements, the first of them is found.

   > binarySearchOn (w => stringLength w) 2 (fromList ["a", "bb", "ccc"])
   Some 1 -}
export
binarySearchOn : Ord k => (a -> <e> k) -> k -> Array a -> <e> Option Int
binarySearchOn key k arr =
  let i = partitionPoint (a => key a < k) arr
  if i >= arrayLength arr then
    None
  else match compare (key (arrayGetUnsafe i arr)) k
    Eq => Some i
    _ => None

-- > binarySearchOn (w => stringLength w) 9 (fromList ["a", "bb"])
-- None

{- | The index of an element that `cmp` calls equal to `x`, in an array sorted
   in ascending order of `cmp`, or `None` when there is none.

   `cmp` is given an element of the array first and `x` second. With several
   equal elements, the first of them is found.

   > binarySearchBy (a b => compare b a) 5 (fromList [7, 5, 3, 1])
   Some 1
   > binarySearchBy (a b => compare b a) 4 (fromList [7, 5, 3, 1])
   None -}
export
binarySearchBy : (a -> a -> <e> Ordering) -> a -> Array a -> <e> Option Int
binarySearchBy cmp x arr =
  let i = partitionPoint (a => cmp a x == Lt) arr
  if i >= arrayLength arr then
    None
  else match cmp (arrayGetUnsafe i arr) x
    Eq => Some i
    _ => None

{- `elem`, `sum`, and `product` are *not* defined here either: the generic
   `Foldable` versions in core (`elem : (Foldable t, Eq a) => …`,
   `sum`/`product : (Foldable t, Num a) => …`) dispatch over `impl Foldable
   Array` and fold through the same tight loop, so the array-specialised
   copies were pure redundancy.  Doctests pinning the dispatch:

   > elem 2 (fromList [1, 2, 3])
   True
   > sum (fromList [1, 2, 3, 4])
   10
   > product (fromList [1, 2, 3, 4])
   24 -}

{- `maximum`/`minimum` are *not* defined here: the generic `(Foldable t,
   Ord a) => t a -> Option a` versions in core dispatch over `impl Foldable
   Array`, so they already work on arrays.  Doctests pinning that:

   > maximum (fromList [3, 1, 2])
   Some 3
   > minimum (fromList [3, 1, 2])
   Some 1 -}

-- # Indexed iteration

-- `arrayGetUnsafe` is internal-only, and the bounds-checked `get` returns an
-- `Option` whose `None` arm a caller walking a known-good index range can
-- never hit, forcing an unreachable match at every call site.  These give
-- bounds-safe indexed access without either: the index is threaded by
-- construction, never taken from caller-supplied input.  Argument/callback
-- order follows `List.mapWithIndex` (index before element) and
-- `Foldable.fold` (accumulator, then element).

{- | A left fold whose step also receives each element's index.

   > foldWithIndex (acc i x => acc + i * x) 0 (fromList [10, 20, 30])
   80 -}
export
foldWithIndex : (b -> Int -> a -> <e> b) -> b -> Array a -> <e> b
foldWithIndex f z arr = foldWithIndexGo f arr 0 (arrayLength arr) z

-- > foldWithIndex (acc i x => (i, x) :: acc) [] (fromList ([] : List Int))
-- []

foldWithIndexGo : (b -> Int -> a -> <e> b) ->
  Array a ->
  Int ->
  Int ->
  b ->
  <e> b
foldWithIndexGo f arr i0 n acc0 = go i0 acc0
  where
    go i acc =
      if i >= n then acc else go (i + 1) (f acc i (arrayGetUnsafe i arr))

{- | Runs `f` on each index and element in order, for its effect.

   > let acc = Ref [] in let _ = eachWithIndex (i x => acc := (i, x) :: !acc) (fromList [7, 8, 9]) in !acc
   [(2, 9), (1, 8), (0, 7)] -}
export
eachWithIndex : (Int -> a -> <e> Unit) -> Array a -> <e> Unit
eachWithIndex f arr = eachWithIndexGo f arr 0 (arrayLength arr)

eachWithIndexGo : (Int -> a -> <e> Unit) -> Array a -> Int -> Int -> <e> Unit
eachWithIndexGo f arr i0 n = go i0
  where
    go i =
      if i >= n then
        ()
      else
        let _ = f i (arrayGetUnsafe i arr)
        go (i + 1)

{- | Like `map`, with `f` also receiving each element's index.

   > toList (mapWithIndex (i x => i * x) (fromList [1, 2, 3]))
   [0, 2, 6] -}
export
mapWithIndex : (Int -> a -> <e> b) -> Array a -> <e> Array b
mapWithIndex f arr =
  arrayMakeWith (arrayLength arr) (i => f i (arrayGetUnsafe i arr))

-- > toList (mapWithIndex (i x => i + x) (fromList ([] : List Int)))
-- []

{- | A new array of each element paired with its index, counting from `0`.

   > toList (indexed (fromList ["a", "b", "c"]))
   [(0, "a"), (1, "b"), (2, "c")] -}
export
indexed : Array a -> Array (Int, a)
indexed arr = mapWithIndex (i x => (i, x)) arr

-- ── Typeclass impls ─────────────────────────────────────────────────────

-- The `Mappable`, `Foldable`, `Semigroup` and `Monoid` impls for `Array`, like
-- `Eq`/`Debug`/`Index`, live in `stdlib/core.mdk` (the prelude), so
-- `length (toChars s)` and `map f arr` work without an `import array`.
-- `impl Eq (Array a)` lives in core for the same reason: `deriving (Eq)` over
-- an array field builds without an `import array`.

-- ── Properties (executed by `medaka test`) ──────────────────────────────

-- Ascending-order check for props below, over `Array`; `list.isSorted` takes a list.
isSortedArr : Ord a => Array a -> Bool
isSortedArr arr = isSortedArrGo arr 0 (arrayLength arr)

isSortedArrGo : Ord a => Array a -> Int -> Int -> Bool
isSortedArrGo arr i0 n = go i0
  where
    go i
      | i >= n - 1 = True
      | lte (arrayGetUnsafe i arr) (arrayGetUnsafe (i + 1) arr) = go (i + 1)
      | otherwise = False

prop "sortBy ascending and length-preserving" (xs : List Int) =
  let arr = fromList xs
  let sorted = sortBy compare arr
  isSortedArr sorted && length sorted == length arr

prop "sortBy idempotent" (xs : List Int) =
  let arr = fromList xs
  let sorted = sortBy compare arr
  eq sorted (sortBy compare sorted)

prop "sortBy stable: equal keys preserve original order" (xs : List Int) =
  let arr = fromList (map (x => (0, x)) xs)
  let sorted = sortBy ((k1, _) (k2, _) => compare k1 k2) arr
  eq (toList (map snd sorted)) xs

prop "makeWith length" (n : Int) =
  let n' = if n < 0 then 0 - n else n
  length (makeWith n' (i => i)) == n'

prop "makeWith element at index 0" (n : Int) =
  let n' = if n <= 0 then 1 else n
  arrayGetUnsafe 0 (makeWith n' (i => i * 3 + 7)) == 7

{- `foldWithIndex`/`eachWithIndex` are checked against an oracle built
   from primitives with no shared implementation with them: `range` (a
   separate index-generation path) paired with the existing array `zip` and
   `Foldable.fold`, not against a restatement of `foldWithIndex` itself. -}

prop "foldWithIndex matches fold over zip with range" (xs : List Int) =
  let arr = fromList xs
  let viaIndex = foldWithIndex (acc i x => (i, x) :: acc) [] arr
  let viaZip =
    fold (acc pair => pair :: acc) [] (zip (range 0 (length arr)) arr)
  eq viaIndex viaZip

prop "eachWithIndex visits every index once, in order, matching zip with range" (xs : List Int) =
  let arr = fromList xs
  let seen = Ref []
  eachWithIndex (i x => seen := (i, x) :: !seen) arr
  let viaZip =
    fold (acc pair => pair :: acc) [] (zip (range 0 (length arr)) arr)
  eq !seen viaZip

-- LAW: `mapWithIndex` is `map` that also sees the index.  Three clauses pin
-- it: it agrees with `map` on an index-ignoring callback, it hands the
-- callback exactly the indices 0..n-1 in order (this is what fixes the
-- `(i x)` argument order, not `(x i)`), and it agrees with its own family
-- sibling `foldWithIndex` on the same callback.
prop "mapWithIndex with an index-ignoring callback is map" (xs : List Int) =
  let arr = fromList xs
  eq (mapWithIndex (_ x => x + 1) arr) (map (+ 1) arr)

prop "mapWithIndex hands the callback 0..n-1 in order" (xs : List Int) =
  let arr = fromList xs
  eq (mapWithIndex (i _ => i) arr) (range 0 (length arr))

prop "mapWithIndex agrees with zipWith over range" (xs : List Int) =
  let arr = fromList xs
  eq
    (mapWithIndex (i x => i * 10 + x) arr)
    (zipWith (i x => i * 10 + x) (range 0 (length arr)) arr)

-- Pairs of (key, original index) must come out ordered by key, and by index
-- within each key: that is what stability means for a sort by key alone.
isStableKeyedArr : Array (Int, Int) -> Int -> Bool
isStableKeyedArr arr i
  | i >= arrayLength arr - 1 = True
  | otherwise =
    let a = arrayGetUnsafe i arr
    let b = arrayGetUnsafe (i + 1) arr
    if fst a < fst b || fst a == fst b && snd a < snd b then
      isStableKeyedArr arr (i + 1)
    else
      False

prop "sortBy is stable on keys with many duplicates" (xs : List Int) =
  let tagged = zip (map (x => x % 3) (fromList xs)) (range 0 (length xs))
  isStableKeyedArr (sortBy ((k1, _) (k2, _) => compare k1 k2) tagged) 0

prop "sort of already-sorted, reversed, and duplicate-heavy input" (xs : List Int) =
  let arr = fromList xs
  let sorted = sort arr
  let dups = map (x => x % 4) arr
  eq (sort sorted) sorted
    && eq (sort (reverse arr)) sorted
    && isSortedArr (sort dups)
    && length (sort dups) == length arr

prop "sortOn agrees with sortBy on the same key" (xs : List Int) =
  let arr = fromList xs
  eq (sortOn (x => x % 5) arr) (sortBy (a b => compare (a % 5) (b % 5)) arr)

prop "filter agrees with List filter" (xs : List Int) =
  let arr = fromList xs
  eq (toList (filter (x => x % 3 == 0) arr)) (filter (x => x % 3 == 0) xs)

prop "filterMap agrees with List filterMap" (xs : List Int) =
  let arr = fromList xs
  let f = x => if x % 3 == 0 then Some (x * 2) else None
  eq (toList (filterMap f arr)) (filterMap f xs)

prop "take, drop and sliceClamped agree with an index filter" (xs : List Int) (lo : Int) (hi : Int) =
  let arr = fromList xs
  let pairs = toList (zip (range 0 (length arr)) arr)
  let inRange = p => fst p >= lo && fst p < hi
  eq (toList (sliceClamped lo hi arr)) (map snd (filter inRange pairs))
    && eq (toList (take lo arr)) (map snd (filter (p => fst p < lo) pairs))
    && eq (toList (drop lo arr)) (map snd (filter (p => fst p >= lo) pairs))

-- LAW: `partitionPoint (< x)` and `partitionPoint (<= x)` on a sorted array
-- are the lower and upper bound of `x`: everything before the index passes
-- the predicate and everything from it on fails.
prop "partitionPoint (< x) is the lower bound on a sorted array" (xs : List Int) (x : Int) =
  let sorted = sort (fromList xs)
  let i = partitionPoint (< x) sorted
  all (< x) (take i sorted) && all (>= x) (drop i sorted)

prop "partitionPoint (<= x) is the upper bound on a sorted array" (xs : List Int) (x : Int) =
  let sorted = sort (fromList xs)
  let i = partitionPoint (<= x) sorted
  all (<= x) (take i sorted) && all (> x) (drop i sorted)

prop "partitionPoint stays within 0 and length for a predicate that does not partition" (xs : List Int) =
  let arr = fromList xs
  let inRange = i => i >= 0 && i <= length arr
  inRange (partitionPoint (x => x % 3 == 0) arr)
    && inRange (partitionPoint isOdd arr)
    && inRange (partitionPoint (< 0) (reverse (sort arr)))

prop "partitionPoint on empty, one-element, all-true and all-false arrays" (x : Int) (xs : List Int) =
  let arr = fromList xs
  partitionPoint (_ => False) (fromList ([] : List Int)) == 0
    && partitionPoint (_ => True) (fromList ([] : List Int)) == 0
    && partitionPoint (_ => True) (singleton x) == 1
    && partitionPoint (_ => False) (singleton x) == 0
    && partitionPoint (_ => True) arr == length arr
    && partitionPoint (_ => False) arr == 0

-- Largest `k` with `2 ^ k <= n`, for `n >= 1`.
log2Floor : Int -> Int
log2Floor n = go 0 n
  where
    go k m = if m <= 1 then k else go (k + 1) (m / 2)

-- Calls to a counting predicate are tallied in `calls`.
countingLt : Ref Int -> Int -> Int -> Bool
countingLt calls x y =
  calls := !calls + 1
  y < x

prop "partitionPoint calls the predicate at most floor(log2 n) + 2 times" (xs : List Int) (x : Int) =
  let sorted = sort (fromList xs)
  let calls = Ref 0
  let _ = partitionPoint (countingLt calls x) sorted
  !calls <= log2Floor (max 1 (length sorted)) + 2

-- At the size where a list walk would pass the interpreter's frame cap: the
-- search is logarithmic and the array comes from `range` without a list.
prop "partitionPoint over 100000 elements finds the bound in at most 18 calls" =
  let big = 100000
  let half = big / 2
  let callBound = 18
  let calls = Ref 0
  let i = partitionPoint (countingLt calls half) (range 0 big)
  i == half && !calls <= callBound
# DESUGAR
(DUse false (UseGroup ("core") ((mem "Ordering" true) (mem "Ord" false) (mem "Filterable" false) (mem "Option" false))))
(DTypeSig true "singleton" (TyFun (TyVar "a") (TyApp (TyCon "Array") (TyVar "a"))))
(DFunDef false "singleton" ((PVar "x")) (EArrayLit (EVar "x")))
(DTypeSig true "make" (TyFun (TyCon "Int") (TyFun (TyVar "a") (TyApp (TyCon "Array") (TyVar "a")))))
(DFunDef false "make" ((PVar "n") (PVar "x")) (EApp (EApp (EVar "arrayMake") (EVar "n")) (EVar "x")))
(DTypeSig true "makeWith" (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyVar "a"))) (TyEffect () (Some "e") (TyApp (TyCon "Array") (TyVar "a"))))))
(DFunDef false "makeWith" ((PVar "n") (PVar "f")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EArrayLit) (EApp (EApp (EVar "arrayMakeWith") (EVar "n")) (EVar "f"))))
(DTypeSig true "fromList" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "Array") (TyVar "a"))))
(DFunDef false "fromList" ((PVar "xs")) (EApp (EVar "arrayFromList") (EVar "xs")))
(DTypeSig true "range" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Array") (TyCon "Int")))))
(DFunDef false "range" ((PVar "lo") (PVar "hi")) (EApp (EApp (EVar "arrayMakeWith") (EIf (EBinOp ">" (EVar "hi") (EVar "lo")) (EBinOp "-" (EVar "hi") (EVar "lo")) (ELit (LInt 0)))) (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "lo") (EVar "$sec$s")))))
(DTypeSig true "copy" (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyApp (TyCon "Array") (TyVar "a"))))
(DFunDef false "copy" ((PVar "arr")) (EApp (EVar "arrayCopy") (EVar "arr")))
(DTypeSig true "get" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a")))))
(DFunDef false "get" ((PVar "i") (PVar "arr")) (EIf (EBinOp "||" (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr")))) (EVar "None") (EApp (EVar "Some") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")))))
(DTypeSig true "first" (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a"))))
(DFunDef false "first" ((PVar "arr")) (EApp (EApp (EVar "get") (ELit (LInt 0))) (EVar "arr")))
(DTypeSig true "last" (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a"))))
(DFunDef false "last" ((PVar "arr")) (EApp (EApp (EVar "get") (EBinOp "-" (EApp (EVar "arrayLength") (EVar "arr")) (ELit (LInt 1)))) (EVar "arr")))
(DTypeSig true "reverse" (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyApp (TyCon "Array") (TyVar "a"))))
(DFunDef false "reverse" ((PVar "arr")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "arr"))) (DoExpr (EApp (EApp (EVar "arrayMakeWith") (EVar "n")) (ELam ((PVar "i")) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EBinOp "-" (EVar "n") (ELit (LInt 1))) (EVar "i"))) (EVar "arr")))))))
(DTypeSig true "sliceClamped" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyApp (TyCon "Array") (TyVar "a"))))))
(DFunDef false "sliceClamped" ((PVar "lo") (PVar "hi") (PVar "arr")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "arr"))) (DoLet false false (PVar "lo'") (EIf (EBinOp "<" (EVar "lo") (ELit (LInt 0))) (ELit (LInt 0)) (EApp (EApp (EVar "min") (EVar "lo")) (EVar "n")))) (DoLet false false (PVar "hi'") (EIf (EBinOp "<" (EVar "hi") (EVar "lo'")) (EVar "lo'") (EApp (EApp (EVar "min") (EVar "hi")) (EVar "n")))) (DoLet false false (PVar "m") (EBinOp "-" (EVar "hi'") (EVar "lo'"))) (DoExpr (EIf (EBinOp "<=" (EVar "m") (ELit (LInt 0))) (EArrayLit) (EBlock (DoLet false false (PVar "out") (EApp (EApp (EVar "arrayMake") (EVar "m")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "lo'")) (EVar "arr")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "arrayBlit") (EVar "arr")) (EVar "lo'")) (EVar "out")) (ELit (LInt 0))) (EVar "m"))) (DoExpr (EVar "out")))))))
(DTypeSig true "take" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyApp (TyCon "Array") (TyVar "a")))))
(DFunDef false "take" ((PVar "n") (PVar "arr")) (EApp (EApp (EApp (EVar "sliceClamped") (ELit (LInt 0))) (EVar "n")) (EVar "arr")))
(DTypeSig true "drop" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyApp (TyCon "Array") (TyVar "a")))))
(DFunDef false "drop" ((PVar "n") (PVar "arr")) (EApp (EApp (EApp (EVar "sliceClamped") (EVar "n")) (EApp (EVar "arrayLength") (EVar "arr"))) (EVar "arr")))
(DTypeSig true "splitAt" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyTuple (TyApp (TyCon "Array") (TyVar "a")) (TyApp (TyCon "Array") (TyVar "a"))))))
(DFunDef false "splitAt" ((PVar "n") (PVar "arr")) (ETuple (EApp (EApp (EVar "take") (EVar "n")) (EVar "arr")) (EApp (EApp (EVar "drop") (EVar "n")) (EVar "arr"))))
(DTypeSig true "takeWhile" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "Array") (TyVar "a"))))))
(DFunDef false "takeWhile" ((PVar "p") (PVar "arr")) (EMatch (EApp (EApp (EVar "findIndex") (ELam ((PVar "x")) (EApp (EVar "not") (EApp (EVar "p") (EVar "x"))))) (EVar "arr")) (arm (PCon "Some" (PVar "i")) () (EApp (EApp (EVar "take") (EVar "i")) (EVar "arr"))) (arm (PCon "None") () (EApp (EVar "copy") (EVar "arr")))))
(DTypeSig true "dropWhile" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "Array") (TyVar "a"))))))
(DFunDef false "dropWhile" ((PVar "p") (PVar "arr")) (EMatch (EApp (EApp (EVar "findIndex") (ELam ((PVar "x")) (EApp (EVar "not") (EApp (EVar "p") (EVar "x"))))) (EVar "arr")) (arm (PCon "Some" (PVar "i")) () (EApp (EApp (EVar "drop") (EVar "i")) (EVar "arr"))) (arm (PCon "None") () (EArrayLit))))
(DTypeSig true "chunks" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyApp (TyCon "Array") (TyApp (TyCon "Array") (TyVar "a"))))))
(DFunDef false "chunks" ((PVar "n") (PVar "arr")) (EBlock (DoLet false false (PVar "len") (EApp (EVar "arrayLength") (EVar "arr"))) (DoExpr (EIf (EBinOp "||" (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EBinOp "==" (EVar "len") (ELit (LInt 0)))) (EArrayLit) (EBlock (DoLet false false (PVar "count") (EBinOp "+" (EBinOp "/" (EVar "len") (EVar "n")) (EIf (EBinOp "==" (EBinOp "%" (EVar "len") (EVar "n")) (ELit (LInt 0))) (ELit (LInt 0)) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "arrayMakeWith") (EVar "count")) (ELam ((PVar "i")) (EApp (EApp (EApp (EVar "sliceClamped") (EBinOp "*" (EVar "i") (EVar "n"))) (EBinOp "+" (EBinOp "*" (EVar "i") (EVar "n")) (EVar "n"))) (EVar "arr"))))))))))
(DTypeSig true "partition" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyEffect () (Some "e") (TyTuple (TyApp (TyCon "Array") (TyVar "a")) (TyApp (TyCon "Array") (TyVar "a")))))))
(DFunDef false "partition" ((PVar "p") (PVar "arr")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "arr"))) (DoExpr (EIf (EBinOp "==" (EVar "n") (ELit (LInt 0))) (ETuple (EArrayLit) (EArrayLit)) (EBlock (DoLet false false (PVar "yes") (EApp (EApp (EVar "arrayMake") (EVar "n")) (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "arr")))) (DoLet false false (PVar "no") (EApp (EApp (EVar "arrayMake") (EVar "n")) (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "arr")))) (DoLet false false (PVar "k") (EApp (EApp (EApp (EApp (EApp (EVar "partitionGo") (EVar "p")) (EVar "arr")) (EVar "yes")) (EVar "no")) (EVar "n"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "filterFinish") (EVar "yes")) (EVar "k")) (EVar "n")) (EApp (EApp (EApp (EVar "filterFinish") (EVar "no")) (EBinOp "-" (EVar "n") (EVar "k"))) (EVar "n")))))))))
(DTypeSig false "partitionGo" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyCon "Int"))))))))
(DFunDef false "partitionGo" ((PVar "p") (PVar "arr") (PVar "yes") (PVar "no") (PVar "n")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "k")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "k") (EBlock (DoLet false false (PVar "x") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (DoExpr (EIf (EApp (EVar "p") (EVar "x")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "k")) (EVar "x")) (EVar "yes"))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "k") (ELit (LInt 1)))))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EBinOp "-" (EVar "i") (EVar "k"))) (EVar "x")) (EVar "no"))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "k"))))))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (ELit (LInt 0)))))
(DTypeSig true "concat" (TyFun (TyApp (TyCon "Array") (TyApp (TyCon "Array") (TyVar "a"))) (TyApp (TyCon "Array") (TyVar "a"))))
(DFunDef false "concat" ((PVar "arrs")) (EBlock (DoLet false false (PVar "outer") (EApp (EVar "arrayLength") (EVar "arrs"))) (DoLet false false (PVar "total") (EApp (EApp (EApp (EApp (EVar "concatTotal") (EVar "arrs")) (ELit (LInt 0))) (ELit (LInt 0))) (EVar "outer"))) (DoExpr (EIf (EBinOp "<=" (EVar "total") (ELit (LInt 0))) (EArrayLit) (EBlock (DoLet false false (PVar "out") (EApp (EApp (EVar "arrayMake") (EVar "total")) (EApp (EApp (EApp (EVar "concatLookup") (EVar "arrs")) (ELit (LInt 0))) (ELit (LInt 0))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "concatBlitAll") (EVar "arrs")) (EVar "out")) (ELit (LInt 0))) (ELit (LInt 0))) (EVar "outer"))))))))
(DTypeSig false "concatBlitAll" (TyFun (TyApp (TyCon "Array") (TyApp (TyCon "Array") (TyVar "a"))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Array") (TyVar "a"))))))))
(DFunDef false "concatBlitAll" ((PVar "arrs") (PVar "out") (PVar "k0") (PVar "dstOff0") (PVar "outer")) (ELetGroup ((lgb "go" (clause ((PVar "k") (PVar "dstOff")) (EIf (EBinOp ">=" (EVar "k") (EVar "outer")) (EVar "out") (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "k")) (EVar "arrs"))) (DoLet false false (PVar "len") (EApp (EVar "arrayLength") (EVar "inner"))) (DoExpr (EIf (EBinOp "<=" (EVar "len") (ELit (LInt 0))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EVar "dstOff")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "arrayBlit") (EVar "inner")) (ELit (LInt 0))) (EVar "out")) (EVar "dstOff")) (EVar "len"))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EBinOp "+" (EVar "dstOff") (EVar "len")))))))))))) (EApp (EApp (EVar "go") (EVar "k0")) (EVar "dstOff0"))))
(DTypeSig false "concatTotal" (TyFun (TyApp (TyCon "Array") (TyApp (TyCon "Array") (TyVar "a"))) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "concatTotal" ((PVar "arrs") (PVar "i0") (PVar "acc0") (PVar "outer")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EVar "outer")) (EVar "acc") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "acc") (EApp (EVar "arrayLength") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arrs"))))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "acc0"))))
(DTypeSig false "concatLookup" (TyFun (TyApp (TyCon "Array") (TyApp (TyCon "Array") (TyVar "a"))) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyVar "a")))))
(DFunDef false "concatLookup" ((PVar "arrs") (PVar "target") (PVar "k")) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "k")) (EVar "arrs"))) (DoLet false false (PVar "len") (EApp (EVar "arrayLength") (EVar "inner"))) (DoExpr (EIf (EBinOp "<" (EVar "target") (EVar "len")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "target")) (EVar "inner")) (EApp (EApp (EApp (EVar "concatLookup") (EVar "arrs")) (EBinOp "-" (EVar "target") (EVar "len"))) (EBinOp "+" (EVar "k") (ELit (LInt 1))))))))
(DTypeSig true "zip" (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyApp (TyCon "Array") (TyVar "b")) (TyApp (TyCon "Array") (TyTuple (TyVar "a") (TyVar "b"))))))
(DFunDef false "zip" ((PVar "a") (PVar "b")) (EBlock (DoLet false false (PVar "n") (EApp (EApp (EVar "min") (EApp (EVar "arrayLength") (EVar "a"))) (EApp (EVar "arrayLength") (EVar "b")))) (DoExpr (EApp (EApp (EVar "arrayMakeWith") (EVar "n")) (ELam ((PVar "i")) (ETuple (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "a")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "b"))))))))
(DTypeSig true "zipWith" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "b") (TyEffect () (Some "e") (TyVar "c")))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyApp (TyCon "Array") (TyVar "b")) (TyEffect () (Some "e") (TyApp (TyCon "Array") (TyVar "c")))))))
(DFunDef false "zipWith" ((PVar "f") (PVar "a") (PVar "b")) (EBlock (DoLet false false (PVar "n") (EApp (EApp (EVar "min") (EApp (EVar "arrayLength") (EVar "a"))) (EApp (EVar "arrayLength") (EVar "b")))) (DoExpr (EApp (EApp (EVar "arrayMakeWith") (EVar "n")) (ELam ((PVar "i")) (EApp (EApp (EVar "f") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "a"))) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "b"))))))))
(DTypeSig true "unzip" (TyFun (TyApp (TyCon "Array") (TyTuple (TyVar "a") (TyVar "b"))) (TyTuple (TyApp (TyCon "Array") (TyVar "a")) (TyApp (TyCon "Array") (TyVar "b")))))
(DFunDef false "unzip" ((PVar "arr")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "arr"))) (DoExpr (ETuple (EApp (EApp (EVar "arrayMakeWith") (EVar "n")) (ELam ((PVar "i")) (EApp (EVar "fst") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))))) (EApp (EApp (EVar "arrayMakeWith") (EVar "n")) (ELam ((PVar "i")) (EApp (EVar "snd") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")))))))))
(DImpl true "Filterable" ((TyCon "Array")) () ((im "filter" ((PVar "p") (PVar "arr")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "arr"))) (DoExpr (EIf (EBinOp "==" (EVar "n") (ELit (LInt 0))) (EArrayLit) (EBlock (DoLet false false (PVar "buf") (EApp (EApp (EVar "arrayMake") (EVar "n")) (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "arr")))) (DoExpr (EApp (EApp (EApp (EVar "filterFinish") (EVar "buf")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "filterGo") (EVar "p")) (EVar "arr")) (EVar "buf")) (ELit (LInt 0))) (ELit (LInt 0))) (EVar "n"))) (EVar "n")))))))) (im "filterMap" ((PVar "f") (PVar "arr")) (EApp (EApp (EApp (EApp (EVar "filterMapFrom") (EVar "f")) (EVar "arr")) (ELit (LInt 0))) (EApp (EVar "arrayLength") (EVar "arr"))))))
(DTypeSig false "filterGo" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyCon "Int")))))))))
(DFunDef false "filterGo" ((PVar "p") (PVar "arr") (PVar "buf") (PVar "i0") (PVar "k0") (PVar "n")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "k")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "k") (EBlock (DoLet false false (PVar "x") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (DoExpr (EIf (EApp (EVar "p") (EVar "x")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "k")) (EVar "x")) (EVar "buf"))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "k") (ELit (LInt 1)))))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "k"))))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "k0"))))
(DTypeSig false "filterFinish" (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Array") (TyVar "a"))))))
(DFunDef false "filterFinish" ((PVar "buf") (PVar "k") (PVar "n")) (EIf (EBinOp "<=" (EVar "k") (ELit (LInt 0))) (EArrayLit) (EIf (EBinOp "==" (EVar "k") (EVar "n")) (EVar "buf") (EBlock (DoLet false false (PVar "out") (EApp (EApp (EVar "arrayMake") (EVar "k")) (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "buf")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "arrayBlit") (EVar "buf")) (ELit (LInt 0))) (EVar "out")) (ELit (LInt 0))) (EVar "k"))) (DoExpr (EVar "out"))))))
(DTypeSig false "filterMapFrom" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyVar "b")))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyApp (TyCon "Array") (TyVar "b"))))))))
(DFunDef false "filterMapFrom" ((PVar "f") (PVar "arr") (PVar "i0") (PVar "n")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EArrayLit) (EMatch (EApp (EVar "f") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (arm (PCon "None") () (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (arm (PCon "Some" (PVar "y")) () (EBlock (DoLet false false (PVar "buf") (EApp (EApp (EVar "arrayMake") (EVar "n")) (EVar "y"))) (DoExpr (EApp (EApp (EApp (EVar "filterFinish") (EVar "buf")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "filterMapGo") (EVar "f")) (EVar "arr")) (EVar "buf")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "n")) (ELit (LInt 1)))) (EVar "n")))))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "filterMapGo" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyVar "b")))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyApp (TyCon "Array") (TyVar "b")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyCon "Int")))))))))
(DFunDef false "filterMapGo" ((PVar "f") (PVar "arr") (PVar "buf") (PVar "i0") (PVar "n") (PVar "k0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "k")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "k") (EMatch (EApp (EVar "f") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (arm (PCon "Some" (PVar "y")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "k")) (EVar "y")) (EVar "buf"))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "k") (ELit (LInt 1))))))) (arm (PCon "None") () (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "k")))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "k0"))))
(DTypeSig true "setInPlace" (TyFun (TyCon "Int") (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyCon "Unit")))))
(DFunDef false "setInPlace" ((PVar "i") (PVar "x") (PVar "arr")) (EIf (EBinOp "||" (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr")))) (EApp (EVar "indexErrorAt") (EVar "i")) (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "i")) (EVar "x")) (EVar "arr"))))
(DTypeSig true "swapInPlace" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyCon "Unit")))))
(DFunDef false "swapInPlace" ((PVar "i") (PVar "j") (PVar "arr")) (EIf (EBinOp "||" (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr")))) (EApp (EVar "indexErrorAt") (EVar "i")) (EIf (EBinOp "||" (EBinOp "<" (EVar "j") (ELit (LInt 0))) (EBinOp ">=" (EVar "j") (EApp (EVar "arrayLength") (EVar "arr")))) (EApp (EVar "indexErrorAt") (EVar "j")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "xi") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "i")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "j")) (EVar "arr"))) (EVar "arr"))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "j")) (EVar "xi")) (EVar "arr")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "fillInPlace" (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyCon "Unit"))))
(DFunDef false "fillInPlace" ((PVar "x") (PVar "arr")) (EApp (EApp (EVar "arrayFill") (EVar "x")) (EVar "arr")))
(DTypeSig true "reverseInPlace" (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyCon "Unit")))
(DFunDef false "reverseInPlace" ((PVar "arr")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "j")) (EIf (EBinOp ">=" (EVar "i") (EVar "j")) (ELit LUnit) (EBlock (DoExpr (EApp (EApp (EApp (EVar "swapInPlace") (EVar "i")) (EVar "j")) (EVar "arr"))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "j") (ELit (LInt 1)))))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EBinOp "-" (EApp (EVar "arrayLength") (EVar "arr")) (ELit (LInt 1))))))
(DTypeSig true "mapInPlace" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "a"))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyEffect () (Some "e") (TyCon "Unit")))))
(DFunDef false "mapInPlace" ((PVar "f") (PVar "arr")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "n")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (ELit LUnit) (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "i")) (EApp (EVar "f") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")))) (EVar "arr"))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "n")))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EApp (EVar "arrayLength") (EVar "arr")))))
(DTypeSig true "adjustInPlace" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "a"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyEffect () (Some "e") (TyCon "Unit"))))))
(DFunDef false "adjustInPlace" ((PVar "f") (PVar "i") (PVar "arr")) (EIf (EBinOp "||" (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr")))) (EApp (EVar "indexErrorAt") (EVar "i")) (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "i")) (EApp (EVar "f") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")))) (EVar "arr"))))
(DTypeSig true "blitInPlace" (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit")))))))
(DFunDef false "blitInPlace" ((PVar "src") (PVar "srcOff") (PVar "dst") (PVar "dstOff") (PVar "len")) (EIf (EBinOp "<" (EVar "len") (ELit (LInt 0))) (EApp (EVar "panic") (ELit (LString "Array.blitInPlace: negative length"))) (EIf (EBinOp "<" (EVar "srcOff") (ELit (LInt 0))) (EApp (EVar "panic") (ELit (LString "Array.blitInPlace: negative srcOff"))) (EIf (EBinOp "<" (EVar "dstOff") (ELit (LInt 0))) (EApp (EVar "panic") (ELit (LString "Array.blitInPlace: negative dstOff"))) (EIf (EBinOp ">" (EVar "len") (EBinOp "-" (EApp (EVar "arrayLength") (EVar "src")) (EVar "srcOff"))) (EApp (EVar "panic") (ELit (LString "Array.blitInPlace: source out of bounds"))) (EIf (EBinOp ">" (EVar "len") (EBinOp "-" (EApp (EVar "arrayLength") (EVar "dst")) (EVar "dstOff"))) (EApp (EVar "panic") (ELit (LString "Array.blitInPlace: destination out of bounds"))) (EApp (EApp (EApp (EApp (EApp (EVar "arrayBlit") (EVar "src")) (EVar "srcOff")) (EVar "dst")) (EVar "dstOff")) (EVar "len"))))))))
(DTypeSig true "sortInPlaceBy" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Ordering")))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyEffect () (Some "e") (TyCon "Unit")))))
(DFunDef false "sortInPlaceBy" ((PVar "cmp") (PVar "arr")) (EBlock (DoLet false false (PVar "sorted") (EApp (EApp (EVar "sortBy") (EVar "cmp")) (EVar "arr"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "arrayBlit") (EVar "sorted")) (ELit (LInt 0))) (EVar "arr")) (ELit (LInt 0))) (EApp (EVar "arrayLength") (EVar "arr"))))))
(DTypeSig true "sortInPlace" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyCon "Unit"))))
(DFunDef false "sortInPlace" ((PVar "arr")) (EApp (EApp (EVar "sortInPlaceBy") (EVar "compare")) (EVar "arr")))
(DTypeSig true "sortBy" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Ordering")))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "Array") (TyVar "a"))))))
(DFunDef false "sortBy" ((PVar "cmp") (PVar "arr")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "arr"))) (DoExpr (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 1))) (EApp (EVar "arrayCopy") (EVar "arr")) (EBlock (DoLet false false (PVar "src") (EApp (EVar "arrayCopy") (EVar "arr"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "sortRuns") (EVar "cmp")) (EVar "src")) (EVar "n")) (ELit (LInt 8))) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "mergePasses") (EVar "cmp")) (EVar "src")) (EApp (EApp (EVar "arrayMake") (EVar "n")) (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "arr")))) (EVar "n")) (ELit (LInt 8)))))))))
(DTypeSig true "sort" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyApp (TyCon "Array") (TyVar "a")))))
(DFunDef false "sort" ((PVar "arr")) (EApp (EApp (EVar "sortBy") (EVar "compare")) (EVar "arr")))
(DTypeSig true "sortOn" (TyConstrained ((cstr "Ord" (TyVar "b"))) (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "b"))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "Array") (TyVar "a")))))))
(DFunDef false "sortOn" ((PVar "key") (PVar "arr")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "arr"))) (DoLet false false (PVar "keys") (EApp (EApp (EVar "arrayMakeWith") (EVar "n")) (ELam ((PVar "i")) (EApp (EVar "key") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")))))) (DoLet false false (PVar "order") (EApp (EApp (EVar "sortBy") (ELam ((PVar "i") (PVar "j")) (EApp (EApp (EVar "compare") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "keys"))) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "j")) (EVar "keys"))))) (EApp (EApp (EVar "arrayMakeWith") (EVar "n")) (ELam ((PVar "i")) (EVar "i"))))) (DoExpr (EApp (EApp (EVar "arrayMakeWith") (EVar "n")) (ELam ((PVar "i")) (EApp (EApp (EVar "arrayGetUnsafe") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "order"))) (EVar "arr")))))))
(DTypeSig false "sortRuns" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Ordering")))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyCon "Unit"))))))))
(DFunDef false "sortRuns" ((PVar "cmp") (PVar "a") (PVar "n") (PVar "w") (PVar "lo0")) (ELetGroup ((lgb "go" (clause ((PVar "lo")) (EIf (EBinOp ">=" (EVar "lo") (EVar "n")) (ELit LUnit) (EBlock (DoLet false false (PVar "hi") (EApp (EApp (EVar "min") (EBinOp "+" (EVar "lo") (EVar "w"))) (EVar "n"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "insertionRun") (EVar "cmp")) (EVar "a")) (EVar "lo")) (EVar "hi")) (EBinOp "+" (EVar "lo") (ELit (LInt 1))))) (DoExpr (EApp (EVar "go") (EVar "hi")))))))) (EApp (EVar "go") (EVar "lo0"))))
(DTypeSig false "insertionRun" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Ordering")))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyCon "Unit"))))))))
(DFunDef false "insertionRun" ((PVar "cmp") (PVar "a") (PVar "lo") (PVar "hi") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "hi")) (ELit LUnit) (EBlock (DoLet false false (PVar "x") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "a"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "insertionShift") (EVar "cmp")) (EVar "a")) (EVar "lo")) (EVar "i")) (EVar "x"))) (DoExpr (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "insertionShift" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Ordering")))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Unit"))))))))
(DFunDef false "insertionShift" ((PVar "cmp") (PVar "a") (PVar "lo") (PVar "j0") (PVar "x")) (ELetGroup ((lgb "go" (clause ((PVar "j")) (EIf (EBinOp "<=" (EVar "j") (EVar "lo")) (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "j")) (EVar "x")) (EVar "a")) (EIf (EApp (EApp (EApp (EVar "isNotGt") (EVar "cmp")) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "j") (ELit (LInt 1)))) (EVar "a"))) (EVar "x")) (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "j")) (EVar "x")) (EVar "a")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "j")) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "j") (ELit (LInt 1)))) (EVar "a"))) (EVar "a"))) (DoExpr (EApp (EVar "go") (EBinOp "-" (EVar "j") (ELit (LInt 1))))))))))) (EApp (EVar "go") (EVar "j0"))))
(DTypeSig false "mergePasses" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Ordering")))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyApp (TyCon "Array") (TyVar "a")))))))))
(DFunDef false "mergePasses" ((PVar "cmp") (PVar "src0") (PVar "dst0") (PVar "n") (PVar "width0")) (ELetGroup ((lgb "go" (clause ((PVar "src") (PVar "dst") (PVar "width")) (EIf (EBinOp ">=" (EVar "width") (EVar "n")) (EVar "src") (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "mergeRuns") (EVar "cmp")) (EVar "src")) (EVar "dst")) (EVar "n")) (EVar "width")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EApp (EVar "go") (EVar "dst")) (EVar "src")) (EBinOp "*" (EVar "width") (ELit (LInt 2)))))))))) (EApp (EApp (EApp (EVar "go") (EVar "src0")) (EVar "dst0")) (EVar "width0"))))
(DTypeSig false "mergeRuns" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Ordering")))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyCon "Unit")))))))))
(DFunDef false "mergeRuns" ((PVar "cmp") (PVar "src") (PVar "dst") (PVar "n") (PVar "width") (PVar "lo0")) (ELetGroup ((lgb "go" (clause ((PVar "lo")) (EIf (EBinOp ">=" (EVar "lo") (EVar "n")) (ELit LUnit) (EBlock (DoLet false false (PVar "mid") (EApp (EApp (EVar "min") (EBinOp "+" (EVar "lo") (EVar "width"))) (EVar "n"))) (DoLet false false (PVar "hi") (EApp (EApp (EVar "min") (EBinOp "+" (EBinOp "+" (EVar "lo") (EVar "width")) (EVar "width"))) (EVar "n"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "mergePair") (EVar "cmp")) (EVar "src")) (EVar "dst")) (EVar "lo")) (EVar "mid")) (EVar "hi"))) (DoExpr (EApp (EVar "go") (EVar "hi")))))))) (EApp (EVar "go") (EVar "lo0"))))
(DTypeSig false "mergePair" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Ordering")))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyCon "Unit")))))))))
(DFunDef false "mergePair" ((PVar "cmp") (PVar "src") (PVar "dst") (PVar "lo") (PVar "mid") (PVar "hi")) (EIf (EBinOp "||" (EBinOp ">=" (EVar "mid") (EVar "hi")) (EApp (EApp (EApp (EVar "isNotGt") (EVar "cmp")) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "mid") (ELit (LInt 1)))) (EVar "src"))) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "mid")) (EVar "src")))) (EApp (EApp (EApp (EApp (EApp (EVar "arrayBlit") (EVar "src")) (EVar "lo")) (EVar "dst")) (EVar "lo")) (EBinOp "-" (EVar "hi") (EVar "lo"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "mergeRun") (EVar "cmp")) (EVar "src")) (EVar "dst")) (EVar "lo")) (EVar "mid")) (EVar "mid")) (EVar "hi")) (EVar "lo"))))
(DTypeSig false "isNotGt" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Ordering")))) (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool"))))))
(DFunDef false "isNotGt" ((PVar "cmp") (PVar "x") (PVar "y")) (EMatch (EApp (EApp (EVar "cmp") (EVar "x")) (EVar "y")) (arm (PCon "Gt") () (EVar "False")) (arm PWild () (EVar "True"))))
(DTypeSig false "mergeRun" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Ordering")))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyCon "Unit")))))))))))
(DFunDef false "mergeRun" ((PVar "cmp") (PVar "src") (PVar "dst") (PVar "i") (PVar "iEnd") (PVar "j") (PVar "jEnd") (PVar "k")) (EIf (EBinOp ">=" (EVar "i") (EVar "iEnd")) (EApp (EApp (EApp (EApp (EApp (EVar "copyRun") (EVar "src")) (EVar "dst")) (EVar "j")) (EVar "jEnd")) (EVar "k")) (EIf (EBinOp ">=" (EVar "j") (EVar "jEnd")) (EApp (EApp (EApp (EApp (EApp (EVar "copyRun") (EVar "src")) (EVar "dst")) (EVar "i")) (EVar "iEnd")) (EVar "k")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "mergeStep") (EVar "cmp")) (EVar "src")) (EVar "dst")) (EVar "i")) (EVar "iEnd")) (EVar "j")) (EVar "jEnd")) (EVar "k")))))
(DTypeSig false "mergeStep" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Ordering")))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyCon "Unit")))))))))))
(DFunDef false "mergeStep" ((PVar "cmp") (PVar "src") (PVar "dst") (PVar "i") (PVar "iEnd") (PVar "j") (PVar "jEnd") (PVar "k")) (EMatch (EApp (EApp (EVar "cmp") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "src"))) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "j")) (EVar "src"))) (arm (PCon "Gt") () (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "k")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "j")) (EVar "src"))) (EVar "dst"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "mergeRun") (EVar "cmp")) (EVar "src")) (EVar "dst")) (EVar "i")) (EVar "iEnd")) (EBinOp "+" (EVar "j") (ELit (LInt 1)))) (EVar "jEnd")) (EBinOp "+" (EVar "k") (ELit (LInt 1))))))) (arm PWild () (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "k")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "src"))) (EVar "dst"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "mergeRun") (EVar "cmp")) (EVar "src")) (EVar "dst")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "iEnd")) (EVar "j")) (EVar "jEnd")) (EBinOp "+" (EVar "k") (ELit (LInt 1)))))))))
(DTypeSig false "copyRun" (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit")))))))
(DFunDef false "copyRun" ((PVar "src") (PVar "dst") (PVar "i0") (PVar "iEnd") (PVar "k0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "k")) (EIf (EBinOp ">=" (EVar "i") (EVar "iEnd")) (ELit LUnit) (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "k")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "src"))) (EVar "dst"))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "k") (ELit (LInt 1)))))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "k0"))))
(DTypeSig true "find" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyVar "a"))))))
(DFunDef false "find" ((PVar "pred") (PVar "arr")) (EApp (EApp (EApp (EApp (EVar "findGo") (EVar "pred")) (EVar "arr")) (ELit (LInt 0))) (EApp (EVar "arrayLength") (EVar "arr"))))
(DTypeSig false "findGo" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyVar "a"))))))))
(DFunDef false "findGo" ((PVar "pred") (PVar "arr") (PVar "i0") (PVar "n")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "None") (EIf (EApp (EVar "pred") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (EApp (EVar "Some") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig true "findIndex" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "findIndex" ((PVar "pred") (PVar "arr")) (EApp (EApp (EApp (EApp (EVar "findIndexGo") (EVar "pred")) (EVar "arr")) (ELit (LInt 0))) (EApp (EVar "arrayLength") (EVar "arr"))))
(DTypeSig false "findIndexGo" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyCon "Int"))))))))
(DFunDef false "findIndexGo" ((PVar "pred") (PVar "arr") (PVar "i0") (PVar "n")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "None") (EIf (EApp (EVar "pred") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (EApp (EVar "Some") (EVar "i")) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig true "elemIndex" (TyConstrained ((cstr "Eq" (TyVar "a"))) (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "elemIndex" ((PVar "x") (PVar "arr")) (EApp (EApp (EVar "findIndex") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "x")))) (EVar "arr")))
(DTypeSig true "partitionPoint" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyEffect () (Some "e") (TyCon "Int")))))
(DFunDef false "partitionPoint" ((PVar "pred") (PVar "arr")) (EApp (EApp (EApp (EApp (EVar "partitionPointGo") (EVar "pred")) (EVar "arr")) (ELit (LInt 0))) (EApp (EVar "arrayLength") (EVar "arr"))))
(DTypeSig false "partitionPointGo" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyCon "Int")))))))
(DFunDef false "partitionPointGo" ((PVar "pred") (PVar "arr") (PVar "lo0") (PVar "hi0")) (ELetGroup ((lgb "go" (clause ((PVar "lo") (PVar "hi")) (EIf (EBinOp ">=" (EVar "lo") (EVar "hi")) (EVar "lo") (EBlock (DoLet false false (PVar "mid") (EBinOp "+" (EVar "lo") (EBinOp "/" (EBinOp "-" (EVar "hi") (EVar "lo")) (ELit (LInt 2))))) (DoExpr (EIf (EApp (EVar "pred") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "mid")) (EVar "arr"))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "mid") (ELit (LInt 1)))) (EVar "hi")) (EApp (EApp (EVar "go") (EVar "lo")) (EVar "mid"))))))))) (EApp (EApp (EVar "go") (EVar "lo0")) (EVar "hi0"))))
(DTypeSig true "binarySearch" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "binarySearch" ((PVar "x") (PVar "arr")) (EApp (EApp (EApp (EVar "binarySearchOn") (EVar "identity")) (EVar "x")) (EVar "arr")))
(DTypeSig true "binarySearchOn" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "k"))) (TyFun (TyVar "k") (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyCon "Int"))))))))
(DFunDef false "binarySearchOn" ((PVar "key") (PVar "k") (PVar "arr")) (EBlock (DoLet false false (PVar "i") (EApp (EApp (EVar "partitionPoint") (ELam ((PVar "a")) (EBinOp "<" (EApp (EVar "key") (EVar "a")) (EVar "k")))) (EVar "arr"))) (DoExpr (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (EVar "None") (EMatch (EApp (EApp (EVar "compare") (EApp (EVar "key") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")))) (EVar "k")) (arm (PCon "Eq") () (EApp (EVar "Some") (EVar "i"))) (arm PWild () (EVar "None")))))))
(DTypeSig true "binarySearchBy" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Ordering")))) (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyCon "Int")))))))
(DFunDef false "binarySearchBy" ((PVar "cmp") (PVar "x") (PVar "arr")) (EBlock (DoLet false false (PVar "i") (EApp (EApp (EVar "partitionPoint") (ELam ((PVar "a")) (EBinOp "==" (EApp (EApp (EVar "cmp") (EVar "a")) (EVar "x")) (EVar "Lt")))) (EVar "arr"))) (DoExpr (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (EVar "None") (EMatch (EApp (EApp (EVar "cmp") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (EVar "x")) (arm (PCon "Eq") () (EApp (EVar "Some") (EVar "i"))) (arm PWild () (EVar "None")))))))
(DTypeSig true "foldWithIndex" (TyFun (TyFun (TyVar "b") (TyFun (TyCon "Int") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "b"))))) (TyFun (TyVar "b") (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyEffect () (Some "e") (TyVar "b"))))))
(DFunDef false "foldWithIndex" ((PVar "f") (PVar "z") (PVar "arr")) (EApp (EApp (EApp (EApp (EApp (EVar "foldWithIndexGo") (EVar "f")) (EVar "arr")) (ELit (LInt 0))) (EApp (EVar "arrayLength") (EVar "arr"))) (EVar "z")))
(DTypeSig false "foldWithIndexGo" (TyFun (TyFun (TyVar "b") (TyFun (TyCon "Int") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "b"))))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyVar "b") (TyEffect () (Some "e") (TyVar "b"))))))))
(DFunDef false "foldWithIndexGo" ((PVar "f") (PVar "arr") (PVar "i0") (PVar "n") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "acc") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EApp (EApp (EVar "f") (EVar "acc")) (EVar "i")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "acc0"))))
(DTypeSig true "eachWithIndex" (TyFun (TyFun (TyCon "Int") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Unit")))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyEffect () (Some "e") (TyCon "Unit")))))
(DFunDef false "eachWithIndex" ((PVar "f") (PVar "arr")) (EApp (EApp (EApp (EApp (EVar "eachWithIndexGo") (EVar "f")) (EVar "arr")) (ELit (LInt 0))) (EApp (EVar "arrayLength") (EVar "arr"))))
(DTypeSig false "eachWithIndexGo" (TyFun (TyFun (TyCon "Int") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Unit")))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyCon "Unit")))))))
(DFunDef false "eachWithIndexGo" ((PVar "f") (PVar "arr") (PVar "i0") (PVar "n")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (ELit LUnit) (EBlock (DoLet false false PWild (EApp (EApp (EVar "f") (EVar "i")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")))) (DoExpr (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig true "mapWithIndex" (TyFun (TyFun (TyCon "Int") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "b")))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "Array") (TyVar "b"))))))
(DFunDef false "mapWithIndex" ((PVar "f") (PVar "arr")) (EApp (EApp (EVar "arrayMakeWith") (EApp (EVar "arrayLength") (EVar "arr"))) (ELam ((PVar "i")) (EApp (EApp (EVar "f") (EVar "i")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))))))
(DTypeSig true "indexed" (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyApp (TyCon "Array") (TyTuple (TyCon "Int") (TyVar "a")))))
(DFunDef false "indexed" ((PVar "arr")) (EApp (EApp (EVar "mapWithIndex") (ELam ((PVar "i") (PVar "x")) (ETuple (EVar "i") (EVar "x")))) (EVar "arr")))
(DTypeSig false "isSortedArr" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyCon "Bool"))))
(DFunDef false "isSortedArr" ((PVar "arr")) (EApp (EApp (EApp (EVar "isSortedArrGo") (EVar "arr")) (ELit (LInt 0))) (EApp (EVar "arrayLength") (EVar "arr"))))
(DTypeSig false "isSortedArrGo" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool"))))))
(DFunDef false "isSortedArrGo" ((PVar "arr") (PVar "i0") (PVar "n")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "True") (EIf (EApp (EApp (EVar "lte") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "arr"))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "False") (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "i0"))))
(DProp false "sortBy ascending and length-preserving" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "fromList") (EVar "xs"))) (DoLet false false (PVar "sorted") (EApp (EApp (EVar "sortBy") (EVar "compare")) (EVar "arr"))) (DoExpr (EBinOp "&&" (EApp (EVar "isSortedArr") (EVar "sorted")) (EBinOp "==" (EApp (EVar "length") (EVar "sorted")) (EApp (EVar "length") (EVar "arr")))))))
(DProp false "sortBy idempotent" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "fromList") (EVar "xs"))) (DoLet false false (PVar "sorted") (EApp (EApp (EVar "sortBy") (EVar "compare")) (EVar "arr"))) (DoExpr (EApp (EApp (EVar "eq") (EVar "sorted")) (EApp (EApp (EVar "sortBy") (EVar "compare")) (EVar "sorted"))))))
(DProp false "sortBy stable: equal keys preserve original order" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "fromList") (EApp (EApp (EVar "map") (ELam ((PVar "x")) (ETuple (ELit (LInt 0)) (EVar "x")))) (EVar "xs")))) (DoLet false false (PVar "sorted") (EApp (EApp (EVar "sortBy") (ELam ((PTuple (PVar "k1") PWild) (PTuple (PVar "k2") PWild)) (EApp (EApp (EVar "compare") (EVar "k1")) (EVar "k2")))) (EVar "arr"))) (DoExpr (EApp (EApp (EVar "eq") (EApp (EVar "toList") (EApp (EApp (EVar "map") (EVar "snd")) (EVar "sorted")))) (EVar "xs")))))
(DProp false "makeWith length" ((pp "n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "n'") (EIf (EBinOp "<" (EVar "n") (ELit (LInt 0))) (EBinOp "-" (ELit (LInt 0)) (EVar "n")) (EVar "n"))) (DoExpr (EBinOp "==" (EApp (EVar "length") (EApp (EApp (EVar "makeWith") (EVar "n'")) (ELam ((PVar "i")) (EVar "i")))) (EVar "n'")))))
(DProp false "makeWith element at index 0" ((pp "n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "n'") (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (ELit (LInt 1)) (EVar "n"))) (DoExpr (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EApp (EApp (EVar "makeWith") (EVar "n'")) (ELam ((PVar "i")) (EBinOp "+" (EBinOp "*" (EVar "i") (ELit (LInt 3))) (ELit (LInt 7)))))) (ELit (LInt 7))))))
(DProp false "foldWithIndex matches fold over zip with range" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "fromList") (EVar "xs"))) (DoLet false false (PVar "viaIndex") (EApp (EApp (EApp (EVar "foldWithIndex") (ELam ((PVar "acc") (PVar "i") (PVar "x")) (EBinOp "::" (ETuple (EVar "i") (EVar "x")) (EVar "acc")))) (EListLit)) (EVar "arr"))) (DoLet false false (PVar "viaZip") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "pair")) (EBinOp "::" (EVar "pair") (EVar "acc")))) (EListLit)) (EApp (EApp (EVar "zip") (EApp (EApp (EVar "range") (ELit (LInt 0))) (EApp (EVar "length") (EVar "arr")))) (EVar "arr")))) (DoExpr (EApp (EApp (EVar "eq") (EVar "viaIndex")) (EVar "viaZip")))))
(DProp false "eachWithIndex visits every index once, in order, matching zip with range" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "fromList") (EVar "xs"))) (DoLet false false (PVar "seen") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EApp (EVar "eachWithIndex") (ELam ((PVar "i") (PVar "x")) (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (ETuple (EVar "i") (EVar "x")) (EUnOp "!" (EVar "seen")))))) (EVar "arr"))) (DoLet false false (PVar "viaZip") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "pair")) (EBinOp "::" (EVar "pair") (EVar "acc")))) (EListLit)) (EApp (EApp (EVar "zip") (EApp (EApp (EVar "range") (ELit (LInt 0))) (EApp (EVar "length") (EVar "arr")))) (EVar "arr")))) (DoExpr (EApp (EApp (EVar "eq") (EUnOp "!" (EVar "seen"))) (EVar "viaZip")))))
(DProp false "mapWithIndex with an index-ignoring callback is map" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "fromList") (EVar "xs"))) (DoExpr (EApp (EApp (EVar "eq") (EApp (EApp (EVar "mapWithIndex") (ELam (PWild (PVar "x")) (EBinOp "+" (EVar "x") (ELit (LInt 1))))) (EVar "arr"))) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (ELit (LInt 1))))) (EVar "arr"))))))
(DProp false "mapWithIndex hands the callback 0..n-1 in order" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "fromList") (EVar "xs"))) (DoExpr (EApp (EApp (EVar "eq") (EApp (EApp (EVar "mapWithIndex") (ELam ((PVar "i") PWild) (EVar "i"))) (EVar "arr"))) (EApp (EApp (EVar "range") (ELit (LInt 0))) (EApp (EVar "length") (EVar "arr")))))))
(DProp false "mapWithIndex agrees with zipWith over range" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "fromList") (EVar "xs"))) (DoExpr (EApp (EApp (EVar "eq") (EApp (EApp (EVar "mapWithIndex") (ELam ((PVar "i") (PVar "x")) (EBinOp "+" (EBinOp "*" (EVar "i") (ELit (LInt 10))) (EVar "x")))) (EVar "arr"))) (EApp (EApp (EApp (EVar "zipWith") (ELam ((PVar "i") (PVar "x")) (EBinOp "+" (EBinOp "*" (EVar "i") (ELit (LInt 10))) (EVar "x")))) (EApp (EApp (EVar "range") (ELit (LInt 0))) (EApp (EVar "length") (EVar "arr")))) (EVar "arr"))))))
(DTypeSig false "isStableKeyedArr" (TyFun (TyApp (TyCon "Array") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "isStableKeyedArr" ((PVar "arr") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EBinOp "-" (EApp (EVar "arrayLength") (EVar "arr")) (ELit (LInt 1)))) (EVar "True") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (DoLet false false (PVar "b") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "arr"))) (DoExpr (EIf (EBinOp "||" (EBinOp "<" (EApp (EVar "fst") (EVar "a")) (EApp (EVar "fst") (EVar "b"))) (EBinOp "&&" (EBinOp "==" (EApp (EVar "fst") (EVar "a")) (EApp (EVar "fst") (EVar "b"))) (EBinOp "<" (EApp (EVar "snd") (EVar "a")) (EApp (EVar "snd") (EVar "b"))))) (EApp (EApp (EVar "isStableKeyedArr") (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "False")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DProp false "sortBy is stable on keys with many duplicates" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "tagged") (EApp (EApp (EVar "zip") (EApp (EApp (EVar "map") (ELam ((PVar "x")) (EBinOp "%" (EVar "x") (ELit (LInt 3))))) (EApp (EVar "fromList") (EVar "xs")))) (EApp (EApp (EVar "range") (ELit (LInt 0))) (EApp (EVar "length") (EVar "xs"))))) (DoExpr (EApp (EApp (EVar "isStableKeyedArr") (EApp (EApp (EVar "sortBy") (ELam ((PTuple (PVar "k1") PWild) (PTuple (PVar "k2") PWild)) (EApp (EApp (EVar "compare") (EVar "k1")) (EVar "k2")))) (EVar "tagged"))) (ELit (LInt 0))))))
(DProp false "sort of already-sorted, reversed, and duplicate-heavy input" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "fromList") (EVar "xs"))) (DoLet false false (PVar "sorted") (EApp (EVar "sort") (EVar "arr"))) (DoLet false false (PVar "dups") (EApp (EApp (EVar "map") (ELam ((PVar "x")) (EBinOp "%" (EVar "x") (ELit (LInt 4))))) (EVar "arr"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "eq") (EApp (EVar "sort") (EVar "sorted"))) (EVar "sorted")) (EApp (EApp (EVar "eq") (EApp (EVar "sort") (EApp (EVar "reverse") (EVar "arr")))) (EVar "sorted"))) (EApp (EVar "isSortedArr") (EApp (EVar "sort") (EVar "dups")))) (EBinOp "==" (EApp (EVar "length") (EApp (EVar "sort") (EVar "dups"))) (EApp (EVar "length") (EVar "arr")))))))
(DProp false "sortOn agrees with sortBy on the same key" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "fromList") (EVar "xs"))) (DoExpr (EApp (EApp (EVar "eq") (EApp (EApp (EVar "sortOn") (ELam ((PVar "x")) (EBinOp "%" (EVar "x") (ELit (LInt 5))))) (EVar "arr"))) (EApp (EApp (EVar "sortBy") (ELam ((PVar "a") (PVar "b")) (EApp (EApp (EVar "compare") (EBinOp "%" (EVar "a") (ELit (LInt 5)))) (EBinOp "%" (EVar "b") (ELit (LInt 5)))))) (EVar "arr"))))))
(DProp false "filter agrees with List filter" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "fromList") (EVar "xs"))) (DoExpr (EApp (EApp (EVar "eq") (EApp (EVar "toList") (EApp (EApp (EVar "filter") (ELam ((PVar "x")) (EBinOp "==" (EBinOp "%" (EVar "x") (ELit (LInt 3))) (ELit (LInt 0))))) (EVar "arr")))) (EApp (EApp (EVar "filter") (ELam ((PVar "x")) (EBinOp "==" (EBinOp "%" (EVar "x") (ELit (LInt 3))) (ELit (LInt 0))))) (EVar "xs"))))))
(DProp false "filterMap agrees with List filterMap" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "fromList") (EVar "xs"))) (DoLet false false (PVar "f") (ELam ((PVar "x")) (EIf (EBinOp "==" (EBinOp "%" (EVar "x") (ELit (LInt 3))) (ELit (LInt 0))) (EApp (EVar "Some") (EBinOp "*" (EVar "x") (ELit (LInt 2)))) (EVar "None")))) (DoExpr (EApp (EApp (EVar "eq") (EApp (EVar "toList") (EApp (EApp (EVar "filterMap") (EVar "f")) (EVar "arr")))) (EApp (EApp (EVar "filterMap") (EVar "f")) (EVar "xs"))))))
(DProp false "take, drop and sliceClamped agree with an index filter" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "lo" (TyCon "Int")) (pp "hi" (TyCon "Int"))) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "fromList") (EVar "xs"))) (DoLet false false (PVar "pairs") (EApp (EVar "toList") (EApp (EApp (EVar "zip") (EApp (EApp (EVar "range") (ELit (LInt 0))) (EApp (EVar "length") (EVar "arr")))) (EVar "arr")))) (DoLet false false (PVar "inRange") (ELam ((PVar "p")) (EBinOp "&&" (EBinOp ">=" (EApp (EVar "fst") (EVar "p")) (EVar "lo")) (EBinOp "<" (EApp (EVar "fst") (EVar "p")) (EVar "hi"))))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "eq") (EApp (EVar "toList") (EApp (EApp (EApp (EVar "sliceClamped") (EVar "lo")) (EVar "hi")) (EVar "arr")))) (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EApp (EVar "filter") (EVar "inRange")) (EVar "pairs")))) (EApp (EApp (EVar "eq") (EApp (EVar "toList") (EApp (EApp (EVar "take") (EVar "lo")) (EVar "arr")))) (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EApp (EVar "filter") (ELam ((PVar "p")) (EBinOp "<" (EApp (EVar "fst") (EVar "p")) (EVar "lo")))) (EVar "pairs"))))) (EApp (EApp (EVar "eq") (EApp (EVar "toList") (EApp (EApp (EVar "drop") (EVar "lo")) (EVar "arr")))) (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EApp (EVar "filter") (ELam ((PVar "p")) (EBinOp ">=" (EApp (EVar "fst") (EVar "p")) (EVar "lo")))) (EVar "pairs"))))))))
(DProp false "partitionPoint (< x) is the lower bound on a sorted array" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "x" (TyCon "Int"))) (EBlock (DoLet false false (PVar "sorted") (EApp (EVar "sort") (EApp (EVar "fromList") (EVar "xs")))) (DoLet false false (PVar "i") (EApp (EApp (EVar "partitionPoint") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (EVar "x")))) (EVar "sorted"))) (DoExpr (EBinOp "&&" (EApp (EApp (EVar "all") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (EVar "x")))) (EApp (EApp (EVar "take") (EVar "i")) (EVar "sorted"))) (EApp (EApp (EVar "all") (ELam ((PVar "$sec$s")) (EBinOp ">=" (EVar "$sec$s") (EVar "x")))) (EApp (EApp (EVar "drop") (EVar "i")) (EVar "sorted")))))))
(DProp false "partitionPoint (<= x) is the upper bound on a sorted array" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "x" (TyCon "Int"))) (EBlock (DoLet false false (PVar "sorted") (EApp (EVar "sort") (EApp (EVar "fromList") (EVar "xs")))) (DoLet false false (PVar "i") (EApp (EApp (EVar "partitionPoint") (ELam ((PVar "$sec$s")) (EBinOp "<=" (EVar "$sec$s") (EVar "x")))) (EVar "sorted"))) (DoExpr (EBinOp "&&" (EApp (EApp (EVar "all") (ELam ((PVar "$sec$s")) (EBinOp "<=" (EVar "$sec$s") (EVar "x")))) (EApp (EApp (EVar "take") (EVar "i")) (EVar "sorted"))) (EApp (EApp (EVar "all") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (EVar "x")))) (EApp (EApp (EVar "drop") (EVar "i")) (EVar "sorted")))))))
(DProp false "partitionPoint stays within 0 and length for a predicate that does not partition" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "fromList") (EVar "xs"))) (DoLet false false (PVar "inRange") (ELam ((PVar "i")) (EBinOp "&&" (EBinOp ">=" (EVar "i") (ELit (LInt 0))) (EBinOp "<=" (EVar "i") (EApp (EVar "length") (EVar "arr")))))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EApp (EVar "inRange") (EApp (EApp (EVar "partitionPoint") (ELam ((PVar "x")) (EBinOp "==" (EBinOp "%" (EVar "x") (ELit (LInt 3))) (ELit (LInt 0))))) (EVar "arr"))) (EApp (EVar "inRange") (EApp (EApp (EVar "partitionPoint") (EVar "isOdd")) (EVar "arr")))) (EApp (EVar "inRange") (EApp (EApp (EVar "partitionPoint") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 0))))) (EApp (EVar "reverse") (EApp (EVar "sort") (EVar "arr")))))))))
(DProp false "partitionPoint on empty, one-element, all-true and all-false arrays" ((pp "x" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "fromList") (EVar "xs"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "partitionPoint") (ELam (PWild) (EVar "False"))) (EApp (EVar "fromList") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int"))))) (ELit (LInt 0))) (EBinOp "==" (EApp (EApp (EVar "partitionPoint") (ELam (PWild) (EVar "True"))) (EApp (EVar "fromList") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int"))))) (ELit (LInt 0)))) (EBinOp "==" (EApp (EApp (EVar "partitionPoint") (ELam (PWild) (EVar "True"))) (EApp (EVar "singleton") (EVar "x"))) (ELit (LInt 1)))) (EBinOp "==" (EApp (EApp (EVar "partitionPoint") (ELam (PWild) (EVar "False"))) (EApp (EVar "singleton") (EVar "x"))) (ELit (LInt 0)))) (EBinOp "==" (EApp (EApp (EVar "partitionPoint") (ELam (PWild) (EVar "True"))) (EVar "arr")) (EApp (EVar "length") (EVar "arr")))) (EBinOp "==" (EApp (EApp (EVar "partitionPoint") (ELam (PWild) (EVar "False"))) (EVar "arr")) (ELit (LInt 0)))))))
(DTypeSig false "log2Floor" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "log2Floor" ((PVar "n")) (ELetGroup ((lgb "go" (clause ((PVar "k") (PVar "m")) (EIf (EBinOp "<=" (EVar "m") (ELit (LInt 1))) (EVar "k") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EBinOp "/" (EVar "m") (ELit (LInt 2)))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "n"))))
(DTypeSig false "countingLt" (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "countingLt" ((PVar "calls") (PVar "x") (PVar "y")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1))))) (DoExpr (EBinOp "<" (EVar "y") (EVar "x")))))
(DProp false "partitionPoint calls the predicate at most floor(log2 n) + 2 times" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "x" (TyCon "Int"))) (EBlock (DoLet false false (PVar "sorted") (EApp (EVar "sort") (EApp (EVar "fromList") (EVar "xs")))) (DoLet false false (PVar "calls") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false PWild (EApp (EApp (EVar "partitionPoint") (EApp (EApp (EVar "countingLt") (EVar "calls")) (EVar "x"))) (EVar "sorted"))) (DoExpr (EBinOp "<=" (EUnOp "!" (EVar "calls")) (EBinOp "+" (EApp (EVar "log2Floor") (EApp (EApp (EVar "max") (ELit (LInt 1))) (EApp (EVar "length") (EVar "sorted")))) (ELit (LInt 2)))))))
(DProp false "partitionPoint over 100000 elements finds the bound in at most 18 calls" () (EBlock (DoLet false false (PVar "big") (ELit (LInt 100000))) (DoLet false false (PVar "half") (EBinOp "/" (EVar "big") (ELit (LInt 2)))) (DoLet false false (PVar "callBound") (ELit (LInt 18))) (DoLet false false (PVar "calls") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "i") (EApp (EApp (EVar "partitionPoint") (EApp (EApp (EVar "countingLt") (EVar "calls")) (EVar "half"))) (EApp (EApp (EVar "range") (ELit (LInt 0))) (EVar "big")))) (DoExpr (EBinOp "&&" (EBinOp "==" (EVar "i") (EVar "half")) (EBinOp "<=" (EUnOp "!" (EVar "calls")) (EVar "callBound"))))))
# MARK
(DUse false (UseGroup ("core") ((mem "Ordering" true) (mem "Ord" false) (mem "Filterable" false) (mem "Option" false))))
(DTypeSig true "singleton" (TyFun (TyVar "a") (TyApp (TyCon "Array") (TyVar "a"))))
(DFunDef false "singleton" ((PVar "x")) (EArrayLit (EVar "x")))
(DTypeSig true "make" (TyFun (TyCon "Int") (TyFun (TyVar "a") (TyApp (TyCon "Array") (TyVar "a")))))
(DFunDef false "make" ((PVar "n") (PVar "x")) (EApp (EApp (EVar "arrayMake") (EVar "n")) (EVar "x")))
(DTypeSig true "makeWith" (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyVar "a"))) (TyEffect () (Some "e") (TyApp (TyCon "Array") (TyVar "a"))))))
(DFunDef false "makeWith" ((PVar "n") (PVar "f")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EArrayLit) (EApp (EApp (EVar "arrayMakeWith") (EVar "n")) (EVar "f"))))
(DTypeSig true "fromList" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "Array") (TyVar "a"))))
(DFunDef false "fromList" ((PVar "xs")) (EApp (EVar "arrayFromList") (EVar "xs")))
(DTypeSig true "range" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Array") (TyCon "Int")))))
(DFunDef false "range" ((PVar "lo") (PVar "hi")) (EApp (EApp (EVar "arrayMakeWith") (EIf (EBinOp ">" (EVar "hi") (EVar "lo")) (EBinOp "-" (EVar "hi") (EVar "lo")) (ELit (LInt 0)))) (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "lo") (EVar "$sec$s")))))
(DTypeSig true "copy" (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyApp (TyCon "Array") (TyVar "a"))))
(DFunDef false "copy" ((PVar "arr")) (EApp (EVar "arrayCopy") (EVar "arr")))
(DTypeSig true "get" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a")))))
(DFunDef false "get" ((PVar "i") (PVar "arr")) (EIf (EBinOp "||" (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr")))) (EVar "None") (EApp (EVar "Some") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")))))
(DTypeSig true "first" (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a"))))
(DFunDef false "first" ((PVar "arr")) (EApp (EApp (EVar "get") (ELit (LInt 0))) (EVar "arr")))
(DTypeSig true "last" (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a"))))
(DFunDef false "last" ((PVar "arr")) (EApp (EApp (EVar "get") (EBinOp "-" (EApp (EVar "arrayLength") (EVar "arr")) (ELit (LInt 1)))) (EVar "arr")))
(DTypeSig true "reverse" (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyApp (TyCon "Array") (TyVar "a"))))
(DFunDef false "reverse" ((PVar "arr")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "arr"))) (DoExpr (EApp (EApp (EVar "arrayMakeWith") (EVar "n")) (ELam ((PVar "i")) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EBinOp "-" (EVar "n") (ELit (LInt 1))) (EVar "i"))) (EVar "arr")))))))
(DTypeSig true "sliceClamped" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyApp (TyCon "Array") (TyVar "a"))))))
(DFunDef false "sliceClamped" ((PVar "lo") (PVar "hi") (PVar "arr")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "arr"))) (DoLet false false (PVar "lo'") (EIf (EBinOp "<" (EVar "lo") (ELit (LInt 0))) (ELit (LInt 0)) (EApp (EApp (EMethodRef "min") (EVar "lo")) (EVar "n")))) (DoLet false false (PVar "hi'") (EIf (EBinOp "<" (EVar "hi") (EVar "lo'")) (EVar "lo'") (EApp (EApp (EMethodRef "min") (EVar "hi")) (EVar "n")))) (DoLet false false (PVar "m") (EBinOp "-" (EVar "hi'") (EVar "lo'"))) (DoExpr (EIf (EBinOp "<=" (EVar "m") (ELit (LInt 0))) (EArrayLit) (EBlock (DoLet false false (PVar "out") (EApp (EApp (EVar "arrayMake") (EVar "m")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "lo'")) (EVar "arr")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "arrayBlit") (EVar "arr")) (EVar "lo'")) (EVar "out")) (ELit (LInt 0))) (EVar "m"))) (DoExpr (EVar "out")))))))
(DTypeSig true "take" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyApp (TyCon "Array") (TyVar "a")))))
(DFunDef false "take" ((PVar "n") (PVar "arr")) (EApp (EApp (EApp (EVar "sliceClamped") (ELit (LInt 0))) (EVar "n")) (EVar "arr")))
(DTypeSig true "drop" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyApp (TyCon "Array") (TyVar "a")))))
(DFunDef false "drop" ((PVar "n") (PVar "arr")) (EApp (EApp (EApp (EVar "sliceClamped") (EVar "n")) (EApp (EVar "arrayLength") (EVar "arr"))) (EVar "arr")))
(DTypeSig true "splitAt" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyTuple (TyApp (TyCon "Array") (TyVar "a")) (TyApp (TyCon "Array") (TyVar "a"))))))
(DFunDef false "splitAt" ((PVar "n") (PVar "arr")) (ETuple (EApp (EApp (EVar "take") (EVar "n")) (EVar "arr")) (EApp (EApp (EVar "drop") (EVar "n")) (EVar "arr"))))
(DTypeSig true "takeWhile" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "Array") (TyVar "a"))))))
(DFunDef false "takeWhile" ((PVar "p") (PVar "arr")) (EMatch (EApp (EApp (EVar "findIndex") (ELam ((PVar "x")) (EApp (EVar "not") (EApp (EVar "p") (EVar "x"))))) (EVar "arr")) (arm (PCon "Some" (PVar "i")) () (EApp (EApp (EVar "take") (EVar "i")) (EVar "arr"))) (arm (PCon "None") () (EApp (EVar "copy") (EVar "arr")))))
(DTypeSig true "dropWhile" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "Array") (TyVar "a"))))))
(DFunDef false "dropWhile" ((PVar "p") (PVar "arr")) (EMatch (EApp (EApp (EVar "findIndex") (ELam ((PVar "x")) (EApp (EVar "not") (EApp (EVar "p") (EVar "x"))))) (EVar "arr")) (arm (PCon "Some" (PVar "i")) () (EApp (EApp (EVar "drop") (EVar "i")) (EVar "arr"))) (arm (PCon "None") () (EArrayLit))))
(DTypeSig true "chunks" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyApp (TyCon "Array") (TyApp (TyCon "Array") (TyVar "a"))))))
(DFunDef false "chunks" ((PVar "n") (PVar "arr")) (EBlock (DoLet false false (PVar "len") (EApp (EVar "arrayLength") (EVar "arr"))) (DoExpr (EIf (EBinOp "||" (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EBinOp "==" (EVar "len") (ELit (LInt 0)))) (EArrayLit) (EBlock (DoLet false false (PVar "count") (EBinOp "+" (EBinOp "/" (EVar "len") (EVar "n")) (EIf (EBinOp "==" (EBinOp "%" (EVar "len") (EVar "n")) (ELit (LInt 0))) (ELit (LInt 0)) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "arrayMakeWith") (EDictApp "count")) (ELam ((PVar "i")) (EApp (EApp (EApp (EVar "sliceClamped") (EBinOp "*" (EVar "i") (EVar "n"))) (EBinOp "+" (EBinOp "*" (EVar "i") (EVar "n")) (EVar "n"))) (EVar "arr"))))))))))
(DTypeSig true "partition" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyEffect () (Some "e") (TyTuple (TyApp (TyCon "Array") (TyVar "a")) (TyApp (TyCon "Array") (TyVar "a")))))))
(DFunDef false "partition" ((PVar "p") (PVar "arr")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "arr"))) (DoExpr (EIf (EBinOp "==" (EVar "n") (ELit (LInt 0))) (ETuple (EArrayLit) (EArrayLit)) (EBlock (DoLet false false (PVar "yes") (EApp (EApp (EVar "arrayMake") (EVar "n")) (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "arr")))) (DoLet false false (PVar "no") (EApp (EApp (EVar "arrayMake") (EVar "n")) (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "arr")))) (DoLet false false (PVar "k") (EApp (EApp (EApp (EApp (EApp (EVar "partitionGo") (EVar "p")) (EVar "arr")) (EVar "yes")) (EVar "no")) (EVar "n"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "filterFinish") (EVar "yes")) (EVar "k")) (EVar "n")) (EApp (EApp (EApp (EVar "filterFinish") (EVar "no")) (EBinOp "-" (EVar "n") (EVar "k"))) (EVar "n")))))))))
(DTypeSig false "partitionGo" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyCon "Int"))))))))
(DFunDef false "partitionGo" ((PVar "p") (PVar "arr") (PVar "yes") (PVar "no") (PVar "n")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "k")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "k") (EBlock (DoLet false false (PVar "x") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (DoExpr (EIf (EApp (EVar "p") (EVar "x")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "k")) (EVar "x")) (EVar "yes"))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "k") (ELit (LInt 1)))))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EBinOp "-" (EVar "i") (EVar "k"))) (EVar "x")) (EVar "no"))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "k"))))))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (ELit (LInt 0)))))
(DTypeSig true "concat" (TyFun (TyApp (TyCon "Array") (TyApp (TyCon "Array") (TyVar "a"))) (TyApp (TyCon "Array") (TyVar "a"))))
(DFunDef false "concat" ((PVar "arrs")) (EBlock (DoLet false false (PVar "outer") (EApp (EVar "arrayLength") (EVar "arrs"))) (DoLet false false (PVar "total") (EApp (EApp (EApp (EApp (EVar "concatTotal") (EVar "arrs")) (ELit (LInt 0))) (ELit (LInt 0))) (EVar "outer"))) (DoExpr (EIf (EBinOp "<=" (EVar "total") (ELit (LInt 0))) (EArrayLit) (EBlock (DoLet false false (PVar "out") (EApp (EApp (EVar "arrayMake") (EVar "total")) (EApp (EApp (EApp (EVar "concatLookup") (EVar "arrs")) (ELit (LInt 0))) (ELit (LInt 0))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "concatBlitAll") (EVar "arrs")) (EVar "out")) (ELit (LInt 0))) (ELit (LInt 0))) (EVar "outer"))))))))
(DTypeSig false "concatBlitAll" (TyFun (TyApp (TyCon "Array") (TyApp (TyCon "Array") (TyVar "a"))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Array") (TyVar "a"))))))))
(DFunDef false "concatBlitAll" ((PVar "arrs") (PVar "out") (PVar "k0") (PVar "dstOff0") (PVar "outer")) (ELetGroup ((lgb "go" (clause ((PVar "k") (PVar "dstOff")) (EIf (EBinOp ">=" (EVar "k") (EVar "outer")) (EVar "out") (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "k")) (EVar "arrs"))) (DoLet false false (PVar "len") (EApp (EVar "arrayLength") (EVar "inner"))) (DoExpr (EIf (EBinOp "<=" (EVar "len") (ELit (LInt 0))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EVar "dstOff")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "arrayBlit") (EVar "inner")) (ELit (LInt 0))) (EVar "out")) (EVar "dstOff")) (EVar "len"))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EBinOp "+" (EVar "dstOff") (EVar "len")))))))))))) (EApp (EApp (EVar "go") (EVar "k0")) (EVar "dstOff0"))))
(DTypeSig false "concatTotal" (TyFun (TyApp (TyCon "Array") (TyApp (TyCon "Array") (TyVar "a"))) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "concatTotal" ((PVar "arrs") (PVar "i0") (PVar "acc0") (PVar "outer")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EVar "outer")) (EVar "acc") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "acc") (EApp (EVar "arrayLength") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arrs"))))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "acc0"))))
(DTypeSig false "concatLookup" (TyFun (TyApp (TyCon "Array") (TyApp (TyCon "Array") (TyVar "a"))) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyVar "a")))))
(DFunDef false "concatLookup" ((PVar "arrs") (PVar "target") (PVar "k")) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "k")) (EVar "arrs"))) (DoLet false false (PVar "len") (EApp (EVar "arrayLength") (EVar "inner"))) (DoExpr (EIf (EBinOp "<" (EVar "target") (EVar "len")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "target")) (EVar "inner")) (EApp (EApp (EApp (EVar "concatLookup") (EVar "arrs")) (EBinOp "-" (EVar "target") (EVar "len"))) (EBinOp "+" (EVar "k") (ELit (LInt 1))))))))
(DTypeSig true "zip" (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyApp (TyCon "Array") (TyVar "b")) (TyApp (TyCon "Array") (TyTuple (TyVar "a") (TyVar "b"))))))
(DFunDef false "zip" ((PVar "a") (PVar "b")) (EBlock (DoLet false false (PVar "n") (EApp (EApp (EMethodRef "min") (EApp (EVar "arrayLength") (EVar "a"))) (EApp (EVar "arrayLength") (EVar "b")))) (DoExpr (EApp (EApp (EVar "arrayMakeWith") (EVar "n")) (ELam ((PVar "i")) (ETuple (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "a")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "b"))))))))
(DTypeSig true "zipWith" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "b") (TyEffect () (Some "e") (TyVar "c")))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyApp (TyCon "Array") (TyVar "b")) (TyEffect () (Some "e") (TyApp (TyCon "Array") (TyVar "c")))))))
(DFunDef false "zipWith" ((PVar "f") (PVar "a") (PVar "b")) (EBlock (DoLet false false (PVar "n") (EApp (EApp (EMethodRef "min") (EApp (EVar "arrayLength") (EVar "a"))) (EApp (EVar "arrayLength") (EVar "b")))) (DoExpr (EApp (EApp (EVar "arrayMakeWith") (EVar "n")) (ELam ((PVar "i")) (EApp (EApp (EVar "f") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "a"))) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "b"))))))))
(DTypeSig true "unzip" (TyFun (TyApp (TyCon "Array") (TyTuple (TyVar "a") (TyVar "b"))) (TyTuple (TyApp (TyCon "Array") (TyVar "a")) (TyApp (TyCon "Array") (TyVar "b")))))
(DFunDef false "unzip" ((PVar "arr")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "arr"))) (DoExpr (ETuple (EApp (EApp (EVar "arrayMakeWith") (EVar "n")) (ELam ((PVar "i")) (EApp (EVar "fst") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))))) (EApp (EApp (EVar "arrayMakeWith") (EVar "n")) (ELam ((PVar "i")) (EApp (EVar "snd") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")))))))))
(DImpl true "Filterable" ((TyCon "Array")) () ((im "filter" ((PVar "p") (PVar "arr")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "arr"))) (DoExpr (EIf (EBinOp "==" (EVar "n") (ELit (LInt 0))) (EArrayLit) (EBlock (DoLet false false (PVar "buf") (EApp (EApp (EVar "arrayMake") (EVar "n")) (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "arr")))) (DoExpr (EApp (EApp (EApp (EVar "filterFinish") (EVar "buf")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "filterGo") (EVar "p")) (EVar "arr")) (EVar "buf")) (ELit (LInt 0))) (ELit (LInt 0))) (EVar "n"))) (EVar "n")))))))) (im "filterMap" ((PVar "f") (PVar "arr")) (EApp (EApp (EApp (EApp (EVar "filterMapFrom") (EVar "f")) (EVar "arr")) (ELit (LInt 0))) (EApp (EVar "arrayLength") (EVar "arr"))))))
(DTypeSig false "filterGo" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyCon "Int")))))))))
(DFunDef false "filterGo" ((PVar "p") (PVar "arr") (PVar "buf") (PVar "i0") (PVar "k0") (PVar "n")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "k")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "k") (EBlock (DoLet false false (PVar "x") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (DoExpr (EIf (EApp (EVar "p") (EVar "x")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "k")) (EVar "x")) (EVar "buf"))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "k") (ELit (LInt 1)))))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "k"))))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "k0"))))
(DTypeSig false "filterFinish" (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Array") (TyVar "a"))))))
(DFunDef false "filterFinish" ((PVar "buf") (PVar "k") (PVar "n")) (EIf (EBinOp "<=" (EVar "k") (ELit (LInt 0))) (EArrayLit) (EIf (EBinOp "==" (EVar "k") (EVar "n")) (EVar "buf") (EBlock (DoLet false false (PVar "out") (EApp (EApp (EVar "arrayMake") (EVar "k")) (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "buf")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "arrayBlit") (EVar "buf")) (ELit (LInt 0))) (EVar "out")) (ELit (LInt 0))) (EVar "k"))) (DoExpr (EVar "out"))))))
(DTypeSig false "filterMapFrom" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyVar "b")))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyApp (TyCon "Array") (TyVar "b"))))))))
(DFunDef false "filterMapFrom" ((PVar "f") (PVar "arr") (PVar "i0") (PVar "n")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EArrayLit) (EMatch (EApp (EVar "f") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (arm (PCon "None") () (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (arm (PCon "Some" (PVar "y")) () (EBlock (DoLet false false (PVar "buf") (EApp (EApp (EVar "arrayMake") (EVar "n")) (EVar "y"))) (DoExpr (EApp (EApp (EApp (EVar "filterFinish") (EVar "buf")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "filterMapGo") (EVar "f")) (EVar "arr")) (EVar "buf")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "n")) (ELit (LInt 1)))) (EVar "n")))))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "filterMapGo" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyVar "b")))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyApp (TyCon "Array") (TyVar "b")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyCon "Int")))))))))
(DFunDef false "filterMapGo" ((PVar "f") (PVar "arr") (PVar "buf") (PVar "i0") (PVar "n") (PVar "k0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "k")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "k") (EMatch (EApp (EVar "f") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (arm (PCon "Some" (PVar "y")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "k")) (EVar "y")) (EVar "buf"))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "k") (ELit (LInt 1))))))) (arm (PCon "None") () (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "k")))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "k0"))))
(DTypeSig true "setInPlace" (TyFun (TyCon "Int") (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyCon "Unit")))))
(DFunDef false "setInPlace" ((PVar "i") (PVar "x") (PVar "arr")) (EIf (EBinOp "||" (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr")))) (EApp (EVar "indexErrorAt") (EVar "i")) (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "i")) (EVar "x")) (EVar "arr"))))
(DTypeSig true "swapInPlace" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyCon "Unit")))))
(DFunDef false "swapInPlace" ((PVar "i") (PVar "j") (PVar "arr")) (EIf (EBinOp "||" (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr")))) (EApp (EVar "indexErrorAt") (EVar "i")) (EIf (EBinOp "||" (EBinOp "<" (EVar "j") (ELit (LInt 0))) (EBinOp ">=" (EVar "j") (EApp (EVar "arrayLength") (EVar "arr")))) (EApp (EVar "indexErrorAt") (EVar "j")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "xi") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "i")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "j")) (EVar "arr"))) (EVar "arr"))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "j")) (EVar "xi")) (EVar "arr")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "fillInPlace" (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyCon "Unit"))))
(DFunDef false "fillInPlace" ((PVar "x") (PVar "arr")) (EApp (EApp (EVar "arrayFill") (EVar "x")) (EVar "arr")))
(DTypeSig true "reverseInPlace" (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyCon "Unit")))
(DFunDef false "reverseInPlace" ((PVar "arr")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "j")) (EIf (EBinOp ">=" (EVar "i") (EVar "j")) (ELit LUnit) (EBlock (DoExpr (EApp (EApp (EApp (EVar "swapInPlace") (EVar "i")) (EVar "j")) (EVar "arr"))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "j") (ELit (LInt 1)))))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EBinOp "-" (EApp (EVar "arrayLength") (EVar "arr")) (ELit (LInt 1))))))
(DTypeSig true "mapInPlace" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "a"))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyEffect () (Some "e") (TyCon "Unit")))))
(DFunDef false "mapInPlace" ((PVar "f") (PVar "arr")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "n")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (ELit LUnit) (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "i")) (EApp (EVar "f") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")))) (EVar "arr"))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "n")))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EApp (EVar "arrayLength") (EVar "arr")))))
(DTypeSig true "adjustInPlace" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "a"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyEffect () (Some "e") (TyCon "Unit"))))))
(DFunDef false "adjustInPlace" ((PVar "f") (PVar "i") (PVar "arr")) (EIf (EBinOp "||" (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr")))) (EApp (EVar "indexErrorAt") (EVar "i")) (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "i")) (EApp (EVar "f") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")))) (EVar "arr"))))
(DTypeSig true "blitInPlace" (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit")))))))
(DFunDef false "blitInPlace" ((PVar "src") (PVar "srcOff") (PVar "dst") (PVar "dstOff") (PVar "len")) (EIf (EBinOp "<" (EVar "len") (ELit (LInt 0))) (EApp (EVar "panic") (ELit (LString "Array.blitInPlace: negative length"))) (EIf (EBinOp "<" (EVar "srcOff") (ELit (LInt 0))) (EApp (EVar "panic") (ELit (LString "Array.blitInPlace: negative srcOff"))) (EIf (EBinOp "<" (EVar "dstOff") (ELit (LInt 0))) (EApp (EVar "panic") (ELit (LString "Array.blitInPlace: negative dstOff"))) (EIf (EBinOp ">" (EVar "len") (EBinOp "-" (EApp (EVar "arrayLength") (EVar "src")) (EVar "srcOff"))) (EApp (EVar "panic") (ELit (LString "Array.blitInPlace: source out of bounds"))) (EIf (EBinOp ">" (EVar "len") (EBinOp "-" (EApp (EVar "arrayLength") (EVar "dst")) (EVar "dstOff"))) (EApp (EVar "panic") (ELit (LString "Array.blitInPlace: destination out of bounds"))) (EApp (EApp (EApp (EApp (EApp (EVar "arrayBlit") (EVar "src")) (EVar "srcOff")) (EVar "dst")) (EVar "dstOff")) (EVar "len"))))))))
(DTypeSig true "sortInPlaceBy" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Ordering")))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyEffect () (Some "e") (TyCon "Unit")))))
(DFunDef false "sortInPlaceBy" ((PVar "cmp") (PVar "arr")) (EBlock (DoLet false false (PVar "sorted") (EApp (EApp (EVar "sortBy") (EVar "cmp")) (EVar "arr"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "arrayBlit") (EVar "sorted")) (ELit (LInt 0))) (EVar "arr")) (ELit (LInt 0))) (EApp (EVar "arrayLength") (EVar "arr"))))))
(DTypeSig true "sortInPlace" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyCon "Unit"))))
(DFunDef false "sortInPlace" ((PVar "arr")) (EApp (EApp (EVar "sortInPlaceBy") (EMethodRef "compare")) (EVar "arr")))
(DTypeSig true "sortBy" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Ordering")))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "Array") (TyVar "a"))))))
(DFunDef false "sortBy" ((PVar "cmp") (PVar "arr")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "arr"))) (DoExpr (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 1))) (EApp (EVar "arrayCopy") (EVar "arr")) (EBlock (DoLet false false (PVar "src") (EApp (EVar "arrayCopy") (EVar "arr"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "sortRuns") (EVar "cmp")) (EVar "src")) (EVar "n")) (ELit (LInt 8))) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "mergePasses") (EVar "cmp")) (EVar "src")) (EApp (EApp (EVar "arrayMake") (EVar "n")) (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "arr")))) (EVar "n")) (ELit (LInt 8)))))))))
(DTypeSig true "sort" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyApp (TyCon "Array") (TyVar "a")))))
(DFunDef false "sort" ((PVar "arr")) (EApp (EApp (EVar "sortBy") (EMethodRef "compare")) (EVar "arr")))
(DTypeSig true "sortOn" (TyConstrained ((cstr "Ord" (TyVar "b"))) (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "b"))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "Array") (TyVar "a")))))))
(DFunDef false "sortOn" ((PVar "key") (PVar "arr")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "arr"))) (DoLet false false (PVar "keys") (EApp (EApp (EVar "arrayMakeWith") (EVar "n")) (ELam ((PVar "i")) (EApp (EVar "key") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")))))) (DoLet false false (PVar "order") (EApp (EApp (EVar "sortBy") (ELam ((PVar "i") (PVar "j")) (EApp (EApp (EMethodRef "compare") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "keys"))) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "j")) (EVar "keys"))))) (EApp (EApp (EVar "arrayMakeWith") (EVar "n")) (ELam ((PVar "i")) (EVar "i"))))) (DoExpr (EApp (EApp (EVar "arrayMakeWith") (EVar "n")) (ELam ((PVar "i")) (EApp (EApp (EVar "arrayGetUnsafe") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "order"))) (EVar "arr")))))))
(DTypeSig false "sortRuns" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Ordering")))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyCon "Unit"))))))))
(DFunDef false "sortRuns" ((PVar "cmp") (PVar "a") (PVar "n") (PVar "w") (PVar "lo0")) (ELetGroup ((lgb "go" (clause ((PVar "lo")) (EIf (EBinOp ">=" (EVar "lo") (EVar "n")) (ELit LUnit) (EBlock (DoLet false false (PVar "hi") (EApp (EApp (EMethodRef "min") (EBinOp "+" (EVar "lo") (EVar "w"))) (EVar "n"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "insertionRun") (EVar "cmp")) (EVar "a")) (EVar "lo")) (EVar "hi")) (EBinOp "+" (EVar "lo") (ELit (LInt 1))))) (DoExpr (EApp (EVar "go") (EVar "hi")))))))) (EApp (EVar "go") (EVar "lo0"))))
(DTypeSig false "insertionRun" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Ordering")))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyCon "Unit"))))))))
(DFunDef false "insertionRun" ((PVar "cmp") (PVar "a") (PVar "lo") (PVar "hi") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "hi")) (ELit LUnit) (EBlock (DoLet false false (PVar "x") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "a"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "insertionShift") (EVar "cmp")) (EVar "a")) (EVar "lo")) (EVar "i")) (EVar "x"))) (DoExpr (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "insertionShift" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Ordering")))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Unit"))))))))
(DFunDef false "insertionShift" ((PVar "cmp") (PVar "a") (PVar "lo") (PVar "j0") (PVar "x")) (ELetGroup ((lgb "go" (clause ((PVar "j")) (EIf (EBinOp "<=" (EVar "j") (EVar "lo")) (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "j")) (EVar "x")) (EVar "a")) (EIf (EApp (EApp (EApp (EVar "isNotGt") (EVar "cmp")) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "j") (ELit (LInt 1)))) (EVar "a"))) (EVar "x")) (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "j")) (EVar "x")) (EVar "a")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "j")) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "j") (ELit (LInt 1)))) (EVar "a"))) (EVar "a"))) (DoExpr (EApp (EVar "go") (EBinOp "-" (EVar "j") (ELit (LInt 1))))))))))) (EApp (EVar "go") (EVar "j0"))))
(DTypeSig false "mergePasses" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Ordering")))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyApp (TyCon "Array") (TyVar "a")))))))))
(DFunDef false "mergePasses" ((PVar "cmp") (PVar "src0") (PVar "dst0") (PVar "n") (PVar "width0")) (ELetGroup ((lgb "go" (clause ((PVar "src") (PVar "dst") (PVar "width")) (EIf (EBinOp ">=" (EVar "width") (EVar "n")) (EVar "src") (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "mergeRuns") (EVar "cmp")) (EVar "src")) (EVar "dst")) (EVar "n")) (EVar "width")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EApp (EVar "go") (EVar "dst")) (EVar "src")) (EBinOp "*" (EVar "width") (ELit (LInt 2)))))))))) (EApp (EApp (EApp (EVar "go") (EVar "src0")) (EVar "dst0")) (EVar "width0"))))
(DTypeSig false "mergeRuns" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Ordering")))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyCon "Unit")))))))))
(DFunDef false "mergeRuns" ((PVar "cmp") (PVar "src") (PVar "dst") (PVar "n") (PVar "width") (PVar "lo0")) (ELetGroup ((lgb "go" (clause ((PVar "lo")) (EIf (EBinOp ">=" (EVar "lo") (EVar "n")) (ELit LUnit) (EBlock (DoLet false false (PVar "mid") (EApp (EApp (EMethodRef "min") (EBinOp "+" (EVar "lo") (EVar "width"))) (EVar "n"))) (DoLet false false (PVar "hi") (EApp (EApp (EMethodRef "min") (EBinOp "+" (EBinOp "+" (EVar "lo") (EVar "width")) (EVar "width"))) (EVar "n"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "mergePair") (EVar "cmp")) (EVar "src")) (EVar "dst")) (EVar "lo")) (EVar "mid")) (EVar "hi"))) (DoExpr (EApp (EVar "go") (EVar "hi")))))))) (EApp (EVar "go") (EVar "lo0"))))
(DTypeSig false "mergePair" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Ordering")))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyCon "Unit")))))))))
(DFunDef false "mergePair" ((PVar "cmp") (PVar "src") (PVar "dst") (PVar "lo") (PVar "mid") (PVar "hi")) (EIf (EBinOp "||" (EBinOp ">=" (EVar "mid") (EVar "hi")) (EApp (EApp (EApp (EVar "isNotGt") (EVar "cmp")) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "mid") (ELit (LInt 1)))) (EVar "src"))) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "mid")) (EVar "src")))) (EApp (EApp (EApp (EApp (EApp (EVar "arrayBlit") (EVar "src")) (EVar "lo")) (EVar "dst")) (EVar "lo")) (EBinOp "-" (EVar "hi") (EVar "lo"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "mergeRun") (EVar "cmp")) (EVar "src")) (EVar "dst")) (EVar "lo")) (EVar "mid")) (EVar "mid")) (EVar "hi")) (EVar "lo"))))
(DTypeSig false "isNotGt" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Ordering")))) (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool"))))))
(DFunDef false "isNotGt" ((PVar "cmp") (PVar "x") (PVar "y")) (EMatch (EApp (EApp (EVar "cmp") (EVar "x")) (EVar "y")) (arm (PCon "Gt") () (EVar "False")) (arm PWild () (EVar "True"))))
(DTypeSig false "mergeRun" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Ordering")))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyCon "Unit")))))))))))
(DFunDef false "mergeRun" ((PVar "cmp") (PVar "src") (PVar "dst") (PVar "i") (PVar "iEnd") (PVar "j") (PVar "jEnd") (PVar "k")) (EIf (EBinOp ">=" (EVar "i") (EVar "iEnd")) (EApp (EApp (EApp (EApp (EApp (EVar "copyRun") (EVar "src")) (EVar "dst")) (EVar "j")) (EVar "jEnd")) (EVar "k")) (EIf (EBinOp ">=" (EVar "j") (EVar "jEnd")) (EApp (EApp (EApp (EApp (EApp (EVar "copyRun") (EVar "src")) (EVar "dst")) (EVar "i")) (EVar "iEnd")) (EVar "k")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "mergeStep") (EVar "cmp")) (EVar "src")) (EVar "dst")) (EVar "i")) (EVar "iEnd")) (EVar "j")) (EVar "jEnd")) (EVar "k")))))
(DTypeSig false "mergeStep" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Ordering")))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyCon "Unit")))))))))))
(DFunDef false "mergeStep" ((PVar "cmp") (PVar "src") (PVar "dst") (PVar "i") (PVar "iEnd") (PVar "j") (PVar "jEnd") (PVar "k")) (EMatch (EApp (EApp (EVar "cmp") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "src"))) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "j")) (EVar "src"))) (arm (PCon "Gt") () (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "k")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "j")) (EVar "src"))) (EVar "dst"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "mergeRun") (EVar "cmp")) (EVar "src")) (EVar "dst")) (EVar "i")) (EVar "iEnd")) (EBinOp "+" (EVar "j") (ELit (LInt 1)))) (EVar "jEnd")) (EBinOp "+" (EVar "k") (ELit (LInt 1))))))) (arm PWild () (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "k")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "src"))) (EVar "dst"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "mergeRun") (EVar "cmp")) (EVar "src")) (EVar "dst")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "iEnd")) (EVar "j")) (EVar "jEnd")) (EBinOp "+" (EVar "k") (ELit (LInt 1)))))))))
(DTypeSig false "copyRun" (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit")))))))
(DFunDef false "copyRun" ((PVar "src") (PVar "dst") (PVar "i0") (PVar "iEnd") (PVar "k0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "k")) (EIf (EBinOp ">=" (EVar "i") (EVar "iEnd")) (ELit LUnit) (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "k")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "src"))) (EVar "dst"))) (DoExpr (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "k") (ELit (LInt 1)))))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "k0"))))
(DTypeSig true "find" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyVar "a"))))))
(DFunDef false "find" ((PVar "pred") (PVar "arr")) (EApp (EApp (EApp (EApp (EVar "findGo") (EVar "pred")) (EVar "arr")) (ELit (LInt 0))) (EApp (EVar "arrayLength") (EVar "arr"))))
(DTypeSig false "findGo" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyVar "a"))))))))
(DFunDef false "findGo" ((PVar "pred") (PVar "arr") (PVar "i0") (PVar "n")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "None") (EIf (EApp (EVar "pred") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (EApp (EVar "Some") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig true "findIndex" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "findIndex" ((PVar "pred") (PVar "arr")) (EApp (EApp (EApp (EApp (EVar "findIndexGo") (EVar "pred")) (EVar "arr")) (ELit (LInt 0))) (EApp (EVar "arrayLength") (EVar "arr"))))
(DTypeSig false "findIndexGo" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyCon "Int"))))))))
(DFunDef false "findIndexGo" ((PVar "pred") (PVar "arr") (PVar "i0") (PVar "n")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "None") (EIf (EApp (EVar "pred") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (EApp (EVar "Some") (EVar "i")) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig true "elemIndex" (TyConstrained ((cstr "Eq" (TyVar "a"))) (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "elemIndex" ((PVar "x") (PVar "arr")) (EApp (EApp (EVar "findIndex") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "x")))) (EVar "arr")))
(DTypeSig true "partitionPoint" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyEffect () (Some "e") (TyCon "Int")))))
(DFunDef false "partitionPoint" ((PVar "pred") (PVar "arr")) (EApp (EApp (EApp (EApp (EVar "partitionPointGo") (EVar "pred")) (EVar "arr")) (ELit (LInt 0))) (EApp (EVar "arrayLength") (EVar "arr"))))
(DTypeSig false "partitionPointGo" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyCon "Int")))))))
(DFunDef false "partitionPointGo" ((PVar "pred") (PVar "arr") (PVar "lo0") (PVar "hi0")) (ELetGroup ((lgb "go" (clause ((PVar "lo") (PVar "hi")) (EIf (EBinOp ">=" (EVar "lo") (EVar "hi")) (EVar "lo") (EBlock (DoLet false false (PVar "mid") (EBinOp "+" (EVar "lo") (EBinOp "/" (EBinOp "-" (EVar "hi") (EVar "lo")) (ELit (LInt 2))))) (DoExpr (EIf (EApp (EVar "pred") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "mid")) (EVar "arr"))) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "mid") (ELit (LInt 1)))) (EVar "hi")) (EApp (EApp (EVar "go") (EVar "lo")) (EVar "mid"))))))))) (EApp (EApp (EVar "go") (EVar "lo0")) (EVar "hi0"))))
(DTypeSig true "binarySearch" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "binarySearch" ((PVar "x") (PVar "arr")) (EApp (EApp (EApp (EDictApp "binarySearchOn") (EVar "identity")) (EVar "x")) (EVar "arr")))
(DTypeSig true "binarySearchOn" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "k"))) (TyFun (TyVar "k") (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyCon "Int"))))))))
(DFunDef false "binarySearchOn" ((PVar "key") (PVar "k") (PVar "arr")) (EBlock (DoLet false false (PVar "i") (EApp (EApp (EVar "partitionPoint") (ELam ((PVar "a")) (EBinOp "<" (EApp (EVar "key") (EVar "a")) (EVar "k")))) (EVar "arr"))) (DoExpr (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (EVar "None") (EMatch (EApp (EApp (EMethodRef "compare") (EApp (EVar "key") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")))) (EVar "k")) (arm (PCon "Eq") () (EApp (EVar "Some") (EVar "i"))) (arm PWild () (EVar "None")))))))
(DTypeSig true "binarySearchBy" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Ordering")))) (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyCon "Int")))))))
(DFunDef false "binarySearchBy" ((PVar "cmp") (PVar "x") (PVar "arr")) (EBlock (DoLet false false (PVar "i") (EApp (EApp (EVar "partitionPoint") (ELam ((PVar "a")) (EBinOp "==" (EApp (EApp (EVar "cmp") (EVar "a")) (EVar "x")) (EVar "Lt")))) (EVar "arr"))) (DoExpr (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (EVar "None") (EMatch (EApp (EApp (EVar "cmp") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (EVar "x")) (arm (PCon "Eq") () (EApp (EVar "Some") (EVar "i"))) (arm PWild () (EVar "None")))))))
(DTypeSig true "foldWithIndex" (TyFun (TyFun (TyVar "b") (TyFun (TyCon "Int") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "b"))))) (TyFun (TyVar "b") (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyEffect () (Some "e") (TyVar "b"))))))
(DFunDef false "foldWithIndex" ((PVar "f") (PVar "z") (PVar "arr")) (EApp (EApp (EApp (EApp (EApp (EVar "foldWithIndexGo") (EVar "f")) (EVar "arr")) (ELit (LInt 0))) (EApp (EVar "arrayLength") (EVar "arr"))) (EVar "z")))
(DTypeSig false "foldWithIndexGo" (TyFun (TyFun (TyVar "b") (TyFun (TyCon "Int") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "b"))))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyVar "b") (TyEffect () (Some "e") (TyVar "b"))))))))
(DFunDef false "foldWithIndexGo" ((PVar "f") (PVar "arr") (PVar "i0") (PVar "n") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "acc") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EApp (EApp (EVar "f") (EVar "acc")) (EVar "i")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "acc0"))))
(DTypeSig true "eachWithIndex" (TyFun (TyFun (TyCon "Int") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Unit")))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyEffect () (Some "e") (TyCon "Unit")))))
(DFunDef false "eachWithIndex" ((PVar "f") (PVar "arr")) (EApp (EApp (EApp (EApp (EVar "eachWithIndexGo") (EVar "f")) (EVar "arr")) (ELit (LInt 0))) (EApp (EVar "arrayLength") (EVar "arr"))))
(DTypeSig false "eachWithIndexGo" (TyFun (TyFun (TyCon "Int") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Unit")))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyCon "Unit")))))))
(DFunDef false "eachWithIndexGo" ((PVar "f") (PVar "arr") (PVar "i0") (PVar "n")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (ELit LUnit) (EBlock (DoLet false false PWild (EApp (EApp (EVar "f") (EVar "i")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")))) (DoExpr (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig true "mapWithIndex" (TyFun (TyFun (TyCon "Int") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "b")))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "Array") (TyVar "b"))))))
(DFunDef false "mapWithIndex" ((PVar "f") (PVar "arr")) (EApp (EApp (EVar "arrayMakeWith") (EApp (EVar "arrayLength") (EVar "arr"))) (ELam ((PVar "i")) (EApp (EApp (EVar "f") (EVar "i")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))))))
(DTypeSig true "indexed" (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyApp (TyCon "Array") (TyTuple (TyCon "Int") (TyVar "a")))))
(DFunDef false "indexed" ((PVar "arr")) (EApp (EApp (EVar "mapWithIndex") (ELam ((PVar "i") (PVar "x")) (ETuple (EVar "i") (EVar "x")))) (EVar "arr")))
(DTypeSig false "isSortedArr" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyCon "Bool"))))
(DFunDef false "isSortedArr" ((PVar "arr")) (EApp (EApp (EApp (EDictApp "isSortedArrGo") (EVar "arr")) (ELit (LInt 0))) (EApp (EVar "arrayLength") (EVar "arr"))))
(DTypeSig false "isSortedArrGo" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool"))))))
(DFunDef false "isSortedArrGo" ((PVar "arr") (PVar "i0") (PVar "n")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "True") (EIf (EApp (EApp (EMethodRef "lte") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "arr"))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "False") (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "i0"))))
(DProp false "sortBy ascending and length-preserving" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "fromList") (EVar "xs"))) (DoLet false false (PVar "sorted") (EApp (EApp (EVar "sortBy") (EMethodRef "compare")) (EVar "arr"))) (DoExpr (EBinOp "&&" (EApp (EDictApp "isSortedArr") (EVar "sorted")) (EBinOp "==" (EApp (EMethodRef "length") (EVar "sorted")) (EApp (EMethodRef "length") (EVar "arr")))))))
(DProp false "sortBy idempotent" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "fromList") (EVar "xs"))) (DoLet false false (PVar "sorted") (EApp (EApp (EVar "sortBy") (EMethodRef "compare")) (EVar "arr"))) (DoExpr (EApp (EApp (EMethodRef "eq") (EVar "sorted")) (EApp (EApp (EVar "sortBy") (EMethodRef "compare")) (EVar "sorted"))))))
(DProp false "sortBy stable: equal keys preserve original order" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (ETuple (ELit (LInt 0)) (EVar "x")))) (EVar "xs")))) (DoLet false false (PVar "sorted") (EApp (EApp (EVar "sortBy") (ELam ((PTuple (PVar "k1") PWild) (PTuple (PVar "k2") PWild)) (EApp (EApp (EMethodRef "compare") (EVar "k1")) (EVar "k2")))) (EVar "arr"))) (DoExpr (EApp (EApp (EMethodRef "eq") (EApp (EMethodRef "toList") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "sorted")))) (EVar "xs")))))
(DProp false "makeWith length" ((pp "n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "n'") (EIf (EBinOp "<" (EVar "n") (ELit (LInt 0))) (EBinOp "-" (ELit (LInt 0)) (EVar "n")) (EVar "n"))) (DoExpr (EBinOp "==" (EApp (EMethodRef "length") (EApp (EApp (EVar "makeWith") (EVar "n'")) (ELam ((PVar "i")) (EVar "i")))) (EVar "n'")))))
(DProp false "makeWith element at index 0" ((pp "n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "n'") (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (ELit (LInt 1)) (EVar "n"))) (DoExpr (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EApp (EApp (EVar "makeWith") (EVar "n'")) (ELam ((PVar "i")) (EBinOp "+" (EBinOp "*" (EVar "i") (ELit (LInt 3))) (ELit (LInt 7)))))) (ELit (LInt 7))))))
(DProp false "foldWithIndex matches fold over zip with range" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "fromList") (EVar "xs"))) (DoLet false false (PVar "viaIndex") (EApp (EApp (EApp (EVar "foldWithIndex") (ELam ((PVar "acc") (PVar "i") (PVar "x")) (EBinOp "::" (ETuple (EVar "i") (EVar "x")) (EVar "acc")))) (EListLit)) (EVar "arr"))) (DoLet false false (PVar "viaZip") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "pair")) (EBinOp "::" (EVar "pair") (EVar "acc")))) (EListLit)) (EApp (EApp (EVar "zip") (EApp (EApp (EVar "range") (ELit (LInt 0))) (EApp (EMethodRef "length") (EVar "arr")))) (EVar "arr")))) (DoExpr (EApp (EApp (EMethodRef "eq") (EVar "viaIndex")) (EVar "viaZip")))))
(DProp false "eachWithIndex visits every index once, in order, matching zip with range" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "fromList") (EVar "xs"))) (DoLet false false (PVar "seen") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EApp (EVar "eachWithIndex") (ELam ((PVar "i") (PVar "x")) (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (ETuple (EVar "i") (EVar "x")) (EUnOp "!" (EVar "seen")))))) (EVar "arr"))) (DoLet false false (PVar "viaZip") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "pair")) (EBinOp "::" (EVar "pair") (EVar "acc")))) (EListLit)) (EApp (EApp (EVar "zip") (EApp (EApp (EVar "range") (ELit (LInt 0))) (EApp (EMethodRef "length") (EVar "arr")))) (EVar "arr")))) (DoExpr (EApp (EApp (EMethodRef "eq") (EUnOp "!" (EVar "seen"))) (EVar "viaZip")))))
(DProp false "mapWithIndex with an index-ignoring callback is map" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "fromList") (EVar "xs"))) (DoExpr (EApp (EApp (EMethodRef "eq") (EApp (EApp (EVar "mapWithIndex") (ELam (PWild (PVar "x")) (EBinOp "+" (EVar "x") (ELit (LInt 1))))) (EVar "arr"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (ELit (LInt 1))))) (EVar "arr"))))))
(DProp false "mapWithIndex hands the callback 0..n-1 in order" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "fromList") (EVar "xs"))) (DoExpr (EApp (EApp (EMethodRef "eq") (EApp (EApp (EVar "mapWithIndex") (ELam ((PVar "i") PWild) (EVar "i"))) (EVar "arr"))) (EApp (EApp (EVar "range") (ELit (LInt 0))) (EApp (EMethodRef "length") (EVar "arr")))))))
(DProp false "mapWithIndex agrees with zipWith over range" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "fromList") (EVar "xs"))) (DoExpr (EApp (EApp (EMethodRef "eq") (EApp (EApp (EVar "mapWithIndex") (ELam ((PVar "i") (PVar "x")) (EBinOp "+" (EBinOp "*" (EVar "i") (ELit (LInt 10))) (EVar "x")))) (EVar "arr"))) (EApp (EApp (EApp (EVar "zipWith") (ELam ((PVar "i") (PVar "x")) (EBinOp "+" (EBinOp "*" (EVar "i") (ELit (LInt 10))) (EVar "x")))) (EApp (EApp (EVar "range") (ELit (LInt 0))) (EApp (EMethodRef "length") (EVar "arr")))) (EVar "arr"))))))
(DTypeSig false "isStableKeyedArr" (TyFun (TyApp (TyCon "Array") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "isStableKeyedArr" ((PVar "arr") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EBinOp "-" (EApp (EVar "arrayLength") (EVar "arr")) (ELit (LInt 1)))) (EVar "True") (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (DoLet false false (PVar "b") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "arr"))) (DoExpr (EIf (EBinOp "||" (EBinOp "<" (EApp (EVar "fst") (EVar "a")) (EApp (EVar "fst") (EVar "b"))) (EBinOp "&&" (EBinOp "==" (EApp (EVar "fst") (EVar "a")) (EApp (EVar "fst") (EVar "b"))) (EBinOp "<" (EApp (EVar "snd") (EVar "a")) (EApp (EVar "snd") (EVar "b"))))) (EApp (EApp (EVar "isStableKeyedArr") (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "False")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DProp false "sortBy is stable on keys with many duplicates" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "tagged") (EApp (EApp (EVar "zip") (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (EBinOp "%" (EVar "x") (ELit (LInt 3))))) (EApp (EVar "fromList") (EVar "xs")))) (EApp (EApp (EVar "range") (ELit (LInt 0))) (EApp (EMethodRef "length") (EVar "xs"))))) (DoExpr (EApp (EApp (EVar "isStableKeyedArr") (EApp (EApp (EVar "sortBy") (ELam ((PTuple (PVar "k1") PWild) (PTuple (PVar "k2") PWild)) (EApp (EApp (EMethodRef "compare") (EVar "k1")) (EVar "k2")))) (EVar "tagged"))) (ELit (LInt 0))))))
(DProp false "sort of already-sorted, reversed, and duplicate-heavy input" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "fromList") (EVar "xs"))) (DoLet false false (PVar "sorted") (EApp (EDictApp "sort") (EVar "arr"))) (DoLet false false (PVar "dups") (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (EBinOp "%" (EVar "x") (ELit (LInt 4))))) (EVar "arr"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EMethodRef "eq") (EApp (EDictApp "sort") (EVar "sorted"))) (EVar "sorted")) (EApp (EApp (EMethodRef "eq") (EApp (EDictApp "sort") (EApp (EVar "reverse") (EVar "arr")))) (EVar "sorted"))) (EApp (EDictApp "isSortedArr") (EApp (EDictApp "sort") (EVar "dups")))) (EBinOp "==" (EApp (EMethodRef "length") (EApp (EDictApp "sort") (EVar "dups"))) (EApp (EMethodRef "length") (EVar "arr")))))))
(DProp false "sortOn agrees with sortBy on the same key" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "fromList") (EVar "xs"))) (DoExpr (EApp (EApp (EMethodRef "eq") (EApp (EApp (EDictApp "sortOn") (ELam ((PVar "x")) (EBinOp "%" (EVar "x") (ELit (LInt 5))))) (EVar "arr"))) (EApp (EApp (EVar "sortBy") (ELam ((PVar "a") (PVar "b")) (EApp (EApp (EMethodRef "compare") (EBinOp "%" (EVar "a") (ELit (LInt 5)))) (EBinOp "%" (EVar "b") (ELit (LInt 5)))))) (EVar "arr"))))))
(DProp false "filter agrees with List filter" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "fromList") (EVar "xs"))) (DoExpr (EApp (EApp (EMethodRef "eq") (EApp (EMethodRef "toList") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "x")) (EBinOp "==" (EBinOp "%" (EVar "x") (ELit (LInt 3))) (ELit (LInt 0))))) (EVar "arr")))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "x")) (EBinOp "==" (EBinOp "%" (EVar "x") (ELit (LInt 3))) (ELit (LInt 0))))) (EVar "xs"))))))
(DProp false "filterMap agrees with List filterMap" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "fromList") (EVar "xs"))) (DoLet false false (PVar "f") (ELam ((PVar "x")) (EIf (EBinOp "==" (EBinOp "%" (EVar "x") (ELit (LInt 3))) (ELit (LInt 0))) (EApp (EVar "Some") (EBinOp "*" (EVar "x") (ELit (LInt 2)))) (EVar "None")))) (DoExpr (EApp (EApp (EMethodRef "eq") (EApp (EMethodRef "toList") (EApp (EApp (EMethodRef "filterMap") (EVar "f")) (EVar "arr")))) (EApp (EApp (EMethodRef "filterMap") (EVar "f")) (EVar "xs"))))))
(DProp false "take, drop and sliceClamped agree with an index filter" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "lo" (TyCon "Int")) (pp "hi" (TyCon "Int"))) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "fromList") (EVar "xs"))) (DoLet false false (PVar "pairs") (EApp (EMethodRef "toList") (EApp (EApp (EVar "zip") (EApp (EApp (EVar "range") (ELit (LInt 0))) (EApp (EMethodRef "length") (EVar "arr")))) (EVar "arr")))) (DoLet false false (PVar "inRange") (ELam ((PVar "p")) (EBinOp "&&" (EBinOp ">=" (EApp (EVar "fst") (EVar "p")) (EVar "lo")) (EBinOp "<" (EApp (EVar "fst") (EVar "p")) (EVar "hi"))))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EMethodRef "eq") (EApp (EMethodRef "toList") (EApp (EApp (EApp (EVar "sliceClamped") (EVar "lo")) (EVar "hi")) (EVar "arr")))) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EApp (EMethodRef "filter") (EVar "inRange")) (EVar "pairs")))) (EApp (EApp (EMethodRef "eq") (EApp (EMethodRef "toList") (EApp (EApp (EVar "take") (EVar "lo")) (EVar "arr")))) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "p")) (EBinOp "<" (EApp (EVar "fst") (EVar "p")) (EVar "lo")))) (EVar "pairs"))))) (EApp (EApp (EMethodRef "eq") (EApp (EMethodRef "toList") (EApp (EApp (EVar "drop") (EVar "lo")) (EVar "arr")))) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "p")) (EBinOp ">=" (EApp (EVar "fst") (EVar "p")) (EVar "lo")))) (EVar "pairs"))))))))
(DProp false "partitionPoint (< x) is the lower bound on a sorted array" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "x" (TyCon "Int"))) (EBlock (DoLet false false (PVar "sorted") (EApp (EDictApp "sort") (EApp (EVar "fromList") (EVar "xs")))) (DoLet false false (PVar "i") (EApp (EApp (EVar "partitionPoint") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (EVar "x")))) (EVar "sorted"))) (DoExpr (EBinOp "&&" (EApp (EApp (EDictApp "all") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (EVar "x")))) (EApp (EApp (EVar "take") (EVar "i")) (EVar "sorted"))) (EApp (EApp (EDictApp "all") (ELam ((PVar "$sec$s")) (EBinOp ">=" (EVar "$sec$s") (EVar "x")))) (EApp (EApp (EVar "drop") (EVar "i")) (EVar "sorted")))))))
(DProp false "partitionPoint (<= x) is the upper bound on a sorted array" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "x" (TyCon "Int"))) (EBlock (DoLet false false (PVar "sorted") (EApp (EDictApp "sort") (EApp (EVar "fromList") (EVar "xs")))) (DoLet false false (PVar "i") (EApp (EApp (EVar "partitionPoint") (ELam ((PVar "$sec$s")) (EBinOp "<=" (EVar "$sec$s") (EVar "x")))) (EVar "sorted"))) (DoExpr (EBinOp "&&" (EApp (EApp (EDictApp "all") (ELam ((PVar "$sec$s")) (EBinOp "<=" (EVar "$sec$s") (EVar "x")))) (EApp (EApp (EVar "take") (EVar "i")) (EVar "sorted"))) (EApp (EApp (EDictApp "all") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (EVar "x")))) (EApp (EApp (EVar "drop") (EVar "i")) (EVar "sorted")))))))
(DProp false "partitionPoint stays within 0 and length for a predicate that does not partition" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "fromList") (EVar "xs"))) (DoLet false false (PVar "inRange") (ELam ((PVar "i")) (EBinOp "&&" (EBinOp ">=" (EVar "i") (ELit (LInt 0))) (EBinOp "<=" (EVar "i") (EApp (EMethodRef "length") (EVar "arr")))))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EApp (EVar "inRange") (EApp (EApp (EVar "partitionPoint") (ELam ((PVar "x")) (EBinOp "==" (EBinOp "%" (EVar "x") (ELit (LInt 3))) (ELit (LInt 0))))) (EVar "arr"))) (EApp (EVar "inRange") (EApp (EApp (EVar "partitionPoint") (EVar "isOdd")) (EVar "arr")))) (EApp (EVar "inRange") (EApp (EApp (EVar "partitionPoint") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 0))))) (EApp (EVar "reverse") (EApp (EDictApp "sort") (EVar "arr")))))))))
(DProp false "partitionPoint on empty, one-element, all-true and all-false arrays" ((pp "x" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "fromList") (EVar "xs"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "partitionPoint") (ELam (PWild) (EVar "False"))) (EApp (EVar "fromList") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int"))))) (ELit (LInt 0))) (EBinOp "==" (EApp (EApp (EVar "partitionPoint") (ELam (PWild) (EVar "True"))) (EApp (EVar "fromList") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int"))))) (ELit (LInt 0)))) (EBinOp "==" (EApp (EApp (EVar "partitionPoint") (ELam (PWild) (EVar "True"))) (EApp (EVar "singleton") (EVar "x"))) (ELit (LInt 1)))) (EBinOp "==" (EApp (EApp (EVar "partitionPoint") (ELam (PWild) (EVar "False"))) (EApp (EVar "singleton") (EVar "x"))) (ELit (LInt 0)))) (EBinOp "==" (EApp (EApp (EVar "partitionPoint") (ELam (PWild) (EVar "True"))) (EVar "arr")) (EApp (EMethodRef "length") (EVar "arr")))) (EBinOp "==" (EApp (EApp (EVar "partitionPoint") (ELam (PWild) (EVar "False"))) (EVar "arr")) (ELit (LInt 0)))))))
(DTypeSig false "log2Floor" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "log2Floor" ((PVar "n")) (ELetGroup ((lgb "go" (clause ((PVar "k") (PVar "m")) (EIf (EBinOp "<=" (EVar "m") (ELit (LInt 1))) (EVar "k") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EBinOp "/" (EVar "m") (ELit (LInt 2)))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "n"))))
(DTypeSig false "countingLt" (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "countingLt" ((PVar "calls") (PVar "x") (PVar "y")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1))))) (DoExpr (EBinOp "<" (EVar "y") (EVar "x")))))
(DProp false "partitionPoint calls the predicate at most floor(log2 n) + 2 times" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "x" (TyCon "Int"))) (EBlock (DoLet false false (PVar "sorted") (EApp (EDictApp "sort") (EApp (EVar "fromList") (EVar "xs")))) (DoLet false false (PVar "calls") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false PWild (EApp (EApp (EVar "partitionPoint") (EApp (EApp (EVar "countingLt") (EVar "calls")) (EVar "x"))) (EVar "sorted"))) (DoExpr (EBinOp "<=" (EUnOp "!" (EVar "calls")) (EBinOp "+" (EApp (EVar "log2Floor") (EApp (EApp (EMethodRef "max") (ELit (LInt 1))) (EApp (EMethodRef "length") (EVar "sorted")))) (ELit (LInt 2)))))))
(DProp false "partitionPoint over 100000 elements finds the bound in at most 18 calls" () (EBlock (DoLet false false (PVar "big") (ELit (LInt 100000))) (DoLet false false (PVar "half") (EBinOp "/" (EVar "big") (ELit (LInt 2)))) (DoLet false false (PVar "callBound") (ELit (LInt 18))) (DoLet false false (PVar "calls") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "i") (EApp (EApp (EVar "partitionPoint") (EApp (EApp (EVar "countingLt") (EVar "calls")) (EVar "half"))) (EApp (EApp (EVar "range") (ELit (LInt 0))) (EVar "big")))) (DoExpr (EBinOp "&&" (EBinOp "==" (EVar "i") (EVar "half")) (EBinOp "<=" (EUnOp "!" (EVar "calls")) (EVar "callBound"))))))
