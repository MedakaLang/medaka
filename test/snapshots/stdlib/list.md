# META
source_lines=1947
stages=DESUGAR,MARK
# SOURCE
{- | Operations on lists: sorting, searching, splitting, grouping and zipping.

   A list is an immutable singly linked sequence. Every operation here returns
   a new list and leaves its argument unchanged. Functions that could fail on
   an empty list or an out-of-range index return an `Option` instead of
   panicking.

   The generic container operations (`map`, `filter`, `fold`, `length`, `elem`,
   `sum`, `maximum`, `any`, `all`, and the rest of the `Foldable` and
   `Traversable` interfaces) are defined in the prelude and work on lists
   without an import. This module holds what is specific to lists.

   To choose between a list and an array, see the guide's section on
   [lists, arrays and vectors](../guide/06-working-with-data.md#list-array-and-vector). -}

import core.{Ordering(..), Ord, Debug, Option, Result}

-- # Re-exports

{- | The prelude's own, exported here as well so that `List.filter` and
   `List.filterMap` can be written after `import list`. -}
export import core.{Filterable, filter, filterMap}

-- `impl Eq (List a)`, `impl Ord (List a)` (lexicographic) and the other
-- prelude instances for `List` live in core.mdk beside the interfaces.

-- # Construction

{- | A list holding one element.

   > singleton 5
   [5] -}
export
singleton : a -> List a
singleton a = [a]

{- | The integers from `lo` up to, but not including, `hi`.

   Empty when `lo >= hi`. `[lo..hi]` is the literal form.

   > range 2 5
   [2, 3, 4] -}
export
range : Int -> Int -> List Int
range lo hi = [lo..hi]

-- > range 5 5
-- []
-- > range 5 2
-- []
-- > range 0 1
-- [0]

{- | The integers from `lo` towards `hi` in steps of `step`, stopping before
   `hi`.

   A negative `step` counts down. Empty when `step` is `0` or points away
   from `hi`.

   > rangeStep 0 10 3
   [0, 3, 6, 9]
   > rangeStep 5 0 (-2)
   [5, 3, 1] -}
export
rangeStep : Int -> Int -> Int -> List Int
rangeStep lo hi step
  | step > 0 && lo < hi || step < 0 && lo > hi = lo :: rangeStepFrom lo hi step
  | otherwise = []

-- The rest after `lo`.  A next element past `Int`'s range is past `hi` too.
rangeStepFrom : Int -> Int -> Int -> List Int
rangeStepFrom lo hi step = match checkedAdd lo step
  Some next => rangeStep next hi step
  None => []

-- > rangeStep 0 10 0
-- []
-- > rangeStep 0 10 (-1)
-- []

{- | A list of `n` copies of `x`.

   Empty when `n <= 0`. Safe for large `n`: the call depth grows with
   `log n`, not `n`.

   > replicate 3 0
   [0, 0, 0] -}
export
replicate : Int -> a -> List a
replicate n x = replicateDbl n x

-- > replicate 0 0
-- []
-- > take 3 (replicate 30000 1)
-- [1, 1, 1]

-- `k <= 0` bottoms out at `[]`; otherwise halve `k`, double the halved
-- result, and prepend one more `x` when `k` is odd. `k / 2` shrinks the
-- argument geometrically, so the call chain is `O(log k)` deep.
replicateDbl : Int -> a -> List a
replicateDbl k x =
  if k <= 0 then
    []
  else
    let h = replicateDbl (k / 2) x
    if isEven k then h ++ h else x :: h ++ h

{- | The first `n` results of applying `f` repeatedly, starting from `x`:
   `[x, f x, f (f x), ...]`.

   Empty when `n <= 0`.

   > iterate 4 (n => n * 2) 1
   [1, 2, 4, 8] -}
export
iterate : Int -> (a -> <e> a) -> a -> <e> List a
iterate n f x
  | n <= 0 = []
  | otherwise = x :: iterate (n - 1) f (f x)

-- > iterate 0 (n => n * 2) 1
-- []
-- > iterate 1 (n => n * 2) 1
-- [1]

{- | Builds a list from a seed.

   `gen` is called with the current seed. It returns `Some` of the element to
   emit and the seed to continue from, or `None` to stop.

   > unfold (n => if n > 5 then None else Some (n, n + 1)) 1
   [1, 2, 3, 4, 5] -}
export
unfold : (b -> <e> Option (a, b)) -> b -> <e> List a
unfold gen seed = match gen seed
  None => []
  Some (x, next) => x :: unfold gen next

-- > unfold (n => if n > 0 then None else Some (n, n + 1)) 1
-- []
-- > unfold (n => if n > 0 then None else Some (n, n + 1)) 0
-- [0]

-- # Accessing elements

{- | The first element, or `None` when the list is empty.

   > head [1, 2, 3]
   Some 1
   > head ([] : List Int)
   None -}
export
head : List a -> Option a
head [] = None
head (x :: _) = Some x

{- | Everything after the first element, or `None` when the list is empty.

   > tail [1, 2, 3]
   Some [2, 3]
   > tail [1]
   Some [] -}
export
tail : List a -> Option (List a)
tail [] = None
tail (_ :: xs) = Some xs

-- > tail ([] : List Int)
-- None

{- | The first element and the rest, or `None` when the list is empty.

   > uncons [1, 2, 3]
   Some (1, [2, 3]) -}
export
uncons : List a -> Option (a, List a)
uncons [] = None
uncons (x :: xs) = Some (x, xs)

-- > uncons [1]
-- Some (1, [])
-- > uncons ([] : List Int)
-- None

{- | The last element, or `None` when the list is empty.

   > last [1, 2, 3]
   Some 3 -}
export
last : List a -> Option a
last [] = None
last [x] = Some x
last (_x :: xs) = last xs

-- > last ([] : List Int)
-- None

{- | Everything except the last element, or `None` when the list is empty.

   > init [1, 2, 3]
   Some [1, 2]
   > init [1]
   Some [] -}
export
init : List a -> Option (List a)
init [] = None
init (_x :: []) = Some []
init (x :: xs) = map (x :: _) (init xs)

-- > init ([] : List Int)
-- None

{- | Everything except the last element, then the last element, or `None`
   when the list is empty. The mirror of `uncons`.

   > unsnoc [1, 2, 3]
   Some ([1, 2], 3)
   > unsnoc [1]
   Some ([], 1) -}
export
unsnoc : List a -> Option (List a, a)
unsnoc [] = None
unsnoc (x :: xs) = Some (unsnocChunks [] x xs)

-- Elements a walk visits in one run of calls. The interpreter has no tail-call
-- optimisation and caps the call depth at 25000, so a walk that must reach
-- 100000 elements returns to its chunk loop after this many.
walkChunk : Int
walkChunk = 250

-- Splits the list into reversed chunks (`done` holds them newest first), then
-- joins them, so no call runs deeper than a chunk or the chunk loop.
unsnocChunks : List (List a) -> a -> List a -> (List a, a)
unsnocChunks done x ys = match unsnocRun [] walkChunk x ys
  (cur, final, []) => (unsnocJoin (cur :: done) [], final)
  (cur, newest, rest) => unsnocChunks (cur :: done) newest rest

-- `cur` holds the elements before `x`, newest first; stops after `k` elements.
unsnocRun : List a -> Int -> a -> List a -> (List a, a, List a)
unsnocRun cur _ x [] = (cur, x, [])
unsnocRun cur 0 x ys = (cur, x, ys)
unsnocRun cur k x (y :: ys) = unsnocRun (x :: cur) (k - 1) y ys

unsnocJoin : List (List a) -> List a -> List a
unsnocJoin [] acc = acc
unsnocJoin (chunk :: older) acc = unsnocJoin older (reverseOnto chunk acc)

-- `ys` (a reversed chunk) read back to front, in front of `acc`.
reverseOnto : List a -> List a -> List a
reverseOnto [] acc = acc
reverseOnto (y :: ys) acc = reverseOnto ys (y :: acc)

-- > unsnoc ([] : List Int)
-- None

{- | The element at index `i`, counting from `0`, or `None` when `i` is out
   of range.

   Walks the list from the front, so the cost grows with `i`.

   > get 1 ["a", "b", "c"]
   Some "b"
   > get 5 ["a", "b", "c"]
   None -}
export
get : Int -> List a -> Option a
get _ [] = None
get 0 (x :: _) = Some x
get i (_ :: xs) = get (i - 1) xs

-- > get (-1) [1, 2]
-- None

-- # Transformation

{- | The list in reverse order.

   Safe on long lists.

   > reverse [1, 2, 3]
   [3, 2, 1] -}
export
reverse : List a -> List a
reverse xs = reverseOnto xs []

{- | The list with `sep` placed between each pair of adjacent elements.

   > intersperse 0 [1, 2, 3]
   [1, 0, 2, 0, 3] -}
export
intersperse : a -> List a -> List a
intersperse _ [] = []
intersperse _ [x] = [x]
intersperse sep (x :: xs) = x :: sep :: intersperse sep xs

{- | The inner lists joined into one, with `sep` between each pair.

   > intercalate [0] [[1], [2, 3], [4]]
   [1, 0, 2, 3, 0, 4] -}
export
intercalate : List a -> List (List a) -> List a
intercalate sep xss = flat (intersperse sep xss)

{- | The rows of a list of lists turned into columns.

   Rows may have different lengths. A short row contributes nothing to the
   columns beyond its end.

   > transpose [[1, 2, 3], [4, 5, 6]]
   [[1, 4], [2, 5], [3, 6]]
   > transpose [[1, 2], [3], [4, 5, 6]]
   [[1, 3, 4], [2, 5], [6]] -}
export
transpose : List (List a) -> List (List a)
transpose [] = []
transpose ([] :: xss) = transpose xss
transpose ((x :: xs) :: xss) =
  (x :: filterMap head xss) :: transpose (xs :: filterMap tail xss)

{- | Every subsequence of the list: each subset of its elements, in their
   original order.

   A list of `n` elements has `2^n` subsequences.

   > subsequences [1, 2, 3]
   [[], [1], [2], [1, 2], [3], [1, 3], [2, 3], [1, 2, 3]] -}
export
subsequences : List a -> List (List a)
subsequences [] = [[]]
subsequences (x :: xs) = flatMap (sub => [sub, x :: sub]) (subsequences xs)

{- | Every ordering of the list's elements.

   A list of `n` elements has `n!` permutations. They are produced in
   lexicographic order of the original positions.

   > permutations [1, 2, 3]
   [[1, 2, 3], [1, 3, 2], [2, 1, 3], [2, 3, 1], [3, 1, 2], [3, 2, 1]] -}
export
permutations : List a -> List (List a)
permutations [] = [[]]
permutations xs =
  flatMap ((h, rest) => map (h :: _) (permutations rest)) (selections xs)

-- Each element paired with the list of the others, original order preserved.
selections : List a -> List (a, List a)
selections [] = []
selections (x :: xs) = (x, xs) :: map ((y, ys) => (y, x :: ys)) (selections xs)

{- | Every way to choose `k` elements of the list, each keeping the order the
   elements have in the list.

   `[[]]` when `k` is `0`. Empty when `k` is negative or exceeds the length.
   A list of `n` elements has `n` choose `k` combinations.

   > combinations 2 [1, 2, 3]
   [[1, 2], [1, 3], [2, 3]]
   > combinations 0 [1, 2, 3]
   [[]] -}
export
combinations : Int -> List a -> List (List a)
combinations k xs = combinationsGo k (length xs) xs

-- `n` is the length of the list; a request for more than remains is empty at once.
combinationsGo : Int -> Int -> List a -> List (List a)
combinationsGo k n xs
  | k < 0 || k > n = []
  | k == 0 = [[]]
  | otherwise = match xs
    [] => []
    x :: rest =>
      map (x :: _) (combinationsGo (k - 1) (n - 1) rest)
        ++ combinationsGo k (n - 1) rest

-- > combinations 3 [1, 2]
-- []
-- > combinations (-1) [1, 2]
-- []
-- > combinations 1 ([] : List Int)
-- []
-- > combinations 0 ([] : List Int)
-- [[]]

-- # Folds and scans

{- | Every intermediate value of a left fold, starting with the seed.

   The result is one element longer than the input.

   > scan (acc x => acc + x) 0 [1, 2, 3]
   [0, 1, 3, 6] -}
export
scan : (b -> a -> <e> b) -> b -> List a -> <e> List b
scan _ z [] = [z]
scan f z (x :: xs) = z :: scan f (f z x) xs

{- | Every intermediate value of a right fold, ending with the seed.

   > scanRight (x acc => x + acc) 0 [1, 2, 3]
   [6, 5, 3, 0] -}
export
scanRight : (a -> b -> <e> b) -> b -> List a -> <e> List b
scanRight f z xs = go xs
  where
    go [] = [z]
    go (x :: rest) = match go rest
      q :: qs => f x q :: q :: qs
      [] => [f x z]

{- | A left fold that uses the first element as the seed.

   `None` when the list is empty. `fold` is the form that takes a seed.

   > reduce (x y => x + y) [1, 2, 3, 4]
   Some 10 -}
export
reduce : (a -> a -> <e> a) -> List a -> <e> Option a
reduce _ [] = None
reduce f (x :: xs) = Some (go x xs)
  where
    go acc [] = acc
    go acc (y :: rest) = go (f acc y) rest

-- > reduce (x y => if x > y then x else y) [3, 1, 2]
-- Some 3
-- > reduce (x y => x + y) ([] : List Int)
-- None

{- | The largest element according to `cmp`, or `None` when the list is
   empty.

   When several elements compare equal, the first one wins. `maximum` is the
   form that uses the `Ord` instance.

   > maximumBy (x y => compare (x % 10) (y % 10)) [23, 47, 15]
   Some 47 -}
export
maximumBy : (a -> a -> <e> Ordering) -> List a -> <e> Option a
maximumBy cmp xs = reduce pick xs
  where
    pick a b = match cmp b a
      Gt => b
      _ => a

-- > maximumBy compare ([] : List Int)
-- None

{- | The smallest element according to `cmp`, or `None` when the list is
   empty.

   When several elements compare equal, the first one wins. `minimum` is the
   form that uses the `Ord` instance.

   > minimumBy (x y => compare (x % 10) (y % 10)) [23, 47, 15]
   Some 23 -}
export
minimumBy : (a -> a -> <e> Ordering) -> List a -> <e> Option a
minimumBy cmp xs = reduce pick xs
  where
    pick a b = match cmp b a
      Lt => b
      _ => a

-- > minimumBy compare ([] : List Int)
-- None

{- | The element with the largest `key`, or `None` when the list is empty.

   When several elements have the same largest key, the first one wins, as in
   `maximumBy`. `key` is computed once per element.

   > maximumOn (w => stringLength w) ["a", "ccc", "bb", "ddd"]
   Some "ccc" -}
export
maximumOn : Ord k => (a -> <e> k) -> List a -> <e> Option a
maximumOn key xs =
  let keyed = map (x => (key x, x)) xs
  map snd (maximumBy ((k1, _) (k2, _) => compare k1 k2) keyed)

-- > maximumOn (x => x) ([] : List Int)
-- None

{- | The element with the smallest `key`, or `None` when the list is empty.

   When several elements have the same smallest key, the first one wins, as in
   `minimumBy`. `key` is computed once per element.

   > minimumOn (w => stringLength w) ["ccc", "a", "bb", "d"]
   Some "a" -}
export
minimumOn : Ord k => (a -> <e> k) -> List a -> <e> Option a
minimumOn key xs =
  let keyed = map (x => (key x, x)) xs
  map snd (minimumBy ((k1, _) (k2, _) => compare k1 k2) keyed)

-- > minimumOn (x => x) ([] : List Int)
-- None

-- # Search

{- | The index of the first element satisfying `p`, or `None`.

   > findIndex (x => x > 2) [1, 2, 3, 4]
   Some 2 -}
export
findIndex : (a -> <e> Bool) -> List a -> <e> Option Int
findIndex p xs = go 0 xs
  where
    go _ [] = None
    go i (x :: rest)
      | p x = Some i
      | otherwise = go (i + 1) rest

{- | The indices of every element satisfying `p`.

   > findIndices (x => x > 2) [1, 3, 2, 4]
   [1, 3] -}
export
findIndices : (a -> <e> Bool) -> List a -> <e> List Int
findIndices p xs = go 0 xs []
  where
    go _ [] acc = reverse acc
    go i (x :: rest) acc
      | p x = go (i + 1) rest (i :: acc)
      | otherwise = go (i + 1) rest acc

{- | The last element satisfying `p`, or `None`.

   `p` is tried from the last element backwards and not again after a match.

   > findLast (x => x < 3) [1, 2, 3, 4]
   Some 2
   > findLast (x => x > 9) [1, 2, 3, 4]
   None -}
export
findLast : (a -> <e> Bool) -> List a -> <e> Option a
findLast p xs = find p (reverse xs)

{- | The index of the first element equal to `x`, or `None`.

   > elemIndex 3 [1, 2, 3, 2]
   Some 2 -}
export
elemIndex : Eq a => a -> List a -> Option Int
elemIndex x xs = findIndex (== x) xs

{- | The indices of every element equal to `x`.

   > elemIndices 2 [1, 2, 3, 2]
   [1, 3] -}
export
elemIndices : Eq a => a -> List a -> List Int
elemIndices x xs = findIndices (== x) xs

-- > elemIndices 9 [1, 2, 3]
-- []

{- | The value paired with `key` in an association list, or `None`.

   The first matching pair wins. Each lookup scans the list, so for a large or
   long-lived table use `map.Map` or `hash_map.HashMap`.

   > lookup 2 [(1, "a"), (2, "b")]
   Some "b"
   > lookup 9 [(1, "a"), (2, "b")]
   None -}
export
lookup : Eq k => k -> List (k, v) -> Option v
lookup _ [] = None
lookup key ((k, v) :: rest)
  | key == k = Some v
  | otherwise = lookup key rest

{- | The first `Some` produced by applying `f` to the elements in order, or
   `None`.

   Stops at the first hit, so `f` is not applied to the remaining elements.

   > findMap (x => if x > 2 then Some (x * 10) else None) [1, 2, 3, 4]
   Some 30 -}
export
findMap : (a -> <e> Option b) -> List a -> <e> Option b
findMap _ [] = None
findMap f (x :: rest) = match f x
  Some y => Some y
  None => findMap f rest

-- > findMap (x => if x > 9 then Some x else None) [1, 2, 3]
-- None

-- # Indexed

{- | Like `map`, with `f` also receiving each element's index, counting
   from `0`.

   > mapWithIndex (i x => i * x) [1, 2, 3]
   [0, 2, 6] -}
export
mapWithIndex : (Int -> a -> <e> b) -> List a -> <e> List b
mapWithIndex f xs = go 0 xs
  where
    go _ [] = []
    go i (x :: rest) = f i x :: go (i + 1) rest

-- > mapWithIndex (i x => i + x) [10, 20]
-- [10, 21]

{- | Each element paired with its index, counting from `0`.

   > indexed ["a", "b", "c"]
   [(0, "a"), (1, "b"), (2, "c")] -}
export
indexed : List a -> List (Int, a)
indexed xs = mapWithIndex (i x => (i, x)) xs

{- | A `map` that threads a state value from left to right.

   `f` receives the state and an element, and returns the new state and the
   mapped element. The result is the final state and the mapped list.

   > mapAccum (s x => (s + x, s)) 0 [1, 2, 3]
   (6, [0, 1, 3]) -}
export
mapAccum : (s -> a -> <e> (s, b)) -> s -> List a -> <e> (s, List b)
mapAccum f s xs = mapAccumOnto f s xs []

mapAccumOnto : (s -> a -> <e> (s, b)) ->
  s ->
  List a ->
  List b ->
  <e> (s, List b)
mapAccumOnto _ s [] ys = (s, reverse ys)
mapAccumOnto f s (x :: xs) ys =
  let (s2, y) = f s x
  mapAccumOnto f s2 xs (y :: ys)

{- | Like `mapAccum`, but threads the state from right to left.

   The mapped list keeps the input's order.

   > mapAccumRight (s x => (s + x, s)) 0 [1, 2, 3]
   (6, [5, 3, 0]) -}
export
mapAccumRight : (s -> a -> <e> (s, b)) -> s -> List a -> <e> (s, List b)
mapAccumRight f s xs = go xs
  where
    go [] = (s, [])
    go (x :: rest) =
      let (s2, ys) = go rest
      let (s3, y) = f s2 x
      (s3, y :: ys)

-- # Positional edits

-- All three clamp rather than panic, matching `sliceClamped`/`take`: an index
-- outside the list is a no-op (`insertAt` clamps to the nearer end).

{- | The list with `x` inserted at index `i`, shifting the following elements
   right.

   An index at or below `0` prepends; an index at or beyond the length
   appends.

   > insertAt 1 9 [1, 2, 3]
   [1, 9, 2, 3] -}
export
insertAt : Int -> a -> List a -> List a
insertAt _ x [] = [x]
insertAt i x (y :: rest)
  | i <= 0 = x :: y :: rest
  | otherwise = y :: insertAt (i - 1) x rest

-- > insertAt 0 9 [1, 2]
-- [9, 1, 2]
-- > insertAt 7 9 [1, 2]
-- [1, 2, 9]

{- | The list with the element at index `i` replaced by `x`.

   Unchanged when `i` is out of range.

   > updateAt 1 9 [1, 2, 3]
   [1, 9, 3] -}
export
updateAt : Int -> a -> List a -> List a
updateAt _ _ [] = []
updateAt i x (y :: rest)
  | i < 0 = y :: rest
  | i == 0 = x :: rest
  | otherwise = y :: updateAt (i - 1) x rest

-- > updateAt 7 9 [1, 2]
-- [1, 2]

{- | The list with the element at index `i` replaced by `f` applied to it.

   Unchanged when `i` is out of range, and then `f` is not called.

   > adjustAt (x => x * 10) 1 [1, 2, 3]
   [1, 20, 3] -}
export
adjustAt : (a -> <e> a) -> Int -> List a -> <e> List a
adjustAt _ _ [] = []
adjustAt f i (y :: rest)
  | i < 0 = y :: rest
  | i == 0 = f y :: rest
  | otherwise = y :: adjustAt f (i - 1) rest

-- > adjustAt (x => x * 10) 7 [1, 2]
-- [1, 2]
-- > adjustAt (x => x * 10) (-1) [1, 2]
-- [1, 2]

{- | The list without the element at index `i`.

   Unchanged when `i` is out of range.

   > removeAt 1 [1, 2, 3]
   [1, 3] -}
export
removeAt : Int -> List a -> List a
removeAt _ [] = []
removeAt i (y :: rest)
  | i < 0 = y :: rest
  | i == 0 = rest
  | otherwise = y :: removeAt (i - 1) rest

-- > removeAt 7 [1, 2]
-- [1, 2]

-- # Sublists

{- | The first `n` elements, or the whole list when it has fewer.

   > take 2 [1, 2, 3, 4]
   [1, 2] -}
export
take : Int -> List a -> List a
take _ [] = []
take n (x :: xs)
  | n <= 0 = []
  | otherwise = x :: take (n - 1) xs

{- | Everything after the first `n` elements.

   > drop 2 [1, 2, 3, 4]
   [3, 4] -}
export
drop : Int -> List a -> List a
drop _ [] = []
drop n (xs@(_ :: rest))
  | n <= 0 = xs
  | otherwise = drop (n - 1) rest

{- | The longest prefix whose elements all satisfy `p`.

   > takeWhile (x => x < 3) [1, 2, 3, 1]
   [1, 2] -}
export
takeWhile : (a -> <e> Bool) -> List a -> <e> List a
takeWhile _ [] = []
takeWhile p (x :: xs)
  | p x = x :: takeWhile p xs
  | otherwise = []

-- > takeWhile (x => x < 9) [1, 2, 3]
-- [1, 2, 3]
-- > takeWhile (x => x < 0) [1, 2, 3]
-- []
-- > takeWhile (x => x < 3) ([] : List Int)
-- []

{- | The list without its longest prefix of elements satisfying `p`.

   > dropWhile (x => x < 3) [1, 2, 3, 1]
   [3, 1] -}
export
dropWhile : (a -> <e> Bool) -> List a -> <e> List a
dropWhile _ [] = []
dropWhile p (xs@(x :: rest))
  | p x = dropWhile p rest
  | otherwise = xs

-- > dropWhile (x => x < 9) [1, 2, 3]
-- []
-- > dropWhile (x => x < 0) [1, 2, 3]
-- [1, 2, 3]
-- > dropWhile (x => x < 3) ([] : List Int)
-- []

{- | The longest prefix satisfying `p`, and the rest of the list.

   Equivalent to `(takeWhile p xs, dropWhile p xs)` in one pass.

   > span (x => x < 3) [1, 2, 3, 1]
   ([1, 2], [3, 1]) -}
export
span : (a -> <e> Bool) -> List a -> <e> (List a, List a)
span p xs = go xs []
  where
    go [] acc = (reverse acc, [])
    go (ys@(y :: rest)) acc
      | p y = go rest (y :: acc)
      | otherwise = (reverse acc, ys)

-- > span (x => x < 9) [1, 2, 3]
-- ([1, 2, 3], [])
-- > span (x => x < 0) [1, 2, 3]
-- ([], [1, 2, 3])
-- > span (x => x < 3) ([] : List Int)
-- ([], [])

{- | The prefix before the first element satisfying `p`, and the rest of the
   list.

   The same as `span` with the predicate negated.

   > break (x => x > 2) [1, 2, 3, 1]
   ([1, 2], [3, 1]) -}
export
break : (a -> <e> Bool) -> List a -> <e> (List a, List a)
break p xs = span (x => not (p x)) xs

-- > break (x => x > 9) [1, 2, 3]
-- ([1, 2, 3], [])
-- > break (x => x > 0) [1, 2, 3]
-- ([], [1, 2, 3])
-- > break (x => x > 2) ([] : List Int)
-- ([], [])

{- | The first `n` elements, and the rest of the list.

   Equivalent to `(take n xs, drop n xs)` in one pass.

   > splitAt 2 [1, 2, 3, 4]
   ([1, 2], [3, 4]) -}
export
splitAt : Int -> List a -> (List a, List a)
splitAt _ [] = ([], [])
splitAt n (xs@(x :: rest))
  | n <= 0 = ([], xs)
  | otherwise = let (a, b) = splitAt (n - 1) rest in (x :: a, b)

{- | The elements at indices `[lo, hi)`.

   Indices are clamped to the list, so an out-of-range slice is shorter
   rather than a panic. `xs.[lo..hi]` is the panicking form.

   > sliceClamped 1 3 [10, 20, 30, 40]
   [20, 30] -}
export
sliceClamped : Int -> Int -> List a -> List a
sliceClamped lo hi xs = drop lo (take hi xs)

-- > sliceClamped 5 9 [1, 2]
-- []

{- | The list split into consecutive groups of `n` elements.

   The last group holds whatever remains, so it may be shorter. Empty when
   `n <= 0`.

   > chunks 2 [1, 2, 3, 4, 5]
   [[1, 2], [3, 4], [5]] -}
export
chunks : Int -> List a -> List (List a)
chunks _ [] = []
chunks n (xs@(_ :: _))
  | n <= 0 = []
  | otherwise = take n xs :: chunks n (drop n xs)

-- > chunks 0 [1, 2]
-- []

{- | The last `n` elements, or the whole list when it has fewer.

   Empty when `n <= 0`.

   > takeEnd 2 [1, 2, 3, 4]
   [3, 4] -}
export
takeEnd : Int -> List a -> List a
takeEnd n xs
  | n <= 0 = []
  | otherwise = drop (length xs - n) xs

-- > takeEnd 9 [1, 2]
-- [1, 2]
-- > takeEnd 0 [1, 2]
-- []

{- | Everything except the last `n` elements.

   Empty when `n` is at least the length, and the whole list when `n <= 0`.

   > dropEnd 2 [1, 2, 3, 4]
   [1, 2] -}
export
dropEnd : Int -> List a -> List a
dropEnd n xs
  | n <= 0 = xs
  | otherwise = take (length xs - n) xs

-- > dropEnd 9 [1, 2]
-- []
-- > dropEnd 0 [1, 2]
-- [1, 2]

{- | Every run of `n` neighbouring elements, in order.

   Empty when the list has fewer than `n` elements or when `n <= 0`.

   > windows 2 [1, 2, 3, 4]
   [[1, 2], [2, 3], [3, 4]]
   > windows 5 [1, 2, 3]
   [] -}
export
windows : Int -> List a -> List (List a)
windows n xs
  | n <= 0 = []
  | otherwise = windowsGo n xs

windowsGo : Int -> List a -> List (List a)
windowsGo n xs =
  let w = take n xs
  if length w < n then [] else w :: windowsGo n (drop 1 xs)

-- > windows 1 [1, 2]
-- [[1], [2]]
-- > windows 0 [1, 2]
-- []
-- > windows 2 ([] : List Int)
-- []

{- | The list without its longest suffix of elements satisfying `p`.

   > dropWhileEnd (x => x == 0) [1, 2, 0, 0]
   [1, 2] -}
export
dropWhileEnd : (a -> <e> Bool) -> List a -> <e> List a
dropWhileEnd p xs = reverse (dropWhile p (reverse xs))

-- > dropWhileEnd (x => x == 0) [0, 1, 0]
-- [0, 1]
-- > dropWhileEnd (x => x == 0) [0, 0]
-- []

{- | The longest suffix whose elements all satisfy `p`.

   > takeWhileEnd (x => x > 1) [1, 2, 3]
   [2, 3] -}
export
takeWhileEnd : (a -> <e> Bool) -> List a -> <e> List a
takeWhileEnd p xs = reverse (takeWhile p (reverse xs))

-- > takeWhileEnd (x => x > 9) [1, 2, 3]
-- []
-- > takeWhileEnd (x => x > 0) [1, 2]
-- [1, 2]

{- | The list split at every occurrence of the separator `sep`, with the
   separators removed.

   An empty separator yields the whole list as the only piece. This is the
   list form of `string.split`; `splitAt` is the positional split.

   > split [0] [1, 0, 2, 0, 3]
   [[1], [2], [3]]
   > split [0] [0, 1]
   [[], [1]] -}
export
split : Eq a => List a -> List a -> List (List a)
split [] xs = [xs]
split sep xs = go xs
  where
    sepLen = length sep
    go ys = match findSub 0 ys
      None => [ys]
      Some i => take i ys :: go (drop (i + sepLen) ys)
    findSub i ys
      | startsWith sep ys = Some i
      | otherwise = findSubTail i ys
    findSubTail _ [] = None
    findSubTail i (_ :: rest) = findSub (i + 1) rest

-- > split [0, 0] [1, 0, 0, 2]
-- [[1], [2]]
-- > split [9] [1, 2]
-- [[1, 2]]

-- # Sublist predicates

-- `startsWith`/`endsWith` mirror `string.startsWith`/`endsWith` (same
-- needle-first argument order) rather than Haskell's isPrefixOf family.
-- The third member is `containsSub`, not `contains`: a reader who meets
-- `contains : List a -> List a -> Bool` expects membership, and the type
-- cannot warn them otherwise.

{- | Whether the second list begins with the first.

   Every list begins with the empty list. `elem` is the test for a single
   element.

   > startsWith [1, 2] [1, 2, 3]
   True
   > startsWith [2, 3] [1, 2, 3]
   False -}
export
startsWith : Eq a => List a -> List a -> Bool
startsWith [] _ = True
startsWith _prefix [] = False
startsWith (p :: ps) (x :: xs) = p == x && startsWith ps xs

-- > startsWith ([] : List Int) [1]
-- True

{- | Whether the list ends with `suffix`.

   > endsWith [2, 3] [1, 2, 3]
   True
   > endsWith [1, 2] [1, 2, 3]
   False -}
export
endsWith : Eq a => List a -> List a -> Bool
endsWith suffix xs = startsWith (reverse suffix) (reverse xs)

{- | The second list after the first is removed from its front, or `None` when
   it does not begin with the first.

   Every list begins with the empty list, so an empty prefix returns the list
   unchanged. `string.stripPrefix` is the string form.

   > stripPrefix [1, 2] [1, 2, 3]
   Some [3]
   > stripPrefix [2] [1, 2, 3]
   None -}
export
stripPrefix : Eq a => List a -> List a -> Option (List a)
stripPrefix [] xs = Some xs
stripPrefix _prefix [] = None
stripPrefix (p :: ps) (x :: xs)
  | p == x = stripPrefix ps xs
  | otherwise = None

-- > stripPrefix [1, 2, 3] [1, 2]
-- None
-- > stripPrefix [1, 2] [1, 2]
-- Some []

{- | The list after `suffix` is removed from its end, or `None` when it does
   not end with `suffix`.

   An empty `suffix` returns the list unchanged.

   > stripSuffix [2, 3] [1, 2, 3]
   Some [1]
   > stripSuffix [2] [1, 2, 3]
   None -}
export
stripSuffix : Eq a => List a -> List a -> Option (List a)
stripSuffix suffix xs = map reverse (stripPrefix (reverse suffix) (reverse xs))

-- > stripSuffix [1, 2, 3] [2, 3]
-- None
-- > stripSuffix [1, 2] [1, 2]
-- Some []

{- | Whether `sub` occurs as a contiguous run anywhere in the list.

   The scan costs `O(n * m)`. For text, `string.contains` is faster.

   > containsSub [2, 3] [1, 2, 3, 4]
   True
   > containsSub [2, 4] [1, 2, 3, 4]
   False -}
export
containsSub : Eq a => List a -> List a -> Bool
containsSub sub [] = startsWith sub []
containsSub sub (xs@(_ :: rest))
  | startsWith sub xs = True
  | otherwise = containsSub sub rest

-- > containsSub ([] : List Int) [1]
-- True

-- # Sorting

{- | The list sorted by `cmp`.

   The sort is stable: elements that compare equal keep their original
   order. It costs `O(n log n)`.

   > sortBy (x y => compare y x) [3, 1, 2]
   [3, 2, 1] -}
export
sortBy : (a -> a -> <e> Ordering) -> List a -> <e> List a
sortBy cmp (xs@(first :: _ :: _)) =
  let arr = arrayFromList xs
  let n = arrayLength arr
  let bounds = arrayMake (n / sortMinRun + 2) 0
  let runs = sortFindRuns cmp arr n bounds
  let sorted = sortMergePasses cmp arr (arrayMake n first) bounds runs
  sortToList sorted (n - 1) []
sortBy _ xs = xs

-- > sortBy compare ([] : List Int)
-- []
-- > sortBy compare [7]
-- [7]
-- > sortBy compare [1, 1, 1]
-- [1, 1, 1]
-- > sortBy compare [1, 2, 3, 2, 1]
-- [1, 1, 2, 2, 3]

-- A run found shorter than this is extended by insertion; so every run but the
-- last is at least this long, whatever the comparator answers, which bounds the
-- run count (and so the size of the boundary array) by `n / sortMinRun + 1`.
sortMinRun : Int
sortMinRun = 12

-- Splits `arr` into sorted runs in place and records where each starts in
-- `bounds`, with `n` after the last; returns the number of runs.
-- The sort bounds its indices with comparisons and not with `min` and `max`:
-- those are methods of `Ord Int`, and a Wasm program that reaches the sort
-- would carry the dictionary and both defaults for every `Ord` instance.
sortFindRuns : (a -> a -> <e> Ordering) ->
  Array a ->
  Int ->
  Array Int ->
  <e> Int
sortFindRuns cmp arr n bounds = go 0 0
  where
    go lo count =
      if lo >= n then
        arraySetUnsafe count n bounds
        count
      else
        let hi = sortExtendRun cmp arr n lo (sortRunEnd cmp arr n lo)
        arraySetUnsafe count lo bounds
        go hi (count + 1)

-- The end of the run that starts at `lo`: the longest non-decreasing prefix of
-- `arr[lo, n)`, or the longest strictly descending one, which is reversed in
-- place. Strictness keeps equal elements in their input order.
sortRunEnd : (a -> a -> <e> Ordering) -> Array a -> Int -> Int -> <e> Int
sortRunEnd cmp arr n lo =
  if lo + 1 >= n then
    n
  else if sortGtAt cmp arr (lo + 1) then
    sortReversed arr lo (sortDescEnd cmp arr n (lo + 2))
  else
    sortAscEnd cmp arr n (lo + 2)

-- The first index from `i0` on that does not continue a non-decreasing run.
sortAscEnd : (a -> a -> <e> Ordering) -> Array a -> Int -> Int -> <e> Int
sortAscEnd cmp arr n i0 = go i0
  where
    go i = if i >= n then n else if sortGtAt cmp arr i then i else go (i + 1)

-- The first index from `i0` on that does not continue a strictly descending run.
sortDescEnd : (a -> a -> <e> Ordering) -> Array a -> Int -> Int -> <e> Int
sortDescEnd cmp arr n i0 = go i0
  where
    go i = if i >= n then n else if sortGtAt cmp arr i then go (i + 1) else i

-- Whether `arr[i - 1]` compares greater than `arr[i]`.
sortGtAt : (a -> a -> <e> Ordering) -> Array a -> Int -> <e> Bool
sortGtAt cmp arr i =
  match cmp (arrayGetUnsafe (i - 1) arr) (arrayGetUnsafe i arr)
    Gt => True
    _ => False

-- Reverses `arr[lo, hi)` in place and returns `hi`.
sortReversed : Array a -> Int -> Int -> Int
sortReversed arr lo hi =
  sortReverseRange arr lo (hi - 1)
  hi

-- Reverses `arr[i..=j]` in place.
sortReverseRange : Array a -> Int -> Int -> Unit
sortReverseRange arr i j =
  if i >= j then
    ()
  else
    let x = arrayGetUnsafe i arr
    arraySetUnsafe i (arrayGetUnsafe j arr) arr
    arraySetUnsafe j x arr
    sortReverseRange arr (i + 1) (j - 1)

-- `arr[lo, hi)` is sorted; inserts the elements after it one by one until the
-- run is `sortMinRun` long or `arr` ends at `n`, and returns where the run ends.
-- An element moves left only past strictly greater ones, so the sort stays stable.
sortExtendRun : (a -> a -> <e> Ordering) ->
  Array a ->
  Int ->
  Int ->
  Int ->
  <e> Int
sortExtendRun cmp arr n lo hi = go hi
  where
    go i =
      if i >= n || i >= lo + sortMinRun then
        i
      else
        sortInsert cmp arr lo i (arrayGetUnsafe i arr)
        go (i + 1)

sortInsert : (a -> a -> <e> Ordering) -> Array a -> Int -> Int -> a -> <e> Unit
sortInsert cmp arr lo j0 x = go j0
  where
    go j =
      if j <= lo then
        arraySetUnsafe j x arr
      else
        let prev = arrayGetUnsafe (j - 1) arr
        match cmp prev x
          Gt =>
            arraySetUnsafe j prev arr
            go (j - 1)
          _ => arraySetUnsafe j x arr

-- Merges adjacent runs from one buffer into the other and swaps their roles
-- until a single run is left; returns the buffer holding it. `bounds` is
-- rewritten in place for each pass: pair `p` reads three slots from `2 * p` on
-- and writes slot `p`, which is never ahead of a slot still to be read.
sortMergePasses : (a -> a -> <e> Ordering) ->
  Array a ->
  Array a ->
  Array Int ->
  Int ->
  <e> Array a
sortMergePasses cmp src0 dst0 bounds runs0 = go src0 dst0 runs0
  where
    go src dst runs =
      if runs <= 1 then
        src
      else
        sortMergePass cmp src dst bounds runs
        go dst src ((runs + 1) / 2)

sortMergePass : (a -> a -> <e> Ordering) ->
  Array a ->
  Array a ->
  Array Int ->
  Int ->
  <e> Unit
sortMergePass cmp src dst bounds runs = go 0
  where
    go p =
      let i = p * 2
      if i >= runs then
        arraySetUnsafe p (arrayGetUnsafe runs bounds) bounds
      else
        let lo = arrayGetUnsafe i bounds
        let mid = arrayGetUnsafe (i + 1) bounds
        -- An odd run out has no partner: its pair ends where it does.
        let hi = arrayGetUnsafe (if i + 1 == runs then runs else i + 2) bounds
        sortMergePair cmp src dst lo mid hi
        arraySetUnsafe p lo bounds
        go (p + 1)

-- Merges the sorted `src[lo, mid)` and `src[mid, hi)` into `dst[lo, hi)`. When
-- the left run's last element is not greater than the right run's first, the
-- merge is a plain copy.
sortMergePair : (a -> a -> <e> Ordering) ->
  Array a ->
  Array a ->
  Int ->
  Int ->
  Int ->
  <e> Unit
sortMergePair cmp src dst lo mid hi =
  if mid >= hi || not (sortGtAt cmp src mid) then
    arrayBlit src lo dst lo (hi - lo)
  else
    sortMergeRuns cmp src dst mid hi lo mid lo

-- Merges `src[i0, mid)` and `src[j0, hi)` into `dst` from index `k0` on.
sortMergeRuns : (a -> a -> <e> Ordering) ->
  Array a ->
  Array a ->
  Int ->
  Int ->
  Int ->
  Int ->
  Int ->
  <e> Unit
sortMergeRuns cmp src dst mid hi i0 j0 k0 = go i0 j0 k0
  where
    go i j k =
      if i >= mid then
        arrayBlit src j dst k (hi - j)
      else if j >= hi then
        arrayBlit src i dst k (mid - i)
      else match cmp (arrayGetUnsafe i src) (arrayGetUnsafe j src)
        Gt =>
          arraySetUnsafe k (arrayGetUnsafe j src) dst
          go i (j + 1) (k + 1)
        _ =>
          arraySetUnsafe k (arrayGetUnsafe i src) dst
          go (i + 1) j (k + 1)

-- `arr[0..=i]` consed onto `acc`.
sortToList : Array a -> Int -> List a -> List a
sortToList arr i acc =
  if i < 0 then acc else sortToList arr (i - 1) (arrayGetUnsafe i arr :: acc)

{- | The list sorted in ascending order.

   The sort is stable.

   > sort [3, 1, 2, 1]
   [1, 1, 2, 3] -}
export
sort : Ord a => List a -> List a
sort xs = sortBy compare xs

{- | Whether every element is related to the next by `rel`.

   `True` for an empty or one-element list. The relation is a `Bool`, not an
   `Ordering`, so strictly ascending is `isSortedBy (<)`. An effectful `rel` is
   called on adjacent pairs from left to right and not again after the first
   `False`.

   > isSortedBy (<) [1, 2, 2]
   False
   > isSortedBy (>=) [3, 2, 2, 1]
   True -}
export
isSortedBy : (a -> a -> <e> Bool) -> List a -> <e> Bool
isSortedBy _ [] = True
isSortedBy rel (x :: rest) = isSortedByChunks rel x rest

-- One chunk at a time (`walkChunk` calls deep), so a long list stays within the
-- interpreter's call depth.
isSortedByChunks : (a -> a -> <e> Bool) -> a -> List a -> <e> Bool
isSortedByChunks rel prev ys = match isSortedByRun rel walkChunk prev ys
  (False, _, _) => False
  (True, _, []) => True
  (True, newest, rest) => isSortedByChunks rel newest rest

-- Whether `prev` and the next `k` elements ascend by `rel`, with the last one
-- reached and the elements after it.
isSortedByRun : (a -> a -> <e> Bool) ->
  Int ->
  a ->
  List a ->
  <e> (Bool, a, List a)
isSortedByRun _ _ prev [] = (True, prev, [])
isSortedByRun _ 0 prev ys = (True, prev, ys)
isSortedByRun rel k prev (y :: ys) =
  if rel prev y then isSortedByRun rel (k - 1) y ys else (False, prev, [])

-- > isSortedBy (<) [1, 2, 3]
-- True
-- > isSortedBy (<) ([] : List Int)
-- True
-- > isSortedBy (<) [7]
-- True

{- | Whether each element is less than or equal to the next.

   Equal neighbours are allowed. `True` for an empty or one-element list.

   > isSorted [1, 2, 2, 3]
   True
   > isSorted [2, 1]
   False -}
export
isSorted : Ord a => List a -> Bool
isSorted xs = isSortedBy lte xs

-- > isSorted ([] : List Int)
-- True

{- | A value ordered in reverse.

   Comparing two `Down` values compares the wrapped values the other way
   round, so `Down 1 > Down 2`. Use it in a sort key to sort descending.

   > Down 1 > Down 2
   True
   > sort [Down 1, Down 3, Down 2]
   [Down 3, Down 2, Down 1] -}
public export data Down a = Down a deriving (Eq, Debug)

export impl Ord (Down a) requires Ord a where
  compare (Down a) (Down b) = compare b a

{- | The list sorted in ascending order of `key`.

   `key` is computed once per element, so it may be expensive. The sort is
   stable. Wrap a key in `Down` to sort that part descending.

   > sortOn (x => Down x) [1, 3, 2]
   [3, 2, 1]
   > sortOn (r => (Down (snd r), fst r)) [("b", 1), ("a", 2), ("c", 2)]
   [("a", 2), ("c", 2), ("b", 1)] -}
export
sortOn : Ord b => (a -> <e> b) -> List a -> <e> List a
sortOn key xs =
  let decorated = map (x => (key x, x)) xs
  map snd (sortBy ((k1, _) (k2, _) => compare k1 k2) decorated)

{- | The list with duplicate elements removed.

   The first occurrence of each element is kept, in its original position.
   It costs `O(n log n)`. An element type without `Ord` takes `uniqueBy (==)`.

   > unique [3, 1, 3, 2, 1]
   [3, 1, 2] -}
export
unique : Ord a => List a -> List a
unique xs = uniqueOn identity xs

-- > unique ([] : List Int)
-- []
-- > unique ["b", "a", "b"]
-- ["b", "a"]

{- | The list with one element kept for each `key`: the first that has it.

   The kept elements stay in their original order. It costs `O(n log n)`, and
   `key` is computed once per element.

   > uniqueOn (word => stringLength word) ["a", "bb", "c", "dd", "eee"]
   ["a", "bb", "eee"] -}
export
uniqueOn : Ord k => (a -> <e> k) -> List a -> <e> List a
uniqueOn key xs =
  let keyed = mapWithIndex (i x => (key x, (i, x))) xs
  let firsts = firstOfEachKey (sortBy ((k1, _) (k2, _) => compare k1 k2) keyed)
  if length firsts == length xs then
    xs
  else
    map
      (entry => snd (snd entry))
      (sortBy ((_, (i, _)) (_, (j, _)) => compare i j) firsts)

-- The first entry of each run of equal keys. [sorted] is in key order, and
-- entries of one key are in their original order, since `sortBy` is stable.
firstOfEachKey : Ord k => List (k, v) -> List (k, v)
firstOfEachKey [] = []
firstOfEachKey (first :: rest) =
  first :: firstOfEachKey (dropWhile (entry => sameKey first entry) rest)

sameKey : Ord k => (k, v) -> (k, v) -> Bool
sameKey (k1, _) (k2, _) = match compare k1 k2
  Eq => True
  _ => False

{- | The list with duplicates removed, where `same` decides which elements
   are duplicates.

   The first occurrence is kept. It costs `O(n^2)`; `unique` and `uniqueOn`
   cost `O(n log n)` when the elements, or a key of them, have an order.

   > uniqueBy (x y => x % 3 == y % 3) [1, 4, 2, 5, 3]
   [1, 2, 3] -}
export
uniqueBy : (a -> a -> <e> Bool) -> List a -> <e> List a
uniqueBy same xs = go xs []
  where
    go [] _ = []
    go (x :: rest) seen
      | any (s => same x s) seen = go rest seen
      | otherwise = x :: go rest (x :: seen)

{- | The list without the first element that `same` matches against `x`.

   Unchanged when nothing matches.

   > deleteBy (x y => x == y) 2 [1, 2, 3, 2]
   [1, 3, 2] -}
export
deleteBy : (a -> a -> <e> Bool) -> a -> List a -> <e> List a
deleteBy same x xs = go xs
  where
    go [] = []
    go (y :: rest)
      | same x y = rest
      | otherwise = y :: go rest

{- | The list without the first occurrence of `x`.

   Unchanged when `x` is absent. `filter (/= x)` removes every occurrence.

   > delete 2 [1, 2, 3, 2]
   [1, 3, 2] -}
export
delete : Eq a => a -> List a -> List a
delete x xs = deleteBy (==) x xs

-- > delete 9 [1, 2]
-- [1, 2]

-- Set-like operations (`union`, `difference` and intersection) are deliberately
-- absent: an `Eq`-based list version is `O(n*m)`, and `set.Set` already does
-- each in `O(n log m)` with the same semantics.  Reach for `set`, or
-- `hash_set` when the element is `Hashable`.

-- # Grouping

{- | The list split into runs of adjacent elements that `same` considers
   equivalent.

   To collect the elements that share a key, wherever they are in the list, use
   [`map.groupOn`](map.md#groupon).

   > groupBy (x y => x == y) [1, 1, 2, 3, 3, 3]
   [[1, 1], [2], [3, 3, 3]] -}
export
groupBy : (a -> a -> <e> Bool) -> List a -> <e> List (List a)
groupBy _ [] = []
groupBy same (x :: xs) =
  let (grp, rest) = span (y => same x y) xs
  (x :: grp) :: groupBy same rest

{- | The list split into runs of adjacent equal elements.

   > group [1, 1, 2, 3, 3]
   [[1, 1], [2], [3, 3]] -}
export
group : Eq a => List a -> List (List a)
group xs = groupBy (==) xs

{- | The elements satisfying `p`, and the elements that do not.

   Both parts keep the input's order.

   > partition (x => x > 2) [1, 2, 3, 4]
   ([3, 4], [1, 2]) -}
export
partition : (a -> <e> Bool) -> List a -> <e> (List a, List a)
partition p xs = partitionOnto p xs [] []

partitionOnto : (a -> <e> Bool) ->
  List a ->
  List a ->
  List a ->
  <e> (List a, List a)
partitionOnto _ [] yes no = (reverse yes, reverse no)
partitionOnto p (x :: xs) yes no
  | p x = partitionOnto p xs (x :: yes) no
  | otherwise = partitionOnto p xs yes (x :: no)

{- | The values inside the `Some`s, with the `None`s dropped.

   > somes [Some 1, None, Some 3]
   [1, 3] -}
export
somes : List (Option a) -> List a
somes [] = []
somes ((Some x) :: rest) = x :: somes rest
somes (None :: rest) = somes rest

-- > somes ([] : List (Option Int))
-- []

{- | The values inside the `Ok`s, with the `Err`s dropped.

   > oks [Ok 1, Err "boom", Ok 3]
   [1, 3] -}
export
oks : List (Result e a) -> List a
oks [] = []
oks ((Ok x) :: rest) = x :: oks rest
oks ((Err _) :: rest) = oks rest

{- | The values inside the `Err`s, with the `Ok`s dropped.

   > errs [Ok 1, Err "boom", Ok 3]
   ["boom"] -}
export
errs : List (Result e a) -> List e
errs [] = []
errs ((Err e) :: rest) = e :: errs rest
errs ((Ok _) :: rest) = errs rest

{- | The `Err` values and the `Ok` values, as two lists.

   > partitionResults [Ok 1, Err "boom", Ok 3]
   (["boom"], [1, 3]) -}
export
partitionResults : List (Result e a) -> (List e, List a)
partitionResults rs = partitionResultsOnto rs [] []

partitionResultsOnto : List (Result e a) -> List e -> List a -> (List e, List a)
partitionResultsOnto [] es xs = (reverse es, reverse xs)
partitionResultsOnto ((Ok x) :: rest) es xs =
  partitionResultsOnto rest es (x :: xs)
partitionResultsOnto ((Err e) :: rest) es xs =
  partitionResultsOnto rest (e :: es) xs

{- | Each distinct element paired with the number of times it occurs.

   Elements appear in the order they were first seen. Needs only `Eq`, so it
   suits few distinct elements; for many, count into a `map.Map` or
   `hash_map.HashMap`.

   > tally [1, 2, 1, 3, 1, 2]
   [(1, 3), (2, 2), (3, 1)] -}
export
tally : Eq a => List a -> List (a, Int)
tally xs = go xs []
  where
    go [] acc = acc
    go (x :: rest) acc = go rest (bump x acc)
    bump x [] = [(x, 1)]
    bump x ((k, c) :: kvs)
      | k == x = (k, c + 1) :: kvs
      | otherwise = (k, c) :: bump x kvs

-- # Zipping

{- | The elements of two lists paired up by position.

   The result is as long as the shorter input. Extra elements of the longer
   one are dropped; `zipExact` refuses lists of different lengths instead.

   > zip [1, 2, 3] [10, 20]
   [(1, 10), (2, 20)] -}
export
zip : List a -> List b -> List (a, b)
zip [] _ = []
zip _ [] = []
zip (x :: xs) (y :: ys) = (x, y) :: zip xs ys

-- > zip ([] : List Int) [1, 2]
-- []

{- | The elements of two lists paired up by position, as long as the longer
   list.

   Where one list runs out, `a` stands in for its missing elements if it is the
   first list, and `b` if it is the second.

   > zipLongest 0 "-" [1, 2, 3] ["a"]
   [(1, "a"), (2, "-"), (3, "-")]
   > zipLongest 0 "-" [1] ["a", "b"]
   [(1, "a"), (0, "b")] -}
export
zipLongest : a -> b -> List a -> List b -> List (a, b)
zipLongest a b xs ys = go xs ys
  where
    go [] rest = map (y => (a, y)) rest
    go rest [] = map (x => (x, b)) rest
    go (x :: xs2) (y :: ys2) = (x, y) :: go xs2 ys2

-- > zipLongest 0 "-" ([] : List Int) ([] : List String)
-- []

{- | The elements of three lists grouped into triples by position.

   The result is as long as the shortest input.

   > zip3 [1, 2] [3, 4] [5, 6]
   [(1, 3, 5), (2, 4, 6)] -}
export
zip3 : List a -> List b -> List c -> List (a, b, c)
zip3 [] _ _ = []
zip3 _ [] _ = []
zip3 _ _ [] = []
zip3 (x :: xs) (y :: ys) (z :: zs) = (x, y, z) :: zip3 xs ys zs

-- > zip3 [1, 2, 3] [4, 5] [6]
-- [(1, 4, 6)]

{- | The elements of two lists combined by position with `f`.

   The result is as long as the shorter input; `zipWithExact` refuses lists
   of different lengths instead. `zip` is `zipWith` with a pairing function.

   > zipWith (x y => x + y) [1, 2, 3] [10, 20, 30]
   [11, 22, 33] -}
export
zipWith : (a -> b -> <e> c) -> List a -> List b -> <e> List c
zipWith _ [] _ = []
zipWith _ _ [] = []
zipWith f (x :: xs) (y :: ys) = f x y :: zipWith f xs ys

-- > zipWith (x y => x * y) [1, 2, 3, 4] [10, 20]
-- [10, 40]

{- | The elements of two lists paired up by position, or `None` when their
   lengths differ.

   > zipExact [1, 2] ["a", "b"]
   Some [(1, "a"), (2, "b")]
   > zipExact [1, 2, 3] ["a", "b"]
   None -}
export
zipExact : List a -> List b -> Option (List (a, b))
zipExact xs ys = if length xs == length ys then Some (zip xs ys) else None

{- | The elements of two lists combined by position with `f`, or `None` when
   their lengths differ.

   The lengths are compared first, so `f` is not called on lists of
   different lengths.

   > zipWithExact (x y => x + y) [1, 2] [10, 20]
   Some [11, 22]
   > zipWithExact (x y => x + y) [1] [10, 20]
   None -}
export
zipWithExact : (a -> b -> <e> c) -> List a -> List b -> <e> Option (List c)
zipWithExact f xs ys =
  if length xs == length ys then Some (zipWith f xs ys) else None

{- | The elements of four lists grouped into 4-tuples by position.

   The result is as long as the shortest input.

   > zip4 [1, 2] [3, 4] [5, 6] [7, 8]
   [(1, 3, 5, 7), (2, 4, 6, 8)] -}
export
zip4 : List a -> List b -> List c -> List d -> List (a, b, c, d)
zip4 [] _ _ _ = []
zip4 _ [] _ _ = []
zip4 _ _ [] _ = []
zip4 _ _ _ [] = []
zip4 (w :: ws) (x :: xs) (y :: ys) (z :: zs) = (w, x, y, z) :: zip4 ws xs ys zs

-- > zip4 [1, 2] [3] [5, 6] [7, 8]
-- [(1, 3, 5, 7)]

{- | The elements of three lists combined by position with `f`.

   The result is as long as the shortest input.

   > zipWith3 (x y z => x + y + z) [1, 2] [10, 20] [100, 200]
   [111, 222] -}
export
zipWith3 : (a -> b -> c -> <e> d) -> List a -> List b -> List c -> <e> List d
zipWith3 _ [] _ _ = []
zipWith3 _ _ [] _ = []
zipWith3 _ _ _ [] = []
zipWith3 f (x :: xs) (y :: ys) (z :: zs) = f x y z :: zipWith3 f xs ys zs

-- > zipWith3 (x y z => x + y + z) [1, 2, 3] [10, 20] [100]
-- [111]

{- | A list of pairs separated into a pair of lists. The inverse of `zip`.

   > unzip [(1, 2), (3, 4)]
   ([1, 3], [2, 4]) -}
export
unzip : List (a, b) -> (List a, List b)
unzip [] = ([], [])
unzip ((x, y) :: xys) = let (xs, ys) = unzip xys in (x :: xs, y :: ys)

-- > unzip ([] : List (Int, Int))
-- ([], [])

{- | A list of triples separated into three lists. The inverse of `zip3`.

   > unzip3 [(1, 2, 3), (4, 5, 6)]
   ([1, 4], [2, 5], [3, 6]) -}
export
unzip3 : List (a, b, c) -> (List a, List b, List c)
unzip3 [] = ([], [], [])
unzip3 ((x, y, z) :: rest) =
  let (xs, ys, zs) = unzip3 rest in (x :: xs, y :: ys, z :: zs)

-- > unzip3 ([] : List (Int, Int, Int))
-- ([], [], [])

-- `traverse`/`sequence` are `Traversable` interface methods in core.mdk, with
-- the `List` instance beside them.

-- ── Properties (executed by `medaka test`) ──────────────────────────────────

-- The double reverse is the property subject: `xs` in its place would make
-- `eq xs xs` a tautology, so the prop keeps both reversals.
-- lint-disable-next-line rule-double-reverse
prop "reverse is an involution" (xs : List Int) = eq (reverse (reverse xs)) xs

prop "take n ++ drop n recovers the list" (n : Int) (xs : List Int) =
  eq (take n xs ++ drop n xs) xs

prop "splitAt agrees with take/drop" (n : Int) (xs : List Int) =
  let (a, b) = splitAt n xs
  eq a (take n xs) && eq b (drop n xs)

prop "span ++ recovers the list" (xs : List Int) =
  let (a, b) = span (< 5) xs
  eq (a ++ b) xs

prop "sort is ascending and length-preserving" (xs : List Int) =
  let ys = sort xs
  isSorted ys && length ys == length xs

-- Reference stable sort: insert each element after the last element that does not compare greater.
refInsert : (a -> a -> <e> Ordering) -> a -> List a -> <e> List a
refInsert cmp x sorted = go sorted
  where
    go [] = [x]
    go (y :: ys) = match cmp y x
      Gt => x :: y :: ys
      _ => y :: go ys

refGo : (a -> a -> <e> Ordering) -> List a -> List a -> <e> List a
refGo _ acc [] = acc
refGo cmp acc (x :: rest) = refGo cmp (refInsert cmp x acc) rest

prop "sortBy is stable: key-only comparator matches a reference insertion sort" (xs : List Int) =
  let keyed = zip (map (x => x % 7) xs) (range 0 (length xs))
  let byKey = (ka, _) (kb, _) => compare ka kb
  eq (sortBy byKey keyed) (refGo byKey [] keyed)

prop "sortBy agrees with a reference insertion sort on Int" (xs : List Int) =
  eq (sortBy compare xs) (refGo compare [] xs)

prop "partition splits by the predicate" (xs : List Int) =
  let (yes, no) = partition (> 0) xs
  all (> 0) yes && all (<= 0) no

prop "somes length is at most the input length" (xs : List Int) =
  let os = map (n => if isEven n then Some n else None) xs
  length (somes os) <= length os

prop "partitionResults sizes sum to the input length" (xs : List Int) =
  let rs = map (n => if isEven n then Ok n else Err n : Result Int Int) xs
  let (es, os) = partitionResults rs
  length es + length os == length rs

prop "oks/errs agree with partitionResults" (xs : List Int) =
  let rs = map (n => if isEven n then Ok n else Err n : Result Int Int) xs
  let (es, os) = partitionResults rs
  eq es (errs rs) && eq os (oks rs)

prop "unique removes all duplicates" (xs : List Int) =
  eq (unique (unique xs)) (unique xs)

prop "concat of group recovers the list" (xs : List Int) =
  eq (flat (group xs)) xs

prop "span prefix all satisfies, and concatenates back" (xs : List Int) =
  let (a, b) = span (< 5) xs
  all (< 5) a && eq (a ++ b) xs

prop "takeWhile ++ dropWhile recovers the list" (xs : List Int) =
  eq (takeWhile (< 5) xs ++ dropWhile (< 5) xs) xs

prop "break equals span of the negated predicate" (xs : List Int) =
  let (a1, b1) = break (> 5) xs
  let (a2, b2) = span (x => not (x > 5)) xs
  eq a1 a2 && eq b1 b2

prop "range length is max 0 (hi - lo)" (lo : Int) (hi : Int) =
  length (range lo hi) == max 0 (hi - lo)

-- Plain non-tail references for span and findIndices.
spanRef : (a -> Bool) -> List a -> (List a, List a)
spanRef _ [] = ([], [])
spanRef p (x :: rest)
  | p x = let (a, b) = spanRef p rest in (x :: a, b)
  | otherwise = ([], x :: rest)

findIndicesRef : (a -> Bool) -> List a -> List Int
findIndicesRef p xs = findIndicesRefGo p 0 xs

findIndicesRefGo : (a -> Bool) -> Int -> List a -> List Int
findIndicesRefGo _ _ [] = []
findIndicesRefGo p i (x :: rest)
  | p x = i :: findIndicesRefGo p (i + 1) rest
  | otherwise = findIndicesRefGo p (i + 1) rest

prop "span agrees with a plain reference on all, none, mixed, [] and singletons" (k : Int) (xs : List Int) =
  let none : List Int = []
  eq (span (x => True) xs) (spanRef (x => True) xs)
    && eq (span (x => False) xs) (spanRef (x => False) xs)
    && eq (span (< k) xs) (spanRef (< k) xs)
    && eq (span (< k) none) (spanRef (< k) none)
    && eq (span (< k) [k]) (spanRef (< k) [k])
    && eq (span (< 3) [1, 2, 3, 1]) (spanRef (< 3) [1, 2, 3, 1])

prop "break agrees with a plain reference on all, none, mixed, [] and singletons" (k : Int) (xs : List Int) =
  let none : List Int = []
  eq (break (x => True) xs) (spanRef (x => False) xs)
    && eq (break (x => False) xs) (spanRef (x => True) xs)
    && eq (break (> k) xs) (spanRef (x => not (x > k)) xs)
    && eq (break (> k) none) (spanRef (x => not (x > k)) none)
    && eq (break (> k) [k]) (spanRef (x => not (x > k)) [k])

prop "findIndices agrees with a plain reference on all, none, mixed, [] and singletons" (k : Int) (xs : List Int) =
  let none : List Int = []
  eq (findIndices (x => True) xs) (findIndicesRef (x => True) xs)
    && eq (findIndices (x => False) xs) (findIndicesRef (x => False) xs)
    && eq (findIndices (< k) xs) (findIndicesRef (< k) xs)
    && eq (findIndices (< k) none) (findIndicesRef (< k) none)
    && eq (findIndices (< k) [k]) (findIndicesRef (< k) [k])
    && eq (findIndices (< 3) [1, 2, 3, 1]) [0, 1, 3]

prop "elemIndices agrees with the plain findIndices reference on [] and singletons" (k : Int) (xs : List Int) =
  eq (elemIndices k []) (findIndicesRef (== k) [])
    && eq (elemIndices k [k]) [0]
    && eq (elemIndices k xs) (findIndicesRef (== k) xs)

prop "unsnoc is None exactly on the empty list" (xs : List Int) =
  isNone (unsnoc xs) == isEmpty xs

prop "unsnoc splits the list into its init and last" (xs : List Int) =
  match unsnoc xs
    None => isEmpty xs
    Some (front, final) => eq (front ++ [final]) xs

prop "unsnoc agrees with init and last" (xs : List Int) =
  let pair = (init xs, last xs)
  match unsnoc xs
    None => eq pair (None, None)
    Some (front, final) => eq pair (Some front, Some final)

-- Reference model for `isSortedBy (<)`: the pairwise strict check, written without it.
strictAscentRef : List Int -> Bool
strictAscentRef [] = True
strictAscentRef [_] = True
strictAscentRef (x :: y :: rest) = x < y && strictAscentRef (y :: rest)

prop "isSortedBy (<) agrees with the hand-written strict ascent check" (xs : List Int) =
  isSortedBy (<) xs == strictAscentRef xs
    && isSortedBy (<) (sort xs) == strictAscentRef (sort xs)

prop "isSortedBy is True for the empty and one-element lists" (x : Int) =
  isSortedBy (a b => False) ([] : List Int) && isSortedBy (a b => False) [x]

-- Each call of `rel` appends its pair to the log held in `seen`.
loggingLt : Ref (List (Int, Int)) -> Int -> Int -> Bool
loggingLt seen x y =
  seen := (x, y) :: !seen
  x < y

prop "isSortedBy calls rel on adjacent pairs left to right and stops at the first False" (xs : List Int) =
  let seen = Ref []
  let result = isSortedBy (loggingLt seen) xs
  let pairs = zip xs (drop 1 xs)
  let (good, rest) = span (p => fst p < snd p) pairs
  eq (reverse !seen) (good ++ take 1 rest) && result == isEmpty rest

prop "isSorted holds for every sorted list" (xs : List Int) = isSorted (sort xs)

prop "isSorted allows equal neighbours" (x : Int) (n : Int) =
  isSorted (replicate (abs n % 20) x)

prop "isSorted agrees with isSortedBy (<=)" (xs : List Int) =
  isSorted xs == isSortedBy (<=) xs
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("core") ((mem "Ordering" true) (mem "Ord" false) (mem "Debug" false) (mem "Option" false) (mem "Result" false))))
(DUse true (UseGroup ("core") ((mem "Filterable" false) (mem "filter" false) (mem "filterMap" false))))
(DTypeSig true "singleton" (TyFun (TyVar "a") (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "singleton" ((PVar "a")) (EListLit (EVar "a")))
(DTypeSig true "range" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "range" ((PVar "lo") (PVar "hi")) (ERangeList (EVar "lo") (EVar "hi") false))
(DTypeSig true "rangeStep" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "rangeStep" ((PVar "lo") (PVar "hi") (PVar "step")) (EIf (EBinOp "||" (EBinOp "&&" (EBinOp ">" (EVar "step") (ELit (LInt 0))) (EBinOp "<" (EVar "lo") (EVar "hi"))) (EBinOp "&&" (EBinOp "<" (EVar "step") (ELit (LInt 0))) (EBinOp ">" (EVar "lo") (EVar "hi")))) (EBinOp "::" (EVar "lo") (EApp (EApp (EApp (EVar "rangeStepFrom") (EVar "lo")) (EVar "hi")) (EVar "step"))) (EIf (EVar "otherwise") (EListLit) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "rangeStepFrom" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "rangeStepFrom" ((PVar "lo") (PVar "hi") (PVar "step")) (EMatch (EApp (EApp (EVar "checkedAdd") (EVar "lo")) (EVar "step")) (arm (PCon "Some" (PVar "next")) () (EApp (EApp (EApp (EVar "rangeStep") (EVar "next")) (EVar "hi")) (EVar "step"))) (arm (PCon "None") () (EListLit))))
(DTypeSig true "replicate" (TyFun (TyCon "Int") (TyFun (TyVar "a") (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "replicate" ((PVar "n") (PVar "x")) (EApp (EApp (EVar "replicateDbl") (EVar "n")) (EVar "x")))
(DTypeSig false "replicateDbl" (TyFun (TyCon "Int") (TyFun (TyVar "a") (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "replicateDbl" ((PVar "k") (PVar "x")) (EIf (EBinOp "<=" (EVar "k") (ELit (LInt 0))) (EListLit) (EBlock (DoLet false false (PVar "h") (EApp (EApp (EVar "replicateDbl") (EBinOp "/" (EVar "k") (ELit (LInt 2)))) (EVar "x"))) (DoExpr (EIf (EApp (EVar "isEven") (EVar "k")) (EBinOp "++" (EVar "h") (EVar "h")) (EBinOp "::" (EVar "x") (EBinOp "++" (EVar "h") (EVar "h"))))))))
(DTypeSig true "iterate" (TyFun (TyCon "Int") (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "a"))) (TyFun (TyVar "a") (TyEffect () (Some "e") (TyApp (TyCon "List") (TyVar "a")))))))
(DFunDef false "iterate" ((PVar "n") (PVar "f") (PVar "x")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EListLit) (EIf (EVar "otherwise") (EBinOp "::" (EVar "x") (EApp (EApp (EApp (EVar "iterate") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "f")) (EApp (EVar "f") (EVar "x")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "unfold" (TyFun (TyFun (TyVar "b") (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyTuple (TyVar "a") (TyVar "b"))))) (TyFun (TyVar "b") (TyEffect () (Some "e") (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "unfold" ((PVar "gen") (PVar "seed")) (EMatch (EApp (EVar "gen") (EVar "seed")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PTuple (PVar "x") (PVar "next"))) () (EBinOp "::" (EVar "x") (EApp (EApp (EVar "unfold") (EVar "gen")) (EVar "next"))))))
(DTypeSig true "head" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a"))))
(DFunDef false "head" ((PList)) (EVar "None"))
(DFunDef false "head" ((PCons (PVar "x") PWild)) (EApp (EVar "Some") (EVar "x")))
(DTypeSig true "tail" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "tail" ((PList)) (EVar "None"))
(DFunDef false "tail" ((PCons PWild (PVar "xs"))) (EApp (EVar "Some") (EVar "xs")))
(DTypeSig true "uncons" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "Option") (TyTuple (TyVar "a") (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "uncons" ((PList)) (EVar "None"))
(DFunDef false "uncons" ((PCons (PVar "x") (PVar "xs"))) (EApp (EVar "Some") (ETuple (EVar "x") (EVar "xs"))))
(DTypeSig true "last" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a"))))
(DFunDef false "last" ((PList)) (EVar "None"))
(DFunDef false "last" ((PList (PVar "x"))) (EApp (EVar "Some") (EVar "x")))
(DFunDef false "last" ((PCons (PVar "_x") (PVar "xs"))) (EApp (EVar "last") (EVar "xs")))
(DTypeSig true "init" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "init" ((PList)) (EVar "None"))
(DFunDef false "init" ((PCons (PVar "_x") (PList))) (EApp (EVar "Some") (EListLit)))
(DFunDef false "init" ((PCons (PVar "x") (PVar "xs"))) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EVar "x") (EVar "$sec$s")))) (EApp (EVar "init") (EVar "xs"))))
(DTypeSig true "unsnoc" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyVar "a")))))
(DFunDef false "unsnoc" ((PList)) (EVar "None"))
(DFunDef false "unsnoc" ((PCons (PVar "x") (PVar "xs"))) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "unsnocChunks") (EListLit)) (EVar "x")) (EVar "xs"))))
(DTypeSig false "walkChunk" (TyCon "Int"))
(DFunDef false "walkChunk" () (ELit (LInt 250)))
(DTypeSig false "unsnocChunks" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyVar "a"))) (TyFun (TyVar "a") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyVar "a"))))))
(DFunDef false "unsnocChunks" ((PVar "done") (PVar "x") (PVar "ys")) (EMatch (EApp (EApp (EApp (EApp (EVar "unsnocRun") (EListLit)) (EVar "walkChunk")) (EVar "x")) (EVar "ys")) (arm (PTuple (PVar "cur") (PVar "final") (PList)) () (ETuple (EApp (EApp (EVar "unsnocJoin") (EBinOp "::" (EVar "cur") (EVar "done"))) (EListLit)) (EVar "final"))) (arm (PTuple (PVar "cur") (PVar "newest") (PVar "rest")) () (EApp (EApp (EApp (EVar "unsnocChunks") (EBinOp "::" (EVar "cur") (EVar "done"))) (EVar "newest")) (EVar "rest")))))
(DTypeSig false "unsnocRun" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyVar "a") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyVar "a") (TyApp (TyCon "List") (TyVar "a"))))))))
(DFunDef false "unsnocRun" ((PVar "cur") PWild (PVar "x") (PList)) (ETuple (EVar "cur") (EVar "x") (EListLit)))
(DFunDef false "unsnocRun" ((PVar "cur") (PLit (LInt 0)) (PVar "x") (PVar "ys")) (ETuple (EVar "cur") (EVar "x") (EVar "ys")))
(DFunDef false "unsnocRun" ((PVar "cur") (PVar "k") (PVar "x") (PCons (PVar "y") (PVar "ys"))) (EApp (EApp (EApp (EApp (EVar "unsnocRun") (EBinOp "::" (EVar "x") (EVar "cur"))) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EVar "y")) (EVar "ys")))
(DTypeSig false "unsnocJoin" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "unsnocJoin" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "unsnocJoin" ((PCons (PVar "chunk") (PVar "older")) (PVar "acc")) (EApp (EApp (EVar "unsnocJoin") (EVar "older")) (EApp (EApp (EVar "reverseOnto") (EVar "chunk")) (EVar "acc"))))
(DTypeSig false "reverseOnto" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "reverseOnto" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "reverseOnto" ((PCons (PVar "y") (PVar "ys")) (PVar "acc")) (EApp (EApp (EVar "reverseOnto") (EVar "ys")) (EBinOp "::" (EVar "y") (EVar "acc"))))
(DTypeSig true "get" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a")))))
(DFunDef false "get" (PWild (PList)) (EVar "None"))
(DFunDef false "get" ((PLit (LInt 0)) (PCons (PVar "x") PWild)) (EApp (EVar "Some") (EVar "x")))
(DFunDef false "get" ((PVar "i") (PCons PWild (PVar "xs"))) (EApp (EApp (EVar "get") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "xs")))
(DTypeSig true "reverse" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "reverse" ((PVar "xs")) (EApp (EApp (EVar "reverseOnto") (EVar "xs")) (EListLit)))
(DTypeSig true "intersperse" (TyFun (TyVar "a") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "intersperse" (PWild (PList)) (EListLit))
(DFunDef false "intersperse" (PWild (PList (PVar "x"))) (EListLit (EVar "x")))
(DFunDef false "intersperse" ((PVar "sep") (PCons (PVar "x") (PVar "xs"))) (EBinOp "::" (EVar "x") (EBinOp "::" (EVar "sep") (EApp (EApp (EVar "intersperse") (EVar "sep")) (EVar "xs")))))
(DTypeSig true "intercalate" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyVar "a"))) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "intercalate" ((PVar "sep") (PVar "xss")) (EApp (EVar "flat") (EApp (EApp (EVar "intersperse") (EVar "sep")) (EVar "xss"))))
(DTypeSig true "transpose" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyVar "a"))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "transpose" ((PList)) (EListLit))
(DFunDef false "transpose" ((PCons (PList) (PVar "xss"))) (EApp (EVar "transpose") (EVar "xss")))
(DFunDef false "transpose" ((PCons (PCons (PVar "x") (PVar "xs")) (PVar "xss"))) (EBinOp "::" (EBinOp "::" (EVar "x") (EApp (EApp (EVar "filterMap") (EVar "head")) (EVar "xss"))) (EApp (EVar "transpose") (EBinOp "::" (EVar "xs") (EApp (EApp (EVar "filterMap") (EVar "tail")) (EVar "xss"))))))
(DTypeSig true "subsequences" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "subsequences" ((PList)) (EListLit (EListLit)))
(DFunDef false "subsequences" ((PCons (PVar "x") (PVar "xs"))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "sub")) (EListLit (EVar "sub") (EBinOp "::" (EVar "x") (EVar "sub"))))) (EApp (EVar "subsequences") (EVar "xs"))))
(DTypeSig true "permutations" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "permutations" ((PList)) (EListLit (EListLit)))
(DFunDef false "permutations" ((PVar "xs")) (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "h") (PVar "rest"))) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EVar "h") (EVar "$sec$s")))) (EApp (EVar "permutations") (EVar "rest"))))) (EApp (EVar "selections") (EVar "xs"))))
(DTypeSig false "selections" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyTuple (TyVar "a") (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "selections" ((PList)) (EListLit))
(DFunDef false "selections" ((PCons (PVar "x") (PVar "xs"))) (EBinOp "::" (ETuple (EVar "x") (EVar "xs")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "y") (PVar "ys"))) (ETuple (EVar "y") (EBinOp "::" (EVar "x") (EVar "ys"))))) (EApp (EVar "selections") (EVar "xs")))))
(DTypeSig true "combinations" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "combinations" ((PVar "k") (PVar "xs")) (EApp (EApp (EApp (EVar "combinationsGo") (EVar "k")) (EApp (EVar "length") (EVar "xs"))) (EVar "xs")))
(DTypeSig false "combinationsGo" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyVar "a")))))))
(DFunDef false "combinationsGo" ((PVar "k") (PVar "n") (PVar "xs")) (EIf (EBinOp "||" (EBinOp "<" (EVar "k") (ELit (LInt 0))) (EBinOp ">" (EVar "k") (EVar "n"))) (EListLit) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 0))) (EListLit (EListLit)) (EIf (EVar "otherwise") (EMatch (EVar "xs") (arm (PList) () (EListLit)) (arm (PCons (PVar "x") (PVar "rest")) () (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EVar "x") (EVar "$sec$s")))) (EApp (EApp (EApp (EVar "combinationsGo") (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "rest"))) (EApp (EApp (EApp (EVar "combinationsGo") (EVar "k")) (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "rest"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "scan" (TyFun (TyFun (TyVar "b") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "b")))) (TyFun (TyVar "b") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyVar "b")))))))
(DFunDef false "scan" (PWild (PVar "z") (PList)) (EListLit (EVar "z")))
(DFunDef false "scan" ((PVar "f") (PVar "z") (PCons (PVar "x") (PVar "xs"))) (EBinOp "::" (EVar "z") (EApp (EApp (EApp (EVar "scan") (EVar "f")) (EApp (EApp (EVar "f") (EVar "z")) (EVar "x"))) (EVar "xs"))))
(DTypeSig true "scanRight" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "b") (TyEffect () (Some "e") (TyVar "b")))) (TyFun (TyVar "b") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyVar "b")))))))
(DFunDef false "scanRight" ((PVar "f") (PVar "z") (PVar "xs")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit (EVar "z"))) (clause ((PCons (PVar "x") (PVar "rest"))) (EMatch (EApp (EVar "go") (EVar "rest")) (arm (PCons (PVar "q") (PVar "qs")) () (EBinOp "::" (EApp (EApp (EVar "f") (EVar "x")) (EVar "q")) (EBinOp "::" (EVar "q") (EVar "qs")))) (arm (PList) () (EListLit (EApp (EApp (EVar "f") (EVar "x")) (EVar "z")))))))) (EApp (EVar "go") (EVar "xs"))))
(DTypeSig true "reduce" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "a")))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyVar "a"))))))
(DFunDef false "reduce" (PWild (PList)) (EVar "None"))
(DFunDef false "reduce" ((PVar "f") (PCons (PVar "x") (PVar "xs"))) (ELetGroup ((lgb "go" (clause ((PVar "acc") (PList)) (EVar "acc")) (clause ((PVar "acc") (PCons (PVar "y") (PVar "rest"))) (EApp (EApp (EVar "go") (EApp (EApp (EVar "f") (EVar "acc")) (EVar "y"))) (EVar "rest"))))) (EApp (EVar "Some") (EApp (EApp (EVar "go") (EVar "x")) (EVar "xs")))))
(DTypeSig true "maximumBy" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Ordering")))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyVar "a"))))))
(DFunDef false "maximumBy" ((PVar "cmp") (PVar "xs")) (ELetGroup ((lgb "pick" (clause ((PVar "a") (PVar "b")) (EMatch (EApp (EApp (EVar "cmp") (EVar "b")) (EVar "a")) (arm (PCon "Gt") () (EVar "b")) (arm PWild () (EVar "a")))))) (EApp (EApp (EVar "reduce") (EVar "pick")) (EVar "xs"))))
(DTypeSig true "minimumBy" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Ordering")))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyVar "a"))))))
(DFunDef false "minimumBy" ((PVar "cmp") (PVar "xs")) (ELetGroup ((lgb "pick" (clause ((PVar "a") (PVar "b")) (EMatch (EApp (EApp (EVar "cmp") (EVar "b")) (EVar "a")) (arm (PCon "Lt") () (EVar "b")) (arm PWild () (EVar "a")))))) (EApp (EApp (EVar "reduce") (EVar "pick")) (EVar "xs"))))
(DTypeSig true "maximumOn" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "k"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyVar "a")))))))
(DFunDef false "maximumOn" ((PVar "key") (PVar "xs")) (EBlock (DoLet false false (PVar "keyed") (EApp (EApp (EVar "map") (ELam ((PVar "x")) (ETuple (EApp (EVar "key") (EVar "x")) (EVar "x")))) (EVar "xs"))) (DoExpr (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EApp (EVar "maximumBy") (ELam ((PTuple (PVar "k1") PWild) (PTuple (PVar "k2") PWild)) (EApp (EApp (EVar "compare") (EVar "k1")) (EVar "k2")))) (EVar "keyed"))))))
(DTypeSig true "minimumOn" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "k"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyVar "a")))))))
(DFunDef false "minimumOn" ((PVar "key") (PVar "xs")) (EBlock (DoLet false false (PVar "keyed") (EApp (EApp (EVar "map") (ELam ((PVar "x")) (ETuple (EApp (EVar "key") (EVar "x")) (EVar "x")))) (EVar "xs"))) (DoExpr (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EApp (EVar "minimumBy") (ELam ((PTuple (PVar "k1") PWild) (PTuple (PVar "k2") PWild)) (EApp (EApp (EVar "compare") (EVar "k1")) (EVar "k2")))) (EVar "keyed"))))))
(DTypeSig true "findIndex" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "findIndex" ((PVar "p") (PVar "xs")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EVar "None")) (clause ((PVar "i") (PCons (PVar "x") (PVar "rest"))) (EIf (EApp (EVar "p") (EVar "x")) (EApp (EVar "Some") (EVar "i")) (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "xs"))))
(DTypeSig true "findIndices" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "findIndices" ((PVar "p") (PVar "xs")) (ELetGroup ((lgb "go" (clause (PWild (PList) (PVar "acc")) (EApp (EVar "reverse") (EVar "acc"))) (clause ((PVar "i") (PCons (PVar "x") (PVar "rest")) (PVar "acc")) (EIf (EApp (EVar "p") (EVar "x")) (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")) (EBinOp "::" (EVar "i") (EVar "acc"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")) (EVar "acc")) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "xs")) (EListLit))))
(DTypeSig true "findLast" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyVar "a"))))))
(DFunDef false "findLast" ((PVar "p") (PVar "xs")) (EApp (EApp (EVar "find") (EVar "p")) (EApp (EVar "reverse") (EVar "xs"))))
(DTypeSig true "elemIndex" (TyConstrained ((cstr "Eq" (TyVar "a"))) (TyFun (TyVar "a") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "elemIndex" ((PVar "x") (PVar "xs")) (EApp (EApp (EVar "findIndex") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "x")))) (EVar "xs")))
(DTypeSig true "elemIndices" (TyConstrained ((cstr "Eq" (TyVar "a"))) (TyFun (TyVar "a") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "elemIndices" ((PVar "x") (PVar "xs")) (EApp (EApp (EVar "findIndices") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "x")))) (EVar "xs")))
(DTypeSig true "lookup" (TyConstrained ((cstr "Eq" (TyVar "k"))) (TyFun (TyVar "k") (TyFun (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "v"))) (TyApp (TyCon "Option") (TyVar "v"))))))
(DFunDef false "lookup" (PWild (PList)) (EVar "None"))
(DFunDef false "lookup" ((PVar "key") (PCons (PTuple (PVar "k") (PVar "v")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "key") (EVar "k")) (EApp (EVar "Some") (EVar "v")) (EIf (EVar "otherwise") (EApp (EApp (EVar "lookup") (EVar "key")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "findMap" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyVar "b")))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyVar "b"))))))
(DFunDef false "findMap" (PWild (PList)) (EVar "None"))
(DFunDef false "findMap" ((PVar "f") (PCons (PVar "x") (PVar "rest"))) (EMatch (EApp (EVar "f") (EVar "x")) (arm (PCon "Some" (PVar "y")) () (EApp (EVar "Some") (EVar "y"))) (arm (PCon "None") () (EApp (EApp (EVar "findMap") (EVar "f")) (EVar "rest")))))
(DTypeSig true "mapWithIndex" (TyFun (TyFun (TyCon "Int") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "b")))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyVar "b"))))))
(DFunDef false "mapWithIndex" ((PVar "f") (PVar "xs")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "i") (PCons (PVar "x") (PVar "rest"))) (EBinOp "::" (EApp (EApp (EVar "f") (EVar "i")) (EVar "x")) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "xs"))))
(DTypeSig true "indexed" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyVar "a")))))
(DFunDef false "indexed" ((PVar "xs")) (EApp (EApp (EVar "mapWithIndex") (ELam ((PVar "i") (PVar "x")) (ETuple (EVar "i") (EVar "x")))) (EVar "xs")))
(DTypeSig true "mapAccum" (TyFun (TyFun (TyVar "s") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyTuple (TyVar "s") (TyVar "b"))))) (TyFun (TyVar "s") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyTuple (TyVar "s") (TyApp (TyCon "List") (TyVar "b"))))))))
(DFunDef false "mapAccum" ((PVar "f") (PVar "s") (PVar "xs")) (EApp (EApp (EApp (EApp (EVar "mapAccumOnto") (EVar "f")) (EVar "s")) (EVar "xs")) (EListLit)))
(DTypeSig false "mapAccumOnto" (TyFun (TyFun (TyVar "s") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyTuple (TyVar "s") (TyVar "b"))))) (TyFun (TyVar "s") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "b")) (TyEffect () (Some "e") (TyTuple (TyVar "s") (TyApp (TyCon "List") (TyVar "b")))))))))
(DFunDef false "mapAccumOnto" (PWild (PVar "s") (PList) (PVar "ys")) (ETuple (EVar "s") (EApp (EVar "reverse") (EVar "ys"))))
(DFunDef false "mapAccumOnto" ((PVar "f") (PVar "s") (PCons (PVar "x") (PVar "xs")) (PVar "ys")) (EBlock (DoLet false false (PTuple (PVar "s2") (PVar "y")) (EApp (EApp (EVar "f") (EVar "s")) (EVar "x"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "mapAccumOnto") (EVar "f")) (EVar "s2")) (EVar "xs")) (EBinOp "::" (EVar "y") (EVar "ys"))))))
(DTypeSig true "mapAccumRight" (TyFun (TyFun (TyVar "s") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyTuple (TyVar "s") (TyVar "b"))))) (TyFun (TyVar "s") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyTuple (TyVar "s") (TyApp (TyCon "List") (TyVar "b"))))))))
(DFunDef false "mapAccumRight" ((PVar "f") (PVar "s") (PVar "xs")) (ELetGroup ((lgb "go" (clause ((PList)) (ETuple (EVar "s") (EListLit))) (clause ((PCons (PVar "x") (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "s2") (PVar "ys")) (EApp (EVar "go") (EVar "rest"))) (DoLet false false (PTuple (PVar "s3") (PVar "y")) (EApp (EApp (EVar "f") (EVar "s2")) (EVar "x"))) (DoExpr (ETuple (EVar "s3") (EBinOp "::" (EVar "y") (EVar "ys")))))))) (EApp (EVar "go") (EVar "xs"))))
(DTypeSig true "insertAt" (TyFun (TyCon "Int") (TyFun (TyVar "a") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "insertAt" (PWild (PVar "x") (PList)) (EListLit (EVar "x")))
(DFunDef false "insertAt" ((PVar "i") (PVar "x") (PCons (PVar "y") (PVar "rest"))) (EIf (EBinOp "<=" (EVar "i") (ELit (LInt 0))) (EBinOp "::" (EVar "x") (EBinOp "::" (EVar "y") (EVar "rest"))) (EIf (EVar "otherwise") (EBinOp "::" (EVar "y") (EApp (EApp (EApp (EVar "insertAt") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "x")) (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "updateAt" (TyFun (TyCon "Int") (TyFun (TyVar "a") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "updateAt" (PWild PWild (PList)) (EListLit))
(DFunDef false "updateAt" ((PVar "i") (PVar "x") (PCons (PVar "y") (PVar "rest"))) (EIf (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EBinOp "::" (EVar "y") (EVar "rest")) (EIf (EBinOp "==" (EVar "i") (ELit (LInt 0))) (EBinOp "::" (EVar "x") (EVar "rest")) (EIf (EVar "otherwise") (EBinOp "::" (EVar "y") (EApp (EApp (EApp (EVar "updateAt") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "x")) (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "adjustAt" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "a"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyVar "a")))))))
(DFunDef false "adjustAt" (PWild PWild (PList)) (EListLit))
(DFunDef false "adjustAt" ((PVar "f") (PVar "i") (PCons (PVar "y") (PVar "rest"))) (EIf (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EBinOp "::" (EVar "y") (EVar "rest")) (EIf (EBinOp "==" (EVar "i") (ELit (LInt 0))) (EBinOp "::" (EApp (EVar "f") (EVar "y")) (EVar "rest")) (EIf (EVar "otherwise") (EBinOp "::" (EVar "y") (EApp (EApp (EApp (EVar "adjustAt") (EVar "f")) (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "removeAt" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "removeAt" (PWild (PList)) (EListLit))
(DFunDef false "removeAt" ((PVar "i") (PCons (PVar "y") (PVar "rest"))) (EIf (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EBinOp "::" (EVar "y") (EVar "rest")) (EIf (EBinOp "==" (EVar "i") (ELit (LInt 0))) (EVar "rest") (EIf (EVar "otherwise") (EBinOp "::" (EVar "y") (EApp (EApp (EVar "removeAt") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "take" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "take" (PWild (PList)) (EListLit))
(DFunDef false "take" ((PVar "n") (PCons (PVar "x") (PVar "xs"))) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EListLit) (EIf (EVar "otherwise") (EBinOp "::" (EVar "x") (EApp (EApp (EVar "take") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "xs"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "drop" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "drop" (PWild (PList)) (EListLit))
(DFunDef false "drop" ((PVar "n") (PAs "xs" (PCons PWild (PVar "rest")))) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EVar "xs") (EIf (EVar "otherwise") (EApp (EApp (EVar "drop") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "takeWhile" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "takeWhile" (PWild (PList)) (EListLit))
(DFunDef false "takeWhile" ((PVar "p") (PCons (PVar "x") (PVar "xs"))) (EIf (EApp (EVar "p") (EVar "x")) (EBinOp "::" (EVar "x") (EApp (EApp (EVar "takeWhile") (EVar "p")) (EVar "xs"))) (EIf (EVar "otherwise") (EListLit) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "dropWhile" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "dropWhile" (PWild (PList)) (EListLit))
(DFunDef false "dropWhile" ((PVar "p") (PAs "xs" (PCons (PVar "x") (PVar "rest")))) (EIf (EApp (EVar "p") (EVar "x")) (EApp (EApp (EVar "dropWhile") (EVar "p")) (EVar "rest")) (EIf (EVar "otherwise") (EVar "xs") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "span" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))))
(DFunDef false "span" ((PVar "p") (PVar "xs")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "acc")) (ETuple (EApp (EVar "reverse") (EVar "acc")) (EListLit))) (clause ((PAs "ys" (PCons (PVar "y") (PVar "rest"))) (PVar "acc")) (EIf (EApp (EVar "p") (EVar "y")) (EApp (EApp (EVar "go") (EVar "rest")) (EBinOp "::" (EVar "y") (EVar "acc"))) (EIf (EVar "otherwise") (ETuple (EApp (EVar "reverse") (EVar "acc")) (EVar "ys")) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "xs")) (EListLit))))
(DTypeSig true "break" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))))
(DFunDef false "break" ((PVar "p") (PVar "xs")) (EApp (EApp (EVar "span") (ELam ((PVar "x")) (EApp (EVar "not") (EApp (EVar "p") (EVar "x"))))) (EVar "xs")))
(DTypeSig true "splitAt" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "splitAt" (PWild (PList)) (ETuple (EListLit) (EListLit)))
(DFunDef false "splitAt" ((PVar "n") (PAs "xs" (PCons (PVar "x") (PVar "rest")))) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (ETuple (EListLit) (EVar "xs")) (EIf (EVar "otherwise") (ELet false (PTuple (PVar "a") (PVar "b")) (EApp (EApp (EVar "splitAt") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "rest")) (ETuple (EBinOp "::" (EVar "x") (EVar "a")) (EVar "b"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "sliceClamped" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "sliceClamped" ((PVar "lo") (PVar "hi") (PVar "xs")) (EApp (EApp (EVar "drop") (EVar "lo")) (EApp (EApp (EVar "take") (EVar "hi")) (EVar "xs"))))
(DTypeSig true "chunks" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "chunks" (PWild (PList)) (EListLit))
(DFunDef false "chunks" ((PVar "n") (PAs "xs" (PCons PWild PWild))) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EListLit) (EIf (EVar "otherwise") (EBinOp "::" (EApp (EApp (EVar "take") (EVar "n")) (EVar "xs")) (EApp (EApp (EVar "chunks") (EVar "n")) (EApp (EApp (EVar "drop") (EVar "n")) (EVar "xs")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "takeEnd" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "takeEnd" ((PVar "n") (PVar "xs")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EListLit) (EIf (EVar "otherwise") (EApp (EApp (EVar "drop") (EBinOp "-" (EApp (EVar "length") (EVar "xs")) (EVar "n"))) (EVar "xs")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "dropEnd" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "dropEnd" ((PVar "n") (PVar "xs")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EVar "xs") (EIf (EVar "otherwise") (EApp (EApp (EVar "take") (EBinOp "-" (EApp (EVar "length") (EVar "xs")) (EVar "n"))) (EVar "xs")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "windows" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "windows" ((PVar "n") (PVar "xs")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EListLit) (EIf (EVar "otherwise") (EApp (EApp (EVar "windowsGo") (EVar "n")) (EVar "xs")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "windowsGo" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "windowsGo" ((PVar "n") (PVar "xs")) (EBlock (DoLet false false (PVar "w") (EApp (EApp (EVar "take") (EVar "n")) (EVar "xs"))) (DoExpr (EIf (EBinOp "<" (EApp (EVar "length") (EVar "w")) (EVar "n")) (EListLit) (EBinOp "::" (EVar "w") (EApp (EApp (EVar "windowsGo") (EVar "n")) (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EVar "xs"))))))))
(DTypeSig true "dropWhileEnd" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "dropWhileEnd" ((PVar "p") (PVar "xs")) (EApp (EVar "reverse") (EApp (EApp (EVar "dropWhile") (EVar "p")) (EApp (EVar "reverse") (EVar "xs")))))
(DTypeSig true "takeWhileEnd" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "takeWhileEnd" ((PVar "p") (PVar "xs")) (EApp (EVar "reverse") (EApp (EApp (EVar "takeWhile") (EVar "p")) (EApp (EVar "reverse") (EVar "xs")))))
(DTypeSig true "split" (TyConstrained ((cstr "Eq" (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyVar "a")))))))
(DFunDef false "split" ((PList) (PVar "xs")) (EListLit (EVar "xs")))
(DFunDef false "split" ((PVar "sep") (PVar "xs")) (ELetGroup ((lgb "sepLen" (clause () (EApp (EVar "length") (EVar "sep")))) (lgb "go" (clause ((PVar "ys")) (EMatch (EApp (EApp (EVar "findSub") (ELit (LInt 0))) (EVar "ys")) (arm (PCon "None") () (EListLit (EVar "ys"))) (arm (PCon "Some" (PVar "i")) () (EBinOp "::" (EApp (EApp (EVar "take") (EVar "i")) (EVar "ys")) (EApp (EVar "go") (EApp (EApp (EVar "drop") (EBinOp "+" (EVar "i") (EVar "sepLen"))) (EVar "ys")))))))) (lgb "findSub" (clause ((PVar "i") (PVar "ys")) (EIf (EApp (EApp (EVar "startsWith") (EVar "sep")) (EVar "ys")) (EApp (EVar "Some") (EVar "i")) (EIf (EVar "otherwise") (EApp (EApp (EVar "findSubTail") (EVar "i")) (EVar "ys")) (EApp (EVar "$fallthrough") (ELit LUnit)))))) (lgb "findSubTail" (clause (PWild (PList)) (EVar "None")) (clause ((PVar "i") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "findSub") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest"))))) (EApp (EVar "go") (EVar "xs"))))
(DTypeSig true "startsWith" (TyConstrained ((cstr "Eq" (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Bool")))))
(DFunDef false "startsWith" ((PList) PWild) (EVar "True"))
(DFunDef false "startsWith" ((PVar "_prefix") (PList)) (EVar "False"))
(DFunDef false "startsWith" ((PCons (PVar "p") (PVar "ps")) (PCons (PVar "x") (PVar "xs"))) (EBinOp "&&" (EBinOp "==" (EVar "p") (EVar "x")) (EApp (EApp (EVar "startsWith") (EVar "ps")) (EVar "xs"))))
(DTypeSig true "endsWith" (TyConstrained ((cstr "Eq" (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Bool")))))
(DFunDef false "endsWith" ((PVar "suffix") (PVar "xs")) (EApp (EApp (EVar "startsWith") (EApp (EVar "reverse") (EVar "suffix"))) (EApp (EVar "reverse") (EVar "xs"))))
(DTypeSig true "stripPrefix" (TyConstrained ((cstr "Eq" (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyVar "a")))))))
(DFunDef false "stripPrefix" ((PList) (PVar "xs")) (EApp (EVar "Some") (EVar "xs")))
(DFunDef false "stripPrefix" ((PVar "_prefix") (PList)) (EVar "None"))
(DFunDef false "stripPrefix" ((PCons (PVar "p") (PVar "ps")) (PCons (PVar "x") (PVar "xs"))) (EIf (EBinOp "==" (EVar "p") (EVar "x")) (EApp (EApp (EVar "stripPrefix") (EVar "ps")) (EVar "xs")) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "stripSuffix" (TyConstrained ((cstr "Eq" (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyVar "a")))))))
(DFunDef false "stripSuffix" ((PVar "suffix") (PVar "xs")) (EApp (EApp (EVar "map") (EVar "reverse")) (EApp (EApp (EVar "stripPrefix") (EApp (EVar "reverse") (EVar "suffix"))) (EApp (EVar "reverse") (EVar "xs")))))
(DTypeSig true "containsSub" (TyConstrained ((cstr "Eq" (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Bool")))))
(DFunDef false "containsSub" ((PVar "sub") (PList)) (EApp (EApp (EVar "startsWith") (EVar "sub")) (EListLit)))
(DFunDef false "containsSub" ((PVar "sub") (PAs "xs" (PCons PWild (PVar "rest")))) (EIf (EApp (EApp (EVar "startsWith") (EVar "sub")) (EVar "xs")) (EVar "True") (EIf (EVar "otherwise") (EApp (EApp (EVar "containsSub") (EVar "sub")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "sortBy" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Ordering")))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "sortBy" ((PVar "cmp") (PAs "xs" (PCons (PVar "first") (PCons PWild PWild)))) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "arrayFromList") (EVar "xs"))) (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "arr"))) (DoLet false false (PVar "bounds") (EApp (EApp (EVar "arrayMake") (EBinOp "+" (EBinOp "/" (EVar "n") (EVar "sortMinRun")) (ELit (LInt 2)))) (ELit (LInt 0)))) (DoLet false false (PVar "runs") (EApp (EApp (EApp (EApp (EVar "sortFindRuns") (EVar "cmp")) (EVar "arr")) (EVar "n")) (EVar "bounds"))) (DoLet false false (PVar "sorted") (EApp (EApp (EApp (EApp (EApp (EVar "sortMergePasses") (EVar "cmp")) (EVar "arr")) (EApp (EApp (EVar "arrayMake") (EVar "n")) (EVar "first"))) (EVar "bounds")) (EVar "runs"))) (DoExpr (EApp (EApp (EApp (EVar "sortToList") (EVar "sorted")) (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EListLit)))))
(DFunDef false "sortBy" (PWild (PVar "xs")) (EVar "xs"))
(DTypeSig false "sortMinRun" (TyCon "Int"))
(DFunDef false "sortMinRun" () (ELit (LInt 12)))
(DTypeSig false "sortFindRuns" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Ordering")))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyEffect () (Some "e") (TyCon "Int")))))))
(DFunDef false "sortFindRuns" ((PVar "cmp") (PVar "arr") (PVar "n") (PVar "bounds")) (ELetGroup ((lgb "go" (clause ((PVar "lo") (PVar "count")) (EIf (EBinOp ">=" (EVar "lo") (EVar "n")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "count")) (EVar "n")) (EVar "bounds"))) (DoExpr (EVar "count"))) (EBlock (DoLet false false (PVar "hi") (EApp (EApp (EApp (EApp (EApp (EVar "sortExtendRun") (EVar "cmp")) (EVar "arr")) (EVar "n")) (EVar "lo")) (EApp (EApp (EApp (EApp (EVar "sortRunEnd") (EVar "cmp")) (EVar "arr")) (EVar "n")) (EVar "lo")))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "count")) (EVar "lo")) (EVar "bounds"))) (DoExpr (EApp (EApp (EVar "go") (EVar "hi")) (EBinOp "+" (EVar "count") (ELit (LInt 1)))))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (ELit (LInt 0)))))
(DTypeSig false "sortRunEnd" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Ordering")))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyCon "Int")))))))
(DFunDef false "sortRunEnd" ((PVar "cmp") (PVar "arr") (PVar "n") (PVar "lo")) (EIf (EBinOp ">=" (EBinOp "+" (EVar "lo") (ELit (LInt 1))) (EVar "n")) (EVar "n") (EIf (EApp (EApp (EApp (EVar "sortGtAt") (EVar "cmp")) (EVar "arr")) (EBinOp "+" (EVar "lo") (ELit (LInt 1)))) (EApp (EApp (EApp (EVar "sortReversed") (EVar "arr")) (EVar "lo")) (EApp (EApp (EApp (EApp (EVar "sortDescEnd") (EVar "cmp")) (EVar "arr")) (EVar "n")) (EBinOp "+" (EVar "lo") (ELit (LInt 2))))) (EApp (EApp (EApp (EApp (EVar "sortAscEnd") (EVar "cmp")) (EVar "arr")) (EVar "n")) (EBinOp "+" (EVar "lo") (ELit (LInt 2)))))))
(DTypeSig false "sortAscEnd" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Ordering")))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyCon "Int")))))))
(DFunDef false "sortAscEnd" ((PVar "cmp") (PVar "arr") (PVar "n") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "n") (EIf (EApp (EApp (EApp (EVar "sortGtAt") (EVar "cmp")) (EVar "arr")) (EVar "i")) (EVar "i") (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "sortDescEnd" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Ordering")))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyCon "Int")))))))
(DFunDef false "sortDescEnd" ((PVar "cmp") (PVar "arr") (PVar "n") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "n") (EIf (EApp (EApp (EApp (EVar "sortGtAt") (EVar "cmp")) (EVar "arr")) (EVar "i")) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "i")))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "sortGtAt" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Ordering")))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyCon "Bool"))))))
(DFunDef false "sortGtAt" ((PVar "cmp") (PVar "arr") (PVar "i")) (EMatch (EApp (EApp (EVar "cmp") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "arr"))) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (arm (PCon "Gt") () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "sortReversed" (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "sortReversed" ((PVar "arr") (PVar "lo") (PVar "hi")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "sortReverseRange") (EVar "arr")) (EVar "lo")) (EBinOp "-" (EVar "hi") (ELit (LInt 1))))) (DoExpr (EVar "hi"))))
(DTypeSig false "sortReverseRange" (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit")))))
(DFunDef false "sortReverseRange" ((PVar "arr") (PVar "i") (PVar "j")) (EIf (EBinOp ">=" (EVar "i") (EVar "j")) (ELit LUnit) (EBlock (DoLet false false (PVar "x") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "i")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "j")) (EVar "arr"))) (EVar "arr"))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "j")) (EVar "x")) (EVar "arr"))) (DoExpr (EApp (EApp (EApp (EVar "sortReverseRange") (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "j") (ELit (LInt 1))))))))
(DTypeSig false "sortExtendRun" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Ordering")))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyCon "Int"))))))))
(DFunDef false "sortExtendRun" ((PVar "cmp") (PVar "arr") (PVar "n") (PVar "lo") (PVar "hi")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp "||" (EBinOp ">=" (EVar "i") (EVar "n")) (EBinOp ">=" (EVar "i") (EBinOp "+" (EVar "lo") (EVar "sortMinRun")))) (EVar "i") (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "sortInsert") (EVar "cmp")) (EVar "arr")) (EVar "lo")) (EVar "i")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")))) (DoExpr (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))))))))) (EApp (EVar "go") (EVar "hi"))))
(DTypeSig false "sortInsert" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Ordering")))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Unit"))))))))
(DFunDef false "sortInsert" ((PVar "cmp") (PVar "arr") (PVar "lo") (PVar "j0") (PVar "x")) (ELetGroup ((lgb "go" (clause ((PVar "j")) (EIf (EBinOp "<=" (EVar "j") (EVar "lo")) (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "j")) (EVar "x")) (EVar "arr")) (EBlock (DoLet false false (PVar "prev") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "j") (ELit (LInt 1)))) (EVar "arr"))) (DoExpr (EMatch (EApp (EApp (EVar "cmp") (EVar "prev")) (EVar "x")) (arm (PCon "Gt") () (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "j")) (EVar "prev")) (EVar "arr"))) (DoExpr (EApp (EVar "go") (EBinOp "-" (EVar "j") (ELit (LInt 1))))))) (arm PWild () (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "j")) (EVar "x")) (EVar "arr")))))))))) (EApp (EVar "go") (EVar "j0"))))
(DTypeSig false "sortMergePasses" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Ordering")))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyApp (TyCon "Array") (TyVar "a")))))))))
(DFunDef false "sortMergePasses" ((PVar "cmp") (PVar "src0") (PVar "dst0") (PVar "bounds") (PVar "runs0")) (ELetGroup ((lgb "go" (clause ((PVar "src") (PVar "dst") (PVar "runs")) (EIf (EBinOp "<=" (EVar "runs") (ELit (LInt 1))) (EVar "src") (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "sortMergePass") (EVar "cmp")) (EVar "src")) (EVar "dst")) (EVar "bounds")) (EVar "runs"))) (DoExpr (EApp (EApp (EApp (EVar "go") (EVar "dst")) (EVar "src")) (EBinOp "/" (EBinOp "+" (EVar "runs") (ELit (LInt 1))) (ELit (LInt 2)))))))))) (EApp (EApp (EApp (EVar "go") (EVar "src0")) (EVar "dst0")) (EVar "runs0"))))
(DTypeSig false "sortMergePass" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Ordering")))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyCon "Unit"))))))))
(DFunDef false "sortMergePass" ((PVar "cmp") (PVar "src") (PVar "dst") (PVar "bounds") (PVar "runs")) (ELetGroup ((lgb "go" (clause ((PVar "p")) (EBlock (DoLet false false (PVar "i") (EBinOp "*" (EVar "p") (ELit (LInt 2)))) (DoExpr (EIf (EBinOp ">=" (EVar "i") (EVar "runs")) (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "p")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "runs")) (EVar "bounds"))) (EVar "bounds")) (EBlock (DoLet false false (PVar "lo") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "bounds"))) (DoLet false false (PVar "mid") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "bounds"))) (DoLet false false (PVar "hi") (EApp (EApp (EVar "arrayGetUnsafe") (EIf (EBinOp "==" (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EVar "runs")) (EVar "runs") (EBinOp "+" (EVar "i") (ELit (LInt 2))))) (EVar "bounds"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "sortMergePair") (EVar "cmp")) (EVar "src")) (EVar "dst")) (EVar "lo")) (EVar "mid")) (EVar "hi"))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "p")) (EVar "lo")) (EVar "bounds"))) (DoExpr (EApp (EVar "go") (EBinOp "+" (EVar "p") (ELit (LInt 1)))))))))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig false "sortMergePair" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Ordering")))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyCon "Unit")))))))))
(DFunDef false "sortMergePair" ((PVar "cmp") (PVar "src") (PVar "dst") (PVar "lo") (PVar "mid") (PVar "hi")) (EIf (EBinOp "||" (EBinOp ">=" (EVar "mid") (EVar "hi")) (EApp (EVar "not") (EApp (EApp (EApp (EVar "sortGtAt") (EVar "cmp")) (EVar "src")) (EVar "mid")))) (EApp (EApp (EApp (EApp (EApp (EVar "arrayBlit") (EVar "src")) (EVar "lo")) (EVar "dst")) (EVar "lo")) (EBinOp "-" (EVar "hi") (EVar "lo"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "sortMergeRuns") (EVar "cmp")) (EVar "src")) (EVar "dst")) (EVar "mid")) (EVar "hi")) (EVar "lo")) (EVar "mid")) (EVar "lo"))))
(DTypeSig false "sortMergeRuns" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Ordering")))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyCon "Unit")))))))))))
(DFunDef false "sortMergeRuns" ((PVar "cmp") (PVar "src") (PVar "dst") (PVar "mid") (PVar "hi") (PVar "i0") (PVar "j0") (PVar "k0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "j") (PVar "k")) (EIf (EBinOp ">=" (EVar "i") (EVar "mid")) (EApp (EApp (EApp (EApp (EApp (EVar "arrayBlit") (EVar "src")) (EVar "j")) (EVar "dst")) (EVar "k")) (EBinOp "-" (EVar "hi") (EVar "j"))) (EIf (EBinOp ">=" (EVar "j") (EVar "hi")) (EApp (EApp (EApp (EApp (EApp (EVar "arrayBlit") (EVar "src")) (EVar "i")) (EVar "dst")) (EVar "k")) (EBinOp "-" (EVar "mid") (EVar "i"))) (EMatch (EApp (EApp (EVar "cmp") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "src"))) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "j")) (EVar "src"))) (arm (PCon "Gt") () (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "k")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "j")) (EVar "src"))) (EVar "dst"))) (DoExpr (EApp (EApp (EApp (EVar "go") (EVar "i")) (EBinOp "+" (EVar "j") (ELit (LInt 1)))) (EBinOp "+" (EVar "k") (ELit (LInt 1))))))) (arm PWild () (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "k")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "src"))) (EVar "dst"))) (DoExpr (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "j")) (EBinOp "+" (EVar "k") (ELit (LInt 1))))))))))))) (EApp (EApp (EApp (EVar "go") (EVar "i0")) (EVar "j0")) (EVar "k0"))))
(DTypeSig false "sortToList" (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "sortToList" ((PVar "arr") (PVar "i") (PVar "acc")) (EIf (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EVar "acc") (EApp (EApp (EApp (EVar "sortToList") (EVar "arr")) (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EBinOp "::" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (EVar "acc")))))
(DTypeSig true "sort" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "sort" ((PVar "xs")) (EApp (EApp (EVar "sortBy") (EVar "compare")) (EVar "xs")))
(DTypeSig true "isSortedBy" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool")))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyCon "Bool")))))
(DFunDef false "isSortedBy" (PWild (PList)) (EVar "True"))
(DFunDef false "isSortedBy" ((PVar "rel") (PCons (PVar "x") (PVar "rest"))) (EApp (EApp (EApp (EVar "isSortedByChunks") (EVar "rel")) (EVar "x")) (EVar "rest")))
(DTypeSig false "isSortedByChunks" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool")))) (TyFun (TyVar "a") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyCon "Bool"))))))
(DFunDef false "isSortedByChunks" ((PVar "rel") (PVar "prev") (PVar "ys")) (EMatch (EApp (EApp (EApp (EApp (EVar "isSortedByRun") (EVar "rel")) (EVar "walkChunk")) (EVar "prev")) (EVar "ys")) (arm (PTuple (PCon "False") PWild PWild) () (EVar "False")) (arm (PTuple (PCon "True") PWild (PList)) () (EVar "True")) (arm (PTuple (PCon "True") (PVar "newest") (PVar "rest")) () (EApp (EApp (EApp (EVar "isSortedByChunks") (EVar "rel")) (EVar "newest")) (EVar "rest")))))
(DTypeSig false "isSortedByRun" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool")))) (TyFun (TyCon "Int") (TyFun (TyVar "a") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyTuple (TyCon "Bool") (TyVar "a") (TyApp (TyCon "List") (TyVar "a")))))))))
(DFunDef false "isSortedByRun" (PWild PWild (PVar "prev") (PList)) (ETuple (EVar "True") (EVar "prev") (EListLit)))
(DFunDef false "isSortedByRun" (PWild (PLit (LInt 0)) (PVar "prev") (PVar "ys")) (ETuple (EVar "True") (EVar "prev") (EVar "ys")))
(DFunDef false "isSortedByRun" ((PVar "rel") (PVar "k") (PVar "prev") (PCons (PVar "y") (PVar "ys"))) (EIf (EApp (EApp (EVar "rel") (EVar "prev")) (EVar "y")) (EApp (EApp (EApp (EApp (EVar "isSortedByRun") (EVar "rel")) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EVar "y")) (EVar "ys")) (ETuple (EVar "False") (EVar "prev") (EListLit))))
(DTypeSig true "isSorted" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Bool"))))
(DFunDef false "isSorted" ((PVar "xs")) (EApp (EApp (EVar "isSortedBy") (EVar "lte")) (EVar "xs")))
(DData Public "Down" ("a") ((variant "Down" (ConPos (TyVar "a")))) ())
(DImpl true "Eq" ((TyApp (TyCon "Down") (TyVar "a"))) ((req "Eq" ((TyVar "a")))) ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Down" (PVar "$der$a0")) (PCon "Down" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")))))))
(DImpl true "Debug" ((TyApp (TyCon "Down") (TyVar "a"))) ((req "Debug" ((TyVar "a")))) ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Down" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Down ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DImpl true "Ord" ((TyApp (TyCon "Down") (TyVar "a"))) ((req "Ord" ((TyVar "a")))) ((im "compare" ((PCon "Down" (PVar "a")) (PCon "Down" (PVar "b"))) (EApp (EApp (EVar "compare") (EVar "b")) (EVar "a")))))
(DTypeSig true "sortOn" (TyConstrained ((cstr "Ord" (TyVar "b"))) (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "b"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyVar "a")))))))
(DFunDef false "sortOn" ((PVar "key") (PVar "xs")) (EBlock (DoLet false false (PVar "decorated") (EApp (EApp (EVar "map") (ELam ((PVar "x")) (ETuple (EApp (EVar "key") (EVar "x")) (EVar "x")))) (EVar "xs"))) (DoExpr (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EApp (EVar "sortBy") (ELam ((PTuple (PVar "k1") PWild) (PTuple (PVar "k2") PWild)) (EApp (EApp (EVar "compare") (EVar "k1")) (EVar "k2")))) (EVar "decorated"))))))
(DTypeSig true "unique" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "unique" ((PVar "xs")) (EApp (EApp (EVar "uniqueOn") (EVar "identity")) (EVar "xs")))
(DTypeSig true "uniqueOn" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "k"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyVar "a")))))))
(DFunDef false "uniqueOn" ((PVar "key") (PVar "xs")) (EBlock (DoLet false false (PVar "keyed") (EApp (EApp (EVar "mapWithIndex") (ELam ((PVar "i") (PVar "x")) (ETuple (EApp (EVar "key") (EVar "x")) (ETuple (EVar "i") (EVar "x"))))) (EVar "xs"))) (DoLet false false (PVar "firsts") (EApp (EVar "firstOfEachKey") (EApp (EApp (EVar "sortBy") (ELam ((PTuple (PVar "k1") PWild) (PTuple (PVar "k2") PWild)) (EApp (EApp (EVar "compare") (EVar "k1")) (EVar "k2")))) (EVar "keyed")))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "length") (EVar "firsts")) (EApp (EVar "length") (EVar "xs"))) (EVar "xs") (EApp (EApp (EVar "map") (ELam ((PVar "entry")) (EApp (EVar "snd") (EApp (EVar "snd") (EVar "entry"))))) (EApp (EApp (EVar "sortBy") (ELam ((PTuple PWild (PTuple (PVar "i") PWild)) (PTuple PWild (PTuple (PVar "j") PWild))) (EApp (EApp (EVar "compare") (EVar "i")) (EVar "j")))) (EVar "firsts")))))))
(DTypeSig false "firstOfEachKey" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "v"))) (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "v"))))))
(DFunDef false "firstOfEachKey" ((PList)) (EListLit))
(DFunDef false "firstOfEachKey" ((PCons (PVar "first") (PVar "rest"))) (EBinOp "::" (EVar "first") (EApp (EVar "firstOfEachKey") (EApp (EApp (EVar "dropWhile") (ELam ((PVar "entry")) (EApp (EApp (EVar "sameKey") (EVar "first")) (EVar "entry")))) (EVar "rest")))))
(DTypeSig false "sameKey" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyTuple (TyVar "k") (TyVar "v")) (TyFun (TyTuple (TyVar "k") (TyVar "v")) (TyCon "Bool")))))
(DFunDef false "sameKey" ((PTuple (PVar "k1") PWild) (PTuple (PVar "k2") PWild)) (EMatch (EApp (EApp (EVar "compare") (EVar "k1")) (EVar "k2")) (arm (PCon "Eq") () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig true "uniqueBy" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool")))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "uniqueBy" ((PVar "same") (PVar "xs")) (ELetGroup ((lgb "go" (clause ((PList) PWild) (EListLit)) (clause ((PCons (PVar "x") (PVar "rest")) (PVar "seen")) (EIf (EApp (EApp (EVar "any") (ELam ((PVar "s")) (EApp (EApp (EVar "same") (EVar "x")) (EVar "s")))) (EVar "seen")) (EApp (EApp (EVar "go") (EVar "rest")) (EVar "seen")) (EIf (EVar "otherwise") (EBinOp "::" (EVar "x") (EApp (EApp (EVar "go") (EVar "rest")) (EBinOp "::" (EVar "x") (EVar "seen")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "xs")) (EListLit))))
(DTypeSig true "deleteBy" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool")))) (TyFun (TyVar "a") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyVar "a")))))))
(DFunDef false "deleteBy" ((PVar "same") (PVar "x") (PVar "xs")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "y") (PVar "rest"))) (EIf (EApp (EApp (EVar "same") (EVar "x")) (EVar "y")) (EVar "rest") (EIf (EVar "otherwise") (EBinOp "::" (EVar "y") (EApp (EVar "go") (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "xs"))))
(DTypeSig true "delete" (TyConstrained ((cstr "Eq" (TyVar "a"))) (TyFun (TyVar "a") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "delete" ((PVar "x") (PVar "xs")) (EApp (EApp (EApp (EVar "deleteBy") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "==" (EVar "$sec$a") (EVar "$sec$b")))) (EVar "x")) (EVar "xs")))
(DTypeSig true "groupBy" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool")))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyVar "a")))))))
(DFunDef false "groupBy" (PWild (PList)) (EListLit))
(DFunDef false "groupBy" ((PVar "same") (PCons (PVar "x") (PVar "xs"))) (EBlock (DoLet false false (PTuple (PVar "grp") (PVar "rest")) (EApp (EApp (EVar "span") (ELam ((PVar "y")) (EApp (EApp (EVar "same") (EVar "x")) (EVar "y")))) (EVar "xs"))) (DoExpr (EBinOp "::" (EBinOp "::" (EVar "x") (EVar "grp")) (EApp (EApp (EVar "groupBy") (EVar "same")) (EVar "rest"))))))
(DTypeSig true "group" (TyConstrained ((cstr "Eq" (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "group" ((PVar "xs")) (EApp (EApp (EVar "groupBy") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "==" (EVar "$sec$a") (EVar "$sec$b")))) (EVar "xs")))
(DTypeSig true "partition" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))))
(DFunDef false "partition" ((PVar "p") (PVar "xs")) (EApp (EApp (EApp (EApp (EVar "partitionOnto") (EVar "p")) (EVar "xs")) (EListLit)) (EListLit)))
(DTypeSig false "partitionOnto" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))))))
(DFunDef false "partitionOnto" (PWild (PList) (PVar "yes") (PVar "no")) (ETuple (EApp (EVar "reverse") (EVar "yes")) (EApp (EVar "reverse") (EVar "no"))))
(DFunDef false "partitionOnto" ((PVar "p") (PCons (PVar "x") (PVar "xs")) (PVar "yes") (PVar "no")) (EIf (EApp (EVar "p") (EVar "x")) (EApp (EApp (EApp (EApp (EVar "partitionOnto") (EVar "p")) (EVar "xs")) (EBinOp "::" (EVar "x") (EVar "yes"))) (EVar "no")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "partitionOnto") (EVar "p")) (EVar "xs")) (EVar "yes")) (EBinOp "::" (EVar "x") (EVar "no"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "somes" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyVar "a"))) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "somes" ((PList)) (EListLit))
(DFunDef false "somes" ((PCons (PCon "Some" (PVar "x")) (PVar "rest"))) (EBinOp "::" (EVar "x") (EApp (EVar "somes") (EVar "rest"))))
(DFunDef false "somes" ((PCons (PCon "None") (PVar "rest"))) (EApp (EVar "somes") (EVar "rest")))
(DTypeSig true "oks" (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyVar "e")) (TyVar "a"))) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "oks" ((PList)) (EListLit))
(DFunDef false "oks" ((PCons (PCon "Ok" (PVar "x")) (PVar "rest"))) (EBinOp "::" (EVar "x") (EApp (EVar "oks") (EVar "rest"))))
(DFunDef false "oks" ((PCons (PCon "Err" PWild) (PVar "rest"))) (EApp (EVar "oks") (EVar "rest")))
(DTypeSig true "errs" (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyVar "e")) (TyVar "a"))) (TyApp (TyCon "List") (TyVar "e"))))
(DFunDef false "errs" ((PList)) (EListLit))
(DFunDef false "errs" ((PCons (PCon "Err" (PVar "e")) (PVar "rest"))) (EBinOp "::" (EVar "e") (EApp (EVar "errs") (EVar "rest"))))
(DFunDef false "errs" ((PCons (PCon "Ok" PWild) (PVar "rest"))) (EApp (EVar "errs") (EVar "rest")))
(DTypeSig true "partitionResults" (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyVar "e")) (TyVar "a"))) (TyTuple (TyApp (TyCon "List") (TyVar "e")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "partitionResults" ((PVar "rs")) (EApp (EApp (EApp (EVar "partitionResultsOnto") (EVar "rs")) (EListLit)) (EListLit)))
(DTypeSig false "partitionResultsOnto" (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyVar "e")) (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyVar "e")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyTuple (TyApp (TyCon "List") (TyVar "e")) (TyApp (TyCon "List") (TyVar "a")))))))
(DFunDef false "partitionResultsOnto" ((PList) (PVar "es") (PVar "xs")) (ETuple (EApp (EVar "reverse") (EVar "es")) (EApp (EVar "reverse") (EVar "xs"))))
(DFunDef false "partitionResultsOnto" ((PCons (PCon "Ok" (PVar "x")) (PVar "rest")) (PVar "es") (PVar "xs")) (EApp (EApp (EApp (EVar "partitionResultsOnto") (EVar "rest")) (EVar "es")) (EBinOp "::" (EVar "x") (EVar "xs"))))
(DFunDef false "partitionResultsOnto" ((PCons (PCon "Err" (PVar "e")) (PVar "rest")) (PVar "es") (PVar "xs")) (EApp (EApp (EApp (EVar "partitionResultsOnto") (EVar "rest")) (EBinOp "::" (EVar "e") (EVar "es"))) (EVar "xs")))
(DTypeSig true "tally" (TyConstrained ((cstr "Eq" (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyTuple (TyVar "a") (TyCon "Int"))))))
(DFunDef false "tally" ((PVar "xs")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "acc")) (EVar "acc")) (clause ((PCons (PVar "x") (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EVar "bump") (EVar "x")) (EVar "acc"))))) (lgb "bump" (clause ((PVar "x") (PList)) (EListLit (ETuple (EVar "x") (ELit (LInt 1))))) (clause ((PVar "x") (PCons (PTuple (PVar "k") (PVar "c")) (PVar "kvs"))) (EIf (EBinOp "==" (EVar "k") (EVar "x")) (EBinOp "::" (ETuple (EVar "k") (EBinOp "+" (EVar "c") (ELit (LInt 1)))) (EVar "kvs")) (EIf (EVar "otherwise") (EBinOp "::" (ETuple (EVar "k") (EVar "c")) (EApp (EApp (EVar "bump") (EVar "x")) (EVar "kvs"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "xs")) (EListLit))))
(DTypeSig true "zip" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "b")) (TyApp (TyCon "List") (TyTuple (TyVar "a") (TyVar "b"))))))
(DFunDef false "zip" ((PList) PWild) (EListLit))
(DFunDef false "zip" (PWild (PList)) (EListLit))
(DFunDef false "zip" ((PCons (PVar "x") (PVar "xs")) (PCons (PVar "y") (PVar "ys"))) (EBinOp "::" (ETuple (EVar "x") (EVar "y")) (EApp (EApp (EVar "zip") (EVar "xs")) (EVar "ys"))))
(DTypeSig true "zipLongest" (TyFun (TyVar "a") (TyFun (TyVar "b") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "b")) (TyApp (TyCon "List") (TyTuple (TyVar "a") (TyVar "b"))))))))
(DFunDef false "zipLongest" ((PVar "a") (PVar "b") (PVar "xs") (PVar "ys")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "rest")) (EApp (EApp (EVar "map") (ELam ((PVar "y")) (ETuple (EVar "a") (EVar "y")))) (EVar "rest"))) (clause ((PVar "rest") (PList)) (EApp (EApp (EVar "map") (ELam ((PVar "x")) (ETuple (EVar "x") (EVar "b")))) (EVar "rest"))) (clause ((PCons (PVar "x") (PVar "xs2")) (PCons (PVar "y") (PVar "ys2"))) (EBinOp "::" (ETuple (EVar "x") (EVar "y")) (EApp (EApp (EVar "go") (EVar "xs2")) (EVar "ys2")))))) (EApp (EApp (EVar "go") (EVar "xs")) (EVar "ys"))))
(DTypeSig true "zip3" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "b")) (TyFun (TyApp (TyCon "List") (TyVar "c")) (TyApp (TyCon "List") (TyTuple (TyVar "a") (TyVar "b") (TyVar "c")))))))
(DFunDef false "zip3" ((PList) PWild PWild) (EListLit))
(DFunDef false "zip3" (PWild (PList) PWild) (EListLit))
(DFunDef false "zip3" (PWild PWild (PList)) (EListLit))
(DFunDef false "zip3" ((PCons (PVar "x") (PVar "xs")) (PCons (PVar "y") (PVar "ys")) (PCons (PVar "z") (PVar "zs"))) (EBinOp "::" (ETuple (EVar "x") (EVar "y") (EVar "z")) (EApp (EApp (EApp (EVar "zip3") (EVar "xs")) (EVar "ys")) (EVar "zs"))))
(DTypeSig true "zipWith" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "b") (TyEffect () (Some "e") (TyVar "c")))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "b")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyVar "c")))))))
(DFunDef false "zipWith" (PWild (PList) PWild) (EListLit))
(DFunDef false "zipWith" (PWild PWild (PList)) (EListLit))
(DFunDef false "zipWith" ((PVar "f") (PCons (PVar "x") (PVar "xs")) (PCons (PVar "y") (PVar "ys"))) (EBinOp "::" (EApp (EApp (EVar "f") (EVar "x")) (EVar "y")) (EApp (EApp (EApp (EVar "zipWith") (EVar "f")) (EVar "xs")) (EVar "ys"))))
(DTypeSig true "zipExact" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "b")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyVar "a") (TyVar "b")))))))
(DFunDef false "zipExact" ((PVar "xs") (PVar "ys")) (EIf (EBinOp "==" (EApp (EVar "length") (EVar "xs")) (EApp (EVar "length") (EVar "ys"))) (EApp (EVar "Some") (EApp (EApp (EVar "zip") (EVar "xs")) (EVar "ys"))) (EVar "None")))
(DTypeSig true "zipWithExact" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "b") (TyEffect () (Some "e") (TyVar "c")))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "b")) (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyVar "c"))))))))
(DFunDef false "zipWithExact" ((PVar "f") (PVar "xs") (PVar "ys")) (EIf (EBinOp "==" (EApp (EVar "length") (EVar "xs")) (EApp (EVar "length") (EVar "ys"))) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "zipWith") (EVar "f")) (EVar "xs")) (EVar "ys"))) (EVar "None")))
(DTypeSig true "zip4" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "b")) (TyFun (TyApp (TyCon "List") (TyVar "c")) (TyFun (TyApp (TyCon "List") (TyVar "d")) (TyApp (TyCon "List") (TyTuple (TyVar "a") (TyVar "b") (TyVar "c") (TyVar "d"))))))))
(DFunDef false "zip4" ((PList) PWild PWild PWild) (EListLit))
(DFunDef false "zip4" (PWild (PList) PWild PWild) (EListLit))
(DFunDef false "zip4" (PWild PWild (PList) PWild) (EListLit))
(DFunDef false "zip4" (PWild PWild PWild (PList)) (EListLit))
(DFunDef false "zip4" ((PCons (PVar "w") (PVar "ws")) (PCons (PVar "x") (PVar "xs")) (PCons (PVar "y") (PVar "ys")) (PCons (PVar "z") (PVar "zs"))) (EBinOp "::" (ETuple (EVar "w") (EVar "x") (EVar "y") (EVar "z")) (EApp (EApp (EApp (EApp (EVar "zip4") (EVar "ws")) (EVar "xs")) (EVar "ys")) (EVar "zs"))))
(DTypeSig true "zipWith3" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "b") (TyFun (TyVar "c") (TyEffect () (Some "e") (TyVar "d"))))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "b")) (TyFun (TyApp (TyCon "List") (TyVar "c")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyVar "d"))))))))
(DFunDef false "zipWith3" (PWild (PList) PWild PWild) (EListLit))
(DFunDef false "zipWith3" (PWild PWild (PList) PWild) (EListLit))
(DFunDef false "zipWith3" (PWild PWild PWild (PList)) (EListLit))
(DFunDef false "zipWith3" ((PVar "f") (PCons (PVar "x") (PVar "xs")) (PCons (PVar "y") (PVar "ys")) (PCons (PVar "z") (PVar "zs"))) (EBinOp "::" (EApp (EApp (EApp (EVar "f") (EVar "x")) (EVar "y")) (EVar "z")) (EApp (EApp (EApp (EApp (EVar "zipWith3") (EVar "f")) (EVar "xs")) (EVar "ys")) (EVar "zs"))))
(DTypeSig true "unzip" (TyFun (TyApp (TyCon "List") (TyTuple (TyVar "a") (TyVar "b"))) (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "b")))))
(DFunDef false "unzip" ((PList)) (ETuple (EListLit) (EListLit)))
(DFunDef false "unzip" ((PCons (PTuple (PVar "x") (PVar "y")) (PVar "xys"))) (ELet false (PTuple (PVar "xs") (PVar "ys")) (EApp (EVar "unzip") (EVar "xys")) (ETuple (EBinOp "::" (EVar "x") (EVar "xs")) (EBinOp "::" (EVar "y") (EVar "ys")))))
(DTypeSig true "unzip3" (TyFun (TyApp (TyCon "List") (TyTuple (TyVar "a") (TyVar "b") (TyVar "c"))) (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "b")) (TyApp (TyCon "List") (TyVar "c")))))
(DFunDef false "unzip3" ((PList)) (ETuple (EListLit) (EListLit) (EListLit)))
(DFunDef false "unzip3" ((PCons (PTuple (PVar "x") (PVar "y") (PVar "z")) (PVar "rest"))) (ELet false (PTuple (PVar "xs") (PVar "ys") (PVar "zs")) (EApp (EVar "unzip3") (EVar "rest")) (ETuple (EBinOp "::" (EVar "x") (EVar "xs")) (EBinOp "::" (EVar "y") (EVar "ys")) (EBinOp "::" (EVar "z") (EVar "zs")))))
(DProp false "reverse is an involution" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EApp (EVar "eq") (EApp (EVar "reverse") (EApp (EVar "reverse") (EVar "xs")))) (EVar "xs")))
(DProp false "take n ++ drop n recovers the list" ((pp "n" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EApp (EVar "eq") (EBinOp "++" (EApp (EApp (EVar "take") (EVar "n")) (EVar "xs")) (EApp (EApp (EVar "drop") (EVar "n")) (EVar "xs")))) (EVar "xs")))
(DProp false "splitAt agrees with take/drop" ((pp "n" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PTuple (PVar "a") (PVar "b")) (EApp (EApp (EVar "splitAt") (EVar "n")) (EVar "xs"))) (DoExpr (EBinOp "&&" (EApp (EApp (EVar "eq") (EVar "a")) (EApp (EApp (EVar "take") (EVar "n")) (EVar "xs"))) (EApp (EApp (EVar "eq") (EVar "b")) (EApp (EApp (EVar "drop") (EVar "n")) (EVar "xs")))))))
(DProp false "span ++ recovers the list" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PTuple (PVar "a") (PVar "b")) (EApp (EApp (EVar "span") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 5))))) (EVar "xs"))) (DoExpr (EApp (EApp (EVar "eq") (EBinOp "++" (EVar "a") (EVar "b"))) (EVar "xs")))))
(DProp false "sort is ascending and length-preserving" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "ys") (EApp (EVar "sort") (EVar "xs"))) (DoExpr (EBinOp "&&" (EApp (EVar "isSorted") (EVar "ys")) (EBinOp "==" (EApp (EVar "length") (EVar "ys")) (EApp (EVar "length") (EVar "xs")))))))
(DTypeSig false "refInsert" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Ordering")))) (TyFun (TyVar "a") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyVar "a")))))))
(DFunDef false "refInsert" ((PVar "cmp") (PVar "x") (PVar "sorted")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit (EVar "x"))) (clause ((PCons (PVar "y") (PVar "ys"))) (EMatch (EApp (EApp (EVar "cmp") (EVar "y")) (EVar "x")) (arm (PCon "Gt") () (EBinOp "::" (EVar "x") (EBinOp "::" (EVar "y") (EVar "ys")))) (arm PWild () (EBinOp "::" (EVar "y") (EApp (EVar "go") (EVar "ys")))))))) (EApp (EVar "go") (EVar "sorted"))))
(DTypeSig false "refGo" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Ordering")))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyVar "a")))))))
(DFunDef false "refGo" (PWild (PVar "acc") (PList)) (EVar "acc"))
(DFunDef false "refGo" ((PVar "cmp") (PVar "acc") (PCons (PVar "x") (PVar "rest"))) (EApp (EApp (EApp (EVar "refGo") (EVar "cmp")) (EApp (EApp (EApp (EVar "refInsert") (EVar "cmp")) (EVar "x")) (EVar "acc"))) (EVar "rest")))
(DProp false "sortBy is stable: key-only comparator matches a reference insertion sort" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "keyed") (EApp (EApp (EVar "zip") (EApp (EApp (EVar "map") (ELam ((PVar "x")) (EBinOp "%" (EVar "x") (ELit (LInt 7))))) (EVar "xs"))) (EApp (EApp (EVar "range") (ELit (LInt 0))) (EApp (EVar "length") (EVar "xs"))))) (DoLet false false (PVar "byKey") (ELam ((PTuple (PVar "ka") PWild) (PTuple (PVar "kb") PWild)) (EApp (EApp (EVar "compare") (EVar "ka")) (EVar "kb")))) (DoExpr (EApp (EApp (EVar "eq") (EApp (EApp (EVar "sortBy") (EVar "byKey")) (EVar "keyed"))) (EApp (EApp (EApp (EVar "refGo") (EVar "byKey")) (EListLit)) (EVar "keyed"))))))
(DProp false "sortBy agrees with a reference insertion sort on Int" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EApp (EVar "eq") (EApp (EApp (EVar "sortBy") (EVar "compare")) (EVar "xs"))) (EApp (EApp (EApp (EVar "refGo") (EVar "compare")) (EListLit)) (EVar "xs"))))
(DProp false "partition splits by the predicate" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PTuple (PVar "yes") (PVar "no")) (EApp (EApp (EVar "partition") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 0))))) (EVar "xs"))) (DoExpr (EBinOp "&&" (EApp (EApp (EVar "all") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 0))))) (EVar "yes")) (EApp (EApp (EVar "all") (ELam ((PVar "$sec$s")) (EBinOp "<=" (EVar "$sec$s") (ELit (LInt 0))))) (EVar "no"))))))
(DProp false "somes length is at most the input length" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "os") (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EIf (EApp (EVar "isEven") (EVar "n")) (EApp (EVar "Some") (EVar "n")) (EVar "None")))) (EVar "xs"))) (DoExpr (EBinOp "<=" (EApp (EVar "length") (EApp (EVar "somes") (EVar "os"))) (EApp (EVar "length") (EVar "os"))))))
(DProp false "partitionResults sizes sum to the input length" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "rs") (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EIf (EApp (EVar "isEven") (EVar "n")) (EApp (EVar "Ok") (EVar "n")) (EAnnot (EApp (EVar "Err") (EVar "n")) (TyApp (TyApp (TyCon "Result") (TyCon "Int")) (TyCon "Int")))))) (EVar "xs"))) (DoLet false false (PTuple (PVar "es") (PVar "os")) (EApp (EVar "partitionResults") (EVar "rs"))) (DoExpr (EBinOp "==" (EBinOp "+" (EApp (EVar "length") (EVar "es")) (EApp (EVar "length") (EVar "os"))) (EApp (EVar "length") (EVar "rs"))))))
(DProp false "oks/errs agree with partitionResults" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "rs") (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EIf (EApp (EVar "isEven") (EVar "n")) (EApp (EVar "Ok") (EVar "n")) (EAnnot (EApp (EVar "Err") (EVar "n")) (TyApp (TyApp (TyCon "Result") (TyCon "Int")) (TyCon "Int")))))) (EVar "xs"))) (DoLet false false (PTuple (PVar "es") (PVar "os")) (EApp (EVar "partitionResults") (EVar "rs"))) (DoExpr (EBinOp "&&" (EApp (EApp (EVar "eq") (EVar "es")) (EApp (EVar "errs") (EVar "rs"))) (EApp (EApp (EVar "eq") (EVar "os")) (EApp (EVar "oks") (EVar "rs")))))))
(DProp false "unique removes all duplicates" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EApp (EVar "eq") (EApp (EVar "unique") (EApp (EVar "unique") (EVar "xs")))) (EApp (EVar "unique") (EVar "xs"))))
(DProp false "concat of group recovers the list" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EApp (EVar "eq") (EApp (EVar "flat") (EApp (EVar "group") (EVar "xs")))) (EVar "xs")))
(DProp false "span prefix all satisfies, and concatenates back" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PTuple (PVar "a") (PVar "b")) (EApp (EApp (EVar "span") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 5))))) (EVar "xs"))) (DoExpr (EBinOp "&&" (EApp (EApp (EVar "all") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 5))))) (EVar "a")) (EApp (EApp (EVar "eq") (EBinOp "++" (EVar "a") (EVar "b"))) (EVar "xs"))))))
(DProp false "takeWhile ++ dropWhile recovers the list" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EApp (EVar "eq") (EBinOp "++" (EApp (EApp (EVar "takeWhile") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 5))))) (EVar "xs")) (EApp (EApp (EVar "dropWhile") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 5))))) (EVar "xs")))) (EVar "xs")))
(DProp false "break equals span of the negated predicate" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PTuple (PVar "a1") (PVar "b1")) (EApp (EApp (EVar "break") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 5))))) (EVar "xs"))) (DoLet false false (PTuple (PVar "a2") (PVar "b2")) (EApp (EApp (EVar "span") (ELam ((PVar "x")) (EApp (EVar "not") (EBinOp ">" (EVar "x") (ELit (LInt 5)))))) (EVar "xs"))) (DoExpr (EBinOp "&&" (EApp (EApp (EVar "eq") (EVar "a1")) (EVar "a2")) (EApp (EApp (EVar "eq") (EVar "b1")) (EVar "b2"))))))
(DProp false "range length is max 0 (hi - lo)" ((pp "lo" (TyCon "Int")) (pp "hi" (TyCon "Int"))) (EBinOp "==" (EApp (EVar "length") (EApp (EApp (EVar "range") (EVar "lo")) (EVar "hi"))) (EApp (EApp (EVar "max") (ELit (LInt 0))) (EBinOp "-" (EVar "hi") (EVar "lo")))))
(DTypeSig false "spanRef" (TyFun (TyFun (TyVar "a") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "spanRef" (PWild (PList)) (ETuple (EListLit) (EListLit)))
(DFunDef false "spanRef" ((PVar "p") (PCons (PVar "x") (PVar "rest"))) (EIf (EApp (EVar "p") (EVar "x")) (ELet false (PTuple (PVar "a") (PVar "b")) (EApp (EApp (EVar "spanRef") (EVar "p")) (EVar "rest")) (ETuple (EBinOp "::" (EVar "x") (EVar "a")) (EVar "b"))) (EIf (EVar "otherwise") (ETuple (EListLit) (EBinOp "::" (EVar "x") (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "findIndicesRef" (TyFun (TyFun (TyVar "a") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "findIndicesRef" ((PVar "p") (PVar "xs")) (EApp (EApp (EApp (EVar "findIndicesRefGo") (EVar "p")) (ELit (LInt 0))) (EVar "xs")))
(DTypeSig false "findIndicesRefGo" (TyFun (TyFun (TyVar "a") (TyCon "Bool")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "findIndicesRefGo" (PWild PWild (PList)) (EListLit))
(DFunDef false "findIndicesRefGo" ((PVar "p") (PVar "i") (PCons (PVar "x") (PVar "rest"))) (EIf (EApp (EVar "p") (EVar "x")) (EBinOp "::" (EVar "i") (EApp (EApp (EApp (EVar "findIndicesRefGo") (EVar "p")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "findIndicesRefGo") (EVar "p")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DProp false "span agrees with a plain reference on all, none, mixed, [] and singletons" ((pp "k" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "none") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "eq") (EApp (EApp (EVar "span") (ELam ((PVar "x")) (EVar "True"))) (EVar "xs"))) (EApp (EApp (EVar "spanRef") (ELam ((PVar "x")) (EVar "True"))) (EVar "xs"))) (EApp (EApp (EVar "eq") (EApp (EApp (EVar "span") (ELam ((PVar "x")) (EVar "False"))) (EVar "xs"))) (EApp (EApp (EVar "spanRef") (ELam ((PVar "x")) (EVar "False"))) (EVar "xs")))) (EApp (EApp (EVar "eq") (EApp (EApp (EVar "span") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (EVar "k")))) (EVar "xs"))) (EApp (EApp (EVar "spanRef") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (EVar "k")))) (EVar "xs")))) (EApp (EApp (EVar "eq") (EApp (EApp (EVar "span") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (EVar "k")))) (EVar "none"))) (EApp (EApp (EVar "spanRef") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (EVar "k")))) (EVar "none")))) (EApp (EApp (EVar "eq") (EApp (EApp (EVar "span") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (EVar "k")))) (EListLit (EVar "k")))) (EApp (EApp (EVar "spanRef") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (EVar "k")))) (EListLit (EVar "k"))))) (EApp (EApp (EVar "eq") (EApp (EApp (EVar "span") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 3))))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 1))))) (EApp (EApp (EVar "spanRef") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 3))))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 1)))))))))
(DProp false "break agrees with a plain reference on all, none, mixed, [] and singletons" ((pp "k" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "none") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "eq") (EApp (EApp (EVar "break") (ELam ((PVar "x")) (EVar "True"))) (EVar "xs"))) (EApp (EApp (EVar "spanRef") (ELam ((PVar "x")) (EVar "False"))) (EVar "xs"))) (EApp (EApp (EVar "eq") (EApp (EApp (EVar "break") (ELam ((PVar "x")) (EVar "False"))) (EVar "xs"))) (EApp (EApp (EVar "spanRef") (ELam ((PVar "x")) (EVar "True"))) (EVar "xs")))) (EApp (EApp (EVar "eq") (EApp (EApp (EVar "break") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (EVar "k")))) (EVar "xs"))) (EApp (EApp (EVar "spanRef") (ELam ((PVar "x")) (EApp (EVar "not") (EBinOp ">" (EVar "x") (EVar "k"))))) (EVar "xs")))) (EApp (EApp (EVar "eq") (EApp (EApp (EVar "break") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (EVar "k")))) (EVar "none"))) (EApp (EApp (EVar "spanRef") (ELam ((PVar "x")) (EApp (EVar "not") (EBinOp ">" (EVar "x") (EVar "k"))))) (EVar "none")))) (EApp (EApp (EVar "eq") (EApp (EApp (EVar "break") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (EVar "k")))) (EListLit (EVar "k")))) (EApp (EApp (EVar "spanRef") (ELam ((PVar "x")) (EApp (EVar "not") (EBinOp ">" (EVar "x") (EVar "k"))))) (EListLit (EVar "k"))))))))
(DProp false "findIndices agrees with a plain reference on all, none, mixed, [] and singletons" ((pp "k" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "none") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "eq") (EApp (EApp (EVar "findIndices") (ELam ((PVar "x")) (EVar "True"))) (EVar "xs"))) (EApp (EApp (EVar "findIndicesRef") (ELam ((PVar "x")) (EVar "True"))) (EVar "xs"))) (EApp (EApp (EVar "eq") (EApp (EApp (EVar "findIndices") (ELam ((PVar "x")) (EVar "False"))) (EVar "xs"))) (EApp (EApp (EVar "findIndicesRef") (ELam ((PVar "x")) (EVar "False"))) (EVar "xs")))) (EApp (EApp (EVar "eq") (EApp (EApp (EVar "findIndices") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (EVar "k")))) (EVar "xs"))) (EApp (EApp (EVar "findIndicesRef") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (EVar "k")))) (EVar "xs")))) (EApp (EApp (EVar "eq") (EApp (EApp (EVar "findIndices") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (EVar "k")))) (EVar "none"))) (EApp (EApp (EVar "findIndicesRef") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (EVar "k")))) (EVar "none")))) (EApp (EApp (EVar "eq") (EApp (EApp (EVar "findIndices") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (EVar "k")))) (EListLit (EVar "k")))) (EApp (EApp (EVar "findIndicesRef") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (EVar "k")))) (EListLit (EVar "k"))))) (EApp (EApp (EVar "eq") (EApp (EApp (EVar "findIndices") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 3))))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 1))))) (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 3))))))))
(DProp false "elemIndices agrees with the plain findIndices reference on [] and singletons" ((pp "k" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "eq") (EApp (EApp (EVar "elemIndices") (EVar "k")) (EListLit))) (EApp (EApp (EVar "findIndicesRef") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "k")))) (EListLit))) (EApp (EApp (EVar "eq") (EApp (EApp (EVar "elemIndices") (EVar "k")) (EListLit (EVar "k")))) (EListLit (ELit (LInt 0))))) (EApp (EApp (EVar "eq") (EApp (EApp (EVar "elemIndices") (EVar "k")) (EVar "xs"))) (EApp (EApp (EVar "findIndicesRef") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "k")))) (EVar "xs")))))
(DProp false "unsnoc is None exactly on the empty list" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "isNone") (EApp (EVar "unsnoc") (EVar "xs"))) (EApp (EVar "isEmpty") (EVar "xs"))))
(DProp false "unsnoc splits the list into its init and last" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EMatch (EApp (EVar "unsnoc") (EVar "xs")) (arm (PCon "None") () (EApp (EVar "isEmpty") (EVar "xs"))) (arm (PCon "Some" (PTuple (PVar "front") (PVar "final"))) () (EApp (EApp (EVar "eq") (EBinOp "++" (EVar "front") (EListLit (EVar "final")))) (EVar "xs")))))
(DProp false "unsnoc agrees with init and last" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "pair") (ETuple (EApp (EVar "init") (EVar "xs")) (EApp (EVar "last") (EVar "xs")))) (DoExpr (EMatch (EApp (EVar "unsnoc") (EVar "xs")) (arm (PCon "None") () (EApp (EApp (EVar "eq") (EVar "pair")) (ETuple (EVar "None") (EVar "None")))) (arm (PCon "Some" (PTuple (PVar "front") (PVar "final"))) () (EApp (EApp (EVar "eq") (EVar "pair")) (ETuple (EApp (EVar "Some") (EVar "front")) (EApp (EVar "Some") (EVar "final")))))))))
(DTypeSig false "strictAscentRef" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Bool")))
(DFunDef false "strictAscentRef" ((PList)) (EVar "True"))
(DFunDef false "strictAscentRef" ((PList PWild)) (EVar "True"))
(DFunDef false "strictAscentRef" ((PCons (PVar "x") (PCons (PVar "y") (PVar "rest")))) (EBinOp "&&" (EBinOp "<" (EVar "x") (EVar "y")) (EApp (EVar "strictAscentRef") (EBinOp "::" (EVar "y") (EVar "rest")))))
(DProp false "isSortedBy (<) agrees with the hand-written strict ascent check" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "isSortedBy") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "<" (EVar "$sec$a") (EVar "$sec$b")))) (EVar "xs")) (EApp (EVar "strictAscentRef") (EVar "xs"))) (EBinOp "==" (EApp (EApp (EVar "isSortedBy") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "<" (EVar "$sec$a") (EVar "$sec$b")))) (EApp (EVar "sort") (EVar "xs"))) (EApp (EVar "strictAscentRef") (EApp (EVar "sort") (EVar "xs"))))))
(DProp false "isSortedBy is True for the empty and one-element lists" ((pp "x" (TyCon "Int"))) (EBinOp "&&" (EApp (EApp (EVar "isSortedBy") (ELam ((PVar "a") (PVar "b")) (EVar "False"))) (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EApp (EVar "isSortedBy") (ELam ((PVar "a") (PVar "b")) (EVar "False"))) (EListLit (EVar "x")))))
(DTypeSig false "loggingLt" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "loggingLt" ((PVar "seen") (PVar "x") (PVar "y")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (ETuple (EVar "x") (EVar "y")) (EUnOp "!" (EVar "seen"))))) (DoExpr (EBinOp "<" (EVar "x") (EVar "y")))))
(DProp false "isSortedBy calls rel on adjacent pairs left to right and stops at the first False" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "seen") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "result") (EApp (EApp (EVar "isSortedBy") (EApp (EVar "loggingLt") (EVar "seen"))) (EVar "xs"))) (DoLet false false (PVar "pairs") (EApp (EApp (EVar "zip") (EVar "xs")) (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EVar "xs")))) (DoLet false false (PTuple (PVar "good") (PVar "rest")) (EApp (EApp (EVar "span") (ELam ((PVar "p")) (EBinOp "<" (EApp (EVar "fst") (EVar "p")) (EApp (EVar "snd") (EVar "p"))))) (EVar "pairs"))) (DoExpr (EBinOp "&&" (EApp (EApp (EVar "eq") (EApp (EVar "reverse") (EUnOp "!" (EVar "seen")))) (EBinOp "++" (EVar "good") (EApp (EApp (EVar "take") (ELit (LInt 1))) (EVar "rest")))) (EBinOp "==" (EVar "result") (EApp (EVar "isEmpty") (EVar "rest")))))))
(DProp false "isSorted holds for every sorted list" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EVar "isSorted") (EApp (EVar "sort") (EVar "xs"))))
(DProp false "isSorted allows equal neighbours" ((pp "x" (TyCon "Int")) (pp "n" (TyCon "Int"))) (EApp (EVar "isSorted") (EApp (EApp (EVar "replicate") (EBinOp "%" (EApp (EVar "abs") (EVar "n")) (ELit (LInt 20)))) (EVar "x"))))
(DProp false "isSorted agrees with isSortedBy (<=)" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "isSorted") (EVar "xs")) (EApp (EApp (EVar "isSortedBy") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "<=" (EVar "$sec$a") (EVar "$sec$b")))) (EVar "xs"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("core") ((mem "Ordering" true) (mem "Ord" false) (mem "Debug" false) (mem "Option" false) (mem "Result" false))))
(DUse true (UseGroup ("core") ((mem "Filterable" false) (mem "filter" false) (mem "filterMap" false))))
(DTypeSig true "singleton" (TyFun (TyVar "a") (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "singleton" ((PVar "a")) (EListLit (EVar "a")))
(DTypeSig true "range" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "range" ((PVar "lo") (PVar "hi")) (ERangeList (EVar "lo") (EVar "hi") false))
(DTypeSig true "rangeStep" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "rangeStep" ((PVar "lo") (PVar "hi") (PVar "step")) (EIf (EBinOp "||" (EBinOp "&&" (EBinOp ">" (EVar "step") (ELit (LInt 0))) (EBinOp "<" (EVar "lo") (EVar "hi"))) (EBinOp "&&" (EBinOp "<" (EVar "step") (ELit (LInt 0))) (EBinOp ">" (EVar "lo") (EVar "hi")))) (EBinOp "::" (EVar "lo") (EApp (EApp (EApp (EVar "rangeStepFrom") (EVar "lo")) (EVar "hi")) (EVar "step"))) (EIf (EVar "otherwise") (EListLit) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "rangeStepFrom" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "rangeStepFrom" ((PVar "lo") (PVar "hi") (PVar "step")) (EMatch (EApp (EApp (EVar "checkedAdd") (EVar "lo")) (EVar "step")) (arm (PCon "Some" (PVar "next")) () (EApp (EApp (EApp (EVar "rangeStep") (EVar "next")) (EVar "hi")) (EVar "step"))) (arm (PCon "None") () (EListLit))))
(DTypeSig true "replicate" (TyFun (TyCon "Int") (TyFun (TyVar "a") (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "replicate" ((PVar "n") (PVar "x")) (EApp (EApp (EVar "replicateDbl") (EVar "n")) (EVar "x")))
(DTypeSig false "replicateDbl" (TyFun (TyCon "Int") (TyFun (TyVar "a") (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "replicateDbl" ((PVar "k") (PVar "x")) (EIf (EBinOp "<=" (EVar "k") (ELit (LInt 0))) (EListLit) (EBlock (DoLet false false (PVar "h") (EApp (EApp (EVar "replicateDbl") (EBinOp "/" (EVar "k") (ELit (LInt 2)))) (EVar "x"))) (DoExpr (EIf (EApp (EVar "isEven") (EVar "k")) (EBinOp "++" (EVar "h") (EVar "h")) (EBinOp "::" (EVar "x") (EBinOp "++" (EVar "h") (EVar "h"))))))))
(DTypeSig true "iterate" (TyFun (TyCon "Int") (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "a"))) (TyFun (TyVar "a") (TyEffect () (Some "e") (TyApp (TyCon "List") (TyVar "a")))))))
(DFunDef false "iterate" ((PVar "n") (PVar "f") (PVar "x")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EListLit) (EIf (EVar "otherwise") (EBinOp "::" (EVar "x") (EApp (EApp (EApp (EVar "iterate") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "f")) (EApp (EVar "f") (EVar "x")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "unfold" (TyFun (TyFun (TyVar "b") (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyTuple (TyVar "a") (TyVar "b"))))) (TyFun (TyVar "b") (TyEffect () (Some "e") (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "unfold" ((PVar "gen") (PVar "seed")) (EMatch (EApp (EVar "gen") (EVar "seed")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PTuple (PVar "x") (PVar "next"))) () (EBinOp "::" (EVar "x") (EApp (EApp (EVar "unfold") (EVar "gen")) (EVar "next"))))))
(DTypeSig true "head" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a"))))
(DFunDef false "head" ((PList)) (EVar "None"))
(DFunDef false "head" ((PCons (PVar "x") PWild)) (EApp (EVar "Some") (EVar "x")))
(DTypeSig true "tail" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "tail" ((PList)) (EVar "None"))
(DFunDef false "tail" ((PCons PWild (PVar "xs"))) (EApp (EVar "Some") (EVar "xs")))
(DTypeSig true "uncons" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "Option") (TyTuple (TyVar "a") (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "uncons" ((PList)) (EVar "None"))
(DFunDef false "uncons" ((PCons (PVar "x") (PVar "xs"))) (EApp (EVar "Some") (ETuple (EVar "x") (EVar "xs"))))
(DTypeSig true "last" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a"))))
(DFunDef false "last" ((PList)) (EVar "None"))
(DFunDef false "last" ((PList (PVar "x"))) (EApp (EVar "Some") (EVar "x")))
(DFunDef false "last" ((PCons (PVar "_x") (PVar "xs"))) (EApp (EVar "last") (EVar "xs")))
(DTypeSig true "init" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "init" ((PList)) (EVar "None"))
(DFunDef false "init" ((PCons (PVar "_x") (PList))) (EApp (EVar "Some") (EListLit)))
(DFunDef false "init" ((PCons (PVar "x") (PVar "xs"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EVar "x") (EVar "$sec$s")))) (EApp (EVar "init") (EVar "xs"))))
(DTypeSig true "unsnoc" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyVar "a")))))
(DFunDef false "unsnoc" ((PList)) (EVar "None"))
(DFunDef false "unsnoc" ((PCons (PVar "x") (PVar "xs"))) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "unsnocChunks") (EListLit)) (EVar "x")) (EVar "xs"))))
(DTypeSig false "walkChunk" (TyCon "Int"))
(DFunDef false "walkChunk" () (ELit (LInt 250)))
(DTypeSig false "unsnocChunks" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyVar "a"))) (TyFun (TyVar "a") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyVar "a"))))))
(DFunDef false "unsnocChunks" ((PVar "done") (PVar "x") (PVar "ys")) (EMatch (EApp (EApp (EApp (EApp (EVar "unsnocRun") (EListLit)) (EVar "walkChunk")) (EVar "x")) (EVar "ys")) (arm (PTuple (PVar "cur") (PVar "final") (PList)) () (ETuple (EApp (EApp (EVar "unsnocJoin") (EBinOp "::" (EVar "cur") (EVar "done"))) (EListLit)) (EVar "final"))) (arm (PTuple (PVar "cur") (PVar "newest") (PVar "rest")) () (EApp (EApp (EApp (EVar "unsnocChunks") (EBinOp "::" (EVar "cur") (EVar "done"))) (EVar "newest")) (EVar "rest")))))
(DTypeSig false "unsnocRun" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyVar "a") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyVar "a") (TyApp (TyCon "List") (TyVar "a"))))))))
(DFunDef false "unsnocRun" ((PVar "cur") PWild (PVar "x") (PList)) (ETuple (EVar "cur") (EVar "x") (EListLit)))
(DFunDef false "unsnocRun" ((PVar "cur") (PLit (LInt 0)) (PVar "x") (PVar "ys")) (ETuple (EVar "cur") (EVar "x") (EVar "ys")))
(DFunDef false "unsnocRun" ((PVar "cur") (PVar "k") (PVar "x") (PCons (PVar "y") (PVar "ys"))) (EApp (EApp (EApp (EApp (EVar "unsnocRun") (EBinOp "::" (EVar "x") (EVar "cur"))) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EVar "y")) (EVar "ys")))
(DTypeSig false "unsnocJoin" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "unsnocJoin" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "unsnocJoin" ((PCons (PVar "chunk") (PVar "older")) (PVar "acc")) (EApp (EApp (EVar "unsnocJoin") (EVar "older")) (EApp (EApp (EVar "reverseOnto") (EVar "chunk")) (EVar "acc"))))
(DTypeSig false "reverseOnto" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "reverseOnto" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "reverseOnto" ((PCons (PVar "y") (PVar "ys")) (PVar "acc")) (EApp (EApp (EVar "reverseOnto") (EVar "ys")) (EBinOp "::" (EVar "y") (EVar "acc"))))
(DTypeSig true "get" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a")))))
(DFunDef false "get" (PWild (PList)) (EVar "None"))
(DFunDef false "get" ((PLit (LInt 0)) (PCons (PVar "x") PWild)) (EApp (EVar "Some") (EVar "x")))
(DFunDef false "get" ((PVar "i") (PCons PWild (PVar "xs"))) (EApp (EApp (EVar "get") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "xs")))
(DTypeSig true "reverse" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "reverse" ((PVar "xs")) (EApp (EApp (EVar "reverseOnto") (EVar "xs")) (EListLit)))
(DTypeSig true "intersperse" (TyFun (TyVar "a") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "intersperse" (PWild (PList)) (EListLit))
(DFunDef false "intersperse" (PWild (PList (PVar "x"))) (EListLit (EVar "x")))
(DFunDef false "intersperse" ((PVar "sep") (PCons (PVar "x") (PVar "xs"))) (EBinOp "::" (EVar "x") (EBinOp "::" (EVar "sep") (EApp (EApp (EVar "intersperse") (EVar "sep")) (EVar "xs")))))
(DTypeSig true "intercalate" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyVar "a"))) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "intercalate" ((PVar "sep") (PVar "xss")) (EApp (EDictApp "flat") (EApp (EApp (EVar "intersperse") (EVar "sep")) (EVar "xss"))))
(DTypeSig true "transpose" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyVar "a"))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "transpose" ((PList)) (EListLit))
(DFunDef false "transpose" ((PCons (PList) (PVar "xss"))) (EApp (EVar "transpose") (EVar "xss")))
(DFunDef false "transpose" ((PCons (PCons (PVar "x") (PVar "xs")) (PVar "xss"))) (EBinOp "::" (EBinOp "::" (EVar "x") (EApp (EApp (EMethodRef "filterMap") (EVar "head")) (EVar "xss"))) (EApp (EVar "transpose") (EBinOp "::" (EVar "xs") (EApp (EApp (EMethodRef "filterMap") (EVar "tail")) (EVar "xss"))))))
(DTypeSig true "subsequences" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "subsequences" ((PList)) (EListLit (EListLit)))
(DFunDef false "subsequences" ((PCons (PVar "x") (PVar "xs"))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "sub")) (EListLit (EMethodRef "sub") (EBinOp "::" (EVar "x") (EMethodRef "sub"))))) (EApp (EVar "subsequences") (EVar "xs"))))
(DTypeSig true "permutations" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "permutations" ((PList)) (EListLit (EListLit)))
(DFunDef false "permutations" ((PVar "xs")) (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "h") (PVar "rest"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EVar "h") (EVar "$sec$s")))) (EApp (EVar "permutations") (EVar "rest"))))) (EApp (EVar "selections") (EVar "xs"))))
(DTypeSig false "selections" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyTuple (TyVar "a") (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "selections" ((PList)) (EListLit))
(DFunDef false "selections" ((PCons (PVar "x") (PVar "xs"))) (EBinOp "::" (ETuple (EVar "x") (EVar "xs")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "y") (PVar "ys"))) (ETuple (EVar "y") (EBinOp "::" (EVar "x") (EVar "ys"))))) (EApp (EVar "selections") (EVar "xs")))))
(DTypeSig true "combinations" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "combinations" ((PVar "k") (PVar "xs")) (EApp (EApp (EApp (EVar "combinationsGo") (EVar "k")) (EApp (EMethodRef "length") (EVar "xs"))) (EVar "xs")))
(DTypeSig false "combinationsGo" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyVar "a")))))))
(DFunDef false "combinationsGo" ((PVar "k") (PVar "n") (PVar "xs")) (EIf (EBinOp "||" (EBinOp "<" (EVar "k") (ELit (LInt 0))) (EBinOp ">" (EVar "k") (EVar "n"))) (EListLit) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 0))) (EListLit (EListLit)) (EIf (EVar "otherwise") (EMatch (EVar "xs") (arm (PList) () (EListLit)) (arm (PCons (PVar "x") (PVar "rest")) () (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EVar "x") (EVar "$sec$s")))) (EApp (EApp (EApp (EVar "combinationsGo") (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "rest"))) (EApp (EApp (EApp (EVar "combinationsGo") (EVar "k")) (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "rest"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "scan" (TyFun (TyFun (TyVar "b") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "b")))) (TyFun (TyVar "b") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyVar "b")))))))
(DFunDef false "scan" (PWild (PVar "z") (PList)) (EListLit (EVar "z")))
(DFunDef false "scan" ((PVar "f") (PVar "z") (PCons (PVar "x") (PVar "xs"))) (EBinOp "::" (EVar "z") (EApp (EApp (EApp (EVar "scan") (EVar "f")) (EApp (EApp (EVar "f") (EVar "z")) (EVar "x"))) (EVar "xs"))))
(DTypeSig true "scanRight" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "b") (TyEffect () (Some "e") (TyVar "b")))) (TyFun (TyVar "b") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyVar "b")))))))
(DFunDef false "scanRight" ((PVar "f") (PVar "z") (PVar "xs")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit (EVar "z"))) (clause ((PCons (PVar "x") (PVar "rest"))) (EMatch (EApp (EVar "go") (EVar "rest")) (arm (PCons (PVar "q") (PVar "qs")) () (EBinOp "::" (EApp (EApp (EVar "f") (EVar "x")) (EVar "q")) (EBinOp "::" (EVar "q") (EVar "qs")))) (arm (PList) () (EListLit (EApp (EApp (EVar "f") (EVar "x")) (EVar "z")))))))) (EApp (EVar "go") (EVar "xs"))))
(DTypeSig true "reduce" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "a")))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyVar "a"))))))
(DFunDef false "reduce" (PWild (PList)) (EVar "None"))
(DFunDef false "reduce" ((PVar "f") (PCons (PVar "x") (PVar "xs"))) (ELetGroup ((lgb "go" (clause ((PVar "acc") (PList)) (EVar "acc")) (clause ((PVar "acc") (PCons (PVar "y") (PVar "rest"))) (EApp (EApp (EVar "go") (EApp (EApp (EVar "f") (EVar "acc")) (EVar "y"))) (EVar "rest"))))) (EApp (EVar "Some") (EApp (EApp (EVar "go") (EVar "x")) (EVar "xs")))))
(DTypeSig true "maximumBy" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Ordering")))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyVar "a"))))))
(DFunDef false "maximumBy" ((PVar "cmp") (PVar "xs")) (ELetGroup ((lgb "pick" (clause ((PVar "a") (PVar "b")) (EMatch (EApp (EApp (EVar "cmp") (EVar "b")) (EVar "a")) (arm (PCon "Gt") () (EVar "b")) (arm PWild () (EVar "a")))))) (EApp (EApp (EVar "reduce") (EVar "pick")) (EVar "xs"))))
(DTypeSig true "minimumBy" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Ordering")))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyVar "a"))))))
(DFunDef false "minimumBy" ((PVar "cmp") (PVar "xs")) (ELetGroup ((lgb "pick" (clause ((PVar "a") (PVar "b")) (EMatch (EApp (EApp (EVar "cmp") (EVar "b")) (EVar "a")) (arm (PCon "Lt") () (EVar "b")) (arm PWild () (EVar "a")))))) (EApp (EApp (EVar "reduce") (EVar "pick")) (EVar "xs"))))
(DTypeSig true "maximumOn" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "k"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyVar "a")))))))
(DFunDef false "maximumOn" ((PVar "key") (PVar "xs")) (EBlock (DoLet false false (PVar "keyed") (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (ETuple (EApp (EVar "key") (EVar "x")) (EVar "x")))) (EVar "xs"))) (DoExpr (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EApp (EVar "maximumBy") (ELam ((PTuple (PVar "k1") PWild) (PTuple (PVar "k2") PWild)) (EApp (EApp (EMethodRef "compare") (EVar "k1")) (EVar "k2")))) (EVar "keyed"))))))
(DTypeSig true "minimumOn" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "k"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyVar "a")))))))
(DFunDef false "minimumOn" ((PVar "key") (PVar "xs")) (EBlock (DoLet false false (PVar "keyed") (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (ETuple (EApp (EVar "key") (EVar "x")) (EVar "x")))) (EVar "xs"))) (DoExpr (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EApp (EVar "minimumBy") (ELam ((PTuple (PVar "k1") PWild) (PTuple (PVar "k2") PWild)) (EApp (EApp (EMethodRef "compare") (EVar "k1")) (EVar "k2")))) (EVar "keyed"))))))
(DTypeSig true "findIndex" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "findIndex" ((PVar "p") (PVar "xs")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EVar "None")) (clause ((PVar "i") (PCons (PVar "x") (PVar "rest"))) (EIf (EApp (EVar "p") (EVar "x")) (EApp (EVar "Some") (EVar "i")) (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "xs"))))
(DTypeSig true "findIndices" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "findIndices" ((PVar "p") (PVar "xs")) (ELetGroup ((lgb "go" (clause (PWild (PList) (PVar "acc")) (EApp (EVar "reverse") (EVar "acc"))) (clause ((PVar "i") (PCons (PVar "x") (PVar "rest")) (PVar "acc")) (EIf (EApp (EVar "p") (EVar "x")) (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")) (EBinOp "::" (EVar "i") (EVar "acc"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")) (EVar "acc")) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "xs")) (EListLit))))
(DTypeSig true "findLast" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyVar "a"))))))
(DFunDef false "findLast" ((PVar "p") (PVar "xs")) (EApp (EApp (EDictApp "find") (EVar "p")) (EApp (EVar "reverse") (EVar "xs"))))
(DTypeSig true "elemIndex" (TyConstrained ((cstr "Eq" (TyVar "a"))) (TyFun (TyVar "a") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "elemIndex" ((PVar "x") (PVar "xs")) (EApp (EApp (EVar "findIndex") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "x")))) (EVar "xs")))
(DTypeSig true "elemIndices" (TyConstrained ((cstr "Eq" (TyVar "a"))) (TyFun (TyVar "a") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "elemIndices" ((PVar "x") (PVar "xs")) (EApp (EApp (EVar "findIndices") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "x")))) (EVar "xs")))
(DTypeSig true "lookup" (TyConstrained ((cstr "Eq" (TyVar "k"))) (TyFun (TyVar "k") (TyFun (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "v"))) (TyApp (TyCon "Option") (TyVar "v"))))))
(DFunDef false "lookup" (PWild (PList)) (EVar "None"))
(DFunDef false "lookup" ((PVar "key") (PCons (PTuple (PVar "k") (PVar "v")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "key") (EVar "k")) (EApp (EVar "Some") (EVar "v")) (EIf (EVar "otherwise") (EApp (EApp (EDictApp "lookup") (EVar "key")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "findMap" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyVar "b")))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyVar "b"))))))
(DFunDef false "findMap" (PWild (PList)) (EVar "None"))
(DFunDef false "findMap" ((PVar "f") (PCons (PVar "x") (PVar "rest"))) (EMatch (EApp (EVar "f") (EVar "x")) (arm (PCon "Some" (PVar "y")) () (EApp (EVar "Some") (EVar "y"))) (arm (PCon "None") () (EApp (EApp (EVar "findMap") (EVar "f")) (EVar "rest")))))
(DTypeSig true "mapWithIndex" (TyFun (TyFun (TyCon "Int") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "b")))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyVar "b"))))))
(DFunDef false "mapWithIndex" ((PVar "f") (PVar "xs")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "i") (PCons (PVar "x") (PVar "rest"))) (EBinOp "::" (EApp (EApp (EVar "f") (EVar "i")) (EVar "x")) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "xs"))))
(DTypeSig true "indexed" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyVar "a")))))
(DFunDef false "indexed" ((PVar "xs")) (EApp (EApp (EVar "mapWithIndex") (ELam ((PVar "i") (PVar "x")) (ETuple (EVar "i") (EVar "x")))) (EVar "xs")))
(DTypeSig true "mapAccum" (TyFun (TyFun (TyVar "s") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyTuple (TyVar "s") (TyVar "b"))))) (TyFun (TyVar "s") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyTuple (TyVar "s") (TyApp (TyCon "List") (TyVar "b"))))))))
(DFunDef false "mapAccum" ((PVar "f") (PVar "s") (PVar "xs")) (EApp (EApp (EApp (EApp (EVar "mapAccumOnto") (EVar "f")) (EVar "s")) (EVar "xs")) (EListLit)))
(DTypeSig false "mapAccumOnto" (TyFun (TyFun (TyVar "s") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyTuple (TyVar "s") (TyVar "b"))))) (TyFun (TyVar "s") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "b")) (TyEffect () (Some "e") (TyTuple (TyVar "s") (TyApp (TyCon "List") (TyVar "b")))))))))
(DFunDef false "mapAccumOnto" (PWild (PVar "s") (PList) (PVar "ys")) (ETuple (EVar "s") (EApp (EVar "reverse") (EVar "ys"))))
(DFunDef false "mapAccumOnto" ((PVar "f") (PVar "s") (PCons (PVar "x") (PVar "xs")) (PVar "ys")) (EBlock (DoLet false false (PTuple (PVar "s2") (PVar "y")) (EApp (EApp (EVar "f") (EVar "s")) (EVar "x"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "mapAccumOnto") (EVar "f")) (EVar "s2")) (EVar "xs")) (EBinOp "::" (EVar "y") (EVar "ys"))))))
(DTypeSig true "mapAccumRight" (TyFun (TyFun (TyVar "s") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyTuple (TyVar "s") (TyVar "b"))))) (TyFun (TyVar "s") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyTuple (TyVar "s") (TyApp (TyCon "List") (TyVar "b"))))))))
(DFunDef false "mapAccumRight" ((PVar "f") (PVar "s") (PVar "xs")) (ELetGroup ((lgb "go" (clause ((PList)) (ETuple (EVar "s") (EListLit))) (clause ((PCons (PVar "x") (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "s2") (PVar "ys")) (EApp (EVar "go") (EVar "rest"))) (DoLet false false (PTuple (PVar "s3") (PVar "y")) (EApp (EApp (EVar "f") (EVar "s2")) (EVar "x"))) (DoExpr (ETuple (EVar "s3") (EBinOp "::" (EVar "y") (EVar "ys")))))))) (EApp (EVar "go") (EVar "xs"))))
(DTypeSig true "insertAt" (TyFun (TyCon "Int") (TyFun (TyVar "a") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "insertAt" (PWild (PVar "x") (PList)) (EListLit (EVar "x")))
(DFunDef false "insertAt" ((PVar "i") (PVar "x") (PCons (PVar "y") (PVar "rest"))) (EIf (EBinOp "<=" (EVar "i") (ELit (LInt 0))) (EBinOp "::" (EVar "x") (EBinOp "::" (EVar "y") (EVar "rest"))) (EIf (EVar "otherwise") (EBinOp "::" (EVar "y") (EApp (EApp (EApp (EVar "insertAt") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "x")) (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "updateAt" (TyFun (TyCon "Int") (TyFun (TyVar "a") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "updateAt" (PWild PWild (PList)) (EListLit))
(DFunDef false "updateAt" ((PVar "i") (PVar "x") (PCons (PVar "y") (PVar "rest"))) (EIf (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EBinOp "::" (EVar "y") (EVar "rest")) (EIf (EBinOp "==" (EVar "i") (ELit (LInt 0))) (EBinOp "::" (EVar "x") (EVar "rest")) (EIf (EVar "otherwise") (EBinOp "::" (EVar "y") (EApp (EApp (EApp (EVar "updateAt") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "x")) (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "adjustAt" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "a"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyVar "a")))))))
(DFunDef false "adjustAt" (PWild PWild (PList)) (EListLit))
(DFunDef false "adjustAt" ((PVar "f") (PVar "i") (PCons (PVar "y") (PVar "rest"))) (EIf (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EBinOp "::" (EVar "y") (EVar "rest")) (EIf (EBinOp "==" (EVar "i") (ELit (LInt 0))) (EBinOp "::" (EApp (EVar "f") (EVar "y")) (EVar "rest")) (EIf (EVar "otherwise") (EBinOp "::" (EVar "y") (EApp (EApp (EApp (EVar "adjustAt") (EVar "f")) (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "removeAt" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "removeAt" (PWild (PList)) (EListLit))
(DFunDef false "removeAt" ((PVar "i") (PCons (PVar "y") (PVar "rest"))) (EIf (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EBinOp "::" (EVar "y") (EVar "rest")) (EIf (EBinOp "==" (EVar "i") (ELit (LInt 0))) (EVar "rest") (EIf (EVar "otherwise") (EBinOp "::" (EVar "y") (EApp (EApp (EVar "removeAt") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "take" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "take" (PWild (PList)) (EListLit))
(DFunDef false "take" ((PVar "n") (PCons (PVar "x") (PVar "xs"))) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EListLit) (EIf (EVar "otherwise") (EBinOp "::" (EVar "x") (EApp (EApp (EVar "take") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "xs"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "drop" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "drop" (PWild (PList)) (EListLit))
(DFunDef false "drop" ((PVar "n") (PAs "xs" (PCons PWild (PVar "rest")))) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EVar "xs") (EIf (EVar "otherwise") (EApp (EApp (EVar "drop") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "takeWhile" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "takeWhile" (PWild (PList)) (EListLit))
(DFunDef false "takeWhile" ((PVar "p") (PCons (PVar "x") (PVar "xs"))) (EIf (EApp (EVar "p") (EVar "x")) (EBinOp "::" (EVar "x") (EApp (EApp (EVar "takeWhile") (EVar "p")) (EVar "xs"))) (EIf (EVar "otherwise") (EListLit) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "dropWhile" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "dropWhile" (PWild (PList)) (EListLit))
(DFunDef false "dropWhile" ((PVar "p") (PAs "xs" (PCons (PVar "x") (PVar "rest")))) (EIf (EApp (EVar "p") (EVar "x")) (EApp (EApp (EVar "dropWhile") (EVar "p")) (EVar "rest")) (EIf (EVar "otherwise") (EVar "xs") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "span" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))))
(DFunDef false "span" ((PVar "p") (PVar "xs")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "acc")) (ETuple (EApp (EVar "reverse") (EVar "acc")) (EListLit))) (clause ((PAs "ys" (PCons (PVar "y") (PVar "rest"))) (PVar "acc")) (EIf (EApp (EVar "p") (EVar "y")) (EApp (EApp (EVar "go") (EVar "rest")) (EBinOp "::" (EVar "y") (EVar "acc"))) (EIf (EVar "otherwise") (ETuple (EApp (EVar "reverse") (EVar "acc")) (EVar "ys")) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "xs")) (EListLit))))
(DTypeSig true "break" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))))
(DFunDef false "break" ((PVar "p") (PVar "xs")) (EApp (EApp (EVar "span") (ELam ((PVar "x")) (EApp (EVar "not") (EApp (EVar "p") (EVar "x"))))) (EVar "xs")))
(DTypeSig true "splitAt" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "splitAt" (PWild (PList)) (ETuple (EListLit) (EListLit)))
(DFunDef false "splitAt" ((PVar "n") (PAs "xs" (PCons (PVar "x") (PVar "rest")))) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (ETuple (EListLit) (EVar "xs")) (EIf (EVar "otherwise") (ELet false (PTuple (PVar "a") (PVar "b")) (EApp (EApp (EVar "splitAt") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "rest")) (ETuple (EBinOp "::" (EVar "x") (EVar "a")) (EVar "b"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "sliceClamped" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "sliceClamped" ((PVar "lo") (PVar "hi") (PVar "xs")) (EApp (EApp (EVar "drop") (EVar "lo")) (EApp (EApp (EVar "take") (EVar "hi")) (EVar "xs"))))
(DTypeSig true "chunks" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "chunks" (PWild (PList)) (EListLit))
(DFunDef false "chunks" ((PVar "n") (PAs "xs" (PCons PWild PWild))) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EListLit) (EIf (EVar "otherwise") (EBinOp "::" (EApp (EApp (EVar "take") (EVar "n")) (EVar "xs")) (EApp (EApp (EVar "chunks") (EVar "n")) (EApp (EApp (EVar "drop") (EVar "n")) (EVar "xs")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "takeEnd" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "takeEnd" ((PVar "n") (PVar "xs")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EListLit) (EIf (EVar "otherwise") (EApp (EApp (EVar "drop") (EBinOp "-" (EApp (EMethodRef "length") (EVar "xs")) (EVar "n"))) (EVar "xs")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "dropEnd" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "dropEnd" ((PVar "n") (PVar "xs")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EVar "xs") (EIf (EVar "otherwise") (EApp (EApp (EVar "take") (EBinOp "-" (EApp (EMethodRef "length") (EVar "xs")) (EVar "n"))) (EVar "xs")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "windows" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "windows" ((PVar "n") (PVar "xs")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EListLit) (EIf (EVar "otherwise") (EApp (EApp (EVar "windowsGo") (EVar "n")) (EVar "xs")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "windowsGo" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "windowsGo" ((PVar "n") (PVar "xs")) (EBlock (DoLet false false (PVar "w") (EApp (EApp (EVar "take") (EVar "n")) (EVar "xs"))) (DoExpr (EIf (EBinOp "<" (EApp (EMethodRef "length") (EVar "w")) (EVar "n")) (EListLit) (EBinOp "::" (EVar "w") (EApp (EApp (EVar "windowsGo") (EVar "n")) (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EVar "xs"))))))))
(DTypeSig true "dropWhileEnd" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "dropWhileEnd" ((PVar "p") (PVar "xs")) (EApp (EVar "reverse") (EApp (EApp (EVar "dropWhile") (EVar "p")) (EApp (EVar "reverse") (EVar "xs")))))
(DTypeSig true "takeWhileEnd" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "takeWhileEnd" ((PVar "p") (PVar "xs")) (EApp (EVar "reverse") (EApp (EApp (EVar "takeWhile") (EVar "p")) (EApp (EVar "reverse") (EVar "xs")))))
(DTypeSig true "split" (TyConstrained ((cstr "Eq" (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyVar "a")))))))
(DFunDef false "split" ((PList) (PVar "xs")) (EListLit (EVar "xs")))
(DFunDef false "split" ((PVar "sep") (PVar "xs")) (ELetGroup ((lgb "sepLen" (clause () (EApp (EMethodRef "length") (EVar "sep")))) (lgb "go" (clause ((PVar "ys")) (EMatch (EApp (EApp (EVar "findSub") (ELit (LInt 0))) (EVar "ys")) (arm (PCon "None") () (EListLit (EVar "ys"))) (arm (PCon "Some" (PVar "i")) () (EBinOp "::" (EApp (EApp (EVar "take") (EVar "i")) (EVar "ys")) (EApp (EVar "go") (EApp (EApp (EVar "drop") (EBinOp "+" (EVar "i") (EVar "sepLen"))) (EVar "ys")))))))) (lgb "findSub" (clause ((PVar "i") (PVar "ys")) (EIf (EApp (EApp (EDictApp "startsWith") (EVar "sep")) (EVar "ys")) (EApp (EVar "Some") (EVar "i")) (EIf (EVar "otherwise") (EApp (EApp (EVar "findSubTail") (EVar "i")) (EVar "ys")) (EApp (EVar "$fallthrough") (ELit LUnit)))))) (lgb "findSubTail" (clause (PWild (PList)) (EVar "None")) (clause ((PVar "i") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "findSub") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest"))))) (EApp (EVar "go") (EVar "xs"))))
(DTypeSig true "startsWith" (TyConstrained ((cstr "Eq" (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Bool")))))
(DFunDef false "startsWith" ((PList) PWild) (EVar "True"))
(DFunDef false "startsWith" ((PVar "_prefix") (PList)) (EVar "False"))
(DFunDef false "startsWith" ((PCons (PVar "p") (PVar "ps")) (PCons (PVar "x") (PVar "xs"))) (EBinOp "&&" (EBinOp "==" (EVar "p") (EVar "x")) (EApp (EApp (EDictApp "startsWith") (EVar "ps")) (EVar "xs"))))
(DTypeSig true "endsWith" (TyConstrained ((cstr "Eq" (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Bool")))))
(DFunDef false "endsWith" ((PVar "suffix") (PVar "xs")) (EApp (EApp (EDictApp "startsWith") (EApp (EVar "reverse") (EVar "suffix"))) (EApp (EVar "reverse") (EVar "xs"))))
(DTypeSig true "stripPrefix" (TyConstrained ((cstr "Eq" (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyVar "a")))))))
(DFunDef false "stripPrefix" ((PList) (PVar "xs")) (EApp (EVar "Some") (EVar "xs")))
(DFunDef false "stripPrefix" ((PVar "_prefix") (PList)) (EVar "None"))
(DFunDef false "stripPrefix" ((PCons (PVar "p") (PVar "ps")) (PCons (PVar "x") (PVar "xs"))) (EIf (EBinOp "==" (EVar "p") (EVar "x")) (EApp (EApp (EDictApp "stripPrefix") (EVar "ps")) (EVar "xs")) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "stripSuffix" (TyConstrained ((cstr "Eq" (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyVar "a")))))))
(DFunDef false "stripSuffix" ((PVar "suffix") (PVar "xs")) (EApp (EApp (EMethodRef "map") (EVar "reverse")) (EApp (EApp (EDictApp "stripPrefix") (EApp (EVar "reverse") (EVar "suffix"))) (EApp (EVar "reverse") (EVar "xs")))))
(DTypeSig true "containsSub" (TyConstrained ((cstr "Eq" (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Bool")))))
(DFunDef false "containsSub" ((PVar "sub") (PList)) (EApp (EApp (EDictApp "startsWith") (EMethodRef "sub")) (EListLit)))
(DFunDef false "containsSub" ((PVar "sub") (PAs "xs" (PCons PWild (PVar "rest")))) (EIf (EApp (EApp (EDictApp "startsWith") (EMethodRef "sub")) (EVar "xs")) (EVar "True") (EIf (EVar "otherwise") (EApp (EApp (EDictApp "containsSub") (EMethodRef "sub")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "sortBy" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Ordering")))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "sortBy" ((PVar "cmp") (PAs "xs" (PCons (PVar "first") (PCons PWild PWild)))) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "arrayFromList") (EVar "xs"))) (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "arr"))) (DoLet false false (PVar "bounds") (EApp (EApp (EVar "arrayMake") (EBinOp "+" (EBinOp "/" (EVar "n") (EVar "sortMinRun")) (ELit (LInt 2)))) (ELit (LInt 0)))) (DoLet false false (PVar "runs") (EApp (EApp (EApp (EApp (EVar "sortFindRuns") (EVar "cmp")) (EVar "arr")) (EVar "n")) (EVar "bounds"))) (DoLet false false (PVar "sorted") (EApp (EApp (EApp (EApp (EApp (EVar "sortMergePasses") (EVar "cmp")) (EVar "arr")) (EApp (EApp (EVar "arrayMake") (EVar "n")) (EVar "first"))) (EVar "bounds")) (EVar "runs"))) (DoExpr (EApp (EApp (EApp (EVar "sortToList") (EVar "sorted")) (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EListLit)))))
(DFunDef false "sortBy" (PWild (PVar "xs")) (EVar "xs"))
(DTypeSig false "sortMinRun" (TyCon "Int"))
(DFunDef false "sortMinRun" () (ELit (LInt 12)))
(DTypeSig false "sortFindRuns" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Ordering")))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyEffect () (Some "e") (TyCon "Int")))))))
(DFunDef false "sortFindRuns" ((PVar "cmp") (PVar "arr") (PVar "n") (PVar "bounds")) (ELetGroup ((lgb "go" (clause ((PVar "lo") (PVar "count")) (EIf (EBinOp ">=" (EVar "lo") (EVar "n")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EDictApp "count")) (EVar "n")) (EVar "bounds"))) (DoExpr (EDictApp "count"))) (EBlock (DoLet false false (PVar "hi") (EApp (EApp (EApp (EApp (EApp (EVar "sortExtendRun") (EVar "cmp")) (EVar "arr")) (EVar "n")) (EVar "lo")) (EApp (EApp (EApp (EApp (EVar "sortRunEnd") (EVar "cmp")) (EVar "arr")) (EVar "n")) (EVar "lo")))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EDictApp "count")) (EVar "lo")) (EVar "bounds"))) (DoExpr (EApp (EApp (EVar "go") (EVar "hi")) (EBinOp "+" (EDictApp "count") (ELit (LInt 1)))))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (ELit (LInt 0)))))
(DTypeSig false "sortRunEnd" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Ordering")))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyCon "Int")))))))
(DFunDef false "sortRunEnd" ((PVar "cmp") (PVar "arr") (PVar "n") (PVar "lo")) (EIf (EBinOp ">=" (EBinOp "+" (EVar "lo") (ELit (LInt 1))) (EVar "n")) (EVar "n") (EIf (EApp (EApp (EApp (EVar "sortGtAt") (EVar "cmp")) (EVar "arr")) (EBinOp "+" (EVar "lo") (ELit (LInt 1)))) (EApp (EApp (EApp (EVar "sortReversed") (EVar "arr")) (EVar "lo")) (EApp (EApp (EApp (EApp (EVar "sortDescEnd") (EVar "cmp")) (EVar "arr")) (EVar "n")) (EBinOp "+" (EVar "lo") (ELit (LInt 2))))) (EApp (EApp (EApp (EApp (EVar "sortAscEnd") (EVar "cmp")) (EVar "arr")) (EVar "n")) (EBinOp "+" (EVar "lo") (ELit (LInt 2)))))))
(DTypeSig false "sortAscEnd" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Ordering")))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyCon "Int")))))))
(DFunDef false "sortAscEnd" ((PVar "cmp") (PVar "arr") (PVar "n") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "n") (EIf (EApp (EApp (EApp (EVar "sortGtAt") (EVar "cmp")) (EVar "arr")) (EVar "i")) (EVar "i") (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "sortDescEnd" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Ordering")))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyCon "Int")))))))
(DFunDef false "sortDescEnd" ((PVar "cmp") (PVar "arr") (PVar "n") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "n") (EIf (EApp (EApp (EApp (EVar "sortGtAt") (EVar "cmp")) (EVar "arr")) (EVar "i")) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "i")))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "sortGtAt" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Ordering")))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyCon "Bool"))))))
(DFunDef false "sortGtAt" ((PVar "cmp") (PVar "arr") (PVar "i")) (EMatch (EApp (EApp (EVar "cmp") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "arr"))) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (arm (PCon "Gt") () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "sortReversed" (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "sortReversed" ((PVar "arr") (PVar "lo") (PVar "hi")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "sortReverseRange") (EVar "arr")) (EVar "lo")) (EBinOp "-" (EVar "hi") (ELit (LInt 1))))) (DoExpr (EVar "hi"))))
(DTypeSig false "sortReverseRange" (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit")))))
(DFunDef false "sortReverseRange" ((PVar "arr") (PVar "i") (PVar "j")) (EIf (EBinOp ">=" (EVar "i") (EVar "j")) (ELit LUnit) (EBlock (DoLet false false (PVar "x") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "i")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "j")) (EVar "arr"))) (EVar "arr"))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "j")) (EVar "x")) (EVar "arr"))) (DoExpr (EApp (EApp (EApp (EVar "sortReverseRange") (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "j") (ELit (LInt 1))))))))
(DTypeSig false "sortExtendRun" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Ordering")))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyCon "Int"))))))))
(DFunDef false "sortExtendRun" ((PVar "cmp") (PVar "arr") (PVar "n") (PVar "lo") (PVar "hi")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp "||" (EBinOp ">=" (EVar "i") (EVar "n")) (EBinOp ">=" (EVar "i") (EBinOp "+" (EVar "lo") (EVar "sortMinRun")))) (EVar "i") (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "sortInsert") (EVar "cmp")) (EVar "arr")) (EVar "lo")) (EVar "i")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")))) (DoExpr (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))))))))) (EApp (EVar "go") (EVar "hi"))))
(DTypeSig false "sortInsert" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Ordering")))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Unit"))))))))
(DFunDef false "sortInsert" ((PVar "cmp") (PVar "arr") (PVar "lo") (PVar "j0") (PVar "x")) (ELetGroup ((lgb "go" (clause ((PVar "j")) (EIf (EBinOp "<=" (EVar "j") (EVar "lo")) (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "j")) (EVar "x")) (EVar "arr")) (EBlock (DoLet false false (PVar "prev") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "j") (ELit (LInt 1)))) (EVar "arr"))) (DoExpr (EMatch (EApp (EApp (EVar "cmp") (EVar "prev")) (EVar "x")) (arm (PCon "Gt") () (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "j")) (EVar "prev")) (EVar "arr"))) (DoExpr (EApp (EVar "go") (EBinOp "-" (EVar "j") (ELit (LInt 1))))))) (arm PWild () (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "j")) (EVar "x")) (EVar "arr")))))))))) (EApp (EVar "go") (EVar "j0"))))
(DTypeSig false "sortMergePasses" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Ordering")))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyApp (TyCon "Array") (TyVar "a")))))))))
(DFunDef false "sortMergePasses" ((PVar "cmp") (PVar "src0") (PVar "dst0") (PVar "bounds") (PVar "runs0")) (ELetGroup ((lgb "go" (clause ((PVar "src") (PVar "dst") (PVar "runs")) (EIf (EBinOp "<=" (EVar "runs") (ELit (LInt 1))) (EVar "src") (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "sortMergePass") (EVar "cmp")) (EVar "src")) (EVar "dst")) (EVar "bounds")) (EVar "runs"))) (DoExpr (EApp (EApp (EApp (EVar "go") (EVar "dst")) (EVar "src")) (EBinOp "/" (EBinOp "+" (EVar "runs") (ELit (LInt 1))) (ELit (LInt 2)))))))))) (EApp (EApp (EApp (EVar "go") (EVar "src0")) (EVar "dst0")) (EVar "runs0"))))
(DTypeSig false "sortMergePass" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Ordering")))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyCon "Unit"))))))))
(DFunDef false "sortMergePass" ((PVar "cmp") (PVar "src") (PVar "dst") (PVar "bounds") (PVar "runs")) (ELetGroup ((lgb "go" (clause ((PVar "p")) (EBlock (DoLet false false (PVar "i") (EBinOp "*" (EVar "p") (ELit (LInt 2)))) (DoExpr (EIf (EBinOp ">=" (EVar "i") (EVar "runs")) (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "p")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "runs")) (EVar "bounds"))) (EVar "bounds")) (EBlock (DoLet false false (PVar "lo") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "bounds"))) (DoLet false false (PVar "mid") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "bounds"))) (DoLet false false (PVar "hi") (EApp (EApp (EVar "arrayGetUnsafe") (EIf (EBinOp "==" (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EVar "runs")) (EVar "runs") (EBinOp "+" (EVar "i") (ELit (LInt 2))))) (EVar "bounds"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "sortMergePair") (EVar "cmp")) (EVar "src")) (EVar "dst")) (EVar "lo")) (EVar "mid")) (EVar "hi"))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "p")) (EVar "lo")) (EVar "bounds"))) (DoExpr (EApp (EVar "go") (EBinOp "+" (EVar "p") (ELit (LInt 1)))))))))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig false "sortMergePair" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Ordering")))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyCon "Unit")))))))))
(DFunDef false "sortMergePair" ((PVar "cmp") (PVar "src") (PVar "dst") (PVar "lo") (PVar "mid") (PVar "hi")) (EIf (EBinOp "||" (EBinOp ">=" (EVar "mid") (EVar "hi")) (EApp (EVar "not") (EApp (EApp (EApp (EVar "sortGtAt") (EVar "cmp")) (EVar "src")) (EVar "mid")))) (EApp (EApp (EApp (EApp (EApp (EVar "arrayBlit") (EVar "src")) (EVar "lo")) (EVar "dst")) (EVar "lo")) (EBinOp "-" (EVar "hi") (EVar "lo"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "sortMergeRuns") (EVar "cmp")) (EVar "src")) (EVar "dst")) (EVar "mid")) (EVar "hi")) (EVar "lo")) (EVar "mid")) (EVar "lo"))))
(DTypeSig false "sortMergeRuns" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Ordering")))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyCon "Unit")))))))))))
(DFunDef false "sortMergeRuns" ((PVar "cmp") (PVar "src") (PVar "dst") (PVar "mid") (PVar "hi") (PVar "i0") (PVar "j0") (PVar "k0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "j") (PVar "k")) (EIf (EBinOp ">=" (EVar "i") (EVar "mid")) (EApp (EApp (EApp (EApp (EApp (EVar "arrayBlit") (EVar "src")) (EVar "j")) (EVar "dst")) (EVar "k")) (EBinOp "-" (EVar "hi") (EVar "j"))) (EIf (EBinOp ">=" (EVar "j") (EVar "hi")) (EApp (EApp (EApp (EApp (EApp (EVar "arrayBlit") (EVar "src")) (EVar "i")) (EVar "dst")) (EVar "k")) (EBinOp "-" (EVar "mid") (EVar "i"))) (EMatch (EApp (EApp (EVar "cmp") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "src"))) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "j")) (EVar "src"))) (arm (PCon "Gt") () (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "k")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "j")) (EVar "src"))) (EVar "dst"))) (DoExpr (EApp (EApp (EApp (EVar "go") (EVar "i")) (EBinOp "+" (EVar "j") (ELit (LInt 1)))) (EBinOp "+" (EVar "k") (ELit (LInt 1))))))) (arm PWild () (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "k")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "src"))) (EVar "dst"))) (DoExpr (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "j")) (EBinOp "+" (EVar "k") (ELit (LInt 1))))))))))))) (EApp (EApp (EApp (EVar "go") (EVar "i0")) (EVar "j0")) (EVar "k0"))))
(DTypeSig false "sortToList" (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "sortToList" ((PVar "arr") (PVar "i") (PVar "acc")) (EIf (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EVar "acc") (EApp (EApp (EApp (EVar "sortToList") (EVar "arr")) (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EBinOp "::" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr")) (EVar "acc")))))
(DTypeSig true "sort" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "sort" ((PVar "xs")) (EApp (EApp (EVar "sortBy") (EMethodRef "compare")) (EVar "xs")))
(DTypeSig true "isSortedBy" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool")))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyCon "Bool")))))
(DFunDef false "isSortedBy" (PWild (PList)) (EVar "True"))
(DFunDef false "isSortedBy" ((PVar "rel") (PCons (PVar "x") (PVar "rest"))) (EApp (EApp (EApp (EVar "isSortedByChunks") (EVar "rel")) (EVar "x")) (EVar "rest")))
(DTypeSig false "isSortedByChunks" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool")))) (TyFun (TyVar "a") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyCon "Bool"))))))
(DFunDef false "isSortedByChunks" ((PVar "rel") (PVar "prev") (PVar "ys")) (EMatch (EApp (EApp (EApp (EApp (EVar "isSortedByRun") (EVar "rel")) (EVar "walkChunk")) (EVar "prev")) (EVar "ys")) (arm (PTuple (PCon "False") PWild PWild) () (EVar "False")) (arm (PTuple (PCon "True") PWild (PList)) () (EVar "True")) (arm (PTuple (PCon "True") (PVar "newest") (PVar "rest")) () (EApp (EApp (EApp (EVar "isSortedByChunks") (EVar "rel")) (EVar "newest")) (EVar "rest")))))
(DTypeSig false "isSortedByRun" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool")))) (TyFun (TyCon "Int") (TyFun (TyVar "a") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyTuple (TyCon "Bool") (TyVar "a") (TyApp (TyCon "List") (TyVar "a")))))))))
(DFunDef false "isSortedByRun" (PWild PWild (PVar "prev") (PList)) (ETuple (EVar "True") (EVar "prev") (EListLit)))
(DFunDef false "isSortedByRun" (PWild (PLit (LInt 0)) (PVar "prev") (PVar "ys")) (ETuple (EVar "True") (EVar "prev") (EVar "ys")))
(DFunDef false "isSortedByRun" ((PVar "rel") (PVar "k") (PVar "prev") (PCons (PVar "y") (PVar "ys"))) (EIf (EApp (EApp (EVar "rel") (EVar "prev")) (EVar "y")) (EApp (EApp (EApp (EApp (EVar "isSortedByRun") (EVar "rel")) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EVar "y")) (EVar "ys")) (ETuple (EVar "False") (EVar "prev") (EListLit))))
(DTypeSig true "isSorted" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Bool"))))
(DFunDef false "isSorted" ((PVar "xs")) (EApp (EApp (EVar "isSortedBy") (EMethodRef "lte")) (EVar "xs")))
(DData Public "Down" ("a") ((variant "Down" (ConPos (TyVar "a")))) ())
(DImpl true "Eq" ((TyApp (TyCon "Down") (TyVar "a"))) ((req "Eq" ((TyVar "a")))) ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Down" (PVar "$der$a0")) (PCon "Down" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")))))))
(DImpl true "Debug" ((TyApp (TyCon "Down") (TyVar "a"))) ((req "Debug" ((TyVar "a")))) ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Down" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Down ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DImpl true "Ord" ((TyApp (TyCon "Down") (TyVar "a"))) ((req "Ord" ((TyVar "a")))) ((im "compare" ((PCon "Down" (PVar "a")) (PCon "Down" (PVar "b"))) (EApp (EApp (EMethodRef "compare") (EVar "b")) (EVar "a")))))
(DTypeSig true "sortOn" (TyConstrained ((cstr "Ord" (TyVar "b"))) (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "b"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyVar "a")))))))
(DFunDef false "sortOn" ((PVar "key") (PVar "xs")) (EBlock (DoLet false false (PVar "decorated") (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (ETuple (EApp (EVar "key") (EVar "x")) (EVar "x")))) (EVar "xs"))) (DoExpr (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EApp (EVar "sortBy") (ELam ((PTuple (PVar "k1") PWild) (PTuple (PVar "k2") PWild)) (EApp (EApp (EMethodRef "compare") (EVar "k1")) (EVar "k2")))) (EVar "decorated"))))))
(DTypeSig true "unique" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "unique" ((PVar "xs")) (EApp (EApp (EDictApp "uniqueOn") (EVar "identity")) (EVar "xs")))
(DTypeSig true "uniqueOn" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "k"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyVar "a")))))))
(DFunDef false "uniqueOn" ((PVar "key") (PVar "xs")) (EBlock (DoLet false false (PVar "keyed") (EApp (EApp (EVar "mapWithIndex") (ELam ((PVar "i") (PVar "x")) (ETuple (EApp (EVar "key") (EVar "x")) (ETuple (EVar "i") (EVar "x"))))) (EVar "xs"))) (DoLet false false (PVar "firsts") (EApp (EDictApp "firstOfEachKey") (EApp (EApp (EVar "sortBy") (ELam ((PTuple (PVar "k1") PWild) (PTuple (PVar "k2") PWild)) (EApp (EApp (EMethodRef "compare") (EVar "k1")) (EVar "k2")))) (EVar "keyed")))) (DoExpr (EIf (EBinOp "==" (EApp (EMethodRef "length") (EVar "firsts")) (EApp (EMethodRef "length") (EVar "xs"))) (EVar "xs") (EApp (EApp (EMethodRef "map") (ELam ((PVar "entry")) (EApp (EVar "snd") (EApp (EVar "snd") (EVar "entry"))))) (EApp (EApp (EVar "sortBy") (ELam ((PTuple PWild (PTuple (PVar "i") PWild)) (PTuple PWild (PTuple (PVar "j") PWild))) (EApp (EApp (EMethodRef "compare") (EVar "i")) (EVar "j")))) (EVar "firsts")))))))
(DTypeSig false "firstOfEachKey" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "v"))) (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "v"))))))
(DFunDef false "firstOfEachKey" ((PList)) (EListLit))
(DFunDef false "firstOfEachKey" ((PCons (PVar "first") (PVar "rest"))) (EBinOp "::" (EVar "first") (EApp (EDictApp "firstOfEachKey") (EApp (EApp (EVar "dropWhile") (ELam ((PVar "entry")) (EApp (EApp (EDictApp "sameKey") (EVar "first")) (EVar "entry")))) (EVar "rest")))))
(DTypeSig false "sameKey" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyTuple (TyVar "k") (TyVar "v")) (TyFun (TyTuple (TyVar "k") (TyVar "v")) (TyCon "Bool")))))
(DFunDef false "sameKey" ((PTuple (PVar "k1") PWild) (PTuple (PVar "k2") PWild)) (EMatch (EApp (EApp (EMethodRef "compare") (EVar "k1")) (EVar "k2")) (arm (PCon "Eq") () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig true "uniqueBy" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool")))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "uniqueBy" ((PVar "same") (PVar "xs")) (ELetGroup ((lgb "go" (clause ((PList) PWild) (EListLit)) (clause ((PCons (PVar "x") (PVar "rest")) (PVar "seen")) (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "s")) (EApp (EApp (EVar "same") (EVar "x")) (EVar "s")))) (EVar "seen")) (EApp (EApp (EVar "go") (EVar "rest")) (EVar "seen")) (EIf (EVar "otherwise") (EBinOp "::" (EVar "x") (EApp (EApp (EVar "go") (EVar "rest")) (EBinOp "::" (EVar "x") (EVar "seen")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "xs")) (EListLit))))
(DTypeSig true "deleteBy" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool")))) (TyFun (TyVar "a") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyVar "a")))))))
(DFunDef false "deleteBy" ((PVar "same") (PVar "x") (PVar "xs")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "y") (PVar "rest"))) (EIf (EApp (EApp (EVar "same") (EVar "x")) (EVar "y")) (EVar "rest") (EIf (EVar "otherwise") (EBinOp "::" (EVar "y") (EApp (EVar "go") (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "xs"))))
(DTypeSig true "delete" (TyConstrained ((cstr "Eq" (TyVar "a"))) (TyFun (TyVar "a") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "delete" ((PVar "x") (PVar "xs")) (EApp (EApp (EApp (EVar "deleteBy") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "==" (EVar "$sec$a") (EVar "$sec$b")))) (EVar "x")) (EVar "xs")))
(DTypeSig true "groupBy" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool")))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyVar "a")))))))
(DFunDef false "groupBy" (PWild (PList)) (EListLit))
(DFunDef false "groupBy" ((PVar "same") (PCons (PVar "x") (PVar "xs"))) (EBlock (DoLet false false (PTuple (PVar "grp") (PVar "rest")) (EApp (EApp (EVar "span") (ELam ((PVar "y")) (EApp (EApp (EVar "same") (EVar "x")) (EVar "y")))) (EVar "xs"))) (DoExpr (EBinOp "::" (EBinOp "::" (EVar "x") (EVar "grp")) (EApp (EApp (EVar "groupBy") (EVar "same")) (EVar "rest"))))))
(DTypeSig true "group" (TyConstrained ((cstr "Eq" (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "group" ((PVar "xs")) (EApp (EApp (EVar "groupBy") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "==" (EVar "$sec$a") (EVar "$sec$b")))) (EVar "xs")))
(DTypeSig true "partition" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))))
(DFunDef false "partition" ((PVar "p") (PVar "xs")) (EApp (EApp (EApp (EApp (EVar "partitionOnto") (EVar "p")) (EVar "xs")) (EListLit)) (EListLit)))
(DTypeSig false "partitionOnto" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))))))
(DFunDef false "partitionOnto" (PWild (PList) (PVar "yes") (PVar "no")) (ETuple (EApp (EVar "reverse") (EVar "yes")) (EApp (EVar "reverse") (EVar "no"))))
(DFunDef false "partitionOnto" ((PVar "p") (PCons (PVar "x") (PVar "xs")) (PVar "yes") (PVar "no")) (EIf (EApp (EVar "p") (EVar "x")) (EApp (EApp (EApp (EApp (EVar "partitionOnto") (EVar "p")) (EVar "xs")) (EBinOp "::" (EVar "x") (EVar "yes"))) (EVar "no")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "partitionOnto") (EVar "p")) (EVar "xs")) (EVar "yes")) (EBinOp "::" (EVar "x") (EVar "no"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "somes" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyVar "a"))) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "somes" ((PList)) (EListLit))
(DFunDef false "somes" ((PCons (PCon "Some" (PVar "x")) (PVar "rest"))) (EBinOp "::" (EVar "x") (EApp (EVar "somes") (EVar "rest"))))
(DFunDef false "somes" ((PCons (PCon "None") (PVar "rest"))) (EApp (EVar "somes") (EVar "rest")))
(DTypeSig true "oks" (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyVar "e")) (TyVar "a"))) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "oks" ((PList)) (EListLit))
(DFunDef false "oks" ((PCons (PCon "Ok" (PVar "x")) (PVar "rest"))) (EBinOp "::" (EVar "x") (EApp (EVar "oks") (EVar "rest"))))
(DFunDef false "oks" ((PCons (PCon "Err" PWild) (PVar "rest"))) (EApp (EVar "oks") (EVar "rest")))
(DTypeSig true "errs" (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyVar "e")) (TyVar "a"))) (TyApp (TyCon "List") (TyVar "e"))))
(DFunDef false "errs" ((PList)) (EListLit))
(DFunDef false "errs" ((PCons (PCon "Err" (PVar "e")) (PVar "rest"))) (EBinOp "::" (EVar "e") (EApp (EVar "errs") (EVar "rest"))))
(DFunDef false "errs" ((PCons (PCon "Ok" PWild) (PVar "rest"))) (EApp (EVar "errs") (EVar "rest")))
(DTypeSig true "partitionResults" (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyVar "e")) (TyVar "a"))) (TyTuple (TyApp (TyCon "List") (TyVar "e")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "partitionResults" ((PVar "rs")) (EApp (EApp (EApp (EVar "partitionResultsOnto") (EVar "rs")) (EListLit)) (EListLit)))
(DTypeSig false "partitionResultsOnto" (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "Result") (TyVar "e")) (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyVar "e")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyTuple (TyApp (TyCon "List") (TyVar "e")) (TyApp (TyCon "List") (TyVar "a")))))))
(DFunDef false "partitionResultsOnto" ((PList) (PVar "es") (PVar "xs")) (ETuple (EApp (EVar "reverse") (EVar "es")) (EApp (EVar "reverse") (EVar "xs"))))
(DFunDef false "partitionResultsOnto" ((PCons (PCon "Ok" (PVar "x")) (PVar "rest")) (PVar "es") (PVar "xs")) (EApp (EApp (EApp (EVar "partitionResultsOnto") (EVar "rest")) (EVar "es")) (EBinOp "::" (EVar "x") (EVar "xs"))))
(DFunDef false "partitionResultsOnto" ((PCons (PCon "Err" (PVar "e")) (PVar "rest")) (PVar "es") (PVar "xs")) (EApp (EApp (EApp (EVar "partitionResultsOnto") (EVar "rest")) (EBinOp "::" (EVar "e") (EVar "es"))) (EVar "xs")))
(DTypeSig true "tally" (TyConstrained ((cstr "Eq" (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyTuple (TyVar "a") (TyCon "Int"))))))
(DFunDef false "tally" ((PVar "xs")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "acc")) (EVar "acc")) (clause ((PCons (PVar "x") (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "go") (EVar "rest")) (EApp (EApp (EVar "bump") (EVar "x")) (EVar "acc"))))) (lgb "bump" (clause ((PVar "x") (PList)) (EListLit (ETuple (EVar "x") (ELit (LInt 1))))) (clause ((PVar "x") (PCons (PTuple (PVar "k") (PVar "c")) (PVar "kvs"))) (EIf (EBinOp "==" (EVar "k") (EVar "x")) (EBinOp "::" (ETuple (EVar "k") (EBinOp "+" (EVar "c") (ELit (LInt 1)))) (EVar "kvs")) (EIf (EVar "otherwise") (EBinOp "::" (ETuple (EVar "k") (EVar "c")) (EApp (EApp (EVar "bump") (EVar "x")) (EVar "kvs"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "xs")) (EListLit))))
(DTypeSig true "zip" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "b")) (TyApp (TyCon "List") (TyTuple (TyVar "a") (TyVar "b"))))))
(DFunDef false "zip" ((PList) PWild) (EListLit))
(DFunDef false "zip" (PWild (PList)) (EListLit))
(DFunDef false "zip" ((PCons (PVar "x") (PVar "xs")) (PCons (PVar "y") (PVar "ys"))) (EBinOp "::" (ETuple (EVar "x") (EVar "y")) (EApp (EApp (EVar "zip") (EVar "xs")) (EVar "ys"))))
(DTypeSig true "zipLongest" (TyFun (TyVar "a") (TyFun (TyVar "b") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "b")) (TyApp (TyCon "List") (TyTuple (TyVar "a") (TyVar "b"))))))))
(DFunDef false "zipLongest" ((PVar "a") (PVar "b") (PVar "xs") (PVar "ys")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "rest")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "y")) (ETuple (EVar "a") (EVar "y")))) (EVar "rest"))) (clause ((PVar "rest") (PList)) (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (ETuple (EVar "x") (EVar "b")))) (EVar "rest"))) (clause ((PCons (PVar "x") (PVar "xs2")) (PCons (PVar "y") (PVar "ys2"))) (EBinOp "::" (ETuple (EVar "x") (EVar "y")) (EApp (EApp (EVar "go") (EVar "xs2")) (EVar "ys2")))))) (EApp (EApp (EVar "go") (EVar "xs")) (EVar "ys"))))
(DTypeSig true "zip3" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "b")) (TyFun (TyApp (TyCon "List") (TyVar "c")) (TyApp (TyCon "List") (TyTuple (TyVar "a") (TyVar "b") (TyVar "c")))))))
(DFunDef false "zip3" ((PList) PWild PWild) (EListLit))
(DFunDef false "zip3" (PWild (PList) PWild) (EListLit))
(DFunDef false "zip3" (PWild PWild (PList)) (EListLit))
(DFunDef false "zip3" ((PCons (PVar "x") (PVar "xs")) (PCons (PVar "y") (PVar "ys")) (PCons (PVar "z") (PVar "zs"))) (EBinOp "::" (ETuple (EVar "x") (EVar "y") (EVar "z")) (EApp (EApp (EApp (EVar "zip3") (EVar "xs")) (EVar "ys")) (EVar "zs"))))
(DTypeSig true "zipWith" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "b") (TyEffect () (Some "e") (TyVar "c")))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "b")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyVar "c")))))))
(DFunDef false "zipWith" (PWild (PList) PWild) (EListLit))
(DFunDef false "zipWith" (PWild PWild (PList)) (EListLit))
(DFunDef false "zipWith" ((PVar "f") (PCons (PVar "x") (PVar "xs")) (PCons (PVar "y") (PVar "ys"))) (EBinOp "::" (EApp (EApp (EVar "f") (EVar "x")) (EVar "y")) (EApp (EApp (EApp (EVar "zipWith") (EVar "f")) (EVar "xs")) (EVar "ys"))))
(DTypeSig true "zipExact" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "b")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyVar "a") (TyVar "b")))))))
(DFunDef false "zipExact" ((PVar "xs") (PVar "ys")) (EIf (EBinOp "==" (EApp (EMethodRef "length") (EVar "xs")) (EApp (EMethodRef "length") (EVar "ys"))) (EApp (EVar "Some") (EApp (EApp (EVar "zip") (EVar "xs")) (EVar "ys"))) (EVar "None")))
(DTypeSig true "zipWithExact" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "b") (TyEffect () (Some "e") (TyVar "c")))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "b")) (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyVar "c"))))))))
(DFunDef false "zipWithExact" ((PVar "f") (PVar "xs") (PVar "ys")) (EIf (EBinOp "==" (EApp (EMethodRef "length") (EVar "xs")) (EApp (EMethodRef "length") (EVar "ys"))) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "zipWith") (EVar "f")) (EVar "xs")) (EVar "ys"))) (EVar "None")))
(DTypeSig true "zip4" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "b")) (TyFun (TyApp (TyCon "List") (TyVar "c")) (TyFun (TyApp (TyCon "List") (TyVar "d")) (TyApp (TyCon "List") (TyTuple (TyVar "a") (TyVar "b") (TyVar "c") (TyVar "d"))))))))
(DFunDef false "zip4" ((PList) PWild PWild PWild) (EListLit))
(DFunDef false "zip4" (PWild (PList) PWild PWild) (EListLit))
(DFunDef false "zip4" (PWild PWild (PList) PWild) (EListLit))
(DFunDef false "zip4" (PWild PWild PWild (PList)) (EListLit))
(DFunDef false "zip4" ((PCons (PVar "w") (PVar "ws")) (PCons (PVar "x") (PVar "xs")) (PCons (PVar "y") (PVar "ys")) (PCons (PVar "z") (PVar "zs"))) (EBinOp "::" (ETuple (EVar "w") (EVar "x") (EVar "y") (EVar "z")) (EApp (EApp (EApp (EApp (EVar "zip4") (EVar "ws")) (EVar "xs")) (EVar "ys")) (EVar "zs"))))
(DTypeSig true "zipWith3" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "b") (TyFun (TyVar "c") (TyEffect () (Some "e") (TyVar "d"))))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "b")) (TyFun (TyApp (TyCon "List") (TyVar "c")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyVar "d"))))))))
(DFunDef false "zipWith3" (PWild (PList) PWild PWild) (EListLit))
(DFunDef false "zipWith3" (PWild PWild (PList) PWild) (EListLit))
(DFunDef false "zipWith3" (PWild PWild PWild (PList)) (EListLit))
(DFunDef false "zipWith3" ((PVar "f") (PCons (PVar "x") (PVar "xs")) (PCons (PVar "y") (PVar "ys")) (PCons (PVar "z") (PVar "zs"))) (EBinOp "::" (EApp (EApp (EApp (EVar "f") (EVar "x")) (EVar "y")) (EVar "z")) (EApp (EApp (EApp (EApp (EVar "zipWith3") (EVar "f")) (EVar "xs")) (EVar "ys")) (EVar "zs"))))
(DTypeSig true "unzip" (TyFun (TyApp (TyCon "List") (TyTuple (TyVar "a") (TyVar "b"))) (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "b")))))
(DFunDef false "unzip" ((PList)) (ETuple (EListLit) (EListLit)))
(DFunDef false "unzip" ((PCons (PTuple (PVar "x") (PVar "y")) (PVar "xys"))) (ELet false (PTuple (PVar "xs") (PVar "ys")) (EApp (EVar "unzip") (EVar "xys")) (ETuple (EBinOp "::" (EVar "x") (EVar "xs")) (EBinOp "::" (EVar "y") (EVar "ys")))))
(DTypeSig true "unzip3" (TyFun (TyApp (TyCon "List") (TyTuple (TyVar "a") (TyVar "b") (TyVar "c"))) (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "b")) (TyApp (TyCon "List") (TyVar "c")))))
(DFunDef false "unzip3" ((PList)) (ETuple (EListLit) (EListLit) (EListLit)))
(DFunDef false "unzip3" ((PCons (PTuple (PVar "x") (PVar "y") (PVar "z")) (PVar "rest"))) (ELet false (PTuple (PVar "xs") (PVar "ys") (PVar "zs")) (EApp (EVar "unzip3") (EVar "rest")) (ETuple (EBinOp "::" (EVar "x") (EVar "xs")) (EBinOp "::" (EVar "y") (EVar "ys")) (EBinOp "::" (EVar "z") (EVar "zs")))))
(DProp false "reverse is an involution" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EApp (EMethodRef "eq") (EApp (EVar "reverse") (EApp (EVar "reverse") (EVar "xs")))) (EVar "xs")))
(DProp false "take n ++ drop n recovers the list" ((pp "n" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EApp (EMethodRef "eq") (EBinOp "++" (EApp (EApp (EVar "take") (EVar "n")) (EVar "xs")) (EApp (EApp (EVar "drop") (EVar "n")) (EVar "xs")))) (EVar "xs")))
(DProp false "splitAt agrees with take/drop" ((pp "n" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PTuple (PVar "a") (PVar "b")) (EApp (EApp (EVar "splitAt") (EVar "n")) (EVar "xs"))) (DoExpr (EBinOp "&&" (EApp (EApp (EMethodRef "eq") (EVar "a")) (EApp (EApp (EVar "take") (EVar "n")) (EVar "xs"))) (EApp (EApp (EMethodRef "eq") (EVar "b")) (EApp (EApp (EVar "drop") (EVar "n")) (EVar "xs")))))))
(DProp false "span ++ recovers the list" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PTuple (PVar "a") (PVar "b")) (EApp (EApp (EVar "span") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 5))))) (EVar "xs"))) (DoExpr (EApp (EApp (EMethodRef "eq") (EBinOp "++" (EVar "a") (EVar "b"))) (EVar "xs")))))
(DProp false "sort is ascending and length-preserving" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "ys") (EApp (EDictApp "sort") (EVar "xs"))) (DoExpr (EBinOp "&&" (EApp (EDictApp "isSorted") (EVar "ys")) (EBinOp "==" (EApp (EMethodRef "length") (EVar "ys")) (EApp (EMethodRef "length") (EVar "xs")))))))
(DTypeSig false "refInsert" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Ordering")))) (TyFun (TyVar "a") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyVar "a")))))))
(DFunDef false "refInsert" ((PVar "cmp") (PVar "x") (PVar "sorted")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit (EVar "x"))) (clause ((PCons (PVar "y") (PVar "ys"))) (EMatch (EApp (EApp (EVar "cmp") (EVar "y")) (EVar "x")) (arm (PCon "Gt") () (EBinOp "::" (EVar "x") (EBinOp "::" (EVar "y") (EVar "ys")))) (arm PWild () (EBinOp "::" (EVar "y") (EApp (EVar "go") (EVar "ys")))))))) (EApp (EVar "go") (EVar "sorted"))))
(DTypeSig false "refGo" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Ordering")))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "List") (TyVar "a")))))))
(DFunDef false "refGo" (PWild (PVar "acc") (PList)) (EVar "acc"))
(DFunDef false "refGo" ((PVar "cmp") (PVar "acc") (PCons (PVar "x") (PVar "rest"))) (EApp (EApp (EApp (EVar "refGo") (EVar "cmp")) (EApp (EApp (EApp (EVar "refInsert") (EVar "cmp")) (EVar "x")) (EVar "acc"))) (EVar "rest")))
(DProp false "sortBy is stable: key-only comparator matches a reference insertion sort" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "keyed") (EApp (EApp (EVar "zip") (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (EBinOp "%" (EVar "x") (ELit (LInt 7))))) (EVar "xs"))) (EApp (EApp (EVar "range") (ELit (LInt 0))) (EApp (EMethodRef "length") (EVar "xs"))))) (DoLet false false (PVar "byKey") (ELam ((PTuple (PVar "ka") PWild) (PTuple (PVar "kb") PWild)) (EApp (EApp (EMethodRef "compare") (EVar "ka")) (EVar "kb")))) (DoExpr (EApp (EApp (EMethodRef "eq") (EApp (EApp (EVar "sortBy") (EVar "byKey")) (EVar "keyed"))) (EApp (EApp (EApp (EVar "refGo") (EVar "byKey")) (EListLit)) (EVar "keyed"))))))
(DProp false "sortBy agrees with a reference insertion sort on Int" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EApp (EMethodRef "eq") (EApp (EApp (EVar "sortBy") (EMethodRef "compare")) (EVar "xs"))) (EApp (EApp (EApp (EVar "refGo") (EMethodRef "compare")) (EListLit)) (EVar "xs"))))
(DProp false "partition splits by the predicate" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PTuple (PVar "yes") (PVar "no")) (EApp (EApp (EVar "partition") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 0))))) (EVar "xs"))) (DoExpr (EBinOp "&&" (EApp (EApp (EDictApp "all") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 0))))) (EVar "yes")) (EApp (EApp (EDictApp "all") (ELam ((PVar "$sec$s")) (EBinOp "<=" (EVar "$sec$s") (ELit (LInt 0))))) (EVar "no"))))))
(DProp false "somes length is at most the input length" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "os") (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EIf (EApp (EVar "isEven") (EVar "n")) (EApp (EVar "Some") (EVar "n")) (EVar "None")))) (EVar "xs"))) (DoExpr (EBinOp "<=" (EApp (EMethodRef "length") (EApp (EVar "somes") (EVar "os"))) (EApp (EMethodRef "length") (EVar "os"))))))
(DProp false "partitionResults sizes sum to the input length" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "rs") (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EIf (EApp (EVar "isEven") (EVar "n")) (EApp (EVar "Ok") (EVar "n")) (EAnnot (EApp (EVar "Err") (EVar "n")) (TyApp (TyApp (TyCon "Result") (TyCon "Int")) (TyCon "Int")))))) (EVar "xs"))) (DoLet false false (PTuple (PVar "es") (PVar "os")) (EApp (EVar "partitionResults") (EVar "rs"))) (DoExpr (EBinOp "==" (EBinOp "+" (EApp (EMethodRef "length") (EVar "es")) (EApp (EMethodRef "length") (EVar "os"))) (EApp (EMethodRef "length") (EVar "rs"))))))
(DProp false "oks/errs agree with partitionResults" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "rs") (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EIf (EApp (EVar "isEven") (EVar "n")) (EApp (EVar "Ok") (EVar "n")) (EAnnot (EApp (EVar "Err") (EVar "n")) (TyApp (TyApp (TyCon "Result") (TyCon "Int")) (TyCon "Int")))))) (EVar "xs"))) (DoLet false false (PTuple (PVar "es") (PVar "os")) (EApp (EVar "partitionResults") (EVar "rs"))) (DoExpr (EBinOp "&&" (EApp (EApp (EMethodRef "eq") (EVar "es")) (EApp (EVar "errs") (EVar "rs"))) (EApp (EApp (EMethodRef "eq") (EVar "os")) (EApp (EVar "oks") (EVar "rs")))))))
(DProp false "unique removes all duplicates" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EApp (EMethodRef "eq") (EApp (EDictApp "unique") (EApp (EDictApp "unique") (EVar "xs")))) (EApp (EDictApp "unique") (EVar "xs"))))
(DProp false "concat of group recovers the list" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EApp (EMethodRef "eq") (EApp (EDictApp "flat") (EApp (EDictApp "group") (EVar "xs")))) (EVar "xs")))
(DProp false "span prefix all satisfies, and concatenates back" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PTuple (PVar "a") (PVar "b")) (EApp (EApp (EVar "span") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 5))))) (EVar "xs"))) (DoExpr (EBinOp "&&" (EApp (EApp (EDictApp "all") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 5))))) (EVar "a")) (EApp (EApp (EMethodRef "eq") (EBinOp "++" (EVar "a") (EVar "b"))) (EVar "xs"))))))
(DProp false "takeWhile ++ dropWhile recovers the list" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EApp (EMethodRef "eq") (EBinOp "++" (EApp (EApp (EVar "takeWhile") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 5))))) (EVar "xs")) (EApp (EApp (EVar "dropWhile") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 5))))) (EVar "xs")))) (EVar "xs")))
(DProp false "break equals span of the negated predicate" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PTuple (PVar "a1") (PVar "b1")) (EApp (EApp (EVar "break") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 5))))) (EVar "xs"))) (DoLet false false (PTuple (PVar "a2") (PVar "b2")) (EApp (EApp (EVar "span") (ELam ((PVar "x")) (EApp (EVar "not") (EBinOp ">" (EVar "x") (ELit (LInt 5)))))) (EVar "xs"))) (DoExpr (EBinOp "&&" (EApp (EApp (EMethodRef "eq") (EVar "a1")) (EVar "a2")) (EApp (EApp (EMethodRef "eq") (EVar "b1")) (EVar "b2"))))))
(DProp false "range length is max 0 (hi - lo)" ((pp "lo" (TyCon "Int")) (pp "hi" (TyCon "Int"))) (EBinOp "==" (EApp (EMethodRef "length") (EApp (EApp (EVar "range") (EVar "lo")) (EVar "hi"))) (EApp (EApp (EMethodRef "max") (ELit (LInt 0))) (EBinOp "-" (EVar "hi") (EVar "lo")))))
(DTypeSig false "spanRef" (TyFun (TyFun (TyVar "a") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "spanRef" (PWild (PList)) (ETuple (EListLit) (EListLit)))
(DFunDef false "spanRef" ((PVar "p") (PCons (PVar "x") (PVar "rest"))) (EIf (EApp (EVar "p") (EVar "x")) (ELet false (PTuple (PVar "a") (PVar "b")) (EApp (EApp (EVar "spanRef") (EVar "p")) (EVar "rest")) (ETuple (EBinOp "::" (EVar "x") (EVar "a")) (EVar "b"))) (EIf (EVar "otherwise") (ETuple (EListLit) (EBinOp "::" (EVar "x") (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "findIndicesRef" (TyFun (TyFun (TyVar "a") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "findIndicesRef" ((PVar "p") (PVar "xs")) (EApp (EApp (EApp (EVar "findIndicesRefGo") (EVar "p")) (ELit (LInt 0))) (EVar "xs")))
(DTypeSig false "findIndicesRefGo" (TyFun (TyFun (TyVar "a") (TyCon "Bool")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "findIndicesRefGo" (PWild PWild (PList)) (EListLit))
(DFunDef false "findIndicesRefGo" ((PVar "p") (PVar "i") (PCons (PVar "x") (PVar "rest"))) (EIf (EApp (EVar "p") (EVar "x")) (EBinOp "::" (EVar "i") (EApp (EApp (EApp (EVar "findIndicesRefGo") (EVar "p")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "findIndicesRefGo") (EVar "p")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DProp false "span agrees with a plain reference on all, none, mixed, [] and singletons" ((pp "k" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "none") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EMethodRef "eq") (EApp (EApp (EVar "span") (ELam ((PVar "x")) (EVar "True"))) (EVar "xs"))) (EApp (EApp (EVar "spanRef") (ELam ((PVar "x")) (EVar "True"))) (EVar "xs"))) (EApp (EApp (EMethodRef "eq") (EApp (EApp (EVar "span") (ELam ((PVar "x")) (EVar "False"))) (EVar "xs"))) (EApp (EApp (EVar "spanRef") (ELam ((PVar "x")) (EVar "False"))) (EVar "xs")))) (EApp (EApp (EMethodRef "eq") (EApp (EApp (EVar "span") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (EVar "k")))) (EVar "xs"))) (EApp (EApp (EVar "spanRef") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (EVar "k")))) (EVar "xs")))) (EApp (EApp (EMethodRef "eq") (EApp (EApp (EVar "span") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (EVar "k")))) (EVar "none"))) (EApp (EApp (EVar "spanRef") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (EVar "k")))) (EVar "none")))) (EApp (EApp (EMethodRef "eq") (EApp (EApp (EVar "span") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (EVar "k")))) (EListLit (EVar "k")))) (EApp (EApp (EVar "spanRef") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (EVar "k")))) (EListLit (EVar "k"))))) (EApp (EApp (EMethodRef "eq") (EApp (EApp (EVar "span") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 3))))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 1))))) (EApp (EApp (EVar "spanRef") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 3))))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 1)))))))))
(DProp false "break agrees with a plain reference on all, none, mixed, [] and singletons" ((pp "k" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "none") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EMethodRef "eq") (EApp (EApp (EVar "break") (ELam ((PVar "x")) (EVar "True"))) (EVar "xs"))) (EApp (EApp (EVar "spanRef") (ELam ((PVar "x")) (EVar "False"))) (EVar "xs"))) (EApp (EApp (EMethodRef "eq") (EApp (EApp (EVar "break") (ELam ((PVar "x")) (EVar "False"))) (EVar "xs"))) (EApp (EApp (EVar "spanRef") (ELam ((PVar "x")) (EVar "True"))) (EVar "xs")))) (EApp (EApp (EMethodRef "eq") (EApp (EApp (EVar "break") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (EVar "k")))) (EVar "xs"))) (EApp (EApp (EVar "spanRef") (ELam ((PVar "x")) (EApp (EVar "not") (EBinOp ">" (EVar "x") (EVar "k"))))) (EVar "xs")))) (EApp (EApp (EMethodRef "eq") (EApp (EApp (EVar "break") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (EVar "k")))) (EVar "none"))) (EApp (EApp (EVar "spanRef") (ELam ((PVar "x")) (EApp (EVar "not") (EBinOp ">" (EVar "x") (EVar "k"))))) (EVar "none")))) (EApp (EApp (EMethodRef "eq") (EApp (EApp (EVar "break") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (EVar "k")))) (EListLit (EVar "k")))) (EApp (EApp (EVar "spanRef") (ELam ((PVar "x")) (EApp (EVar "not") (EBinOp ">" (EVar "x") (EVar "k"))))) (EListLit (EVar "k"))))))))
(DProp false "findIndices agrees with a plain reference on all, none, mixed, [] and singletons" ((pp "k" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "none") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EMethodRef "eq") (EApp (EApp (EVar "findIndices") (ELam ((PVar "x")) (EVar "True"))) (EVar "xs"))) (EApp (EApp (EVar "findIndicesRef") (ELam ((PVar "x")) (EVar "True"))) (EVar "xs"))) (EApp (EApp (EMethodRef "eq") (EApp (EApp (EVar "findIndices") (ELam ((PVar "x")) (EVar "False"))) (EVar "xs"))) (EApp (EApp (EVar "findIndicesRef") (ELam ((PVar "x")) (EVar "False"))) (EVar "xs")))) (EApp (EApp (EMethodRef "eq") (EApp (EApp (EVar "findIndices") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (EVar "k")))) (EVar "xs"))) (EApp (EApp (EVar "findIndicesRef") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (EVar "k")))) (EVar "xs")))) (EApp (EApp (EMethodRef "eq") (EApp (EApp (EVar "findIndices") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (EVar "k")))) (EVar "none"))) (EApp (EApp (EVar "findIndicesRef") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (EVar "k")))) (EVar "none")))) (EApp (EApp (EMethodRef "eq") (EApp (EApp (EVar "findIndices") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (EVar "k")))) (EListLit (EVar "k")))) (EApp (EApp (EVar "findIndicesRef") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (EVar "k")))) (EListLit (EVar "k"))))) (EApp (EApp (EMethodRef "eq") (EApp (EApp (EVar "findIndices") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 3))))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 1))))) (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 3))))))))
(DProp false "elemIndices agrees with the plain findIndices reference on [] and singletons" ((pp "k" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EMethodRef "eq") (EApp (EApp (EDictApp "elemIndices") (EVar "k")) (EListLit))) (EApp (EApp (EVar "findIndicesRef") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "k")))) (EListLit))) (EApp (EApp (EMethodRef "eq") (EApp (EApp (EDictApp "elemIndices") (EVar "k")) (EListLit (EVar "k")))) (EListLit (ELit (LInt 0))))) (EApp (EApp (EMethodRef "eq") (EApp (EApp (EDictApp "elemIndices") (EVar "k")) (EVar "xs"))) (EApp (EApp (EVar "findIndicesRef") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "k")))) (EVar "xs")))))
(DProp false "unsnoc is None exactly on the empty list" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "isNone") (EApp (EVar "unsnoc") (EVar "xs"))) (EApp (EMethodRef "isEmpty") (EVar "xs"))))
(DProp false "unsnoc splits the list into its init and last" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EMatch (EApp (EVar "unsnoc") (EVar "xs")) (arm (PCon "None") () (EApp (EMethodRef "isEmpty") (EVar "xs"))) (arm (PCon "Some" (PTuple (PVar "front") (PVar "final"))) () (EApp (EApp (EMethodRef "eq") (EBinOp "++" (EVar "front") (EListLit (EVar "final")))) (EVar "xs")))))
(DProp false "unsnoc agrees with init and last" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "pair") (ETuple (EApp (EVar "init") (EVar "xs")) (EApp (EVar "last") (EVar "xs")))) (DoExpr (EMatch (EApp (EVar "unsnoc") (EVar "xs")) (arm (PCon "None") () (EApp (EApp (EMethodRef "eq") (EVar "pair")) (ETuple (EVar "None") (EVar "None")))) (arm (PCon "Some" (PTuple (PVar "front") (PVar "final"))) () (EApp (EApp (EMethodRef "eq") (EVar "pair")) (ETuple (EApp (EVar "Some") (EVar "front")) (EApp (EVar "Some") (EVar "final")))))))))
(DTypeSig false "strictAscentRef" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Bool")))
(DFunDef false "strictAscentRef" ((PList)) (EVar "True"))
(DFunDef false "strictAscentRef" ((PList PWild)) (EVar "True"))
(DFunDef false "strictAscentRef" ((PCons (PVar "x") (PCons (PVar "y") (PVar "rest")))) (EBinOp "&&" (EBinOp "<" (EVar "x") (EVar "y")) (EApp (EVar "strictAscentRef") (EBinOp "::" (EVar "y") (EVar "rest")))))
(DProp false "isSortedBy (<) agrees with the hand-written strict ascent check" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "isSortedBy") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "<" (EVar "$sec$a") (EVar "$sec$b")))) (EVar "xs")) (EApp (EVar "strictAscentRef") (EVar "xs"))) (EBinOp "==" (EApp (EApp (EVar "isSortedBy") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "<" (EVar "$sec$a") (EVar "$sec$b")))) (EApp (EDictApp "sort") (EVar "xs"))) (EApp (EVar "strictAscentRef") (EApp (EDictApp "sort") (EVar "xs"))))))
(DProp false "isSortedBy is True for the empty and one-element lists" ((pp "x" (TyCon "Int"))) (EBinOp "&&" (EApp (EApp (EVar "isSortedBy") (ELam ((PVar "a") (PVar "b")) (EVar "False"))) (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EApp (EVar "isSortedBy") (ELam ((PVar "a") (PVar "b")) (EVar "False"))) (EListLit (EVar "x")))))
(DTypeSig false "loggingLt" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "loggingLt" ((PVar "seen") (PVar "x") (PVar "y")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (ETuple (EVar "x") (EVar "y")) (EUnOp "!" (EVar "seen"))))) (DoExpr (EBinOp "<" (EVar "x") (EVar "y")))))
(DProp false "isSortedBy calls rel on adjacent pairs left to right and stops at the first False" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "seen") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "result") (EApp (EApp (EVar "isSortedBy") (EApp (EVar "loggingLt") (EVar "seen"))) (EVar "xs"))) (DoLet false false (PVar "pairs") (EApp (EApp (EVar "zip") (EVar "xs")) (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EVar "xs")))) (DoLet false false (PTuple (PVar "good") (PVar "rest")) (EApp (EApp (EVar "span") (ELam ((PVar "p")) (EBinOp "<" (EApp (EVar "fst") (EVar "p")) (EApp (EVar "snd") (EVar "p"))))) (EVar "pairs"))) (DoExpr (EBinOp "&&" (EApp (EApp (EMethodRef "eq") (EApp (EVar "reverse") (EUnOp "!" (EVar "seen")))) (EBinOp "++" (EVar "good") (EApp (EApp (EVar "take") (ELit (LInt 1))) (EVar "rest")))) (EBinOp "==" (EVar "result") (EApp (EMethodRef "isEmpty") (EVar "rest")))))))
(DProp false "isSorted holds for every sorted list" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EDictApp "isSorted") (EApp (EDictApp "sort") (EVar "xs"))))
(DProp false "isSorted allows equal neighbours" ((pp "x" (TyCon "Int")) (pp "n" (TyCon "Int"))) (EApp (EDictApp "isSorted") (EApp (EApp (EVar "replicate") (EBinOp "%" (EApp (EMethodRef "abs") (EVar "n")) (ELit (LInt 20)))) (EVar "x"))))
(DProp false "isSorted agrees with isSortedBy (<=)" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EDictApp "isSorted") (EVar "xs")) (EApp (EApp (EVar "isSortedBy") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "<=" (EVar "$sec$a") (EVar "$sec$b")))) (EVar "xs"))))
