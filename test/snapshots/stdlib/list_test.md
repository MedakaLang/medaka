# META
source_lines=678
stages=DESUGAR,MARK
# SOURCE
-- Tests for `Down`, `unsnoc`, `isSortedBy`, `isSorted`, `sortBy`, `unique`,
-- `uniqueBy`, `uniqueOn`, `zipExact`, `zipWithExact`, `windows`, `zipLongest`,
-- `maximumOn`, `minimumOn`, `takeEnd`, `dropEnd`, `findLast`, `stripPrefix`,
-- `stripSuffix`, `combinations` and `adjustAt` in `stdlib/list.mdk`.

import list.{
  Down(..), adjustAt, combinations, drop, dropEnd, endsWith, findLast, head,
  isSorted, isSortedBy, last, mapWithIndex, maximumBy, maximumOn, minimumBy,
  minimumOn, partition, reverse, sort, sortBy, sortOn, startsWith, stripPrefix,
  stripSuffix, subsequences, take, takeEnd, unique, uniqueBy, uniqueOn, unsnoc,
  unzip, windows, zip, zipExact, zipLongest, zipWithExact
}
import test.{
  Expectation, expectAll, expectAtMost, expectEach, expectEqual, expectFalse,
  expectTrue, fail
}

-- # Ordering

test "Down reverses every comparison operator" =
  expectTrue
    (Down 1 > Down 2 && Down 1 >= Down 2 && Down 2 < Down 1 && Down 2 <= Down 1)

test "Down of equal values is neither less nor greater" =
  expectFalse (Down 3 < Down 3 || Down 3 > Down 3)

test "Down compares as the reverse of the wrapped compare" =
  expectEqual Gt (compare (Down 1) (Down 2))

test "Down renders with its constructor" = expectEqual "Down 3" (debug (Down 3))

-- # Sorting

test "sortOn Down sorts descending" =
  expectEqual [3, 2, 1] (sortOn (x => Down x) [1, 3, 2])

test "sortOn Down keeps input order among equal keys" =
  expectEqual
    [("b", 2), ("a", 2), ("c", 1)]
    (sortOn (r => Down (snd r)) [("b", 2), ("c", 1), ("a", 2)])

test "a tuple key sorts one part descending and another ascending" =
  expectEqual
    [("a", 2), ("c", 2), ("b", 1)]
    (sortOn (r => (Down (snd r), fst r)) [("b", 1), ("c", 2), ("a", 2)])

-- # Walks over 100000 elements

-- A chunked builder like `tabulate` in `map_test.mdk` and `heap_test.mdk`, with
-- its own chunk size and an outer loop that walks upward. One shared copy
-- would need a new stdlib export: no module the test files import can hold it
-- without one.
chunk : Int
chunk = 250

-- The list `[f 0, ..., f (n - 1)]`, built in chunks so no call goes deeper
-- than one chunk and the chunk loop.
tabulate : Int -> (Int -> a) -> List a
tabulate n f = chunksFrom 0
  where
    chunksFrom lo
      | lo >= n = []
      | otherwise = fillDown lo (min n (lo + chunk)) (chunksFrom (lo + chunk))
    fillDown lo hi acc =
      if hi <= lo then acc else fillDown lo (hi - 1) (f (hi - 1) :: acc)

big : Int
big = 100000

-- The prefix is read back without a whole-list walk of its own, which would
-- pass the interpreter's call depth: it counts up by one from 0 and its own
-- `unsnoc` ends at `big - 2`.
test "unsnoc of 100000 elements returns the prefix and the last element" =
  match unsnoc (tabulate big (i => i))
    None => fail "unsnoc of a 100000-element list returned None"
    Some (front, final) => expectAll [
      expectEqual (big - 1) final,
      expectEqual (Some 0) (head front),
      expectTrue (isSortedBy (a b => b == a + 1) front),
      expectEqual (Some (big - 2)) (map snd (unsnoc front)),
    ]

test "isSortedBy over 100000 ascending elements is True" =
  expectTrue (isSortedBy (<) (tabulate big (i => i)))

test "isSortedBy over 100000 elements with a repeat at the end is False" =
  expectFalse (isSortedBy (<) (tabulate big (i => min i (big - 2))))

test "isSorted over 100000 elements allows equal neighbours" =
  expectTrue (isSorted (tabulate big (/ 2)))

test "isSorted over 100000 elements with a drop at the end is False" =
  expectFalse (isSorted (tabulate big (i => if i == big - 1 then 0 else i)))

-- # sortBy

-- An insertion sort: obviously stable, since an element goes after every
-- element not greater than it. The model every `sortBy` result is compared to.
modelInsert : (a -> a -> Ordering) -> a -> List a -> List a
modelInsert cmp x ys0 = go ys0
  where
    go [] = [x]
    go (y :: ys) = match cmp y x
      Gt => x :: y :: ys
      _ => y :: go ys

modelSort : (a -> a -> Ordering) -> List a -> List a
modelSort cmp xs = modelFrom cmp [] xs

modelFrom : (a -> a -> Ordering) -> List a -> List a -> List a
modelFrom _ acc [] = acc
modelFrom cmp acc (x :: rest) = modelFrom cmp (modelInsert cmp x acc) rest

-- `n` pseudo-random Ints in `[0, range)` from a linear congruential generator.
randomInts : Int -> Int -> Int -> List Int
randomInts n seed range = go n seed []
  where
    go k s acc =
      if k <= 0 then
        acc
      else
        go
          (k - 1)
          ((s * 1103515245 + 12345) % 2147483648)
          (s / 65536 % range :: acc)

-- The lengths around the run-extension limit and the first few merge levels.
sortLengths : List Int
sortLengths =
  [0, 1, 2, 7, 8, 9, 11, 12, 13, 15, 16, 17, 24, 25, 31, 32, 33, 1000]

byKey : (Int, Int) -> (Int, Int) -> Ordering
byKey (k1, _) (k2, _) = compare k1 k2

-- Each element tagged with its input position.
tagged : List Int -> List (Int, Int)
tagged keys = zip keys [0..length keys]

-- Sorted by key with positions increasing inside each key: stable, and sorted.
stableByKey : List (Int, Int) -> Bool
stableByKey = isSortedBy ((k1, i) (k2, j) => k1 < k2 || k1 == k2 && i < j)

test "sortBy on keys with many ties keeps input order, at every length" =
  expectEach
    (map
      (n => (
        "length \{n}",
        expectTrue
          (stableByKey (sortBy byKey (tagged (randomInts n (n + 7) 5)))),
      ))
      sortLengths)

test "sortBy on keys with many ties agrees with the model, at every length" =
  expectEach
    (map
      (n =>
        let keyed = tagged (randomInts n (n + 3) 4)
        (
          "length \{n}",
          expectEqual (modelSort byKey keyed) (sortBy byKey keyed),
        ))
      sortLengths)

prop "sortBy by key alone is stable on Int lists with many ties" (xs : List Int) =
  stableByKey (sortBy byKey (tagged (map (x => x % 3) xs)))

prop "sortBy agrees with the model under compare" (xs : List Int) =
  sortBy compare xs == modelSort compare xs

prop "sortBy agrees with the model under a reversed comparator" (xs : List Int) =
  sortBy (a b => compare b a) xs == modelSort (a b => compare b a) xs

test "sortBy agrees with the model on random lists under compare and a reversed comparator" =
  expectEach
    (map
      (n =>
        let xs = randomInts n (n + 11) 100
        (
          "length \{n}",
          expectAll [
            expectEqual (modelSort compare xs) (sortBy compare xs),
            expectEqual
              (modelSort (a b => compare b a) xs)
              (sortBy (a b => compare b a) xs),
          ],
        ))
      sortLengths)

test "an already sorted list is unchanged" =
  expectEqual [0..100] (sortBy compare [0..100])

test "a strictly descending list is reversed" =
  expectEqual [0..100] (sortBy compare (reverse [0..100]))

test "a list of equal elements keeps every tagged element in place" =
  let keyed = tagged (map (_ => 5) [0..50])
  expectEqual keyed (sortBy byKey keyed)

test "a descending run with ties keeps equal elements in input order" =
  expectEqual
    [(1, 4), (2, 2), (2, 3), (3, 0), (3, 1)]
    (sortBy byKey [(3, 0), (3, 1), (2, 2), (2, 3), (1, 4)])

test "a descending run with ties longer than the run-extension limit stays stable" =
  let keyed = tagged (flatMap (k => [k, k]) (reverse [0..40]))
  expectTrue (stableByKey (sortBy byKey keyed))

test "a sawtooth sorts like the model" =
  let xs = map (i => i % 10) [0..200]
  expectEqual (modelSort compare xs) (sortBy compare xs)

test "a descending sawtooth sorts like the model" =
  let xs = map (i => 9 - i % 10) [0..200]
  expectEqual (modelSort compare xs) (sortBy compare xs)

test "two sorted halves merge into one sorted list" =
  let xs = map (2 * _) [0..500] ++ map (i => 2 * i + 1) [0..500]
  expectEqual [0..1000] (sortBy compare xs)

test "two sorted halves with the larger half first sort like the model" =
  let xs = map (1000 + _) [0..500] ++ [0..500]
  expectEqual (modelSort compare xs) (sortBy compare xs)

test "a sorted list with one element out of place at the front" =
  expectEqual [0..=1000] (sortBy compare (1000 :: [0..1000]))

test "a sorted list with one element out of place at the back" =
  expectEqual (-1 :: [0..1000]) (sortBy compare ([0..1000] ++ [-1]))

test "a sorted list with one tied element out of place keeps the tie in input order" =
  let keyed = (5, 100) :: map (i => (i, i)) [0..20]
  expectEqual (modelSort byKey keyed) (sortBy byKey keyed)

-- # Comparison counts

-- `sortBy compare xs` and the number of times `compare` was called.
countedSort : List Int -> (List Int, Int)
countedSort xs =
  let calls : Ref Int = Ref 0
  let cmp a b =
    calls := !calls + 1
    compare a b
  let sorted = sortBy cmp xs
  (sorted, !calls)

test "a sorted list of 1000 takes 999 comparisons" =
  expectEqual 999 (snd (countedSort [0..1000]))

test "a list of 1000 equal elements takes 999 comparisons" =
  expectEqual 999 (snd (countedSort (map (_ => 3) [0..1000])))

test "a strictly descending list of 1000 takes 999 comparisons" =
  expectEqual 999 (snd (countedSort (reverse [0..1000])))

test "1000 random elements take at most 11000 comparisons" =
  expectAtMost 11000 (snd (countedSort (randomInts 1000 99 100000)))

test "the comparator sees the earlier element first on a sorted list" =
  let bad : Ref Int = Ref 0
  let cmp a b =
    if a > b then bad := !bad + 1
    compare a b
  let sorted = sortBy cmp [0..100]
  expectAll [expectEqual 0 !bad, expectEqual [0..100] sorted]

-- # Inconsistent comparators

-- Whatever the comparator answers, the result holds the same elements.
expectPermutation : List Int -> List Int -> Expectation
expectPermutation xs ys =
  expectEqual (modelSort compare xs) (modelSort compare ys)

test "a comparator that always answers Gt returns a permutation of the input" =
  expectEach
    (map
      (n =>
        let xs = randomInts n (n + 5) 50
        ("length \{n}", expectPermutation xs (sortBy (_ _ => Gt) xs)))
      sortLengths)

test "a comparator that always answers Lt returns a permutation of the input" =
  expectEach
    (map
      (n =>
        let xs = randomInts n (n + 5) 50
        ("length \{n}", expectPermutation xs (sortBy (_ _ => Lt) xs)))
      sortLengths)

test "a comparator that alternates Lt and Gt returns a permutation of the input" =
  expectEach
    (map
      (n =>
        let xs = randomInts n (n + 5) 50
        let flips : Ref Int = Ref 0
        let cmp _ _ =
          flips := !flips + 1
          if isEven !flips then Lt else Gt
        ("length \{n}", expectPermutation xs (sortBy cmp xs)))
      sortLengths)

-- # Size

-- The tree evaluator has no tail-call elimination and caps call depth at 25000,
-- and this module runs on it, so the list stays under that.
test "20000 random Ints sort into order and keep their count" =
  let sorted = sortBy compare (randomInts 20000 1 1000000)
  expectAll [expectEqual 20000 (length sorted), expectTrue (isSorted sorted)]

-- # Removing duplicates

prop "unique agrees with uniqueBy under == on lists with many ties" (xs : List Int) =
  let tied = map (x => x % 5) xs
  unique tied == uniqueBy (==) tied

prop "unique agrees with uniqueBy under == on arbitrary Int lists" (xs : List Int) =
  unique xs == uniqueBy (==) xs

prop "uniqueOn keeps the first element of each key, in its place" (xs : List Int) =
  uniqueOn (x => x % 3) xs == uniqueBy (a b => a % 3 == b % 3) xs

test "unique of a list without duplicates is that list" =
  expectEqual [3, 1, 2] (unique [3, 1, 2])

test "uniqueOn computes its key once per element" =
  let calls : Ref Int = Ref 0
  let key x =
    calls := !calls + 1
    x % 2
  let kept = uniqueOn key [1, 2, 3, 4]
  expectAll [expectEqual [1, 2] kept, expectEqual 4 !calls]

-- # Exact zips

prop "zipExact of equal lengths undoes unzip" (pairs : List (Int, Bool)) =
  let (xs, ys) = unzip pairs
  zipExact xs ys == Some pairs

prop "zipExact refuses lists of different lengths" (xs : List Int) (y : Int) =
  zipExact xs (y :: xs) == None && zipExact (y :: xs) xs == None

test "zipWithExact calls nothing when the lengths differ" =
  let calls : Ref Int = Ref 0
  let add a b =
    calls := !calls + 1
    a + b
  let refused = zipWithExact add [1, 2, 3] [10, 20]
  let combined = zipWithExact add [1, 2] [10, 20]
  expectAll [
    expectEqual None refused,
    expectEqual (Some [11, 22]) combined,
    expectEqual 2 !calls,
  ]

-- # windows

test "windows of every size over a four-element list" =
  expectEqual
    (
      [[1], [2], [3], [4]],
      [[1, 2], [2, 3], [3, 4]],
      [[1, 2, 3, 4]],
      [] : List (List Int),
    )
    (
      windows 1 [1, 2, 3, 4],
      windows 2 [1, 2, 3, 4],
      windows 4 [1, 2, 3, 4],
      windows 5 [1, 2, 3, 4],
    )

test "windows with n of zero or below is empty" =
  expectEqual
    ([] : List (List Int), [] : List (List Int))
    (windows 0 [1, 2, 3], windows (0 - 3) [1, 2, 3])

test "windows of an empty list is empty" =
  expectEqual ([] : List (List Int)) (windows 1 [])

prop "windows has length - n + 1 runs, each of n neighbours" (n : Int) (xs : List Int) =
  let k = abs n % 6 + 1
  let ws = windows k xs
  length ws == max 0 (length xs - k + 1) && all (w => length w == k) ws

prop "windows are the slices starting at each index" (n : Int) (xs : List Int) =
  let k = abs n % 6 + 1
  eq
    (windows k xs)
    (map (i => take k (drop i xs)) [0..max 0 (length xs - k + 1)])

-- # zipLongest

test "zipLongest fills in for the shorter list on either side" =
  expectEqual
    ([(1, "a"), (2, "-"), (3, "-")], [(1, "a"), (0, "b")])
    (zipLongest 0 "-" [1, 2, 3] ["a"], zipLongest 0 "-" [1] ["a", "b"])

test "zipLongest of two empty lists is empty" =
  expectEqual ([] : List (Int, String)) (zipLongest 0 "-" [] [])

test "zipLongest with one empty list fills every pair" =
  expectEqual
    ([(0, "a"), (0, "b")], [(1, "-"), (2, "-")])
    (zipLongest 0 "-" [] ["a", "b"], zipLongest 0 "-" [1, 2] [])

prop "zipLongest is as long as the longer list and agrees with zip on the shared part" (xs : List Int) (ys : List Int) =
  let both = zipLongest 0 0 xs ys
  length both == max (length xs) (length ys)
    && eq (take (min (length xs) (length ys)) both) (zip xs ys)

-- # maximumOn and minimumOn

test "maximumOn and minimumOn pick by key" =
  expectEqual
    (Some "ccc", Some "a")
    (
      maximumOn (w => stringLength w) ["a", "ccc", "bb"],
      minimumOn (w => stringLength w) ["bb", "a", "ccc"],
    )

test "maximumOn and minimumOn of an empty list are None" =
  expectEqual
    (None, None)
    (maximumOn (x => x) ([] : List Int), minimumOn (x => x) ([] : List Int))

test "maximumOn and minimumOn of one element return it" =
  expectEqual (Some 7, Some 7) (maximumOn (x => x) [7], minimumOn (x => x) [7])

test "a tie goes to the first element, as in maximumBy and minimumBy" =
  let pairs = [(1, "x"), (1, "y")]
  expectEqual
    (maximumBy byFst pairs, minimumBy byFst pairs)
    (maximumOn fst pairs, minimumOn fst pairs)

byFst : (Int, String) -> (Int, String) -> Ordering
byFst (a, _) (b, _) = compare a b

test "maximumOn keeps the first of several tied maxima in a longer list" =
  expectEqual
    (Some (3, 0), Some (1, 1))
    (
      maximumOn fst [(1, 9), (3, 0), (2, 5), (3, 1)],
      minimumOn fst [(2, 0), (1, 1), (3, 2), (1, 3)],
    )

test "maximumOn computes the key once per element, in order" =
  let seen : Ref (List Int) = Ref []
  let key x =
    seen := x :: !seen
    x % 5
  let result = maximumOn key [3, 9, 4, 1]
  expectEqual (Some 9, [3, 9, 4, 1]) (result, reverse !seen)

test "minimumOn computes the key once per element, in order" =
  let seen : Ref (List Int) = Ref []
  let key x =
    seen := x :: !seen
    x % 5
  let result = minimumOn key [3, 9, 4, 1]
  expectEqual (Some 1, [3, 9, 4, 1]) (result, reverse !seen)

prop "maximumOn returns the first element holding the largest key" (xs : List Int) =
  let key = x => x % 7
  match maximum (map key xs)
    None => isNone (maximumOn key xs)
    Some m => eq (maximumOn key xs) (find (x => key x == m) xs)

prop "minimumOn returns the first element holding the smallest key" (xs : List Int) =
  let key = x => x % 7
  match minimum (map key xs)
    None => isNone (minimumOn key xs)
    Some m => eq (minimumOn key xs) (find (x => key x == m) xs)

-- # takeEnd and dropEnd

test "takeEnd and dropEnd split off the last n elements" =
  expectEqual ([3, 4], [1, 2]) (takeEnd 2 [1, 2, 3, 4], dropEnd 2 [1, 2, 3, 4])

test "takeEnd and dropEnd clamp when n is at least the length" =
  expectEqual
    ([1, 2], [], [1, 2], [])
    (takeEnd 2 [1, 2], dropEnd 2 [1, 2], takeEnd 9 [1, 2], dropEnd 9 [1, 2])

test "takeEnd and dropEnd with n of zero or below" =
  expectEqual
    ([], [1, 2], [], [1, 2])
    (
      takeEnd 0 [1, 2],
      dropEnd 0 [1, 2],
      takeEnd (0 - 5) [1, 2],
      dropEnd (0 - 5) [1, 2],
    )

test "takeEnd and dropEnd clamp at the extremes of Int" =
  expectEqual
    ([] : List Int, [1, 2], [1, 2], [] : List Int)
    (
      takeEnd minBound [1, 2],
      dropEnd minBound [1, 2],
      takeEnd maxBound [1, 2],
      dropEnd maxBound [1, 2],
    )

test "takeEnd and dropEnd of an empty list are empty" =
  expectEqual ([] : List Int, [] : List Int) (takeEnd 3 [], dropEnd 3 [])

prop "dropEnd n ++ takeEnd n recovers the list" (n : Int) (xs : List Int) =
  eq (dropEnd n xs ++ takeEnd n xs) xs

prop "takeEnd n has min n length elements and is a suffix" (n : Int) (xs : List Int) =
  let t = takeEnd n xs
  length t == max 0 (min n (length xs))
    && eq (reverse (take (length t) (reverse xs))) t

-- # findLast

test "findLast returns the last match" =
  expectEqual
    (Some 2, None, Some 5)
    (
      findLast (< 3) [1, 2, 3, 4],
      findLast (> 9) [1, 2, 3, 4],
      findLast (> 4) [5],
    )

test "findLast of an empty list is None" =
  expectEqual None (findLast (> 0) ([] : List Int))

test "findLast tries elements from the end and stops at the first match" =
  let seen : Ref (List Int) = Ref []
  let p x =
    seen := x :: !seen
    isEven x
  let result = findLast p [1, 2, 3, 4, 5]
  expectEqual (Some 4, [5, 4]) (result, reverse !seen)

prop "findLast agrees with the last of the matches" (xs : List Int) =
  eq (findLast (x => x % 3 == 0) xs) (last (filter (x => x % 3 == 0) xs))

-- # stripPrefix and stripSuffix

test "stripPrefix removes a matching prefix and refuses any other" =
  expectEqual
    (Some [3], None, Some [1, 2, 3], Some ([] : List Int), None)
    (
      stripPrefix [1, 2] [1, 2, 3],
      stripPrefix [2] [1, 2, 3],
      stripPrefix [] [1, 2, 3],
      stripPrefix [1, 2] [1, 2],
      stripPrefix [1, 2, 3] [1, 2],
    )

test "stripSuffix removes a matching suffix and refuses any other" =
  expectEqual
    (Some [1], None, Some [1, 2, 3], Some ([] : List Int), None)
    (
      stripSuffix [2, 3] [1, 2, 3],
      stripSuffix [2] [1, 2, 3],
      stripSuffix [] [1, 2, 3],
      stripSuffix [1, 2] [1, 2],
      stripSuffix [1, 2, 3] [2, 3],
    )

test "stripPrefix and stripSuffix of an empty list" =
  expectEqual
    (Some ([] : List Int), None, Some ([] : List Int), None)
    (
      stripPrefix [] [],
      stripPrefix [1] [],
      stripSuffix [] [],
      stripSuffix [1] [],
    )

prop "stripPrefix of the first n elements leaves the rest" (n : Int) (xs : List Int) =
  eq (stripPrefix (take n xs) xs) (Some (drop n xs))

prop "stripSuffix of the last n elements leaves the rest" (n : Int) (xs : List Int) =
  eq (stripSuffix (takeEnd n xs) xs) (Some (dropEnd n xs))

prop "stripPrefix succeeds exactly when startsWith holds" (xs : List Int) (ys : List Int) =
  isSome (stripPrefix xs ys) == startsWith xs ys

prop "stripSuffix succeeds exactly when endsWith holds" (xs : List Int) (ys : List Int) =
  isSome (stripSuffix xs ys) == endsWith xs ys

-- # combinations

test "combinations lists the choices in order" =
  expectEqual
    (
      [[1, 2], [1, 3], [2, 3]],
      [[1], [2], [3]],
      [[1, 2, 3]],
      [[]],
      [] : List (List Int),
    )
    (
      combinations 2 [1, 2, 3],
      combinations 1 [1, 2, 3],
      combinations 3 [1, 2, 3],
      combinations 0 [1, 2, 3],
      combinations 4 [1, 2, 3],
    )

test "combinations of an empty list" =
  expectEqual
    ([[]], [] : List (List Int))
    (combinations 0 ([] : List Int), combinations 1 ([] : List Int))

test "combinations with a negative k is empty" =
  expectEqual ([] : List (List Int)) (combinations (0 - 1) [1, 2])

test "combinations with k beyond the length returns at once on a long list" =
  expectEqual ([] : List (List Int)) (combinations 50 (take 40 [0..100]))

-- The binomial coefficient by Pascal's rule, for the counting law.
choose : Int -> Int -> Int
choose n k
  | k < 0 || k > n = 0
  | k == 0 = 1
  | otherwise = choose (n - 1) (k - 1) + choose (n - 1) k

prop "combinations counts n choose k and each has k elements" (n : Int) (xs : List Int) =
  let ys = take 8 xs
  let k = abs n % 10
  let cs = combinations k ys
  length cs == choose (length ys) k && all (c => length c == k) cs

prop "combinations are the subsequences of length k, in order" (n : Int) (xs : List Int) =
  let ys = take 7 xs
  let k = abs n % 9
  eq
    (sort (combinations k ys))
    (sort (filter (s => length s == k) (subsequences ys)))

-- # adjustAt

test "adjustAt applies the function at an index in range" =
  expectEqual
    ([10, 2, 3], [1, 20, 3], [1, 2, 30])
    (
      adjustAt (* 10) 0 [1, 2, 3],
      adjustAt (* 10) 1 [1, 2, 3],
      adjustAt (* 10) 2 [1, 2, 3],
    )

test "adjustAt leaves the list as it is for an index out of range" =
  expectEqual
    ([1, 2], [1, 2], [] : List Int)
    (
      adjustAt (* 10) 2 [1, 2],
      adjustAt (* 10) (0 - 1) [1, 2],
      adjustAt (* 10) 0 [],
    )

test "adjustAt calls the function once in range and not at all out of range" =
  let calls : Ref Int = Ref 0
  let f x =
    calls := !calls + 1
    x + 1
  let inRange = adjustAt f 1 [1, 2, 3]
  let afterIn = !calls
  let outOfRange = adjustAt f 9 [1, 2, 3]
  expectEqual
    ([1, 3, 3], 1, [1, 2, 3], 1)
    (inRange, afterIn, outOfRange, !calls)

prop "adjustAt agrees with mapping over the index" (i : Int) (xs : List Int) =
  eq
    (adjustAt (+ 7) i xs)
    (mapWithIndex (j x => if j == i then x + 7 else x) xs)

test "partition asks the predicate of the elements from first to last" =
  let asked : Ref (List Int) = Ref []
  let p x =
    asked := x :: !asked
    x > 1
  let parts = partition p [1, 2, 3]
  expectEqual (([2, 3], [1]), [3, 2, 1]) (parts, !asked)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("list") ((mem "Down" true) (mem "adjustAt" false) (mem "combinations" false) (mem "drop" false) (mem "dropEnd" false) (mem "endsWith" false) (mem "findLast" false) (mem "head" false) (mem "isSorted" false) (mem "isSortedBy" false) (mem "last" false) (mem "mapWithIndex" false) (mem "maximumBy" false) (mem "maximumOn" false) (mem "minimumBy" false) (mem "minimumOn" false) (mem "partition" false) (mem "reverse" false) (mem "sort" false) (mem "sortBy" false) (mem "sortOn" false) (mem "startsWith" false) (mem "stripPrefix" false) (mem "stripSuffix" false) (mem "subsequences" false) (mem "take" false) (mem "takeEnd" false) (mem "unique" false) (mem "uniqueBy" false) (mem "uniqueOn" false) (mem "unsnoc" false) (mem "unzip" false) (mem "windows" false) (mem "zip" false) (mem "zipExact" false) (mem "zipLongest" false) (mem "zipWithExact" false))))
(DUse false (UseGroup ("test") ((mem "Expectation" false) (mem "expectAll" false) (mem "expectAtMost" false) (mem "expectEach" false) (mem "expectEqual" false) (mem "expectFalse" false) (mem "expectTrue" false) (mem "fail" false))))
(DTest false "Down reverses every comparison operator" (EApp (EVar "expectTrue") (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EApp (EVar "Down") (ELit (LInt 1))) (EApp (EVar "Down") (ELit (LInt 2)))) (EBinOp ">=" (EApp (EVar "Down") (ELit (LInt 1))) (EApp (EVar "Down") (ELit (LInt 2))))) (EBinOp "<" (EApp (EVar "Down") (ELit (LInt 2))) (EApp (EVar "Down") (ELit (LInt 1))))) (EBinOp "<=" (EApp (EVar "Down") (ELit (LInt 2))) (EApp (EVar "Down") (ELit (LInt 1)))))))
(DTest false "Down of equal values is neither less nor greater" (EApp (EVar "expectFalse") (EBinOp "||" (EBinOp "<" (EApp (EVar "Down") (ELit (LInt 3))) (EApp (EVar "Down") (ELit (LInt 3)))) (EBinOp ">" (EApp (EVar "Down") (ELit (LInt 3))) (EApp (EVar "Down") (ELit (LInt 3)))))))
(DTest false "Down compares as the reverse of the wrapped compare" (EApp (EApp (EVar "expectEqual") (EVar "Gt")) (EApp (EApp (EVar "compare") (EApp (EVar "Down") (ELit (LInt 1)))) (EApp (EVar "Down") (ELit (LInt 2))))))
(DTest false "Down renders with its constructor" (EApp (EApp (EVar "expectEqual") (ELit (LString "Down 3"))) (EApp (EVar "debug") (EApp (EVar "Down") (ELit (LInt 3))))))
(DTest false "sortOn Down sorts descending" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 3)) (ELit (LInt 2)) (ELit (LInt 1)))) (EApp (EApp (EVar "sortOn") (ELam ((PVar "x")) (EApp (EVar "Down") (EVar "x")))) (EListLit (ELit (LInt 1)) (ELit (LInt 3)) (ELit (LInt 2))))))
(DTest false "sortOn Down keeps input order among equal keys" (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LString "b")) (ELit (LInt 2))) (ETuple (ELit (LString "a")) (ELit (LInt 2))) (ETuple (ELit (LString "c")) (ELit (LInt 1))))) (EApp (EApp (EVar "sortOn") (ELam ((PVar "r")) (EApp (EVar "Down") (EApp (EVar "snd") (EVar "r"))))) (EListLit (ETuple (ELit (LString "b")) (ELit (LInt 2))) (ETuple (ELit (LString "c")) (ELit (LInt 1))) (ETuple (ELit (LString "a")) (ELit (LInt 2)))))))
(DTest false "a tuple key sorts one part descending and another ascending" (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LString "a")) (ELit (LInt 2))) (ETuple (ELit (LString "c")) (ELit (LInt 2))) (ETuple (ELit (LString "b")) (ELit (LInt 1))))) (EApp (EApp (EVar "sortOn") (ELam ((PVar "r")) (ETuple (EApp (EVar "Down") (EApp (EVar "snd") (EVar "r"))) (EApp (EVar "fst") (EVar "r"))))) (EListLit (ETuple (ELit (LString "b")) (ELit (LInt 1))) (ETuple (ELit (LString "c")) (ELit (LInt 2))) (ETuple (ELit (LString "a")) (ELit (LInt 2)))))))
(DTypeSig false "chunk" (TyCon "Int"))
(DFunDef false "chunk" () (ELit (LInt 250)))
(DTypeSig false "tabulate" (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "Int") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "tabulate" ((PVar "n") (PVar "f")) (ELetGroup ((lgb "chunksFrom" (clause ((PVar "lo")) (EIf (EBinOp ">=" (EVar "lo") (EVar "n")) (EListLit) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "fillDown") (EVar "lo")) (EApp (EApp (EVar "min") (EVar "n")) (EBinOp "+" (EVar "lo") (EVar "chunk")))) (EApp (EVar "chunksFrom") (EBinOp "+" (EVar "lo") (EVar "chunk")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))) (lgb "fillDown" (clause ((PVar "lo") (PVar "hi") (PVar "acc")) (EIf (EBinOp "<=" (EVar "hi") (EVar "lo")) (EVar "acc") (EApp (EApp (EApp (EVar "fillDown") (EVar "lo")) (EBinOp "-" (EVar "hi") (ELit (LInt 1)))) (EBinOp "::" (EApp (EVar "f") (EBinOp "-" (EVar "hi") (ELit (LInt 1)))) (EVar "acc"))))))) (EApp (EVar "chunksFrom") (ELit (LInt 0)))))
(DTypeSig false "big" (TyCon "Int"))
(DFunDef false "big" () (ELit (LInt 100000)))
(DTest false "unsnoc of 100000 elements returns the prefix and the last element" (EMatch (EApp (EVar "unsnoc") (EApp (EApp (EVar "tabulate") (EVar "big")) (ELam ((PVar "i")) (EVar "i")))) (arm (PCon "None") () (EApp (EVar "fail") (ELit (LString "unsnoc of a 100000-element list returned None")))) (arm (PCon "Some" (PTuple (PVar "front") (PVar "final"))) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EBinOp "-" (EVar "big") (ELit (LInt 1)))) (EVar "final")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 0)))) (EApp (EVar "head") (EVar "front"))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "isSortedBy") (ELam ((PVar "a") (PVar "b")) (EBinOp "==" (EVar "b") (EBinOp "+" (EVar "a") (ELit (LInt 1)))))) (EVar "front"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EBinOp "-" (EVar "big") (ELit (LInt 2))))) (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EVar "unsnoc") (EVar "front")))))))))
(DTest false "isSortedBy over 100000 ascending elements is True" (EApp (EVar "expectTrue") (EApp (EApp (EVar "isSortedBy") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "<" (EVar "$sec$a") (EVar "$sec$b")))) (EApp (EApp (EVar "tabulate") (EVar "big")) (ELam ((PVar "i")) (EVar "i"))))))
(DTest false "isSortedBy over 100000 elements with a repeat at the end is False" (EApp (EVar "expectFalse") (EApp (EApp (EVar "isSortedBy") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "<" (EVar "$sec$a") (EVar "$sec$b")))) (EApp (EApp (EVar "tabulate") (EVar "big")) (ELam ((PVar "i")) (EApp (EApp (EVar "min") (EVar "i")) (EBinOp "-" (EVar "big") (ELit (LInt 2)))))))))
(DTest false "isSorted over 100000 elements allows equal neighbours" (EApp (EVar "expectTrue") (EApp (EVar "isSorted") (EApp (EApp (EVar "tabulate") (EVar "big")) (ELam ((PVar "$sec$s")) (EBinOp "/" (EVar "$sec$s") (ELit (LInt 2))))))))
(DTest false "isSorted over 100000 elements with a drop at the end is False" (EApp (EVar "expectFalse") (EApp (EVar "isSorted") (EApp (EApp (EVar "tabulate") (EVar "big")) (ELam ((PVar "i")) (EIf (EBinOp "==" (EVar "i") (EBinOp "-" (EVar "big") (ELit (LInt 1)))) (ELit (LInt 0)) (EVar "i")))))))
(DTypeSig false "modelInsert" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyCon "Ordering"))) (TyFun (TyVar "a") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "modelInsert" ((PVar "cmp") (PVar "x") (PVar "ys0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit (EVar "x"))) (clause ((PCons (PVar "y") (PVar "ys"))) (EMatch (EApp (EApp (EVar "cmp") (EVar "y")) (EVar "x")) (arm (PCon "Gt") () (EBinOp "::" (EVar "x") (EBinOp "::" (EVar "y") (EVar "ys")))) (arm PWild () (EBinOp "::" (EVar "y") (EApp (EVar "go") (EVar "ys")))))))) (EApp (EVar "go") (EVar "ys0"))))
(DTypeSig false "modelSort" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyCon "Ordering"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "modelSort" ((PVar "cmp") (PVar "xs")) (EApp (EApp (EApp (EVar "modelFrom") (EVar "cmp")) (EListLit)) (EVar "xs")))
(DTypeSig false "modelFrom" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyCon "Ordering"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "modelFrom" (PWild (PVar "acc") (PList)) (EVar "acc"))
(DFunDef false "modelFrom" ((PVar "cmp") (PVar "acc") (PCons (PVar "x") (PVar "rest"))) (EApp (EApp (EApp (EVar "modelFrom") (EVar "cmp")) (EApp (EApp (EApp (EVar "modelInsert") (EVar "cmp")) (EVar "x")) (EVar "acc"))) (EVar "rest")))
(DTypeSig false "randomInts" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "randomInts" ((PVar "n") (PVar "seed") (PVar "range")) (ELetGroup ((lgb "go" (clause ((PVar "k") (PVar "s") (PVar "acc")) (EIf (EBinOp "<=" (EVar "k") (ELit (LInt 0))) (EVar "acc") (EApp (EApp (EApp (EVar "go") (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EBinOp "%" (EBinOp "+" (EBinOp "*" (EVar "s") (ELit (LInt 1103515245))) (ELit (LInt 12345))) (ELit (LInt 2147483648)))) (EBinOp "::" (EBinOp "%" (EBinOp "/" (EVar "s") (ELit (LInt 65536))) (EVar "range")) (EVar "acc"))))))) (EApp (EApp (EApp (EVar "go") (EVar "n")) (EVar "seed")) (EListLit))))
(DTypeSig false "sortLengths" (TyApp (TyCon "List") (TyCon "Int")))
(DFunDef false "sortLengths" () (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 7)) (ELit (LInt 8)) (ELit (LInt 9)) (ELit (LInt 11)) (ELit (LInt 12)) (ELit (LInt 13)) (ELit (LInt 15)) (ELit (LInt 16)) (ELit (LInt 17)) (ELit (LInt 24)) (ELit (LInt 25)) (ELit (LInt 31)) (ELit (LInt 32)) (ELit (LInt 33)) (ELit (LInt 1000))))
(DTypeSig false "byKey" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyCon "Ordering"))))
(DFunDef false "byKey" ((PTuple (PVar "k1") PWild) (PTuple (PVar "k2") PWild)) (EApp (EApp (EVar "compare") (EVar "k1")) (EVar "k2")))
(DTypeSig false "tagged" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "tagged" ((PVar "keys")) (EApp (EApp (EVar "zip") (EVar "keys")) (ERangeList (ELit (LInt 0)) (EApp (EVar "length") (EVar "keys")) false)))
(DTypeSig false "stableByKey" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyCon "Bool")))
(DFunDef false "stableByKey" () (EApp (EVar "isSortedBy") (ELam ((PTuple (PVar "k1") (PVar "i")) (PTuple (PVar "k2") (PVar "j"))) (EBinOp "||" (EBinOp "<" (EVar "k1") (EVar "k2")) (EBinOp "&&" (EBinOp "==" (EVar "k1") (EVar "k2")) (EBinOp "<" (EVar "i") (EVar "j")))))))
(DTest false "sortBy on keys with many ties keeps input order, at every length" (EApp (EVar "expectEach") (EApp (EApp (EVar "map") (ELam ((PVar "n")) (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "length ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ""))) (EApp (EVar "expectTrue") (EApp (EVar "stableByKey") (EApp (EApp (EVar "sortBy") (EVar "byKey")) (EApp (EVar "tagged") (EApp (EApp (EApp (EVar "randomInts") (EVar "n")) (EBinOp "+" (EVar "n") (ELit (LInt 7)))) (ELit (LInt 5)))))))))) (EVar "sortLengths"))))
(DTest false "sortBy on keys with many ties agrees with the model, at every length" (EApp (EVar "expectEach") (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EBlock (DoLet false false (PVar "keyed") (EApp (EVar "tagged") (EApp (EApp (EApp (EVar "randomInts") (EVar "n")) (EBinOp "+" (EVar "n") (ELit (LInt 3)))) (ELit (LInt 4))))) (DoExpr (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "length ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ""))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "modelSort") (EVar "byKey")) (EVar "keyed"))) (EApp (EApp (EVar "sortBy") (EVar "byKey")) (EVar "keyed")))))))) (EVar "sortLengths"))))
(DProp false "sortBy by key alone is stable on Int lists with many ties" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EVar "stableByKey") (EApp (EApp (EVar "sortBy") (EVar "byKey")) (EApp (EVar "tagged") (EApp (EApp (EVar "map") (ELam ((PVar "x")) (EBinOp "%" (EVar "x") (ELit (LInt 3))))) (EVar "xs"))))))
(DProp false "sortBy agrees with the model under compare" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EApp (EVar "sortBy") (EVar "compare")) (EVar "xs")) (EApp (EApp (EVar "modelSort") (EVar "compare")) (EVar "xs"))))
(DProp false "sortBy agrees with the model under a reversed comparator" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EApp (EVar "sortBy") (ELam ((PVar "a") (PVar "b")) (EApp (EApp (EVar "compare") (EVar "b")) (EVar "a")))) (EVar "xs")) (EApp (EApp (EVar "modelSort") (ELam ((PVar "a") (PVar "b")) (EApp (EApp (EVar "compare") (EVar "b")) (EVar "a")))) (EVar "xs"))))
(DTest false "sortBy agrees with the model on random lists under compare and a reversed comparator" (EApp (EVar "expectEach") (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EBlock (DoLet false false (PVar "xs") (EApp (EApp (EApp (EVar "randomInts") (EVar "n")) (EBinOp "+" (EVar "n") (ELit (LInt 11)))) (ELit (LInt 100)))) (DoExpr (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "length ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ""))) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "modelSort") (EVar "compare")) (EVar "xs"))) (EApp (EApp (EVar "sortBy") (EVar "compare")) (EVar "xs"))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "modelSort") (ELam ((PVar "a") (PVar "b")) (EApp (EApp (EVar "compare") (EVar "b")) (EVar "a")))) (EVar "xs"))) (EApp (EApp (EVar "sortBy") (ELam ((PVar "a") (PVar "b")) (EApp (EApp (EVar "compare") (EVar "b")) (EVar "a")))) (EVar "xs")))))))))) (EVar "sortLengths"))))
(DTest false "an already sorted list is unchanged" (EApp (EApp (EVar "expectEqual") (ERangeList (ELit (LInt 0)) (ELit (LInt 100)) false)) (EApp (EApp (EVar "sortBy") (EVar "compare")) (ERangeList (ELit (LInt 0)) (ELit (LInt 100)) false))))
(DTest false "a strictly descending list is reversed" (EApp (EApp (EVar "expectEqual") (ERangeList (ELit (LInt 0)) (ELit (LInt 100)) false)) (EApp (EApp (EVar "sortBy") (EVar "compare")) (EApp (EVar "reverse") (ERangeList (ELit (LInt 0)) (ELit (LInt 100)) false)))))
(DTest false "a list of equal elements keeps every tagged element in place" (EBlock (DoLet false false (PVar "keyed") (EApp (EVar "tagged") (EApp (EApp (EVar "map") (ELam (PWild) (ELit (LInt 5)))) (ERangeList (ELit (LInt 0)) (ELit (LInt 50)) false)))) (DoExpr (EApp (EApp (EVar "expectEqual") (EVar "keyed")) (EApp (EApp (EVar "sortBy") (EVar "byKey")) (EVar "keyed"))))))
(DTest false "a descending run with ties keeps equal elements in input order" (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 4))) (ETuple (ELit (LInt 2)) (ELit (LInt 2))) (ETuple (ELit (LInt 2)) (ELit (LInt 3))) (ETuple (ELit (LInt 3)) (ELit (LInt 0))) (ETuple (ELit (LInt 3)) (ELit (LInt 1))))) (EApp (EApp (EVar "sortBy") (EVar "byKey")) (EListLit (ETuple (ELit (LInt 3)) (ELit (LInt 0))) (ETuple (ELit (LInt 3)) (ELit (LInt 1))) (ETuple (ELit (LInt 2)) (ELit (LInt 2))) (ETuple (ELit (LInt 2)) (ELit (LInt 3))) (ETuple (ELit (LInt 1)) (ELit (LInt 4)))))))
(DTest false "a descending run with ties longer than the run-extension limit stays stable" (EBlock (DoLet false false (PVar "keyed") (EApp (EVar "tagged") (EApp (EApp (EVar "flatMap") (ELam ((PVar "k")) (EListLit (EVar "k") (EVar "k")))) (EApp (EVar "reverse") (ERangeList (ELit (LInt 0)) (ELit (LInt 40)) false))))) (DoExpr (EApp (EVar "expectTrue") (EApp (EVar "stableByKey") (EApp (EApp (EVar "sortBy") (EVar "byKey")) (EVar "keyed")))))))
(DTest false "a sawtooth sorts like the model" (EBlock (DoLet false false (PVar "xs") (EApp (EApp (EVar "map") (ELam ((PVar "i")) (EBinOp "%" (EVar "i") (ELit (LInt 10))))) (ERangeList (ELit (LInt 0)) (ELit (LInt 200)) false))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "modelSort") (EVar "compare")) (EVar "xs"))) (EApp (EApp (EVar "sortBy") (EVar "compare")) (EVar "xs"))))))
(DTest false "a descending sawtooth sorts like the model" (EBlock (DoLet false false (PVar "xs") (EApp (EApp (EVar "map") (ELam ((PVar "i")) (EBinOp "-" (ELit (LInt 9)) (EBinOp "%" (EVar "i") (ELit (LInt 10)))))) (ERangeList (ELit (LInt 0)) (ELit (LInt 200)) false))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "modelSort") (EVar "compare")) (EVar "xs"))) (EApp (EApp (EVar "sortBy") (EVar "compare")) (EVar "xs"))))))
(DTest false "two sorted halves merge into one sorted list" (EBlock (DoLet false false (PVar "xs") (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "*" (ELit (LInt 2)) (EVar "$sec$s")))) (ERangeList (ELit (LInt 0)) (ELit (LInt 500)) false)) (EApp (EApp (EVar "map") (ELam ((PVar "i")) (EBinOp "+" (EBinOp "*" (ELit (LInt 2)) (EVar "i")) (ELit (LInt 1))))) (ERangeList (ELit (LInt 0)) (ELit (LInt 500)) false)))) (DoExpr (EApp (EApp (EVar "expectEqual") (ERangeList (ELit (LInt 0)) (ELit (LInt 1000)) false)) (EApp (EApp (EVar "sortBy") (EVar "compare")) (EVar "xs"))))))
(DTest false "two sorted halves with the larger half first sort like the model" (EBlock (DoLet false false (PVar "xs") (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "+" (ELit (LInt 1000)) (EVar "$sec$s")))) (ERangeList (ELit (LInt 0)) (ELit (LInt 500)) false)) (ERangeList (ELit (LInt 0)) (ELit (LInt 500)) false))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "modelSort") (EVar "compare")) (EVar "xs"))) (EApp (EApp (EVar "sortBy") (EVar "compare")) (EVar "xs"))))))
(DTest false "a sorted list with one element out of place at the front" (EApp (EApp (EVar "expectEqual") (ERangeList (ELit (LInt 0)) (ELit (LInt 1000)) true)) (EApp (EApp (EVar "sortBy") (EVar "compare")) (EBinOp "::" (ELit (LInt 1000)) (ERangeList (ELit (LInt 0)) (ELit (LInt 1000)) false)))))
(DTest false "a sorted list with one element out of place at the back" (EApp (EApp (EVar "expectEqual") (EBinOp "::" (EUnOp "-" (ELit (LInt 1))) (ERangeList (ELit (LInt 0)) (ELit (LInt 1000)) false))) (EApp (EApp (EVar "sortBy") (EVar "compare")) (EBinOp "++" (ERangeList (ELit (LInt 0)) (ELit (LInt 1000)) false) (EListLit (EUnOp "-" (ELit (LInt 1))))))))
(DTest false "a sorted list with one tied element out of place keeps the tie in input order" (EBlock (DoLet false false (PVar "keyed") (EBinOp "::" (ETuple (ELit (LInt 5)) (ELit (LInt 100))) (EApp (EApp (EVar "map") (ELam ((PVar "i")) (ETuple (EVar "i") (EVar "i")))) (ERangeList (ELit (LInt 0)) (ELit (LInt 20)) false)))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "modelSort") (EVar "byKey")) (EVar "keyed"))) (EApp (EApp (EVar "sortBy") (EVar "byKey")) (EVar "keyed"))))))
(DTypeSig false "countedSort" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyTuple (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Int"))))
(DFunDef false "countedSort" ((PVar "xs")) (EBlock (DoLet false false (PVar "calls") (EAnnot (EApp (EVar "Ref") (ELit (LInt 0))) (TyApp (TyCon "Ref") (TyCon "Int")))) (DoLet false true (PVar "cmp") (ELam ((PVar "a")) (ELam ((PVar "b")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "compare") (EVar "a")) (EVar "b"))))))) (DoLet false false (PVar "sorted") (EApp (EApp (EVar "sortBy") (EVar "cmp")) (EVar "xs"))) (DoExpr (ETuple (EVar "sorted") (EUnOp "!" (EVar "calls"))))))
(DTest false "a sorted list of 1000 takes 999 comparisons" (EApp (EApp (EVar "expectEqual") (ELit (LInt 999))) (EApp (EVar "snd") (EApp (EVar "countedSort") (ERangeList (ELit (LInt 0)) (ELit (LInt 1000)) false)))))
(DTest false "a list of 1000 equal elements takes 999 comparisons" (EApp (EApp (EVar "expectEqual") (ELit (LInt 999))) (EApp (EVar "snd") (EApp (EVar "countedSort") (EApp (EApp (EVar "map") (ELam (PWild) (ELit (LInt 3)))) (ERangeList (ELit (LInt 0)) (ELit (LInt 1000)) false))))))
(DTest false "a strictly descending list of 1000 takes 999 comparisons" (EApp (EApp (EVar "expectEqual") (ELit (LInt 999))) (EApp (EVar "snd") (EApp (EVar "countedSort") (EApp (EVar "reverse") (ERangeList (ELit (LInt 0)) (ELit (LInt 1000)) false))))))
(DTest false "1000 random elements take at most 11000 comparisons" (EApp (EApp (EVar "expectAtMost") (ELit (LInt 11000))) (EApp (EVar "snd") (EApp (EVar "countedSort") (EApp (EApp (EApp (EVar "randomInts") (ELit (LInt 1000))) (ELit (LInt 99))) (ELit (LInt 100000)))))))
(DTest false "the comparator sees the earlier element first on a sorted list" (EBlock (DoLet false false (PVar "bad") (EAnnot (EApp (EVar "Ref") (ELit (LInt 0))) (TyApp (TyCon "Ref") (TyCon "Int")))) (DoLet false true (PVar "cmp") (ELam ((PVar "a")) (ELam ((PVar "b")) (EBlock (DoExpr (EIf (EBinOp ">" (EVar "a") (EVar "b")) (EApp (EApp (EVar "$setRef") (EVar "bad")) (EBinOp "+" (EUnOp "!" (EVar "bad")) (ELit (LInt 1)))) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "compare") (EVar "a")) (EVar "b"))))))) (DoLet false false (PVar "sorted") (EApp (EApp (EVar "sortBy") (EVar "cmp")) (ERangeList (ELit (LInt 0)) (ELit (LInt 100)) false))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EUnOp "!" (EVar "bad"))) (EApp (EApp (EVar "expectEqual") (ERangeList (ELit (LInt 0)) (ELit (LInt 100)) false)) (EVar "sorted")))))))
(DTypeSig false "expectPermutation" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Expectation"))))
(DFunDef false "expectPermutation" ((PVar "xs") (PVar "ys")) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "modelSort") (EVar "compare")) (EVar "xs"))) (EApp (EApp (EVar "modelSort") (EVar "compare")) (EVar "ys"))))
(DTest false "a comparator that always answers Gt returns a permutation of the input" (EApp (EVar "expectEach") (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EBlock (DoLet false false (PVar "xs") (EApp (EApp (EApp (EVar "randomInts") (EVar "n")) (EBinOp "+" (EVar "n") (ELit (LInt 5)))) (ELit (LInt 50)))) (DoExpr (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "length ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ""))) (EApp (EApp (EVar "expectPermutation") (EVar "xs")) (EApp (EApp (EVar "sortBy") (ELam (PWild PWild) (EVar "Gt"))) (EVar "xs")))))))) (EVar "sortLengths"))))
(DTest false "a comparator that always answers Lt returns a permutation of the input" (EApp (EVar "expectEach") (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EBlock (DoLet false false (PVar "xs") (EApp (EApp (EApp (EVar "randomInts") (EVar "n")) (EBinOp "+" (EVar "n") (ELit (LInt 5)))) (ELit (LInt 50)))) (DoExpr (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "length ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ""))) (EApp (EApp (EVar "expectPermutation") (EVar "xs")) (EApp (EApp (EVar "sortBy") (ELam (PWild PWild) (EVar "Lt"))) (EVar "xs")))))))) (EVar "sortLengths"))))
(DTest false "a comparator that alternates Lt and Gt returns a permutation of the input" (EApp (EVar "expectEach") (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EBlock (DoLet false false (PVar "xs") (EApp (EApp (EApp (EVar "randomInts") (EVar "n")) (EBinOp "+" (EVar "n") (ELit (LInt 5)))) (ELit (LInt 50)))) (DoLet false false (PVar "flips") (EAnnot (EApp (EVar "Ref") (ELit (LInt 0))) (TyApp (TyCon "Ref") (TyCon "Int")))) (DoLet false true (PVar "cmp") (ELam (PWild) (ELam (PWild) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "flips")) (EBinOp "+" (EUnOp "!" (EVar "flips")) (ELit (LInt 1))))) (DoExpr (EIf (EApp (EVar "isEven") (EUnOp "!" (EVar "flips"))) (EVar "Lt") (EVar "Gt"))))))) (DoExpr (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "length ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ""))) (EApp (EApp (EVar "expectPermutation") (EVar "xs")) (EApp (EApp (EVar "sortBy") (EVar "cmp")) (EVar "xs")))))))) (EVar "sortLengths"))))
(DTest false "20000 random Ints sort into order and keep their count" (EBlock (DoLet false false (PVar "sorted") (EApp (EApp (EVar "sortBy") (EVar "compare")) (EApp (EApp (EApp (EVar "randomInts") (ELit (LInt 20000))) (ELit (LInt 1))) (ELit (LInt 1000000))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 20000))) (EApp (EVar "length") (EVar "sorted"))) (EApp (EVar "expectTrue") (EApp (EVar "isSorted") (EVar "sorted"))))))))
(DProp false "unique agrees with uniqueBy under == on lists with many ties" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "tied") (EApp (EApp (EVar "map") (ELam ((PVar "x")) (EBinOp "%" (EVar "x") (ELit (LInt 5))))) (EVar "xs"))) (DoExpr (EBinOp "==" (EApp (EVar "unique") (EVar "tied")) (EApp (EApp (EVar "uniqueBy") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "==" (EVar "$sec$a") (EVar "$sec$b")))) (EVar "tied"))))))
(DProp false "unique agrees with uniqueBy under == on arbitrary Int lists" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "unique") (EVar "xs")) (EApp (EApp (EVar "uniqueBy") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "==" (EVar "$sec$a") (EVar "$sec$b")))) (EVar "xs"))))
(DProp false "uniqueOn keeps the first element of each key, in its place" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EApp (EVar "uniqueOn") (ELam ((PVar "x")) (EBinOp "%" (EVar "x") (ELit (LInt 3))))) (EVar "xs")) (EApp (EApp (EVar "uniqueBy") (ELam ((PVar "a") (PVar "b")) (EBinOp "==" (EBinOp "%" (EVar "a") (ELit (LInt 3))) (EBinOp "%" (EVar "b") (ELit (LInt 3)))))) (EVar "xs"))))
(DTest false "unique of a list without duplicates is that list" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 3)) (ELit (LInt 1)) (ELit (LInt 2)))) (EApp (EVar "unique") (EListLit (ELit (LInt 3)) (ELit (LInt 1)) (ELit (LInt 2))))))
(DTest false "uniqueOn computes its key once per element" (EBlock (DoLet false false (PVar "calls") (EAnnot (EApp (EVar "Ref") (ELit (LInt 0))) (TyApp (TyCon "Ref") (TyCon "Int")))) (DoLet false true (PVar "key") (ELam ((PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1))))) (DoExpr (EBinOp "%" (EVar "x") (ELit (LInt 2))))))) (DoLet false false (PVar "kept") (EApp (EApp (EVar "uniqueOn") (EVar "key")) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (EVar "kept")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 4))) (EUnOp "!" (EVar "calls"))))))))
(DProp false "zipExact of equal lengths undoes unzip" ((pp "pairs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Bool"))))) (EBlock (DoLet false false (PTuple (PVar "xs") (PVar "ys")) (EApp (EVar "unzip") (EVar "pairs"))) (DoExpr (EBinOp "==" (EApp (EApp (EVar "zipExact") (EVar "xs")) (EVar "ys")) (EApp (EVar "Some") (EVar "pairs"))))))
(DProp false "zipExact refuses lists of different lengths" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "y" (TyCon "Int"))) (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "zipExact") (EVar "xs")) (EBinOp "::" (EVar "y") (EVar "xs"))) (EVar "None")) (EBinOp "==" (EApp (EApp (EVar "zipExact") (EBinOp "::" (EVar "y") (EVar "xs"))) (EVar "xs")) (EVar "None"))))
(DTest false "zipWithExact calls nothing when the lengths differ" (EBlock (DoLet false false (PVar "calls") (EAnnot (EApp (EVar "Ref") (ELit (LInt 0))) (TyApp (TyCon "Ref") (TyCon "Int")))) (DoLet false true (PVar "add") (ELam ((PVar "a")) (ELam ((PVar "b")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1))))) (DoExpr (EBinOp "+" (EVar "a") (EVar "b"))))))) (DoLet false false (PVar "refused") (EApp (EApp (EApp (EVar "zipWithExact") (EVar "add")) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EListLit (ELit (LInt 10)) (ELit (LInt 20))))) (DoLet false false (PVar "combined") (EApp (EApp (EApp (EVar "zipWithExact") (EVar "add")) (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (EListLit (ELit (LInt 10)) (ELit (LInt 20))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EVar "refused")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EListLit (ELit (LInt 11)) (ELit (LInt 22))))) (EVar "combined")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 2))) (EUnOp "!" (EVar "calls"))))))))
(DTest false "windows of every size over a four-element list" (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (EListLit (ELit (LInt 1))) (EListLit (ELit (LInt 2))) (EListLit (ELit (LInt 3))) (EListLit (ELit (LInt 4)))) (EListLit (EListLit (ELit (LInt 1)) (ELit (LInt 2))) (EListLit (ELit (LInt 2)) (ELit (LInt 3))) (EListLit (ELit (LInt 3)) (ELit (LInt 4)))) (EListLit (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))) (EAnnot (EListLit) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int")))))) (ETuple (EApp (EApp (EVar "windows") (ELit (LInt 1))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))) (EApp (EApp (EVar "windows") (ELit (LInt 2))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))) (EApp (EApp (EVar "windows") (ELit (LInt 4))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))) (EApp (EApp (EVar "windows") (ELit (LInt 5))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))))))
(DTest false "windows with n of zero or below is empty" (EApp (EApp (EVar "expectEqual") (ETuple (EAnnot (EListLit) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int")))) (EAnnot (EListLit) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int")))))) (ETuple (EApp (EApp (EVar "windows") (ELit (LInt 0))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EApp (EVar "windows") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 3)))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))))))
(DTest false "windows of an empty list is empty" (EApp (EApp (EVar "expectEqual") (EAnnot (EListLit) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int"))))) (EApp (EApp (EVar "windows") (ELit (LInt 1))) (EListLit))))
(DProp false "windows has length - n + 1 runs, each of n neighbours" ((pp "n" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "k") (EBinOp "+" (EBinOp "%" (EApp (EVar "abs") (EVar "n")) (ELit (LInt 6))) (ELit (LInt 1)))) (DoLet false false (PVar "ws") (EApp (EApp (EVar "windows") (EVar "k")) (EVar "xs"))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EVar "length") (EVar "ws")) (EApp (EApp (EVar "max") (ELit (LInt 0))) (EBinOp "+" (EBinOp "-" (EApp (EVar "length") (EVar "xs")) (EVar "k")) (ELit (LInt 1))))) (EApp (EApp (EVar "all") (ELam ((PVar "w")) (EBinOp "==" (EApp (EVar "length") (EVar "w")) (EVar "k")))) (EVar "ws"))))))
(DProp false "windows are the slices starting at each index" ((pp "n" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "k") (EBinOp "+" (EBinOp "%" (EApp (EVar "abs") (EVar "n")) (ELit (LInt 6))) (ELit (LInt 1)))) (DoExpr (EApp (EApp (EVar "eq") (EApp (EApp (EVar "windows") (EVar "k")) (EVar "xs"))) (EApp (EApp (EVar "map") (ELam ((PVar "i")) (EApp (EApp (EVar "take") (EVar "k")) (EApp (EApp (EVar "drop") (EVar "i")) (EVar "xs"))))) (ERangeList (ELit (LInt 0)) (EApp (EApp (EVar "max") (ELit (LInt 0))) (EBinOp "+" (EBinOp "-" (EApp (EVar "length") (EVar "xs")) (EVar "k")) (ELit (LInt 1)))) false))))))
(DTest false "zipLongest fills in for the shorter list on either side" (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ETuple (ELit (LInt 1)) (ELit (LString "a"))) (ETuple (ELit (LInt 2)) (ELit (LString "-"))) (ETuple (ELit (LInt 3)) (ELit (LString "-")))) (EListLit (ETuple (ELit (LInt 1)) (ELit (LString "a"))) (ETuple (ELit (LInt 0)) (ELit (LString "b")))))) (ETuple (EApp (EApp (EApp (EApp (EVar "zipLongest") (ELit (LInt 0))) (ELit (LString "-"))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EListLit (ELit (LString "a")))) (EApp (EApp (EApp (EApp (EVar "zipLongest") (ELit (LInt 0))) (ELit (LString "-"))) (EListLit (ELit (LInt 1)))) (EListLit (ELit (LString "a")) (ELit (LString "b")))))))
(DTest false "zipLongest of two empty lists is empty" (EApp (EApp (EVar "expectEqual") (EAnnot (EListLit) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))))) (EApp (EApp (EApp (EApp (EVar "zipLongest") (ELit (LInt 0))) (ELit (LString "-"))) (EListLit)) (EListLit))))
(DTest false "zipLongest with one empty list fills every pair" (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ETuple (ELit (LInt 0)) (ELit (LString "a"))) (ETuple (ELit (LInt 0)) (ELit (LString "b")))) (EListLit (ETuple (ELit (LInt 1)) (ELit (LString "-"))) (ETuple (ELit (LInt 2)) (ELit (LString "-")))))) (ETuple (EApp (EApp (EApp (EApp (EVar "zipLongest") (ELit (LInt 0))) (ELit (LString "-"))) (EListLit)) (EListLit (ELit (LString "a")) (ELit (LString "b")))) (EApp (EApp (EApp (EApp (EVar "zipLongest") (ELit (LInt 0))) (ELit (LString "-"))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (EListLit)))))
(DProp false "zipLongest is as long as the longer list and agrees with zip on the shared part" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "both") (EApp (EApp (EApp (EApp (EVar "zipLongest") (ELit (LInt 0))) (ELit (LInt 0))) (EVar "xs")) (EVar "ys"))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EVar "length") (EVar "both")) (EApp (EApp (EVar "max") (EApp (EVar "length") (EVar "xs"))) (EApp (EVar "length") (EVar "ys")))) (EApp (EApp (EVar "eq") (EApp (EApp (EVar "take") (EApp (EApp (EVar "min") (EApp (EVar "length") (EVar "xs"))) (EApp (EVar "length") (EVar "ys")))) (EVar "both"))) (EApp (EApp (EVar "zip") (EVar "xs")) (EVar "ys")))))))
(DTest false "maximumOn and minimumOn pick by key" (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LString "ccc"))) (EApp (EVar "Some") (ELit (LString "a"))))) (ETuple (EApp (EApp (EVar "maximumOn") (ELam ((PVar "w")) (EApp (EVar "stringLength") (EVar "w")))) (EListLit (ELit (LString "a")) (ELit (LString "ccc")) (ELit (LString "bb")))) (EApp (EApp (EVar "minimumOn") (ELam ((PVar "w")) (EApp (EVar "stringLength") (EVar "w")))) (EListLit (ELit (LString "bb")) (ELit (LString "a")) (ELit (LString "ccc")))))))
(DTest false "maximumOn and minimumOn of an empty list are None" (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EVar "None"))) (ETuple (EApp (EApp (EVar "maximumOn") (ELam ((PVar "x")) (EVar "x"))) (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EApp (EVar "minimumOn") (ELam ((PVar "x")) (EVar "x"))) (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))))))
(DTest false "maximumOn and minimumOn of one element return it" (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 7))) (EApp (EVar "Some") (ELit (LInt 7))))) (ETuple (EApp (EApp (EVar "maximumOn") (ELam ((PVar "x")) (EVar "x"))) (EListLit (ELit (LInt 7)))) (EApp (EApp (EVar "minimumOn") (ELam ((PVar "x")) (EVar "x"))) (EListLit (ELit (LInt 7)))))))
(DTest false "a tie goes to the first element, as in maximumBy and minimumBy" (EBlock (DoLet false false (PVar "pairs") (EListLit (ETuple (ELit (LInt 1)) (ELit (LString "x"))) (ETuple (ELit (LInt 1)) (ELit (LString "y"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EApp (EVar "maximumBy") (EVar "byFst")) (EVar "pairs")) (EApp (EApp (EVar "minimumBy") (EVar "byFst")) (EVar "pairs")))) (ETuple (EApp (EApp (EVar "maximumOn") (EVar "fst")) (EVar "pairs")) (EApp (EApp (EVar "minimumOn") (EVar "fst")) (EVar "pairs")))))))
(DTypeSig false "byFst" (TyFun (TyTuple (TyCon "Int") (TyCon "String")) (TyFun (TyTuple (TyCon "Int") (TyCon "String")) (TyCon "Ordering"))))
(DFunDef false "byFst" ((PTuple (PVar "a") PWild) (PTuple (PVar "b") PWild)) (EApp (EApp (EVar "compare") (EVar "a")) (EVar "b")))
(DTest false "maximumOn keeps the first of several tied maxima in a longer list" (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ETuple (ELit (LInt 3)) (ELit (LInt 0)))) (EApp (EVar "Some") (ETuple (ELit (LInt 1)) (ELit (LInt 1)))))) (ETuple (EApp (EApp (EVar "maximumOn") (EVar "fst")) (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 9))) (ETuple (ELit (LInt 3)) (ELit (LInt 0))) (ETuple (ELit (LInt 2)) (ELit (LInt 5))) (ETuple (ELit (LInt 3)) (ELit (LInt 1))))) (EApp (EApp (EVar "minimumOn") (EVar "fst")) (EListLit (ETuple (ELit (LInt 2)) (ELit (LInt 0))) (ETuple (ELit (LInt 1)) (ELit (LInt 1))) (ETuple (ELit (LInt 3)) (ELit (LInt 2))) (ETuple (ELit (LInt 1)) (ELit (LInt 3))))))))
(DTest false "maximumOn computes the key once per element, in order" (EBlock (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false true (PVar "key") (ELam ((PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "seen"))))) (DoExpr (EBinOp "%" (EVar "x") (ELit (LInt 5))))))) (DoLet false false (PVar "result") (EApp (EApp (EVar "maximumOn") (EVar "key")) (EListLit (ELit (LInt 3)) (ELit (LInt 9)) (ELit (LInt 4)) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 9))) (EListLit (ELit (LInt 3)) (ELit (LInt 9)) (ELit (LInt 4)) (ELit (LInt 1))))) (ETuple (EVar "result") (EApp (EVar "reverse") (EUnOp "!" (EVar "seen"))))))))
(DTest false "minimumOn computes the key once per element, in order" (EBlock (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false true (PVar "key") (ELam ((PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "seen"))))) (DoExpr (EBinOp "%" (EVar "x") (ELit (LInt 5))))))) (DoLet false false (PVar "result") (EApp (EApp (EVar "minimumOn") (EVar "key")) (EListLit (ELit (LInt 3)) (ELit (LInt 9)) (ELit (LInt 4)) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 1))) (EListLit (ELit (LInt 3)) (ELit (LInt 9)) (ELit (LInt 4)) (ELit (LInt 1))))) (ETuple (EVar "result") (EApp (EVar "reverse") (EUnOp "!" (EVar "seen"))))))))
(DProp false "maximumOn returns the first element holding the largest key" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "key") (ELam ((PVar "x")) (EBinOp "%" (EVar "x") (ELit (LInt 7))))) (DoExpr (EMatch (EApp (EVar "maximum") (EApp (EApp (EVar "map") (EVar "key")) (EVar "xs"))) (arm (PCon "None") () (EApp (EVar "isNone") (EApp (EApp (EVar "maximumOn") (EVar "key")) (EVar "xs")))) (arm (PCon "Some" (PVar "m")) () (EApp (EApp (EVar "eq") (EApp (EApp (EVar "maximumOn") (EVar "key")) (EVar "xs"))) (EApp (EApp (EVar "find") (ELam ((PVar "x")) (EBinOp "==" (EApp (EVar "key") (EVar "x")) (EVar "m")))) (EVar "xs"))))))))
(DProp false "minimumOn returns the first element holding the smallest key" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "key") (ELam ((PVar "x")) (EBinOp "%" (EVar "x") (ELit (LInt 7))))) (DoExpr (EMatch (EApp (EVar "minimum") (EApp (EApp (EVar "map") (EVar "key")) (EVar "xs"))) (arm (PCon "None") () (EApp (EVar "isNone") (EApp (EApp (EVar "minimumOn") (EVar "key")) (EVar "xs")))) (arm (PCon "Some" (PVar "m")) () (EApp (EApp (EVar "eq") (EApp (EApp (EVar "minimumOn") (EVar "key")) (EVar "xs"))) (EApp (EApp (EVar "find") (ELam ((PVar "x")) (EBinOp "==" (EApp (EVar "key") (EVar "x")) (EVar "m")))) (EVar "xs"))))))))
(DTest false "takeEnd and dropEnd split off the last n elements" (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ELit (LInt 3)) (ELit (LInt 4))) (EListLit (ELit (LInt 1)) (ELit (LInt 2))))) (ETuple (EApp (EApp (EVar "takeEnd") (ELit (LInt 2))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))) (EApp (EApp (EVar "dropEnd") (ELit (LInt 2))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))))))
(DTest false "takeEnd and dropEnd clamp when n is at least the length" (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ELit (LInt 1)) (ELit (LInt 2))) (EListLit) (EListLit (ELit (LInt 1)) (ELit (LInt 2))) (EListLit))) (ETuple (EApp (EApp (EVar "takeEnd") (ELit (LInt 2))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (EApp (EApp (EVar "dropEnd") (ELit (LInt 2))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (EApp (EApp (EVar "takeEnd") (ELit (LInt 9))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (EApp (EApp (EVar "dropEnd") (ELit (LInt 9))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)))))))
(DTest false "takeEnd and dropEnd with n of zero or below" (EApp (EApp (EVar "expectEqual") (ETuple (EListLit) (EListLit (ELit (LInt 1)) (ELit (LInt 2))) (EListLit) (EListLit (ELit (LInt 1)) (ELit (LInt 2))))) (ETuple (EApp (EApp (EVar "takeEnd") (ELit (LInt 0))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (EApp (EApp (EVar "dropEnd") (ELit (LInt 0))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (EApp (EApp (EVar "takeEnd") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 5)))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (EApp (EApp (EVar "dropEnd") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 5)))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)))))))
(DTest false "takeEnd and dropEnd clamp at the extremes of Int" (EApp (EApp (EVar "expectEqual") (ETuple (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int"))) (EListLit (ELit (LInt 1)) (ELit (LInt 2))) (EListLit (ELit (LInt 1)) (ELit (LInt 2))) (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int"))))) (ETuple (EApp (EApp (EVar "takeEnd") (EVar "minBound")) (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (EApp (EApp (EVar "dropEnd") (EVar "minBound")) (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (EApp (EApp (EVar "takeEnd") (EVar "maxBound")) (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (EApp (EApp (EVar "dropEnd") (EVar "maxBound")) (EListLit (ELit (LInt 1)) (ELit (LInt 2)))))))
(DTest false "takeEnd and dropEnd of an empty list are empty" (EApp (EApp (EVar "expectEqual") (ETuple (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int"))) (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int"))))) (ETuple (EApp (EApp (EVar "takeEnd") (ELit (LInt 3))) (EListLit)) (EApp (EApp (EVar "dropEnd") (ELit (LInt 3))) (EListLit)))))
(DProp false "dropEnd n ++ takeEnd n recovers the list" ((pp "n" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EApp (EVar "eq") (EBinOp "++" (EApp (EApp (EVar "dropEnd") (EVar "n")) (EVar "xs")) (EApp (EApp (EVar "takeEnd") (EVar "n")) (EVar "xs")))) (EVar "xs")))
(DProp false "takeEnd n has min n length elements and is a suffix" ((pp "n" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "t") (EApp (EApp (EVar "takeEnd") (EVar "n")) (EVar "xs"))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EVar "length") (EVar "t")) (EApp (EApp (EVar "max") (ELit (LInt 0))) (EApp (EApp (EVar "min") (EVar "n")) (EApp (EVar "length") (EVar "xs"))))) (EApp (EApp (EVar "eq") (EApp (EVar "reverse") (EApp (EApp (EVar "take") (EApp (EVar "length") (EVar "t"))) (EApp (EVar "reverse") (EVar "xs"))))) (EVar "t"))))))
(DTest false "findLast returns the last match" (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 2))) (EVar "None") (EApp (EVar "Some") (ELit (LInt 5))))) (ETuple (EApp (EApp (EVar "findLast") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 3))))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))) (EApp (EApp (EVar "findLast") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 9))))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))) (EApp (EApp (EVar "findLast") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 4))))) (EListLit (ELit (LInt 5)))))))
(DTest false "findLast of an empty list is None" (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "findLast") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 0))))) (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int"))))))
(DTest false "findLast tries elements from the end and stops at the first match" (EBlock (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false true (PVar "p") (ELam ((PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "seen"))))) (DoExpr (EApp (EVar "isEven") (EVar "x")))))) (DoLet false false (PVar "result") (EApp (EApp (EVar "findLast") (EVar "p")) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 4))) (EListLit (ELit (LInt 5)) (ELit (LInt 4))))) (ETuple (EVar "result") (EApp (EVar "reverse") (EUnOp "!" (EVar "seen"))))))))
(DProp false "findLast agrees with the last of the matches" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EApp (EVar "eq") (EApp (EApp (EVar "findLast") (ELam ((PVar "x")) (EBinOp "==" (EBinOp "%" (EVar "x") (ELit (LInt 3))) (ELit (LInt 0))))) (EVar "xs"))) (EApp (EVar "last") (EApp (EApp (EVar "filter") (ELam ((PVar "x")) (EBinOp "==" (EBinOp "%" (EVar "x") (ELit (LInt 3))) (ELit (LInt 0))))) (EVar "xs")))))
(DTest false "stripPrefix removes a matching prefix and refuses any other" (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (EListLit (ELit (LInt 3)))) (EVar "None") (EApp (EVar "Some") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EVar "Some") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (EVar "None"))) (ETuple (EApp (EApp (EVar "stripPrefix") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EApp (EVar "stripPrefix") (EListLit (ELit (LInt 2)))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EApp (EVar "stripPrefix") (EListLit)) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EApp (EVar "stripPrefix") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (EApp (EApp (EVar "stripPrefix") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)))))))
(DTest false "stripSuffix removes a matching suffix and refuses any other" (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (EListLit (ELit (LInt 1)))) (EVar "None") (EApp (EVar "Some") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EVar "Some") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (EVar "None"))) (ETuple (EApp (EApp (EVar "stripSuffix") (EListLit (ELit (LInt 2)) (ELit (LInt 3)))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EApp (EVar "stripSuffix") (EListLit (ELit (LInt 2)))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EApp (EVar "stripSuffix") (EListLit)) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EApp (EVar "stripSuffix") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (EApp (EApp (EVar "stripSuffix") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EListLit (ELit (LInt 2)) (ELit (LInt 3)))))))
(DTest false "stripPrefix and stripSuffix of an empty list" (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (EVar "None") (EApp (EVar "Some") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (EVar "None"))) (ETuple (EApp (EApp (EVar "stripPrefix") (EListLit)) (EListLit)) (EApp (EApp (EVar "stripPrefix") (EListLit (ELit (LInt 1)))) (EListLit)) (EApp (EApp (EVar "stripSuffix") (EListLit)) (EListLit)) (EApp (EApp (EVar "stripSuffix") (EListLit (ELit (LInt 1)))) (EListLit)))))
(DProp false "stripPrefix of the first n elements leaves the rest" ((pp "n" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EApp (EVar "eq") (EApp (EApp (EVar "stripPrefix") (EApp (EApp (EVar "take") (EVar "n")) (EVar "xs"))) (EVar "xs"))) (EApp (EVar "Some") (EApp (EApp (EVar "drop") (EVar "n")) (EVar "xs")))))
(DProp false "stripSuffix of the last n elements leaves the rest" ((pp "n" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EApp (EVar "eq") (EApp (EApp (EVar "stripSuffix") (EApp (EApp (EVar "takeEnd") (EVar "n")) (EVar "xs"))) (EVar "xs"))) (EApp (EVar "Some") (EApp (EApp (EVar "dropEnd") (EVar "n")) (EVar "xs")))))
(DProp false "stripPrefix succeeds exactly when startsWith holds" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "isSome") (EApp (EApp (EVar "stripPrefix") (EVar "xs")) (EVar "ys"))) (EApp (EApp (EVar "startsWith") (EVar "xs")) (EVar "ys"))))
(DProp false "stripSuffix succeeds exactly when endsWith holds" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "isSome") (EApp (EApp (EVar "stripSuffix") (EVar "xs")) (EVar "ys"))) (EApp (EApp (EVar "endsWith") (EVar "xs")) (EVar "ys"))))
(DTest false "combinations lists the choices in order" (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (EListLit (ELit (LInt 1)) (ELit (LInt 2))) (EListLit (ELit (LInt 1)) (ELit (LInt 3))) (EListLit (ELit (LInt 2)) (ELit (LInt 3)))) (EListLit (EListLit (ELit (LInt 1))) (EListLit (ELit (LInt 2))) (EListLit (ELit (LInt 3)))) (EListLit (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EListLit (EListLit)) (EAnnot (EListLit) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int")))))) (ETuple (EApp (EApp (EVar "combinations") (ELit (LInt 2))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EApp (EVar "combinations") (ELit (LInt 1))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EApp (EVar "combinations") (ELit (LInt 3))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EApp (EVar "combinations") (ELit (LInt 0))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EApp (EVar "combinations") (ELit (LInt 4))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))))))
(DTest false "combinations of an empty list" (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (EListLit)) (EAnnot (EListLit) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int")))))) (ETuple (EApp (EApp (EVar "combinations") (ELit (LInt 0))) (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EApp (EVar "combinations") (ELit (LInt 1))) (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))))))
(DTest false "combinations with a negative k is empty" (EApp (EApp (EVar "expectEqual") (EAnnot (EListLit) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int"))))) (EApp (EApp (EVar "combinations") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (EListLit (ELit (LInt 1)) (ELit (LInt 2))))))
(DTest false "combinations with k beyond the length returns at once on a long list" (EApp (EApp (EVar "expectEqual") (EAnnot (EListLit) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int"))))) (EApp (EApp (EVar "combinations") (ELit (LInt 50))) (EApp (EApp (EVar "take") (ELit (LInt 40))) (ERangeList (ELit (LInt 0)) (ELit (LInt 100)) false)))))
(DTypeSig false "choose" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "choose" ((PVar "n") (PVar "k")) (EIf (EBinOp "||" (EBinOp "<" (EVar "k") (ELit (LInt 0))) (EBinOp ">" (EVar "k") (EVar "n"))) (ELit (LInt 0)) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 0))) (ELit (LInt 1)) (EIf (EVar "otherwise") (EBinOp "+" (EApp (EApp (EVar "choose") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EApp (EApp (EVar "choose") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "k"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DProp false "combinations counts n choose k and each has k elements" ((pp "n" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "ys") (EApp (EApp (EVar "take") (ELit (LInt 8))) (EVar "xs"))) (DoLet false false (PVar "k") (EBinOp "%" (EApp (EVar "abs") (EVar "n")) (ELit (LInt 10)))) (DoLet false false (PVar "cs") (EApp (EApp (EVar "combinations") (EVar "k")) (EVar "ys"))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EVar "length") (EVar "cs")) (EApp (EApp (EVar "choose") (EApp (EVar "length") (EVar "ys"))) (EVar "k"))) (EApp (EApp (EVar "all") (ELam ((PVar "c")) (EBinOp "==" (EApp (EVar "length") (EVar "c")) (EVar "k")))) (EVar "cs"))))))
(DProp false "combinations are the subsequences of length k, in order" ((pp "n" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "ys") (EApp (EApp (EVar "take") (ELit (LInt 7))) (EVar "xs"))) (DoLet false false (PVar "k") (EBinOp "%" (EApp (EVar "abs") (EVar "n")) (ELit (LInt 9)))) (DoExpr (EApp (EApp (EVar "eq") (EApp (EVar "sort") (EApp (EApp (EVar "combinations") (EVar "k")) (EVar "ys")))) (EApp (EVar "sort") (EApp (EApp (EVar "filter") (ELam ((PVar "s")) (EBinOp "==" (EApp (EVar "length") (EVar "s")) (EVar "k")))) (EApp (EVar "subsequences") (EVar "ys"))))))))
(DTest false "adjustAt applies the function at an index in range" (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ELit (LInt 10)) (ELit (LInt 2)) (ELit (LInt 3))) (EListLit (ELit (LInt 1)) (ELit (LInt 20)) (ELit (LInt 3))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 30))))) (ETuple (EApp (EApp (EApp (EVar "adjustAt") (ELam ((PVar "$sec$s")) (EBinOp "*" (EVar "$sec$s") (ELit (LInt 10))))) (ELit (LInt 0))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EApp (EApp (EVar "adjustAt") (ELam ((PVar "$sec$s")) (EBinOp "*" (EVar "$sec$s") (ELit (LInt 10))))) (ELit (LInt 1))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EApp (EApp (EVar "adjustAt") (ELam ((PVar "$sec$s")) (EBinOp "*" (EVar "$sec$s") (ELit (LInt 10))))) (ELit (LInt 2))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))))))
(DTest false "adjustAt leaves the list as it is for an index out of range" (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ELit (LInt 1)) (ELit (LInt 2))) (EListLit (ELit (LInt 1)) (ELit (LInt 2))) (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int"))))) (ETuple (EApp (EApp (EApp (EVar "adjustAt") (ELam ((PVar "$sec$s")) (EBinOp "*" (EVar "$sec$s") (ELit (LInt 10))))) (ELit (LInt 2))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (EApp (EApp (EApp (EVar "adjustAt") (ELam ((PVar "$sec$s")) (EBinOp "*" (EVar "$sec$s") (ELit (LInt 10))))) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (EApp (EApp (EApp (EVar "adjustAt") (ELam ((PVar "$sec$s")) (EBinOp "*" (EVar "$sec$s") (ELit (LInt 10))))) (ELit (LInt 0))) (EListLit)))))
(DTest false "adjustAt calls the function once in range and not at all out of range" (EBlock (DoLet false false (PVar "calls") (EAnnot (EApp (EVar "Ref") (ELit (LInt 0))) (TyApp (TyCon "Ref") (TyCon "Int")))) (DoLet false true (PVar "f") (ELam ((PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1))))) (DoExpr (EBinOp "+" (EVar "x") (ELit (LInt 1))))))) (DoLet false false (PVar "inRange") (EApp (EApp (EApp (EVar "adjustAt") (EVar "f")) (ELit (LInt 1))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (DoLet false false (PVar "afterIn") (EUnOp "!" (EVar "calls"))) (DoLet false false (PVar "outOfRange") (EApp (EApp (EApp (EVar "adjustAt") (EVar "f")) (ELit (LInt 9))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ELit (LInt 1)) (ELit (LInt 3)) (ELit (LInt 3))) (ELit (LInt 1)) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))) (ELit (LInt 1)))) (ETuple (EVar "inRange") (EVar "afterIn") (EVar "outOfRange") (EUnOp "!" (EVar "calls")))))))
(DProp false "adjustAt agrees with mapping over the index" ((pp "i" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EApp (EVar "eq") (EApp (EApp (EApp (EVar "adjustAt") (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (ELit (LInt 7))))) (EVar "i")) (EVar "xs"))) (EApp (EApp (EVar "mapWithIndex") (ELam ((PVar "j") (PVar "x")) (EIf (EBinOp "==" (EVar "j") (EVar "i")) (EBinOp "+" (EVar "x") (ELit (LInt 7))) (EVar "x")))) (EVar "xs"))))
(DTest false "partition asks the predicate of the elements from first to last" (EBlock (DoLet false false (PVar "asked") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false true (PVar "p") (ELam ((PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "asked")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "asked"))))) (DoExpr (EBinOp ">" (EVar "x") (ELit (LInt 1))))))) (DoLet false false (PVar "parts") (EApp (EApp (EVar "partition") (EVar "p")) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ETuple (EListLit (ELit (LInt 2)) (ELit (LInt 3))) (EListLit (ELit (LInt 1)))) (EListLit (ELit (LInt 3)) (ELit (LInt 2)) (ELit (LInt 1))))) (ETuple (EVar "parts") (EUnOp "!" (EVar "asked")))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("list") ((mem "Down" true) (mem "adjustAt" false) (mem "combinations" false) (mem "drop" false) (mem "dropEnd" false) (mem "endsWith" false) (mem "findLast" false) (mem "head" false) (mem "isSorted" false) (mem "isSortedBy" false) (mem "last" false) (mem "mapWithIndex" false) (mem "maximumBy" false) (mem "maximumOn" false) (mem "minimumBy" false) (mem "minimumOn" false) (mem "partition" false) (mem "reverse" false) (mem "sort" false) (mem "sortBy" false) (mem "sortOn" false) (mem "startsWith" false) (mem "stripPrefix" false) (mem "stripSuffix" false) (mem "subsequences" false) (mem "take" false) (mem "takeEnd" false) (mem "unique" false) (mem "uniqueBy" false) (mem "uniqueOn" false) (mem "unsnoc" false) (mem "unzip" false) (mem "windows" false) (mem "zip" false) (mem "zipExact" false) (mem "zipLongest" false) (mem "zipWithExact" false))))
(DUse false (UseGroup ("test") ((mem "Expectation" false) (mem "expectAll" false) (mem "expectAtMost" false) (mem "expectEach" false) (mem "expectEqual" false) (mem "expectFalse" false) (mem "expectTrue" false) (mem "fail" false))))
(DTest false "Down reverses every comparison operator" (EApp (EVar "expectTrue") (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EApp (EVar "Down") (ELit (LInt 1))) (EApp (EVar "Down") (ELit (LInt 2)))) (EBinOp ">=" (EApp (EVar "Down") (ELit (LInt 1))) (EApp (EVar "Down") (ELit (LInt 2))))) (EBinOp "<" (EApp (EVar "Down") (ELit (LInt 2))) (EApp (EVar "Down") (ELit (LInt 1))))) (EBinOp "<=" (EApp (EVar "Down") (ELit (LInt 2))) (EApp (EVar "Down") (ELit (LInt 1)))))))
(DTest false "Down of equal values is neither less nor greater" (EApp (EVar "expectFalse") (EBinOp "||" (EBinOp "<" (EApp (EVar "Down") (ELit (LInt 3))) (EApp (EVar "Down") (ELit (LInt 3)))) (EBinOp ">" (EApp (EVar "Down") (ELit (LInt 3))) (EApp (EVar "Down") (ELit (LInt 3)))))))
(DTest false "Down compares as the reverse of the wrapped compare" (EApp (EApp (EVar "expectEqual") (EVar "Gt")) (EApp (EApp (EMethodRef "compare") (EApp (EVar "Down") (ELit (LInt 1)))) (EApp (EVar "Down") (ELit (LInt 2))))))
(DTest false "Down renders with its constructor" (EApp (EApp (EVar "expectEqual") (ELit (LString "Down 3"))) (EApp (EMethodRef "debug") (EApp (EVar "Down") (ELit (LInt 3))))))
(DTest false "sortOn Down sorts descending" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 3)) (ELit (LInt 2)) (ELit (LInt 1)))) (EApp (EApp (EVar "sortOn") (ELam ((PVar "x")) (EApp (EVar "Down") (EVar "x")))) (EListLit (ELit (LInt 1)) (ELit (LInt 3)) (ELit (LInt 2))))))
(DTest false "sortOn Down keeps input order among equal keys" (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LString "b")) (ELit (LInt 2))) (ETuple (ELit (LString "a")) (ELit (LInt 2))) (ETuple (ELit (LString "c")) (ELit (LInt 1))))) (EApp (EApp (EVar "sortOn") (ELam ((PVar "r")) (EApp (EVar "Down") (EApp (EVar "snd") (EVar "r"))))) (EListLit (ETuple (ELit (LString "b")) (ELit (LInt 2))) (ETuple (ELit (LString "c")) (ELit (LInt 1))) (ETuple (ELit (LString "a")) (ELit (LInt 2)))))))
(DTest false "a tuple key sorts one part descending and another ascending" (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LString "a")) (ELit (LInt 2))) (ETuple (ELit (LString "c")) (ELit (LInt 2))) (ETuple (ELit (LString "b")) (ELit (LInt 1))))) (EApp (EApp (EVar "sortOn") (ELam ((PVar "r")) (ETuple (EApp (EVar "Down") (EApp (EVar "snd") (EVar "r"))) (EApp (EVar "fst") (EVar "r"))))) (EListLit (ETuple (ELit (LString "b")) (ELit (LInt 1))) (ETuple (ELit (LString "c")) (ELit (LInt 2))) (ETuple (ELit (LString "a")) (ELit (LInt 2)))))))
(DTypeSig false "chunk" (TyCon "Int"))
(DFunDef false "chunk" () (ELit (LInt 250)))
(DTypeSig false "tabulate" (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "Int") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "tabulate" ((PVar "n") (PVar "f")) (ELetGroup ((lgb "chunksFrom" (clause ((PVar "lo")) (EIf (EBinOp ">=" (EVar "lo") (EVar "n")) (EListLit) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "fillDown") (EVar "lo")) (EApp (EApp (EMethodRef "min") (EVar "n")) (EBinOp "+" (EVar "lo") (EVar "chunk")))) (EApp (EVar "chunksFrom") (EBinOp "+" (EVar "lo") (EVar "chunk")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))) (lgb "fillDown" (clause ((PVar "lo") (PVar "hi") (PVar "acc")) (EIf (EBinOp "<=" (EVar "hi") (EVar "lo")) (EVar "acc") (EApp (EApp (EApp (EVar "fillDown") (EVar "lo")) (EBinOp "-" (EVar "hi") (ELit (LInt 1)))) (EBinOp "::" (EApp (EVar "f") (EBinOp "-" (EVar "hi") (ELit (LInt 1)))) (EVar "acc"))))))) (EApp (EVar "chunksFrom") (ELit (LInt 0)))))
(DTypeSig false "big" (TyCon "Int"))
(DFunDef false "big" () (ELit (LInt 100000)))
(DTest false "unsnoc of 100000 elements returns the prefix and the last element" (EMatch (EApp (EVar "unsnoc") (EApp (EApp (EVar "tabulate") (EVar "big")) (ELam ((PVar "i")) (EVar "i")))) (arm (PCon "None") () (EApp (EVar "fail") (ELit (LString "unsnoc of a 100000-element list returned None")))) (arm (PCon "Some" (PTuple (PVar "front") (PVar "final"))) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EBinOp "-" (EVar "big") (ELit (LInt 1)))) (EVar "final")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 0)))) (EApp (EVar "head") (EVar "front"))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "isSortedBy") (ELam ((PVar "a") (PVar "b")) (EBinOp "==" (EVar "b") (EBinOp "+" (EVar "a") (ELit (LInt 1)))))) (EVar "front"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EBinOp "-" (EVar "big") (ELit (LInt 2))))) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EVar "unsnoc") (EVar "front")))))))))
(DTest false "isSortedBy over 100000 ascending elements is True" (EApp (EVar "expectTrue") (EApp (EApp (EVar "isSortedBy") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "<" (EVar "$sec$a") (EVar "$sec$b")))) (EApp (EApp (EVar "tabulate") (EVar "big")) (ELam ((PVar "i")) (EVar "i"))))))
(DTest false "isSortedBy over 100000 elements with a repeat at the end is False" (EApp (EVar "expectFalse") (EApp (EApp (EVar "isSortedBy") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "<" (EVar "$sec$a") (EVar "$sec$b")))) (EApp (EApp (EVar "tabulate") (EVar "big")) (ELam ((PVar "i")) (EApp (EApp (EMethodRef "min") (EVar "i")) (EBinOp "-" (EVar "big") (ELit (LInt 2)))))))))
(DTest false "isSorted over 100000 elements allows equal neighbours" (EApp (EVar "expectTrue") (EApp (EVar "isSorted") (EApp (EApp (EVar "tabulate") (EVar "big")) (ELam ((PVar "$sec$s")) (EBinOp "/" (EVar "$sec$s") (ELit (LInt 2))))))))
(DTest false "isSorted over 100000 elements with a drop at the end is False" (EApp (EVar "expectFalse") (EApp (EVar "isSorted") (EApp (EApp (EVar "tabulate") (EVar "big")) (ELam ((PVar "i")) (EIf (EBinOp "==" (EVar "i") (EBinOp "-" (EVar "big") (ELit (LInt 1)))) (ELit (LInt 0)) (EVar "i")))))))
(DTypeSig false "modelInsert" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyCon "Ordering"))) (TyFun (TyVar "a") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "modelInsert" ((PVar "cmp") (PVar "x") (PVar "ys0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit (EVar "x"))) (clause ((PCons (PVar "y") (PVar "ys"))) (EMatch (EApp (EApp (EVar "cmp") (EVar "y")) (EVar "x")) (arm (PCon "Gt") () (EBinOp "::" (EVar "x") (EBinOp "::" (EVar "y") (EVar "ys")))) (arm PWild () (EBinOp "::" (EVar "y") (EApp (EVar "go") (EVar "ys")))))))) (EApp (EVar "go") (EVar "ys0"))))
(DTypeSig false "modelSort" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyCon "Ordering"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "modelSort" ((PVar "cmp") (PVar "xs")) (EApp (EApp (EApp (EVar "modelFrom") (EVar "cmp")) (EListLit)) (EVar "xs")))
(DTypeSig false "modelFrom" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyCon "Ordering"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "modelFrom" (PWild (PVar "acc") (PList)) (EVar "acc"))
(DFunDef false "modelFrom" ((PVar "cmp") (PVar "acc") (PCons (PVar "x") (PVar "rest"))) (EApp (EApp (EApp (EVar "modelFrom") (EVar "cmp")) (EApp (EApp (EApp (EVar "modelInsert") (EVar "cmp")) (EVar "x")) (EVar "acc"))) (EVar "rest")))
(DTypeSig false "randomInts" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "randomInts" ((PVar "n") (PVar "seed") (PVar "range")) (ELetGroup ((lgb "go" (clause ((PVar "k") (PVar "s") (PVar "acc")) (EIf (EBinOp "<=" (EVar "k") (ELit (LInt 0))) (EVar "acc") (EApp (EApp (EApp (EVar "go") (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EBinOp "%" (EBinOp "+" (EBinOp "*" (EVar "s") (ELit (LInt 1103515245))) (ELit (LInt 12345))) (ELit (LInt 2147483648)))) (EBinOp "::" (EBinOp "%" (EBinOp "/" (EVar "s") (ELit (LInt 65536))) (EVar "range")) (EVar "acc"))))))) (EApp (EApp (EApp (EVar "go") (EVar "n")) (EVar "seed")) (EListLit))))
(DTypeSig false "sortLengths" (TyApp (TyCon "List") (TyCon "Int")))
(DFunDef false "sortLengths" () (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 7)) (ELit (LInt 8)) (ELit (LInt 9)) (ELit (LInt 11)) (ELit (LInt 12)) (ELit (LInt 13)) (ELit (LInt 15)) (ELit (LInt 16)) (ELit (LInt 17)) (ELit (LInt 24)) (ELit (LInt 25)) (ELit (LInt 31)) (ELit (LInt 32)) (ELit (LInt 33)) (ELit (LInt 1000))))
(DTypeSig false "byKey" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyCon "Ordering"))))
(DFunDef false "byKey" ((PTuple (PVar "k1") PWild) (PTuple (PVar "k2") PWild)) (EApp (EApp (EMethodRef "compare") (EVar "k1")) (EVar "k2")))
(DTypeSig false "tagged" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "tagged" ((PVar "keys")) (EApp (EApp (EVar "zip") (EVar "keys")) (ERangeList (ELit (LInt 0)) (EApp (EMethodRef "length") (EVar "keys")) false)))
(DTypeSig false "stableByKey" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyCon "Bool")))
(DFunDef false "stableByKey" () (EApp (EVar "isSortedBy") (ELam ((PTuple (PVar "k1") (PVar "i")) (PTuple (PVar "k2") (PVar "j"))) (EBinOp "||" (EBinOp "<" (EVar "k1") (EVar "k2")) (EBinOp "&&" (EBinOp "==" (EVar "k1") (EVar "k2")) (EBinOp "<" (EVar "i") (EVar "j")))))))
(DTest false "sortBy on keys with many ties keeps input order, at every length" (EApp (EVar "expectEach") (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "length ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ""))) (EApp (EVar "expectTrue") (EApp (EVar "stableByKey") (EApp (EApp (EVar "sortBy") (EVar "byKey")) (EApp (EVar "tagged") (EApp (EApp (EApp (EVar "randomInts") (EVar "n")) (EBinOp "+" (EVar "n") (ELit (LInt 7)))) (ELit (LInt 5)))))))))) (EVar "sortLengths"))))
(DTest false "sortBy on keys with many ties agrees with the model, at every length" (EApp (EVar "expectEach") (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EBlock (DoLet false false (PVar "keyed") (EApp (EVar "tagged") (EApp (EApp (EApp (EVar "randomInts") (EVar "n")) (EBinOp "+" (EVar "n") (ELit (LInt 3)))) (ELit (LInt 4))))) (DoExpr (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "length ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ""))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "modelSort") (EVar "byKey")) (EVar "keyed"))) (EApp (EApp (EVar "sortBy") (EVar "byKey")) (EVar "keyed")))))))) (EVar "sortLengths"))))
(DProp false "sortBy by key alone is stable on Int lists with many ties" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EVar "stableByKey") (EApp (EApp (EVar "sortBy") (EVar "byKey")) (EApp (EVar "tagged") (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (EBinOp "%" (EVar "x") (ELit (LInt 3))))) (EVar "xs"))))))
(DProp false "sortBy agrees with the model under compare" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EApp (EVar "sortBy") (EMethodRef "compare")) (EVar "xs")) (EApp (EApp (EVar "modelSort") (EMethodRef "compare")) (EVar "xs"))))
(DProp false "sortBy agrees with the model under a reversed comparator" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EApp (EVar "sortBy") (ELam ((PVar "a") (PVar "b")) (EApp (EApp (EMethodRef "compare") (EVar "b")) (EVar "a")))) (EVar "xs")) (EApp (EApp (EVar "modelSort") (ELam ((PVar "a") (PVar "b")) (EApp (EApp (EMethodRef "compare") (EVar "b")) (EVar "a")))) (EVar "xs"))))
(DTest false "sortBy agrees with the model on random lists under compare and a reversed comparator" (EApp (EVar "expectEach") (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EBlock (DoLet false false (PVar "xs") (EApp (EApp (EApp (EVar "randomInts") (EVar "n")) (EBinOp "+" (EVar "n") (ELit (LInt 11)))) (ELit (LInt 100)))) (DoExpr (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "length ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ""))) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "modelSort") (EMethodRef "compare")) (EVar "xs"))) (EApp (EApp (EVar "sortBy") (EMethodRef "compare")) (EVar "xs"))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "modelSort") (ELam ((PVar "a") (PVar "b")) (EApp (EApp (EMethodRef "compare") (EVar "b")) (EVar "a")))) (EVar "xs"))) (EApp (EApp (EVar "sortBy") (ELam ((PVar "a") (PVar "b")) (EApp (EApp (EMethodRef "compare") (EVar "b")) (EVar "a")))) (EVar "xs")))))))))) (EVar "sortLengths"))))
(DTest false "an already sorted list is unchanged" (EApp (EApp (EVar "expectEqual") (ERangeList (ELit (LInt 0)) (ELit (LInt 100)) false)) (EApp (EApp (EVar "sortBy") (EMethodRef "compare")) (ERangeList (ELit (LInt 0)) (ELit (LInt 100)) false))))
(DTest false "a strictly descending list is reversed" (EApp (EApp (EVar "expectEqual") (ERangeList (ELit (LInt 0)) (ELit (LInt 100)) false)) (EApp (EApp (EVar "sortBy") (EMethodRef "compare")) (EApp (EVar "reverse") (ERangeList (ELit (LInt 0)) (ELit (LInt 100)) false)))))
(DTest false "a list of equal elements keeps every tagged element in place" (EBlock (DoLet false false (PVar "keyed") (EApp (EVar "tagged") (EApp (EApp (EMethodRef "map") (ELam (PWild) (ELit (LInt 5)))) (ERangeList (ELit (LInt 0)) (ELit (LInt 50)) false)))) (DoExpr (EApp (EApp (EVar "expectEqual") (EVar "keyed")) (EApp (EApp (EVar "sortBy") (EVar "byKey")) (EVar "keyed"))))))
(DTest false "a descending run with ties keeps equal elements in input order" (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 4))) (ETuple (ELit (LInt 2)) (ELit (LInt 2))) (ETuple (ELit (LInt 2)) (ELit (LInt 3))) (ETuple (ELit (LInt 3)) (ELit (LInt 0))) (ETuple (ELit (LInt 3)) (ELit (LInt 1))))) (EApp (EApp (EVar "sortBy") (EVar "byKey")) (EListLit (ETuple (ELit (LInt 3)) (ELit (LInt 0))) (ETuple (ELit (LInt 3)) (ELit (LInt 1))) (ETuple (ELit (LInt 2)) (ELit (LInt 2))) (ETuple (ELit (LInt 2)) (ELit (LInt 3))) (ETuple (ELit (LInt 1)) (ELit (LInt 4)))))))
(DTest false "a descending run with ties longer than the run-extension limit stays stable" (EBlock (DoLet false false (PVar "keyed") (EApp (EVar "tagged") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "k")) (EListLit (EVar "k") (EVar "k")))) (EApp (EVar "reverse") (ERangeList (ELit (LInt 0)) (ELit (LInt 40)) false))))) (DoExpr (EApp (EVar "expectTrue") (EApp (EVar "stableByKey") (EApp (EApp (EVar "sortBy") (EVar "byKey")) (EVar "keyed")))))))
(DTest false "a sawtooth sorts like the model" (EBlock (DoLet false false (PVar "xs") (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (EBinOp "%" (EVar "i") (ELit (LInt 10))))) (ERangeList (ELit (LInt 0)) (ELit (LInt 200)) false))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "modelSort") (EMethodRef "compare")) (EVar "xs"))) (EApp (EApp (EVar "sortBy") (EMethodRef "compare")) (EVar "xs"))))))
(DTest false "a descending sawtooth sorts like the model" (EBlock (DoLet false false (PVar "xs") (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (EBinOp "-" (ELit (LInt 9)) (EBinOp "%" (EVar "i") (ELit (LInt 10)))))) (ERangeList (ELit (LInt 0)) (ELit (LInt 200)) false))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "modelSort") (EMethodRef "compare")) (EVar "xs"))) (EApp (EApp (EVar "sortBy") (EMethodRef "compare")) (EVar "xs"))))))
(DTest false "two sorted halves merge into one sorted list" (EBlock (DoLet false false (PVar "xs") (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "*" (ELit (LInt 2)) (EVar "$sec$s")))) (ERangeList (ELit (LInt 0)) (ELit (LInt 500)) false)) (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (EBinOp "+" (EBinOp "*" (ELit (LInt 2)) (EVar "i")) (ELit (LInt 1))))) (ERangeList (ELit (LInt 0)) (ELit (LInt 500)) false)))) (DoExpr (EApp (EApp (EVar "expectEqual") (ERangeList (ELit (LInt 0)) (ELit (LInt 1000)) false)) (EApp (EApp (EVar "sortBy") (EMethodRef "compare")) (EVar "xs"))))))
(DTest false "two sorted halves with the larger half first sort like the model" (EBlock (DoLet false false (PVar "xs") (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "+" (ELit (LInt 1000)) (EVar "$sec$s")))) (ERangeList (ELit (LInt 0)) (ELit (LInt 500)) false)) (ERangeList (ELit (LInt 0)) (ELit (LInt 500)) false))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "modelSort") (EMethodRef "compare")) (EVar "xs"))) (EApp (EApp (EVar "sortBy") (EMethodRef "compare")) (EVar "xs"))))))
(DTest false "a sorted list with one element out of place at the front" (EApp (EApp (EVar "expectEqual") (ERangeList (ELit (LInt 0)) (ELit (LInt 1000)) true)) (EApp (EApp (EVar "sortBy") (EMethodRef "compare")) (EBinOp "::" (ELit (LInt 1000)) (ERangeList (ELit (LInt 0)) (ELit (LInt 1000)) false)))))
(DTest false "a sorted list with one element out of place at the back" (EApp (EApp (EVar "expectEqual") (EBinOp "::" (EUnOp "-" (ELit (LInt 1))) (ERangeList (ELit (LInt 0)) (ELit (LInt 1000)) false))) (EApp (EApp (EVar "sortBy") (EMethodRef "compare")) (EBinOp "++" (ERangeList (ELit (LInt 0)) (ELit (LInt 1000)) false) (EListLit (EUnOp "-" (ELit (LInt 1))))))))
(DTest false "a sorted list with one tied element out of place keeps the tie in input order" (EBlock (DoLet false false (PVar "keyed") (EBinOp "::" (ETuple (ELit (LInt 5)) (ELit (LInt 100))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (ETuple (EVar "i") (EVar "i")))) (ERangeList (ELit (LInt 0)) (ELit (LInt 20)) false)))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "modelSort") (EVar "byKey")) (EVar "keyed"))) (EApp (EApp (EVar "sortBy") (EVar "byKey")) (EVar "keyed"))))))
(DTypeSig false "countedSort" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyTuple (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Int"))))
(DFunDef false "countedSort" ((PVar "xs")) (EBlock (DoLet false false (PVar "calls") (EAnnot (EApp (EVar "Ref") (ELit (LInt 0))) (TyApp (TyCon "Ref") (TyCon "Int")))) (DoLet false true (PVar "cmp") (ELam ((PVar "a")) (ELam ((PVar "b")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EMethodRef "compare") (EVar "a")) (EVar "b"))))))) (DoLet false false (PVar "sorted") (EApp (EApp (EVar "sortBy") (EVar "cmp")) (EVar "xs"))) (DoExpr (ETuple (EVar "sorted") (EUnOp "!" (EVar "calls"))))))
(DTest false "a sorted list of 1000 takes 999 comparisons" (EApp (EApp (EVar "expectEqual") (ELit (LInt 999))) (EApp (EVar "snd") (EApp (EVar "countedSort") (ERangeList (ELit (LInt 0)) (ELit (LInt 1000)) false)))))
(DTest false "a list of 1000 equal elements takes 999 comparisons" (EApp (EApp (EVar "expectEqual") (ELit (LInt 999))) (EApp (EVar "snd") (EApp (EVar "countedSort") (EApp (EApp (EMethodRef "map") (ELam (PWild) (ELit (LInt 3)))) (ERangeList (ELit (LInt 0)) (ELit (LInt 1000)) false))))))
(DTest false "a strictly descending list of 1000 takes 999 comparisons" (EApp (EApp (EVar "expectEqual") (ELit (LInt 999))) (EApp (EVar "snd") (EApp (EVar "countedSort") (EApp (EVar "reverse") (ERangeList (ELit (LInt 0)) (ELit (LInt 1000)) false))))))
(DTest false "1000 random elements take at most 11000 comparisons" (EApp (EApp (EVar "expectAtMost") (ELit (LInt 11000))) (EApp (EVar "snd") (EApp (EVar "countedSort") (EApp (EApp (EApp (EVar "randomInts") (ELit (LInt 1000))) (ELit (LInt 99))) (ELit (LInt 100000)))))))
(DTest false "the comparator sees the earlier element first on a sorted list" (EBlock (DoLet false false (PVar "bad") (EAnnot (EApp (EVar "Ref") (ELit (LInt 0))) (TyApp (TyCon "Ref") (TyCon "Int")))) (DoLet false true (PVar "cmp") (ELam ((PVar "a")) (ELam ((PVar "b")) (EBlock (DoExpr (EIf (EBinOp ">" (EVar "a") (EVar "b")) (EApp (EApp (EVar "$setRef") (EVar "bad")) (EBinOp "+" (EUnOp "!" (EVar "bad")) (ELit (LInt 1)))) (ELit LUnit))) (DoExpr (EApp (EApp (EMethodRef "compare") (EVar "a")) (EVar "b"))))))) (DoLet false false (PVar "sorted") (EApp (EApp (EVar "sortBy") (EVar "cmp")) (ERangeList (ELit (LInt 0)) (ELit (LInt 100)) false))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EUnOp "!" (EVar "bad"))) (EApp (EApp (EVar "expectEqual") (ERangeList (ELit (LInt 0)) (ELit (LInt 100)) false)) (EVar "sorted")))))))
(DTypeSig false "expectPermutation" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Expectation"))))
(DFunDef false "expectPermutation" ((PVar "xs") (PVar "ys")) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "modelSort") (EMethodRef "compare")) (EVar "xs"))) (EApp (EApp (EVar "modelSort") (EMethodRef "compare")) (EVar "ys"))))
(DTest false "a comparator that always answers Gt returns a permutation of the input" (EApp (EVar "expectEach") (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EBlock (DoLet false false (PVar "xs") (EApp (EApp (EApp (EVar "randomInts") (EVar "n")) (EBinOp "+" (EVar "n") (ELit (LInt 5)))) (ELit (LInt 50)))) (DoExpr (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "length ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ""))) (EApp (EApp (EVar "expectPermutation") (EVar "xs")) (EApp (EApp (EVar "sortBy") (ELam (PWild PWild) (EVar "Gt"))) (EVar "xs")))))))) (EVar "sortLengths"))))
(DTest false "a comparator that always answers Lt returns a permutation of the input" (EApp (EVar "expectEach") (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EBlock (DoLet false false (PVar "xs") (EApp (EApp (EApp (EVar "randomInts") (EVar "n")) (EBinOp "+" (EVar "n") (ELit (LInt 5)))) (ELit (LInt 50)))) (DoExpr (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "length ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ""))) (EApp (EApp (EVar "expectPermutation") (EVar "xs")) (EApp (EApp (EVar "sortBy") (ELam (PWild PWild) (EVar "Lt"))) (EVar "xs")))))))) (EVar "sortLengths"))))
(DTest false "a comparator that alternates Lt and Gt returns a permutation of the input" (EApp (EVar "expectEach") (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EBlock (DoLet false false (PVar "xs") (EApp (EApp (EApp (EVar "randomInts") (EVar "n")) (EBinOp "+" (EVar "n") (ELit (LInt 5)))) (ELit (LInt 50)))) (DoLet false false (PVar "flips") (EAnnot (EApp (EVar "Ref") (ELit (LInt 0))) (TyApp (TyCon "Ref") (TyCon "Int")))) (DoLet false true (PVar "cmp") (ELam (PWild) (ELam (PWild) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "flips")) (EBinOp "+" (EUnOp "!" (EVar "flips")) (ELit (LInt 1))))) (DoExpr (EIf (EApp (EVar "isEven") (EUnOp "!" (EVar "flips"))) (EVar "Lt") (EVar "Gt"))))))) (DoExpr (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "length ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ""))) (EApp (EApp (EVar "expectPermutation") (EVar "xs")) (EApp (EApp (EVar "sortBy") (EVar "cmp")) (EVar "xs")))))))) (EVar "sortLengths"))))
(DTest false "20000 random Ints sort into order and keep their count" (EBlock (DoLet false false (PVar "sorted") (EApp (EApp (EVar "sortBy") (EMethodRef "compare")) (EApp (EApp (EApp (EVar "randomInts") (ELit (LInt 20000))) (ELit (LInt 1))) (ELit (LInt 1000000))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 20000))) (EApp (EMethodRef "length") (EVar "sorted"))) (EApp (EVar "expectTrue") (EApp (EVar "isSorted") (EVar "sorted"))))))))
(DProp false "unique agrees with uniqueBy under == on lists with many ties" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "tied") (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (EBinOp "%" (EVar "x") (ELit (LInt 5))))) (EVar "xs"))) (DoExpr (EBinOp "==" (EApp (EVar "unique") (EVar "tied")) (EApp (EApp (EVar "uniqueBy") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "==" (EVar "$sec$a") (EVar "$sec$b")))) (EVar "tied"))))))
(DProp false "unique agrees with uniqueBy under == on arbitrary Int lists" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "unique") (EVar "xs")) (EApp (EApp (EVar "uniqueBy") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "==" (EVar "$sec$a") (EVar "$sec$b")))) (EVar "xs"))))
(DProp false "uniqueOn keeps the first element of each key, in its place" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EApp (EVar "uniqueOn") (ELam ((PVar "x")) (EBinOp "%" (EVar "x") (ELit (LInt 3))))) (EVar "xs")) (EApp (EApp (EVar "uniqueBy") (ELam ((PVar "a") (PVar "b")) (EBinOp "==" (EBinOp "%" (EVar "a") (ELit (LInt 3))) (EBinOp "%" (EVar "b") (ELit (LInt 3)))))) (EVar "xs"))))
(DTest false "unique of a list without duplicates is that list" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 3)) (ELit (LInt 1)) (ELit (LInt 2)))) (EApp (EVar "unique") (EListLit (ELit (LInt 3)) (ELit (LInt 1)) (ELit (LInt 2))))))
(DTest false "uniqueOn computes its key once per element" (EBlock (DoLet false false (PVar "calls") (EAnnot (EApp (EVar "Ref") (ELit (LInt 0))) (TyApp (TyCon "Ref") (TyCon "Int")))) (DoLet false true (PVar "key") (ELam ((PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1))))) (DoExpr (EBinOp "%" (EVar "x") (ELit (LInt 2))))))) (DoLet false false (PVar "kept") (EApp (EApp (EVar "uniqueOn") (EVar "key")) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (EVar "kept")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 4))) (EUnOp "!" (EVar "calls"))))))))
(DProp false "zipExact of equal lengths undoes unzip" ((pp "pairs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Bool"))))) (EBlock (DoLet false false (PTuple (PVar "xs") (PVar "ys")) (EApp (EVar "unzip") (EVar "pairs"))) (DoExpr (EBinOp "==" (EApp (EApp (EVar "zipExact") (EVar "xs")) (EVar "ys")) (EApp (EVar "Some") (EVar "pairs"))))))
(DProp false "zipExact refuses lists of different lengths" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "y" (TyCon "Int"))) (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "zipExact") (EVar "xs")) (EBinOp "::" (EVar "y") (EVar "xs"))) (EVar "None")) (EBinOp "==" (EApp (EApp (EVar "zipExact") (EBinOp "::" (EVar "y") (EVar "xs"))) (EVar "xs")) (EVar "None"))))
(DTest false "zipWithExact calls nothing when the lengths differ" (EBlock (DoLet false false (PVar "calls") (EAnnot (EApp (EVar "Ref") (ELit (LInt 0))) (TyApp (TyCon "Ref") (TyCon "Int")))) (DoLet false true (PVar "add") (ELam ((PVar "a")) (ELam ((PVar "b")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1))))) (DoExpr (EBinOp "+" (EVar "a") (EVar "b"))))))) (DoLet false false (PVar "refused") (EApp (EApp (EApp (EVar "zipWithExact") (EMethodRef "add")) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EListLit (ELit (LInt 10)) (ELit (LInt 20))))) (DoLet false false (PVar "combined") (EApp (EApp (EApp (EVar "zipWithExact") (EMethodRef "add")) (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (EListLit (ELit (LInt 10)) (ELit (LInt 20))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EVar "refused")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EListLit (ELit (LInt 11)) (ELit (LInt 22))))) (EVar "combined")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 2))) (EUnOp "!" (EVar "calls"))))))))
(DTest false "windows of every size over a four-element list" (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (EListLit (ELit (LInt 1))) (EListLit (ELit (LInt 2))) (EListLit (ELit (LInt 3))) (EListLit (ELit (LInt 4)))) (EListLit (EListLit (ELit (LInt 1)) (ELit (LInt 2))) (EListLit (ELit (LInt 2)) (ELit (LInt 3))) (EListLit (ELit (LInt 3)) (ELit (LInt 4)))) (EListLit (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))) (EAnnot (EListLit) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int")))))) (ETuple (EApp (EApp (EVar "windows") (ELit (LInt 1))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))) (EApp (EApp (EVar "windows") (ELit (LInt 2))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))) (EApp (EApp (EVar "windows") (ELit (LInt 4))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))) (EApp (EApp (EVar "windows") (ELit (LInt 5))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))))))
(DTest false "windows with n of zero or below is empty" (EApp (EApp (EVar "expectEqual") (ETuple (EAnnot (EListLit) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int")))) (EAnnot (EListLit) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int")))))) (ETuple (EApp (EApp (EVar "windows") (ELit (LInt 0))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EApp (EVar "windows") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 3)))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))))))
(DTest false "windows of an empty list is empty" (EApp (EApp (EVar "expectEqual") (EAnnot (EListLit) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int"))))) (EApp (EApp (EVar "windows") (ELit (LInt 1))) (EListLit))))
(DProp false "windows has length - n + 1 runs, each of n neighbours" ((pp "n" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "k") (EBinOp "+" (EBinOp "%" (EApp (EMethodRef "abs") (EVar "n")) (ELit (LInt 6))) (ELit (LInt 1)))) (DoLet false false (PVar "ws") (EApp (EApp (EVar "windows") (EVar "k")) (EVar "xs"))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EMethodRef "length") (EVar "ws")) (EApp (EApp (EMethodRef "max") (ELit (LInt 0))) (EBinOp "+" (EBinOp "-" (EApp (EMethodRef "length") (EVar "xs")) (EVar "k")) (ELit (LInt 1))))) (EApp (EApp (EDictApp "all") (ELam ((PVar "w")) (EBinOp "==" (EApp (EMethodRef "length") (EVar "w")) (EVar "k")))) (EVar "ws"))))))
(DProp false "windows are the slices starting at each index" ((pp "n" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "k") (EBinOp "+" (EBinOp "%" (EApp (EMethodRef "abs") (EVar "n")) (ELit (LInt 6))) (ELit (LInt 1)))) (DoExpr (EApp (EApp (EMethodRef "eq") (EApp (EApp (EVar "windows") (EVar "k")) (EVar "xs"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (EApp (EApp (EVar "take") (EVar "k")) (EApp (EApp (EVar "drop") (EVar "i")) (EVar "xs"))))) (ERangeList (ELit (LInt 0)) (EApp (EApp (EMethodRef "max") (ELit (LInt 0))) (EBinOp "+" (EBinOp "-" (EApp (EMethodRef "length") (EVar "xs")) (EVar "k")) (ELit (LInt 1)))) false))))))
(DTest false "zipLongest fills in for the shorter list on either side" (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ETuple (ELit (LInt 1)) (ELit (LString "a"))) (ETuple (ELit (LInt 2)) (ELit (LString "-"))) (ETuple (ELit (LInt 3)) (ELit (LString "-")))) (EListLit (ETuple (ELit (LInt 1)) (ELit (LString "a"))) (ETuple (ELit (LInt 0)) (ELit (LString "b")))))) (ETuple (EApp (EApp (EApp (EApp (EVar "zipLongest") (ELit (LInt 0))) (ELit (LString "-"))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EListLit (ELit (LString "a")))) (EApp (EApp (EApp (EApp (EVar "zipLongest") (ELit (LInt 0))) (ELit (LString "-"))) (EListLit (ELit (LInt 1)))) (EListLit (ELit (LString "a")) (ELit (LString "b")))))))
(DTest false "zipLongest of two empty lists is empty" (EApp (EApp (EVar "expectEqual") (EAnnot (EListLit) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String"))))) (EApp (EApp (EApp (EApp (EVar "zipLongest") (ELit (LInt 0))) (ELit (LString "-"))) (EListLit)) (EListLit))))
(DTest false "zipLongest with one empty list fills every pair" (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ETuple (ELit (LInt 0)) (ELit (LString "a"))) (ETuple (ELit (LInt 0)) (ELit (LString "b")))) (EListLit (ETuple (ELit (LInt 1)) (ELit (LString "-"))) (ETuple (ELit (LInt 2)) (ELit (LString "-")))))) (ETuple (EApp (EApp (EApp (EApp (EVar "zipLongest") (ELit (LInt 0))) (ELit (LString "-"))) (EListLit)) (EListLit (ELit (LString "a")) (ELit (LString "b")))) (EApp (EApp (EApp (EApp (EVar "zipLongest") (ELit (LInt 0))) (ELit (LString "-"))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (EListLit)))))
(DProp false "zipLongest is as long as the longer list and agrees with zip on the shared part" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "both") (EApp (EApp (EApp (EApp (EVar "zipLongest") (ELit (LInt 0))) (ELit (LInt 0))) (EVar "xs")) (EVar "ys"))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EMethodRef "length") (EVar "both")) (EApp (EApp (EMethodRef "max") (EApp (EMethodRef "length") (EVar "xs"))) (EApp (EMethodRef "length") (EVar "ys")))) (EApp (EApp (EMethodRef "eq") (EApp (EApp (EVar "take") (EApp (EApp (EMethodRef "min") (EApp (EMethodRef "length") (EVar "xs"))) (EApp (EMethodRef "length") (EVar "ys")))) (EVar "both"))) (EApp (EApp (EVar "zip") (EVar "xs")) (EVar "ys")))))))
(DTest false "maximumOn and minimumOn pick by key" (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LString "ccc"))) (EApp (EVar "Some") (ELit (LString "a"))))) (ETuple (EApp (EApp (EVar "maximumOn") (ELam ((PVar "w")) (EApp (EVar "stringLength") (EVar "w")))) (EListLit (ELit (LString "a")) (ELit (LString "ccc")) (ELit (LString "bb")))) (EApp (EApp (EVar "minimumOn") (ELam ((PVar "w")) (EApp (EVar "stringLength") (EVar "w")))) (EListLit (ELit (LString "bb")) (ELit (LString "a")) (ELit (LString "ccc")))))))
(DTest false "maximumOn and minimumOn of an empty list are None" (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EVar "None"))) (ETuple (EApp (EApp (EVar "maximumOn") (ELam ((PVar "x")) (EVar "x"))) (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EApp (EVar "minimumOn") (ELam ((PVar "x")) (EVar "x"))) (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))))))
(DTest false "maximumOn and minimumOn of one element return it" (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 7))) (EApp (EVar "Some") (ELit (LInt 7))))) (ETuple (EApp (EApp (EVar "maximumOn") (ELam ((PVar "x")) (EVar "x"))) (EListLit (ELit (LInt 7)))) (EApp (EApp (EVar "minimumOn") (ELam ((PVar "x")) (EVar "x"))) (EListLit (ELit (LInt 7)))))))
(DTest false "a tie goes to the first element, as in maximumBy and minimumBy" (EBlock (DoLet false false (PVar "pairs") (EListLit (ETuple (ELit (LInt 1)) (ELit (LString "x"))) (ETuple (ELit (LInt 1)) (ELit (LString "y"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EApp (EVar "maximumBy") (EVar "byFst")) (EVar "pairs")) (EApp (EApp (EVar "minimumBy") (EVar "byFst")) (EVar "pairs")))) (ETuple (EApp (EApp (EVar "maximumOn") (EVar "fst")) (EVar "pairs")) (EApp (EApp (EVar "minimumOn") (EVar "fst")) (EVar "pairs")))))))
(DTypeSig false "byFst" (TyFun (TyTuple (TyCon "Int") (TyCon "String")) (TyFun (TyTuple (TyCon "Int") (TyCon "String")) (TyCon "Ordering"))))
(DFunDef false "byFst" ((PTuple (PVar "a") PWild) (PTuple (PVar "b") PWild)) (EApp (EApp (EMethodRef "compare") (EVar "a")) (EVar "b")))
(DTest false "maximumOn keeps the first of several tied maxima in a longer list" (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ETuple (ELit (LInt 3)) (ELit (LInt 0)))) (EApp (EVar "Some") (ETuple (ELit (LInt 1)) (ELit (LInt 1)))))) (ETuple (EApp (EApp (EVar "maximumOn") (EVar "fst")) (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 9))) (ETuple (ELit (LInt 3)) (ELit (LInt 0))) (ETuple (ELit (LInt 2)) (ELit (LInt 5))) (ETuple (ELit (LInt 3)) (ELit (LInt 1))))) (EApp (EApp (EVar "minimumOn") (EVar "fst")) (EListLit (ETuple (ELit (LInt 2)) (ELit (LInt 0))) (ETuple (ELit (LInt 1)) (ELit (LInt 1))) (ETuple (ELit (LInt 3)) (ELit (LInt 2))) (ETuple (ELit (LInt 1)) (ELit (LInt 3))))))))
(DTest false "maximumOn computes the key once per element, in order" (EBlock (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false true (PVar "key") (ELam ((PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "seen"))))) (DoExpr (EBinOp "%" (EVar "x") (ELit (LInt 5))))))) (DoLet false false (PVar "result") (EApp (EApp (EVar "maximumOn") (EVar "key")) (EListLit (ELit (LInt 3)) (ELit (LInt 9)) (ELit (LInt 4)) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 9))) (EListLit (ELit (LInt 3)) (ELit (LInt 9)) (ELit (LInt 4)) (ELit (LInt 1))))) (ETuple (EVar "result") (EApp (EVar "reverse") (EUnOp "!" (EVar "seen"))))))))
(DTest false "minimumOn computes the key once per element, in order" (EBlock (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false true (PVar "key") (ELam ((PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "seen"))))) (DoExpr (EBinOp "%" (EVar "x") (ELit (LInt 5))))))) (DoLet false false (PVar "result") (EApp (EApp (EVar "minimumOn") (EVar "key")) (EListLit (ELit (LInt 3)) (ELit (LInt 9)) (ELit (LInt 4)) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 1))) (EListLit (ELit (LInt 3)) (ELit (LInt 9)) (ELit (LInt 4)) (ELit (LInt 1))))) (ETuple (EVar "result") (EApp (EVar "reverse") (EUnOp "!" (EVar "seen"))))))))
(DProp false "maximumOn returns the first element holding the largest key" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "key") (ELam ((PVar "x")) (EBinOp "%" (EVar "x") (ELit (LInt 7))))) (DoExpr (EMatch (EApp (EDictApp "maximum") (EApp (EApp (EMethodRef "map") (EVar "key")) (EVar "xs"))) (arm (PCon "None") () (EApp (EVar "isNone") (EApp (EApp (EVar "maximumOn") (EVar "key")) (EVar "xs")))) (arm (PCon "Some" (PVar "m")) () (EApp (EApp (EMethodRef "eq") (EApp (EApp (EVar "maximumOn") (EVar "key")) (EVar "xs"))) (EApp (EApp (EDictApp "find") (ELam ((PVar "x")) (EBinOp "==" (EApp (EVar "key") (EVar "x")) (EVar "m")))) (EVar "xs"))))))))
(DProp false "minimumOn returns the first element holding the smallest key" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "key") (ELam ((PVar "x")) (EBinOp "%" (EVar "x") (ELit (LInt 7))))) (DoExpr (EMatch (EApp (EDictApp "minimum") (EApp (EApp (EMethodRef "map") (EVar "key")) (EVar "xs"))) (arm (PCon "None") () (EApp (EVar "isNone") (EApp (EApp (EVar "minimumOn") (EVar "key")) (EVar "xs")))) (arm (PCon "Some" (PVar "m")) () (EApp (EApp (EMethodRef "eq") (EApp (EApp (EVar "minimumOn") (EVar "key")) (EVar "xs"))) (EApp (EApp (EDictApp "find") (ELam ((PVar "x")) (EBinOp "==" (EApp (EVar "key") (EVar "x")) (EVar "m")))) (EVar "xs"))))))))
(DTest false "takeEnd and dropEnd split off the last n elements" (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ELit (LInt 3)) (ELit (LInt 4))) (EListLit (ELit (LInt 1)) (ELit (LInt 2))))) (ETuple (EApp (EApp (EVar "takeEnd") (ELit (LInt 2))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))) (EApp (EApp (EVar "dropEnd") (ELit (LInt 2))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))))))
(DTest false "takeEnd and dropEnd clamp when n is at least the length" (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ELit (LInt 1)) (ELit (LInt 2))) (EListLit) (EListLit (ELit (LInt 1)) (ELit (LInt 2))) (EListLit))) (ETuple (EApp (EApp (EVar "takeEnd") (ELit (LInt 2))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (EApp (EApp (EVar "dropEnd") (ELit (LInt 2))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (EApp (EApp (EVar "takeEnd") (ELit (LInt 9))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (EApp (EApp (EVar "dropEnd") (ELit (LInt 9))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)))))))
(DTest false "takeEnd and dropEnd with n of zero or below" (EApp (EApp (EVar "expectEqual") (ETuple (EListLit) (EListLit (ELit (LInt 1)) (ELit (LInt 2))) (EListLit) (EListLit (ELit (LInt 1)) (ELit (LInt 2))))) (ETuple (EApp (EApp (EVar "takeEnd") (ELit (LInt 0))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (EApp (EApp (EVar "dropEnd") (ELit (LInt 0))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (EApp (EApp (EVar "takeEnd") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 5)))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (EApp (EApp (EVar "dropEnd") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 5)))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)))))))
(DTest false "takeEnd and dropEnd clamp at the extremes of Int" (EApp (EApp (EVar "expectEqual") (ETuple (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int"))) (EListLit (ELit (LInt 1)) (ELit (LInt 2))) (EListLit (ELit (LInt 1)) (ELit (LInt 2))) (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int"))))) (ETuple (EApp (EApp (EVar "takeEnd") (EMethodRef "minBound")) (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (EApp (EApp (EVar "dropEnd") (EMethodRef "minBound")) (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (EApp (EApp (EVar "takeEnd") (EMethodRef "maxBound")) (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (EApp (EApp (EVar "dropEnd") (EMethodRef "maxBound")) (EListLit (ELit (LInt 1)) (ELit (LInt 2)))))))
(DTest false "takeEnd and dropEnd of an empty list are empty" (EApp (EApp (EVar "expectEqual") (ETuple (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int"))) (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int"))))) (ETuple (EApp (EApp (EVar "takeEnd") (ELit (LInt 3))) (EListLit)) (EApp (EApp (EVar "dropEnd") (ELit (LInt 3))) (EListLit)))))
(DProp false "dropEnd n ++ takeEnd n recovers the list" ((pp "n" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EApp (EMethodRef "eq") (EBinOp "++" (EApp (EApp (EVar "dropEnd") (EVar "n")) (EVar "xs")) (EApp (EApp (EVar "takeEnd") (EVar "n")) (EVar "xs")))) (EVar "xs")))
(DProp false "takeEnd n has min n length elements and is a suffix" ((pp "n" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "t") (EApp (EApp (EVar "takeEnd") (EVar "n")) (EVar "xs"))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EMethodRef "length") (EVar "t")) (EApp (EApp (EMethodRef "max") (ELit (LInt 0))) (EApp (EApp (EMethodRef "min") (EVar "n")) (EApp (EMethodRef "length") (EVar "xs"))))) (EApp (EApp (EMethodRef "eq") (EApp (EVar "reverse") (EApp (EApp (EVar "take") (EApp (EMethodRef "length") (EVar "t"))) (EApp (EVar "reverse") (EVar "xs"))))) (EVar "t"))))))
(DTest false "findLast returns the last match" (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 2))) (EVar "None") (EApp (EVar "Some") (ELit (LInt 5))))) (ETuple (EApp (EApp (EVar "findLast") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 3))))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))) (EApp (EApp (EVar "findLast") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 9))))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))) (EApp (EApp (EVar "findLast") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 4))))) (EListLit (ELit (LInt 5)))))))
(DTest false "findLast of an empty list is None" (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "findLast") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 0))))) (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int"))))))
(DTest false "findLast tries elements from the end and stops at the first match" (EBlock (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false true (PVar "p") (ELam ((PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "seen"))))) (DoExpr (EApp (EVar "isEven") (EVar "x")))))) (DoLet false false (PVar "result") (EApp (EApp (EVar "findLast") (EVar "p")) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 4))) (EListLit (ELit (LInt 5)) (ELit (LInt 4))))) (ETuple (EVar "result") (EApp (EVar "reverse") (EUnOp "!" (EVar "seen"))))))))
(DProp false "findLast agrees with the last of the matches" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EApp (EMethodRef "eq") (EApp (EApp (EVar "findLast") (ELam ((PVar "x")) (EBinOp "==" (EBinOp "%" (EVar "x") (ELit (LInt 3))) (ELit (LInt 0))))) (EVar "xs"))) (EApp (EVar "last") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "x")) (EBinOp "==" (EBinOp "%" (EVar "x") (ELit (LInt 3))) (ELit (LInt 0))))) (EVar "xs")))))
(DTest false "stripPrefix removes a matching prefix and refuses any other" (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (EListLit (ELit (LInt 3)))) (EVar "None") (EApp (EVar "Some") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EVar "Some") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (EVar "None"))) (ETuple (EApp (EApp (EVar "stripPrefix") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EApp (EVar "stripPrefix") (EListLit (ELit (LInt 2)))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EApp (EVar "stripPrefix") (EListLit)) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EApp (EVar "stripPrefix") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (EApp (EApp (EVar "stripPrefix") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)))))))
(DTest false "stripSuffix removes a matching suffix and refuses any other" (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (EListLit (ELit (LInt 1)))) (EVar "None") (EApp (EVar "Some") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EVar "Some") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (EVar "None"))) (ETuple (EApp (EApp (EVar "stripSuffix") (EListLit (ELit (LInt 2)) (ELit (LInt 3)))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EApp (EVar "stripSuffix") (EListLit (ELit (LInt 2)))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EApp (EVar "stripSuffix") (EListLit)) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EApp (EVar "stripSuffix") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (EApp (EApp (EVar "stripSuffix") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EListLit (ELit (LInt 2)) (ELit (LInt 3)))))))
(DTest false "stripPrefix and stripSuffix of an empty list" (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (EVar "None") (EApp (EVar "Some") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (EVar "None"))) (ETuple (EApp (EApp (EVar "stripPrefix") (EListLit)) (EListLit)) (EApp (EApp (EVar "stripPrefix") (EListLit (ELit (LInt 1)))) (EListLit)) (EApp (EApp (EVar "stripSuffix") (EListLit)) (EListLit)) (EApp (EApp (EVar "stripSuffix") (EListLit (ELit (LInt 1)))) (EListLit)))))
(DProp false "stripPrefix of the first n elements leaves the rest" ((pp "n" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EApp (EMethodRef "eq") (EApp (EApp (EVar "stripPrefix") (EApp (EApp (EVar "take") (EVar "n")) (EVar "xs"))) (EVar "xs"))) (EApp (EVar "Some") (EApp (EApp (EVar "drop") (EVar "n")) (EVar "xs")))))
(DProp false "stripSuffix of the last n elements leaves the rest" ((pp "n" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EApp (EMethodRef "eq") (EApp (EApp (EVar "stripSuffix") (EApp (EApp (EVar "takeEnd") (EVar "n")) (EVar "xs"))) (EVar "xs"))) (EApp (EVar "Some") (EApp (EApp (EVar "dropEnd") (EVar "n")) (EVar "xs")))))
(DProp false "stripPrefix succeeds exactly when startsWith holds" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "isSome") (EApp (EApp (EVar "stripPrefix") (EVar "xs")) (EVar "ys"))) (EApp (EApp (EVar "startsWith") (EVar "xs")) (EVar "ys"))))
(DProp false "stripSuffix succeeds exactly when endsWith holds" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "isSome") (EApp (EApp (EVar "stripSuffix") (EVar "xs")) (EVar "ys"))) (EApp (EApp (EVar "endsWith") (EVar "xs")) (EVar "ys"))))
(DTest false "combinations lists the choices in order" (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (EListLit (ELit (LInt 1)) (ELit (LInt 2))) (EListLit (ELit (LInt 1)) (ELit (LInt 3))) (EListLit (ELit (LInt 2)) (ELit (LInt 3)))) (EListLit (EListLit (ELit (LInt 1))) (EListLit (ELit (LInt 2))) (EListLit (ELit (LInt 3)))) (EListLit (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EListLit (EListLit)) (EAnnot (EListLit) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int")))))) (ETuple (EApp (EApp (EVar "combinations") (ELit (LInt 2))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EApp (EVar "combinations") (ELit (LInt 1))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EApp (EVar "combinations") (ELit (LInt 3))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EApp (EVar "combinations") (ELit (LInt 0))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EApp (EVar "combinations") (ELit (LInt 4))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))))))
(DTest false "combinations of an empty list" (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (EListLit)) (EAnnot (EListLit) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int")))))) (ETuple (EApp (EApp (EVar "combinations") (ELit (LInt 0))) (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EApp (EVar "combinations") (ELit (LInt 1))) (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))))))
(DTest false "combinations with a negative k is empty" (EApp (EApp (EVar "expectEqual") (EAnnot (EListLit) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int"))))) (EApp (EApp (EVar "combinations") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (EListLit (ELit (LInt 1)) (ELit (LInt 2))))))
(DTest false "combinations with k beyond the length returns at once on a long list" (EApp (EApp (EVar "expectEqual") (EAnnot (EListLit) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int"))))) (EApp (EApp (EVar "combinations") (ELit (LInt 50))) (EApp (EApp (EVar "take") (ELit (LInt 40))) (ERangeList (ELit (LInt 0)) (ELit (LInt 100)) false)))))
(DTypeSig false "choose" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "choose" ((PVar "n") (PVar "k")) (EIf (EBinOp "||" (EBinOp "<" (EVar "k") (ELit (LInt 0))) (EBinOp ">" (EVar "k") (EVar "n"))) (ELit (LInt 0)) (EIf (EBinOp "==" (EVar "k") (ELit (LInt 0))) (ELit (LInt 1)) (EIf (EVar "otherwise") (EBinOp "+" (EApp (EApp (EVar "choose") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EApp (EApp (EVar "choose") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "k"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DProp false "combinations counts n choose k and each has k elements" ((pp "n" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "ys") (EApp (EApp (EVar "take") (ELit (LInt 8))) (EVar "xs"))) (DoLet false false (PVar "k") (EBinOp "%" (EApp (EMethodRef "abs") (EVar "n")) (ELit (LInt 10)))) (DoLet false false (PVar "cs") (EApp (EApp (EVar "combinations") (EVar "k")) (EVar "ys"))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EMethodRef "length") (EVar "cs")) (EApp (EApp (EVar "choose") (EApp (EMethodRef "length") (EVar "ys"))) (EVar "k"))) (EApp (EApp (EDictApp "all") (ELam ((PVar "c")) (EBinOp "==" (EApp (EMethodRef "length") (EVar "c")) (EVar "k")))) (EVar "cs"))))))
(DProp false "combinations are the subsequences of length k, in order" ((pp "n" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "ys") (EApp (EApp (EVar "take") (ELit (LInt 7))) (EVar "xs"))) (DoLet false false (PVar "k") (EBinOp "%" (EApp (EMethodRef "abs") (EVar "n")) (ELit (LInt 9)))) (DoExpr (EApp (EApp (EMethodRef "eq") (EApp (EVar "sort") (EApp (EApp (EVar "combinations") (EVar "k")) (EVar "ys")))) (EApp (EVar "sort") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "s")) (EBinOp "==" (EApp (EMethodRef "length") (EVar "s")) (EVar "k")))) (EApp (EVar "subsequences") (EVar "ys"))))))))
(DTest false "adjustAt applies the function at an index in range" (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ELit (LInt 10)) (ELit (LInt 2)) (ELit (LInt 3))) (EListLit (ELit (LInt 1)) (ELit (LInt 20)) (ELit (LInt 3))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 30))))) (ETuple (EApp (EApp (EApp (EVar "adjustAt") (ELam ((PVar "$sec$s")) (EBinOp "*" (EVar "$sec$s") (ELit (LInt 10))))) (ELit (LInt 0))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EApp (EApp (EVar "adjustAt") (ELam ((PVar "$sec$s")) (EBinOp "*" (EVar "$sec$s") (ELit (LInt 10))))) (ELit (LInt 1))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EApp (EApp (EVar "adjustAt") (ELam ((PVar "$sec$s")) (EBinOp "*" (EVar "$sec$s") (ELit (LInt 10))))) (ELit (LInt 2))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))))))
(DTest false "adjustAt leaves the list as it is for an index out of range" (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ELit (LInt 1)) (ELit (LInt 2))) (EListLit (ELit (LInt 1)) (ELit (LInt 2))) (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int"))))) (ETuple (EApp (EApp (EApp (EVar "adjustAt") (ELam ((PVar "$sec$s")) (EBinOp "*" (EVar "$sec$s") (ELit (LInt 10))))) (ELit (LInt 2))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (EApp (EApp (EApp (EVar "adjustAt") (ELam ((PVar "$sec$s")) (EBinOp "*" (EVar "$sec$s") (ELit (LInt 10))))) (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (EApp (EApp (EApp (EVar "adjustAt") (ELam ((PVar "$sec$s")) (EBinOp "*" (EVar "$sec$s") (ELit (LInt 10))))) (ELit (LInt 0))) (EListLit)))))
(DTest false "adjustAt calls the function once in range and not at all out of range" (EBlock (DoLet false false (PVar "calls") (EAnnot (EApp (EVar "Ref") (ELit (LInt 0))) (TyApp (TyCon "Ref") (TyCon "Int")))) (DoLet false true (PVar "f") (ELam ((PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1))))) (DoExpr (EBinOp "+" (EVar "x") (ELit (LInt 1))))))) (DoLet false false (PVar "inRange") (EApp (EApp (EApp (EVar "adjustAt") (EVar "f")) (ELit (LInt 1))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (DoLet false false (PVar "afterIn") (EUnOp "!" (EVar "calls"))) (DoLet false false (PVar "outOfRange") (EApp (EApp (EApp (EVar "adjustAt") (EVar "f")) (ELit (LInt 9))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ELit (LInt 1)) (ELit (LInt 3)) (ELit (LInt 3))) (ELit (LInt 1)) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))) (ELit (LInt 1)))) (ETuple (EVar "inRange") (EVar "afterIn") (EVar "outOfRange") (EUnOp "!" (EVar "calls")))))))
(DProp false "adjustAt agrees with mapping over the index" ((pp "i" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EApp (EMethodRef "eq") (EApp (EApp (EApp (EVar "adjustAt") (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (ELit (LInt 7))))) (EVar "i")) (EVar "xs"))) (EApp (EApp (EVar "mapWithIndex") (ELam ((PVar "j") (PVar "x")) (EIf (EBinOp "==" (EVar "j") (EVar "i")) (EBinOp "+" (EVar "x") (ELit (LInt 7))) (EVar "x")))) (EVar "xs"))))
(DTest false "partition asks the predicate of the elements from first to last" (EBlock (DoLet false false (PVar "asked") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false true (PVar "p") (ELam ((PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "asked")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "asked"))))) (DoExpr (EBinOp ">" (EVar "x") (ELit (LInt 1))))))) (DoLet false false (PVar "parts") (EApp (EApp (EVar "partition") (EVar "p")) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ETuple (EListLit (ELit (LInt 2)) (ELit (LInt 3))) (EListLit (ELit (LInt 1)))) (EListLit (ELit (LInt 3)) (ELit (LInt 2)) (ELit (LInt 1))))) (ETuple (EVar "parts") (EUnOp "!" (EVar "asked")))))))
