# META
source_lines=683
stages=DESUGAR,MARK
# SOURCE
-- Tests for `stdlib/hash_map.mdk`: the `Foldable` `foldUntil`, and the
-- operations that combine, filter and map whole tables.
--
-- The order a table visits its values in is unspecified, so the `foldUntil`
-- rows compare against `toList` of the same table, and the other rows read a
-- table through `display`, which orders by key, or through `sortedEntries`.
-- The last rows run each new operation on 12,000 entries, the size the module
-- promises to handle under `medaka run`.

import hash_map as HM
import list.{reverse, sort, sortOn}
import map as M
import test.{Expectation, expectAll, expectEqual, expectNone, expectFalse, fail}

prop "foldUntil on a HashMap calls f on what foldUntil on its toList calls f on" (xs : List Int) (limit : Int) =
  let m = HM.fromList (map (x => (x, x * 2)) xs)
  let seenReal : Ref (List Int) = Ref []
  let seenModel : Ref (List Int) = Ref []
  let stepWith =
    seen acc x =>
      seen := x :: !seen
      if acc + x > limit then Break (acc * 1000 + x) else Continue (acc + x)
  let real = foldUntil (stepWith seenReal) 0 m
  let model = foldUntil (stepWith seenModel) 0 (toList m)
  real == model && !seenReal == !seenModel

test "foldUntil on a HashMap that never breaks visits every value in toList order" =
  let m = HM.fromList (map (x => (x, x + 1000)) [0..=300])
  let seen : Ref (List Int) = Ref []
  let visit =
    n x =>
      seen := !seen ++ [x]
      Continue (n + 1)
  let count = foldUntil visit 0 m
  expectEqual (301, toList m) (count, !seen)

test "foldUntil on a HashMap that breaks at the first element visits exactly one" =
  let m = HM.fromList (map (x => (x, x + 1000)) [0..=300])
  match toList m
    [] => fail "the table built from [0..=300] has no first value"
    first :: _ =>
      let seen : Ref (List Int) = Ref []
      let breakFirst =
        _ x =>
          seen := x :: !seen
          Break x
      let result = foldUntil breakFirst 0 m
      expectEqual (first, [first]) (result, !seen)

test "any on a HashMap of 10,000 elements that misses returns False" =
  let m = HM.fromList (map (x => (x, x)) [1..10000])
  expectFalse (any (== -1) m)

test "foldUntil on an empty HashMap is the seed" =
  expectEqual
    7
    (foldUntil (_ x => Break x) 7 (HM.fromList ([] : List (Int, Int))))

-- # Reading a table

sortedEntries : HM.HashMap Int Int -> List (Int, Int)
sortedEntries m = sortOn fst (HM.entries m)

firstTable : Unit -> HM.HashMap Int Int
firstTable _ = HM.fromList [(1, 10), (2, 20), (3, 30)]

secondTable : Unit -> HM.HashMap Int Int
secondTable _ = HM.fromList [(2, 200), (3, 300), (4, 400)]

-- Changes a table in all three ways: an overwrite, an addition, a deletion.
scribble : HM.HashMap Int Int -> Unit
scribble m =
  HM.insertInPlace 1 (-1) m
  HM.insertInPlace 100 100 m
  HM.deleteInPlace 2 m

-- # Single-key operations

test "insertWithInPlace gives the function the new value first and the old value second" =
  let m = HM.fromList [(2, 200)]
  HM.insertWithInPlace (new old => new * 1000 + old) 2 7 m
  expectEqual (Some 7200) (HM.get 2 m)

test "insertWithInPlace on an absent key stores the new value and grows the table" =
  let m = HM.fromList [(2, 200)]
  HM.insertWithInPlace (new old => new * 1000 + old) 5 7 m
  expectEqual (2, Some 7) (HM.size m, HM.get 5 m)

test "insertWithInPlace on a present key leaves the size alone" =
  let m = HM.fromList [(2, 200)]
  HM.insertWithInPlace (-) 2 7 m
  expectEqual (1, Some (-193)) (HM.size m, HM.get 2 m)

test "adjustInPlace replaces the value at a present key" =
  let m = HM.fromList [(1, 10), (2, 20)]
  HM.adjustInPlace (* 3) 2 m
  expectEqual "HashMap { 1 => 10, 2 => 60 }" (display m)

test "adjustInPlace on an absent key changes neither the size nor the rendering" =
  let m = HM.fromList [(1, 10), (2, 20)]
  let before = display m
  HM.adjustInPlace (* 3) 9 m
  expectEqual (2, before) (HM.size m, display m)

prop "insertWithInPlace agrees with map.insertWith" (xs : List (Int, Int)) (k : Int) (v : Int) =
  let m = HM.fromList xs
  HM.insertWithInPlace (new old => new * 7 - old) k v m
  sortedEntries m
    == M.entries (M.insertWith (new old => new * 7 - old) k v (M.fromList xs))

prop "adjustInPlace agrees with map.adjust" (xs : List (Int, Int)) (k : Int) =
  let m = HM.fromList xs
  HM.adjustInPlace (v => v * 7 + 1) k m
  sortedEntries m == M.entries (M.adjust (v => v * 7 + 1) k (M.fromList xs))

-- # Singleton

test "singleton holds one entry" =
  expectEqual "HashMap { 4 => 40 }" (display (HM.singleton 4 40))

test "two singletons of the same entry share nothing" =
  let a = HM.singleton 4 40
  let b = HM.singleton 4 40
  scribble a
  expectEqual "HashMap { 4 => 40 }" (display b)

-- # Combining

test "union keeps the first table's value on a shared key" =
  expectEqual
    "HashMap { 1 => 10, 2 => 20, 3 => 30, 4 => 400 }"
    (display (HM.union (firstTable ()) (secondTable ())))

test "unionWith calls the function with the first table's value first" =
  expectEqual
    "HashMap { 1 => 10, 2 => -180, 3 => -270, 4 => 400 }"
    (display (HM.unionWith (-) (firstTable ()) (secondTable ())))

test "difference keeps the entries of the first table whose key is absent from the second" =
  expectEqual
    "HashMap { 1 => 10 }"
    (display (HM.difference (firstTable ()) (secondTable ())))

test "difference accepts a second table with another value type" =
  let names = HM.fromList [(2, "two"), (9, "nine")]
  expectEqual
    "HashMap { 1 => 10, 3 => 30 }"
    (display (HM.difference (firstTable ()) names))

test "intersectionWith calls the function with the first table's value first" =
  expectEqual
    "HashMap { 2 => -180, 3 => -270 }"
    (display (HM.intersectionWith (-) (firstTable ()) (secondTable ())))

test "intersectionWith may change the value type" =
  let names = HM.fromList [(2, "two"), (9, "nine")]
  expectEqual
    (Some "20:two")
    (HM.get 2 (HM.intersectionWith (n s => "\{n}:\{s}") (firstTable ()) names))

-- Mutating either argument leaves the result alone, and mutating the result
-- leaves both arguments alone.
expectFreshBinary : (HM.HashMap Int Int -> HM.HashMap Int Int -> HM.HashMap Int Int) ->
  Expectation
expectFreshBinary op =
  let a = firstTable ()
  let b = secondTable ()
  let r = op a b
  let before = display r
  scribble a
  scribble b
  let a2 = firstTable ()
  let b2 = secondTable ()
  let r2 = op a2 b2
  scribble r2
  expectAll [
    expectEqual before (display r),
    expectEqual (display (firstTable ())) (display a2),
    expectEqual (display (secondTable ())) (display b2),
  ]

test "union shares no mutable cell with either argument" =
  expectFreshBinary HM.union

test "unionWith shares no mutable cell with either argument" =
  expectFreshBinary (HM.unionWith (+))

test "difference shares no mutable cell with either argument" =
  expectFreshBinary HM.difference

test "intersectionWith shares no mutable cell with either argument" =
  expectFreshBinary (HM.intersectionWith (+))

prop "union agrees with map.union" (xs : List (Int, Int)) (ys : List (Int, Int)) =
  sortedEntries (HM.union (HM.fromList xs) (HM.fromList ys))
    == M.entries (M.union (M.fromList xs) (M.fromList ys))

prop "unionWith agrees with map.unionWith" (xs : List (Int, Int)) (ys : List (Int, Int)) =
  sortedEntries
      (HM.unionWith (x y => x * 3 - y) (HM.fromList xs) (HM.fromList ys))
    == M.entries
      (M.unionWith (x y => x * 3 - y) (M.fromList xs) (M.fromList ys))

prop "difference agrees with map.difference" (xs : List (Int, Int)) (ys : List (Int, Int)) =
  sortedEntries (HM.difference (HM.fromList xs) (HM.fromList ys))
    == M.entries (M.difference (M.fromList xs) (M.fromList ys))

prop "intersectionWith agrees with map.intersectionWith" (xs : List (Int, Int)) (ys : List (Int, Int)) =
  sortedEntries
      (HM.intersectionWith (x y => x * 3 - y) (HM.fromList xs) (HM.fromList ys))
    == M.entries
      (M.intersectionWith (x y => x * 3 - y) (M.fromList xs) (M.fromList ys))

-- # Filtering and mapping

test "filterWithKey keeps the entries the predicate accepts" =
  let m = HM.fromList (map (i => (i, i * 10)) [1..=20])
  let kept = HM.filterWithKey (k v => k % 3 == 0 && v > 100) m
  expectEqual [(12, 120), (15, 150), (18, 180)] (sortedEntries kept)

test "mapWithKey rewrites each value from its key and value" =
  expectEqual
    "HashMap { 1 => 11, 2 => 22, 3 => 33 }"
    (display (HM.mapWithKey (+) (firstTable ())))

test "mapWithKey may change the value type" =
  expectEqual
    (Some "2:20")
    (HM.get 2 (HM.mapWithKey (k v => "\{k}:\{v}") (firstTable ())))

test "filterWithKey draws once per entry and calls the predicate once per entry" =
  let m = HM.fromList (map (i => (i, i * 10)) [1..=50])
  let visits : Ref (List Int) = Ref []
  let kept =
    HM.filterWithKey
      (k _ =>
        let zero = randomInt 0 0
        visits := k :: !visits
        k % 2 == zero)
      m
  expectAll [
    expectEqual [1..=50] (sort !visits),
    expectEqual 25 (HM.size kept),
    expectEqual (Some 40) (HM.get 4 kept),
    expectNone (HM.get 5 kept),
  ]

test "mapWithKey draws once per entry and calls the function once per entry" =
  let m = HM.fromList (map (i => (i, i * 10)) [1..=50])
  let visits : Ref (List Int) = Ref []
  let out =
    HM.mapWithKey
      (k v =>
        let zero = randomInt 0 0
        visits := k :: !visits
        v + zero)
      m
  expectAll [
    expectEqual [1..=50] (sort !visits),
    expectEqual (sortedEntries m) (sortedEntries out),
  ]

-- Mutating the argument leaves the result alone, and mutating the result
-- leaves the argument alone.
expectFreshUnary : (HM.HashMap Int Int -> HM.HashMap Int Int) -> Expectation
expectFreshUnary op = expectFreshBinary (a _ => op a)

test "filterWithKey shares no mutable cell with its argument" =
  expectFreshUnary (HM.filterWithKey (k _ => k > 1))

test "mapWithKey shares no mutable cell with its argument" =
  expectFreshUnary (HM.mapWithKey (_ v => v + 1))

-- # A callback that writes the argument
--
-- Each row passes a callback that writes to the table it was called on, once
-- per entry. The result must hold the three entries present at the call, its
-- `size` must be its entry count, and the callback must run three times.

-- Adds one entry beside `k`.
addBeside : HM.HashMap Int Int -> Int -> Unit
addBeside m k = HM.insertInPlace (k + 100) 0 m

-- Adds 100 entries, enough to resize a table of three.
addHundred : HM.HashMap Int Int -> Unit
addHundred m = forEachUpTo 100 (i => HM.insertInPlace (1000 + i) 0 m)

test "mapWithKey of a callback that writes its argument maps the entries present at the call" =
  let m = HM.fromList [(1, 1), (2, 2), (3, 3)]
  let visits : Ref Int = Ref 0
  let r =
    HM.mapWithKey
      (k v =>
        visits := !visits + 1
        addBeside m k
        v * 10)
      m
  expectEqual
    (3, [(1, 10), (2, 20), (3, 30)], True, 3)
    (HM.size r, sortedEntries r, r == HM.fromList (HM.entries r), !visits)

test "mapWithKey of a callback that resizes its argument maps the entries present at the call" =
  let m = HM.fromList [(1, 1), (2, 2), (3, 3)]
  let visits : Ref Int = Ref 0
  let r =
    HM.mapWithKey
      (_ v =>
        visits := !visits + 1
        addHundred m
        v * 10)
      m
  expectEqual
    (3, [(1, 10), (2, 20), (3, 30)], True, 3)
    (HM.size r, sortedEntries r, r == HM.fromList (HM.entries r), !visits)

test "filterWithKey of a callback that writes its argument filters the entries present at the call" =
  let m = HM.fromList [(1, 1), (2, 2), (3, 3)]
  let visits : Ref Int = Ref 0
  let r =
    HM.filterWithKey
      (k _ =>
        visits := !visits + 1
        addBeside m k
        True)
      m
  expectEqual
    (3, [(1, 1), (2, 2), (3, 3)], True, 3)
    (HM.size r, sortedEntries r, r == HM.fromList (HM.entries r), !visits)

test "filterWithKey of a callback that resizes its argument filters the entries present at the call" =
  let m = HM.fromList [(1, 1), (2, 2), (3, 3)]
  let visits : Ref Int = Ref 0
  let r =
    HM.filterWithKey
      (_ _ =>
        visits := !visits + 1
        addHundred m
        True)
      m
  expectEqual
    (3, [(1, 1), (2, 2), (3, 3)], True, 3)
    (HM.size r, sortedEntries r, r == HM.fromList (HM.entries r), !visits)

test "filterWithKey of nothing and of everything" = expectAll [
  expectEqual 0 (HM.size (HM.filterWithKey (_ _ => False) (firstTable ()))),
  expectEqual
    (display (firstTable ()))
    (display (HM.filterWithKey (_ _ => True) (firstTable ()))),
]

prop "filterWithKey agrees with map.filterWithKey" (xs : List (Int, Int)) =
  sortedEntries (HM.filterWithKey (k v => isEven (k + v)) (HM.fromList xs))
    == M.entries (M.filterWithKey (k v => isEven (k + v)) (M.fromList xs))

prop "mapWithKey agrees with map.mapWithKey" (xs : List (Int, Int)) =
  sortedEntries (HM.mapWithKey (k v => k * 3 + v) (HM.fromList xs))
    == M.entries (M.mapWithKey (k v => k * 3 + v) (M.fromList xs))

prop "a filtered table counts the entries it kept" (xs : List (Int, Int)) =
  let kept = HM.filterWithKey (k _ => k % 3 == 0) (HM.fromList xs)
  HM.size kept == length (HM.entries kept)

-- # At 12,000 entries
--
-- `fromList` of 12,000 entries returns under `medaka run`; each new operation
-- is held to the same size. The tables below pass several bucket-array
-- doublings, so the rows cover the resize path as well as the operation.

big : Int
big = 12000

-- Calls `f` on 1, 2, ..., n.
forEachUpTo : Int -> (Int -> Unit) -> Unit
forEachUpTo n f = go 1
  where
    go i =
      if i <= n then
        f i
        go (i + 1)

bigTable : Int -> HM.HashMap Int Int
bigTable v = HM.fromList (map (i => (i, v)) [1..=big])

-- The sum of the values.
total : HM.HashMap Int Int -> Int
total m = fold (+) 0 m

test "singleton at 12,000 keys returns a table of one entry each time" =
  let counted : Ref Int = Ref 0
  forEachUpTo big (i => counted := !counted + HM.size (HM.singleton i i))
  expectEqual big !counted

test "insertWithInPlace at 12,000 keys combines on the second pass" =
  let m = HM.new ()
  forEachUpTo big (i => HM.insertWithInPlace (+) i 1 m)
  forEachUpTo big (i => HM.insertWithInPlace (+) i 1 m)
  expectEqual (big, 2 * big) (HM.size m, total m)

test "adjustInPlace at 12,000 keys changes every value" =
  let m = bigTable 1
  forEachUpTo big (i => HM.adjustInPlace (+ i) i m)
  expectEqual (big, big + big * (big + 1) / 2) (HM.size m, total m)

test "union of two tables of 12,000 entries sharing every key" =
  let u = HM.union (bigTable 1) (bigTable 2)
  expectEqual (big, big) (HM.size u, total u)

test "union of two disjoint halves of 12,000 entries" =
  let lower = HM.fromList (map (i => (i, 1)) [1..=big / 2])
  let upper = HM.fromList (map (i => (i, 2)) [big / 2 + 1..=big])
  let u = HM.union lower upper
  expectEqual (big, big / 2 * 3) (HM.size u, total u)

test "unionWith of two tables of 12,000 entries sharing every key" =
  let u = HM.unionWith (x y => x * 10 + y) (bigTable 1) (bigTable 2)
  expectEqual (big, 12 * big) (HM.size u, total u)

test "difference of 12,000 entries by 6,000 of them" =
  let evens = HM.fromList (map (i => (i * 2, "even")) [1..=big / 2])
  let d = HM.difference (bigTable 1) evens
  expectEqual (big / 2, big / 2) (HM.size d, total d)

test "intersectionWith of two tables of 12,000 entries sharing every key" =
  let r = HM.intersectionWith (x y => x * 10 + y) (bigTable 1) (bigTable 2)
  expectEqual (big, 12 * big) (HM.size r, total r)

test "filterWithKey of 12,000 entries keeps the even keys" =
  let kept = HM.filterWithKey (k _ => isEven k) (bigTable 1)
  expectEqual (big / 2, big / 2) (HM.size kept, total kept)

test "mapWithKey of 12,000 entries rewrites every value" =
  let out = HM.mapWithKey (+) (bigTable 1)
  expectEqual (big, big + big * (big + 1) / 2) (HM.size out, total out)

-- # Effectful callbacks

-- Each callback sleeps for no time, which gives it an effect its type shows.

test "insertWithInPlace and adjustInPlace run an effectful function once, on the stored value" =
  let calls : Ref (List Int) = Ref []
  let noting v =
    sleepMs 0
    calls := v :: !calls
    v + 1
  let m = HM.fromList [(1, 1)]
  HM.insertWithInPlace (new old => noting old + new) 1 5 m
  HM.adjustInPlace noting 1 m
  HM.adjustInPlace noting 2 m
  expectEqual (Some 8, [7, 1]) (HM.get 1 m, !calls)

test "unionWith and intersectionWith run an effectful function once per shared key" =
  let seen : Ref (List Int) = Ref []
  let noting a b =
    sleepMs 0
    seen := a :: !seen
    a + b
  let a = HM.fromList [(1, 1), (2, 2), (3, 3)]
  let b = HM.fromList [(2, 20), (3, 30), (4, 40)]
  let both = HM.intersectionWith noting a b
  let afterIntersection = sort !seen
  let either = HM.unionWith noting a b
  expectEqual
    (
      [(2, 22), (3, 33)],
      [2, 3],
      [(1, 1), (2, 22), (3, 33), (4, 40)],
      [2, 2, 3, 3],
    )
    (
      sort (HM.entries both),
      afterIntersection,
      sort (HM.entries either),
      sort !seen,
    )

-- # foldWithKey

test "foldWithKey of an empty table is the starting value" =
  expectEqual 7 (HM.foldWithKey (acc k v => acc + k + v) 7 (HM.fromList []))

test "foldWithKey gives each key with its own value" =
  let m = HM.fromList [(1, 10), (2, 20), (3, 30)]
  expectEqual
    [(1, 10), (2, 20), (3, 30)]
    (sort (HM.foldWithKey (acc k v => (k, v) :: acc) [] m))

test "foldWithKey visits the entries in the order of entries" =
  let m = HM.fromList (map (i => (i * 7919, i)) [0..200])
  expectEqual
    (HM.entries m)
    (reverse (HM.foldWithKey (acc k v => (k, v) :: acc) [] m))

prop "foldWithKey sums what a fold over entries sums" (xs : List Int) =
  let m = HM.fromList (map (x => (x, x * 3)) xs)
  HM.foldWithKey (acc k v => acc + k - v) 0 m
    == fold (acc (k, v) => acc + k - v) 0 (HM.entries m)

test "foldWithKey runs an effectful function once per entry" =
  let seen : Ref (List Int) = Ref []
  let noting acc k v =
    sleepMs 0
    seen := k :: !seen
    acc + v
  let total = HM.foldWithKey noting 0 (HM.fromList [(1, 10), (2, 20), (3, 30)])
  expectEqual (60, [1, 2, 3]) (total, sort !seen)

test "foldWithKey is given the entries the table had when the call began" =
  let m = HM.fromList [(1, 10), (2, 20)]
  let adding acc k v =
    HM.insertInPlace (k + 100) v m
    HM.deleteInPlace 2 m
    k :: acc
  expectEqual
    ([1, 2], [(1, 10), (101, 10), (102, 20)])
    (sort (HM.foldWithKey adding [] m), sort (HM.entries m))

-- # alterInPlace, clearInPlace and fromListWith

test "alterInPlace on an absent key can insert" =
  let m = HM.fromList [(1, 10)]
  HM.alterInPlace (_ => Some 5) 2 m
  expectEqual [(1, 10), (2, 5)] (sortedEntries m)

test "alterInPlace on an absent key with None leaves the table alone" =
  let m = HM.fromList [(1, 10)]
  HM.alterInPlace (_ => None) 2 m
  expectEqual [(1, 10)] (sortedEntries m)

test "alterInPlace on a present key can change or delete" =
  let changed = HM.fromList [(1, 10), (2, 20)]
  let deleted = HM.fromList [(1, 10), (2, 20)]
  HM.alterInPlace (o => map (+ 1) o) 1 changed
  HM.alterInPlace (_ => None) 1 deleted
  expectEqual
    ([(1, 11), (2, 20)], [(2, 20)], 1)
    (sortedEntries changed, sortedEntries deleted, HM.size deleted)

test "alterInPlace on an empty table with None keeps it empty" =
  let m : HM.HashMap Int Int = HM.new ()
  HM.alterInPlace (_ => None) 1 m
  expectEqual 0 (HM.size m)

test "alterInPlace calls the function once, with the old value or None" =
  let seen : Ref (List (Option Int)) = Ref []
  let step o =
    sleepMs 0
    seen := o :: !seen
    o
  let m = HM.fromList [(1, 10)]
  HM.alterInPlace step 1 m
  HM.alterInPlace step 2 m
  expectEqual ([(1, 10)], [None, Some 10]) (sortedEntries m, !seen)

prop "alterInPlace agrees with map.alter" (xs : List (Int, Int)) (k : Int) (v : Int) =
  let m = HM.fromList xs
  HM.alterInPlace (o => if isSome o then None else Some v) k m
  sortedEntries m
    == M.entries
      (M.alter (o => if isSome o then None else Some v) k (M.fromList xs))

test "clearInPlace empties a table" =
  let m = HM.fromList [(1, 10), (2, 20)]
  HM.clearInPlace m
  expectEqual (0, True, None : Option Int) (HM.size m, HM.isEmpty m, HM.get 1 m)

test "clearInPlace on an empty table changes nothing" =
  let m : HM.HashMap Int Int = HM.new ()
  HM.clearInPlace m
  expectEqual 0 (HM.size m)

test "a table works again after clearInPlace" =
  let m = HM.fromList (map (i => (i, i)) [1..=100])
  HM.clearInPlace m
  HM.insertInPlace 1 5 m
  HM.insertInPlace 2 6 m
  expectEqual [(1, 5), (2, 6)] (sortedEntries m)

test "a table grows past its starting capacity after clearInPlace" =
  let m = HM.fromList (map (i => (i, i)) [1..=100])
  HM.clearInPlace m
  each (i => HM.insertInPlace i i m) [1..=200]
  expectEqual (200, Some 150) (HM.size m, HM.get 150 m)

test "clearInPlace leaves a union's result untouched" =
  let a = HM.fromList [(1, 10)]
  let u = HM.union a (HM.fromList [(2, 20)])
  HM.clearInPlace a
  expectEqual [(1, 10), (2, 20)] (sortedEntries u)

test "fromListWith of an empty list is an empty table" =
  expectEqual 0 (HM.size (HM.fromListWith (+) ([] : List (Int, Int))))

test "fromListWith of one pair is that pair" =
  expectEqual [(1, 7)] (sortedEntries (HM.fromListWith (+) [(1, 7)]))

test "fromListWith gives the function the later value first, as insertWithInPlace does" =
  let m =
    HM.fromListWith
      (new old => new * 100 + old)
      [(1, 1), (2, 5), (1, 2), (1, 3)]
  expectEqual [(1, 501), (2, 5)] (sortedEntries m)

prop "fromListWith agrees with map.fromListWith" (xs : List (Int, Int)) =
  sortedEntries (HM.fromListWith (n o => n * 3 - o) xs)
    == M.entries (M.fromListWith (n o => n * 3 - o) xs)

-- # getOrInsertWithInPlace

test "getOrInsertWithInPlace on a present key answers the stored value and does not call the function" =
  let m = HM.fromList [(1, 10)]
  let calls : Ref Int = Ref 0
  let v =
    HM.getOrInsertWithInPlace
      (k =>
        calls := !calls + 1
        k * 100)
      1
      m
  expectEqual (10, 0, [(1, 10)]) (v, !calls, sortedEntries m)

test "getOrInsertWithInPlace on an absent key stores the function's result and answers it" =
  let m = HM.fromList [(1, 10)]
  let v = HM.getOrInsertWithInPlace (* 100) 2 m
  expectEqual (200, 2, [(1, 10), (2, 200)]) (v, HM.size m, sortedEntries m)

test "getOrInsertWithInPlace computes a key once across calls" =
  let m : HM.HashMap Int Int = HM.new ()
  let calls : Ref (List Int) = Ref []
  let noting k =
    sleepMs 0
    calls := k :: !calls
    k + 1
  let first = HM.getOrInsertWithInPlace noting 5 m
  let second = HM.getOrInsertWithInPlace noting 5 m
  let other = HM.getOrInsertWithInPlace noting 6 m
  expectEqual ([6, 6, 7], [6, 5]) ([first, second, other], !calls)

test "getOrInsertWithInPlace keeps its result when the function resizes the table" =
  let m = HM.fromList [(1, 1), (2, 2), (3, 3)]
  let v =
    HM.getOrInsertWithInPlace
      (k =>
        addHundred m
        k * 10)
      4
      m
  expectEqual
    (40, Some 40, 104, True)
    (v, HM.get 4 m, HM.size m, m == HM.fromList (HM.entries m))

test "getOrInsertWithInPlace replaces a value the function stored at the same key" =
  let m : HM.HashMap Int Int = HM.new ()
  let v =
    HM.getOrInsertWithInPlace
      (k =>
        HM.insertInPlace k 1 m
        2)
      7
      m
  expectEqual (2, [(7, 2)]) (v, sortedEntries m)

-- Fibonacci with the table as its memo: the function given for `n` calls
-- back into the same table for `n - 1` and `n - 2`.
memoFib : HM.HashMap Int Int -> Int -> Int
memoFib memo n =
  if n < 2 then
    n
  else
    HM.getOrInsertWithInPlace
      (k => memoFib memo (k - 1) + memoFib memo (k - 2))
      n
      memo

test "getOrInsertWithInPlace memoizes a function that recurs into the same table" =
  let memo : HM.HashMap Int Int = HM.new ()
  expectEqual (12586269025, 49) (memoFib memo 50, HM.size memo)

prop "getOrInsertWithInPlace agrees with a map that inserts when the key is absent" (xs : List (Int, Int)) (k : Int) =
  let m = HM.fromList xs
  let model = M.fromList xs
  let v = HM.getOrInsertWithInPlace (+ 1) k m
  let expected = M.getOr (k + 1) k model
  v == expected && sortedEntries m == M.entries (M.insert k expected model)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("hash_map") "HM"))
(DUse false (UseGroup ("list") ((mem "reverse" false) (mem "sort" false) (mem "sortOn" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("test") ((mem "Expectation" false) (mem "expectAll" false) (mem "expectEqual" false) (mem "expectNone" false) (mem "expectFalse" false) (mem "fail" false))))
(DProp false "foldUntil on a HashMap calls f on what foldUntil on its toList calls f on" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "limit" (TyCon "Int"))) (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "x")) (ETuple (EVar "x") (EBinOp "*" (EVar "x") (ELit (LInt 2)))))) (EVar "xs")))) (DoLet false false (PVar "seenReal") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "seenModel") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "stepWith") (ELam ((PVar "seen") (PVar "acc") (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "seen"))))) (DoExpr (EIf (EBinOp ">" (EBinOp "+" (EVar "acc") (EVar "x")) (EVar "limit")) (EApp (EVar "Break") (EBinOp "+" (EBinOp "*" (EVar "acc") (ELit (LInt 1000))) (EVar "x"))) (EApp (EVar "Continue") (EBinOp "+" (EVar "acc") (EVar "x")))))))) (DoLet false false (PVar "real") (EApp (EApp (EApp (EVar "foldUntil") (EApp (EVar "stepWith") (EVar "seenReal"))) (ELit (LInt 0))) (EVar "m"))) (DoLet false false (PVar "model") (EApp (EApp (EApp (EVar "foldUntil") (EApp (EVar "stepWith") (EVar "seenModel"))) (ELit (LInt 0))) (EApp (EVar "toList") (EVar "m")))) (DoExpr (EBinOp "&&" (EBinOp "==" (EVar "real") (EVar "model")) (EBinOp "==" (EUnOp "!" (EVar "seenReal")) (EUnOp "!" (EVar "seenModel")))))))
(DTest false "foldUntil on a HashMap that never breaks visits every value in toList order" (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "x")) (ETuple (EVar "x") (EBinOp "+" (EVar "x") (ELit (LInt 1000)))))) (ERangeList (ELit (LInt 0)) (ELit (LInt 300)) true)))) (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "visit") (ELam ((PVar "n") (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "++" (EUnOp "!" (EVar "seen")) (EListLit (EVar "x"))))) (DoExpr (EApp (EVar "Continue") (EBinOp "+" (EVar "n") (ELit (LInt 1)))))))) (DoLet false false (PVar "count") (EApp (EApp (EApp (EVar "foldUntil") (EVar "visit")) (ELit (LInt 0))) (EVar "m"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 301)) (EApp (EVar "toList") (EVar "m")))) (ETuple (EVar "count") (EUnOp "!" (EVar "seen")))))))
(DTest false "foldUntil on a HashMap that breaks at the first element visits exactly one" (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "x")) (ETuple (EVar "x") (EBinOp "+" (EVar "x") (ELit (LInt 1000)))))) (ERangeList (ELit (LInt 0)) (ELit (LInt 300)) true)))) (DoExpr (EMatch (EApp (EVar "toList") (EVar "m")) (arm (PList) () (EApp (EVar "fail") (ELit (LString "the table built from [0..=300] has no first value")))) (arm (PCons (PVar "first") PWild) () (EBlock (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "breakFirst") (ELam (PWild (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "seen"))))) (DoExpr (EApp (EVar "Break") (EVar "x")))))) (DoLet false false (PVar "result") (EApp (EApp (EApp (EVar "foldUntil") (EVar "breakFirst")) (ELit (LInt 0))) (EVar "m"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "first") (EListLit (EVar "first")))) (ETuple (EVar "result") (EUnOp "!" (EVar "seen")))))))))))
(DTest false "any on a HashMap of 10,000 elements that misses returns False" (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "x")) (ETuple (EVar "x") (EVar "x")))) (ERangeList (ELit (LInt 1)) (ELit (LInt 10000)) false)))) (DoExpr (EApp (EVar "expectFalse") (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EUnOp "-" (ELit (LInt 1)))))) (EVar "m"))))))
(DTest false "foldUntil on an empty HashMap is the seed" (EApp (EApp (EVar "expectEqual") (ELit (LInt 7))) (EApp (EApp (EApp (EVar "foldUntil") (ELam (PWild (PVar "x")) (EApp (EVar "Break") (EVar "x")))) (ELit (LInt 7))) (EApp (EVar "HM.fromList") (EAnnot (EListLit) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))))))
(DTypeSig false "sortedEntries" (TyFun (TyApp (TyApp (TyCon "HM.HashMap") (TyCon "Int")) (TyCon "Int")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "sortedEntries" ((PVar "m")) (EApp (EApp (EVar "sortOn") (EVar "fst")) (EApp (EVar "HM.entries") (EVar "m"))))
(DTypeSig false "firstTable" (TyFun (TyCon "Unit") (TyApp (TyApp (TyCon "HM.HashMap") (TyCon "Int")) (TyCon "Int"))))
(DFunDef false "firstTable" (PWild) (EApp (EVar "HM.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10))) (ETuple (ELit (LInt 2)) (ELit (LInt 20))) (ETuple (ELit (LInt 3)) (ELit (LInt 30))))))
(DTypeSig false "secondTable" (TyFun (TyCon "Unit") (TyApp (TyApp (TyCon "HM.HashMap") (TyCon "Int")) (TyCon "Int"))))
(DFunDef false "secondTable" (PWild) (EApp (EVar "HM.fromList") (EListLit (ETuple (ELit (LInt 2)) (ELit (LInt 200))) (ETuple (ELit (LInt 3)) (ELit (LInt 300))) (ETuple (ELit (LInt 4)) (ELit (LInt 400))))))
(DTypeSig false "scribble" (TyFun (TyApp (TyApp (TyCon "HM.HashMap") (TyCon "Int")) (TyCon "Int")) (TyCon "Unit")))
(DFunDef false "scribble" ((PVar "m")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "HM.insertInPlace") (ELit (LInt 1))) (EUnOp "-" (ELit (LInt 1)))) (EVar "m"))) (DoExpr (EApp (EApp (EApp (EVar "HM.insertInPlace") (ELit (LInt 100))) (ELit (LInt 100))) (EVar "m"))) (DoExpr (EApp (EApp (EVar "HM.deleteInPlace") (ELit (LInt 2))) (EVar "m")))))
(DTest false "insertWithInPlace gives the function the new value first and the old value second" (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EListLit (ETuple (ELit (LInt 2)) (ELit (LInt 200)))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "HM.insertWithInPlace") (ELam ((PVar "new") (PVar "old")) (EBinOp "+" (EBinOp "*" (EVar "new") (ELit (LInt 1000))) (EVar "old")))) (ELit (LInt 2))) (ELit (LInt 7))) (EVar "m"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 7200)))) (EApp (EApp (EVar "HM.get") (ELit (LInt 2))) (EVar "m"))))))
(DTest false "insertWithInPlace on an absent key stores the new value and grows the table" (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EListLit (ETuple (ELit (LInt 2)) (ELit (LInt 200)))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "HM.insertWithInPlace") (ELam ((PVar "new") (PVar "old")) (EBinOp "+" (EBinOp "*" (EVar "new") (ELit (LInt 1000))) (EVar "old")))) (ELit (LInt 5))) (ELit (LInt 7))) (EVar "m"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 2)) (EApp (EVar "Some") (ELit (LInt 7))))) (ETuple (EApp (EVar "HM.size") (EVar "m")) (EApp (EApp (EVar "HM.get") (ELit (LInt 5))) (EVar "m")))))))
(DTest false "insertWithInPlace on a present key leaves the size alone" (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EListLit (ETuple (ELit (LInt 2)) (ELit (LInt 200)))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "HM.insertWithInPlace") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "-" (EVar "$sec$a") (EVar "$sec$b")))) (ELit (LInt 2))) (ELit (LInt 7))) (EVar "m"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 1)) (EApp (EVar "Some") (EUnOp "-" (ELit (LInt 193)))))) (ETuple (EApp (EVar "HM.size") (EVar "m")) (EApp (EApp (EVar "HM.get") (ELit (LInt 2))) (EVar "m")))))))
(DTest false "adjustInPlace replaces the value at a present key" (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10))) (ETuple (ELit (LInt 2)) (ELit (LInt 20)))))) (DoExpr (EApp (EApp (EApp (EVar "HM.adjustInPlace") (ELam ((PVar "$sec$s")) (EBinOp "*" (EVar "$sec$s") (ELit (LInt 3))))) (ELit (LInt 2))) (EVar "m"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ELit (LString "HashMap { 1 => 10, 2 => 60 }"))) (EApp (EVar "display") (EVar "m"))))))
(DTest false "adjustInPlace on an absent key changes neither the size nor the rendering" (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10))) (ETuple (ELit (LInt 2)) (ELit (LInt 20)))))) (DoLet false false (PVar "before") (EApp (EVar "display") (EVar "m"))) (DoExpr (EApp (EApp (EApp (EVar "HM.adjustInPlace") (ELam ((PVar "$sec$s")) (EBinOp "*" (EVar "$sec$s") (ELit (LInt 3))))) (ELit (LInt 9))) (EVar "m"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 2)) (EVar "before"))) (ETuple (EApp (EVar "HM.size") (EVar "m")) (EApp (EVar "display") (EVar "m")))))))
(DProp false "insertWithInPlace agrees with map.insertWith" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))) (pp "k" (TyCon "Int")) (pp "v" (TyCon "Int"))) (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EVar "xs"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "HM.insertWithInPlace") (ELam ((PVar "new") (PVar "old")) (EBinOp "-" (EBinOp "*" (EVar "new") (ELit (LInt 7))) (EVar "old")))) (EVar "k")) (EVar "v")) (EVar "m"))) (DoExpr (EBinOp "==" (EApp (EVar "sortedEntries") (EVar "m")) (EApp (EVar "M.entries") (EApp (EApp (EApp (EApp (EVar "M.insertWith") (ELam ((PVar "new") (PVar "old")) (EBinOp "-" (EBinOp "*" (EVar "new") (ELit (LInt 7))) (EVar "old")))) (EVar "k")) (EVar "v")) (EApp (EVar "M.fromList") (EVar "xs"))))))))
(DProp false "adjustInPlace agrees with map.adjust" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))) (pp "k" (TyCon "Int"))) (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EVar "xs"))) (DoExpr (EApp (EApp (EApp (EVar "HM.adjustInPlace") (ELam ((PVar "v")) (EBinOp "+" (EBinOp "*" (EVar "v") (ELit (LInt 7))) (ELit (LInt 1))))) (EVar "k")) (EVar "m"))) (DoExpr (EBinOp "==" (EApp (EVar "sortedEntries") (EVar "m")) (EApp (EVar "M.entries") (EApp (EApp (EApp (EVar "M.adjust") (ELam ((PVar "v")) (EBinOp "+" (EBinOp "*" (EVar "v") (ELit (LInt 7))) (ELit (LInt 1))))) (EVar "k")) (EApp (EVar "M.fromList") (EVar "xs"))))))))
(DTest false "singleton holds one entry" (EApp (EApp (EVar "expectEqual") (ELit (LString "HashMap { 4 => 40 }"))) (EApp (EVar "display") (EApp (EApp (EVar "HM.singleton") (ELit (LInt 4))) (ELit (LInt 40))))))
(DTest false "two singletons of the same entry share nothing" (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "HM.singleton") (ELit (LInt 4))) (ELit (LInt 40)))) (DoLet false false (PVar "b") (EApp (EApp (EVar "HM.singleton") (ELit (LInt 4))) (ELit (LInt 40)))) (DoExpr (EApp (EVar "scribble") (EVar "a"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ELit (LString "HashMap { 4 => 40 }"))) (EApp (EVar "display") (EVar "b"))))))
(DTest false "union keeps the first table's value on a shared key" (EApp (EApp (EVar "expectEqual") (ELit (LString "HashMap { 1 => 10, 2 => 20, 3 => 30, 4 => 400 }"))) (EApp (EVar "display") (EApp (EApp (EVar "HM.union") (EApp (EVar "firstTable") (ELit LUnit))) (EApp (EVar "secondTable") (ELit LUnit))))))
(DTest false "unionWith calls the function with the first table's value first" (EApp (EApp (EVar "expectEqual") (ELit (LString "HashMap { 1 => 10, 2 => -180, 3 => -270, 4 => 400 }"))) (EApp (EVar "display") (EApp (EApp (EApp (EVar "HM.unionWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "-" (EVar "$sec$a") (EVar "$sec$b")))) (EApp (EVar "firstTable") (ELit LUnit))) (EApp (EVar "secondTable") (ELit LUnit))))))
(DTest false "difference keeps the entries of the first table whose key is absent from the second" (EApp (EApp (EVar "expectEqual") (ELit (LString "HashMap { 1 => 10 }"))) (EApp (EVar "display") (EApp (EApp (EVar "HM.difference") (EApp (EVar "firstTable") (ELit LUnit))) (EApp (EVar "secondTable") (ELit LUnit))))))
(DTest false "difference accepts a second table with another value type" (EBlock (DoLet false false (PVar "names") (EApp (EVar "HM.fromList") (EListLit (ETuple (ELit (LInt 2)) (ELit (LString "two"))) (ETuple (ELit (LInt 9)) (ELit (LString "nine")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ELit (LString "HashMap { 1 => 10, 3 => 30 }"))) (EApp (EVar "display") (EApp (EApp (EVar "HM.difference") (EApp (EVar "firstTable") (ELit LUnit))) (EVar "names")))))))
(DTest false "intersectionWith calls the function with the first table's value first" (EApp (EApp (EVar "expectEqual") (ELit (LString "HashMap { 2 => -180, 3 => -270 }"))) (EApp (EVar "display") (EApp (EApp (EApp (EVar "HM.intersectionWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "-" (EVar "$sec$a") (EVar "$sec$b")))) (EApp (EVar "firstTable") (ELit LUnit))) (EApp (EVar "secondTable") (ELit LUnit))))))
(DTest false "intersectionWith may change the value type" (EBlock (DoLet false false (PVar "names") (EApp (EVar "HM.fromList") (EListLit (ETuple (ELit (LInt 2)) (ELit (LString "two"))) (ETuple (ELit (LInt 9)) (ELit (LString "nine")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "20:two")))) (EApp (EApp (EVar "HM.get") (ELit (LInt 2))) (EApp (EApp (EApp (EVar "HM.intersectionWith") (ELam ((PVar "n") (PVar "s")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "s"))) (ELit (LString ""))))) (EApp (EVar "firstTable") (ELit LUnit))) (EVar "names")))))))
(DTypeSig false "expectFreshBinary" (TyFun (TyFun (TyApp (TyApp (TyCon "HM.HashMap") (TyCon "Int")) (TyCon "Int")) (TyFun (TyApp (TyApp (TyCon "HM.HashMap") (TyCon "Int")) (TyCon "Int")) (TyApp (TyApp (TyCon "HM.HashMap") (TyCon "Int")) (TyCon "Int")))) (TyCon "Expectation")))
(DFunDef false "expectFreshBinary" ((PVar "op")) (EBlock (DoLet false false (PVar "a") (EApp (EVar "firstTable") (ELit LUnit))) (DoLet false false (PVar "b") (EApp (EVar "secondTable") (ELit LUnit))) (DoLet false false (PVar "r") (EApp (EApp (EVar "op") (EVar "a")) (EVar "b"))) (DoLet false false (PVar "before") (EApp (EVar "display") (EVar "r"))) (DoExpr (EApp (EVar "scribble") (EVar "a"))) (DoExpr (EApp (EVar "scribble") (EVar "b"))) (DoLet false false (PVar "a2") (EApp (EVar "firstTable") (ELit LUnit))) (DoLet false false (PVar "b2") (EApp (EVar "secondTable") (ELit LUnit))) (DoLet false false (PVar "r2") (EApp (EApp (EVar "op") (EVar "a2")) (EVar "b2"))) (DoExpr (EApp (EVar "scribble") (EVar "r2"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "before")) (EApp (EVar "display") (EVar "r"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "display") (EApp (EVar "firstTable") (ELit LUnit)))) (EApp (EVar "display") (EVar "a2"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "display") (EApp (EVar "secondTable") (ELit LUnit)))) (EApp (EVar "display") (EVar "b2"))))))))
(DTest false "union shares no mutable cell with either argument" (EApp (EVar "expectFreshBinary") (EVar "HM.union")))
(DTest false "unionWith shares no mutable cell with either argument" (EApp (EVar "expectFreshBinary") (EApp (EVar "HM.unionWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b"))))))
(DTest false "difference shares no mutable cell with either argument" (EApp (EVar "expectFreshBinary") (EVar "HM.difference")))
(DTest false "intersectionWith shares no mutable cell with either argument" (EApp (EVar "expectFreshBinary") (EApp (EVar "HM.intersectionWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b"))))))
(DProp false "union agrees with map.union" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))) (pp "ys" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBinOp "==" (EApp (EVar "sortedEntries") (EApp (EApp (EVar "HM.union") (EApp (EVar "HM.fromList") (EVar "xs"))) (EApp (EVar "HM.fromList") (EVar "ys")))) (EApp (EVar "M.entries") (EApp (EApp (EVar "M.union") (EApp (EVar "M.fromList") (EVar "xs"))) (EApp (EVar "M.fromList") (EVar "ys"))))))
(DProp false "unionWith agrees with map.unionWith" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))) (pp "ys" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBinOp "==" (EApp (EVar "sortedEntries") (EApp (EApp (EApp (EVar "HM.unionWith") (ELam ((PVar "x") (PVar "y")) (EBinOp "-" (EBinOp "*" (EVar "x") (ELit (LInt 3))) (EVar "y")))) (EApp (EVar "HM.fromList") (EVar "xs"))) (EApp (EVar "HM.fromList") (EVar "ys")))) (EApp (EVar "M.entries") (EApp (EApp (EApp (EVar "M.unionWith") (ELam ((PVar "x") (PVar "y")) (EBinOp "-" (EBinOp "*" (EVar "x") (ELit (LInt 3))) (EVar "y")))) (EApp (EVar "M.fromList") (EVar "xs"))) (EApp (EVar "M.fromList") (EVar "ys"))))))
(DProp false "difference agrees with map.difference" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))) (pp "ys" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBinOp "==" (EApp (EVar "sortedEntries") (EApp (EApp (EVar "HM.difference") (EApp (EVar "HM.fromList") (EVar "xs"))) (EApp (EVar "HM.fromList") (EVar "ys")))) (EApp (EVar "M.entries") (EApp (EApp (EVar "M.difference") (EApp (EVar "M.fromList") (EVar "xs"))) (EApp (EVar "M.fromList") (EVar "ys"))))))
(DProp false "intersectionWith agrees with map.intersectionWith" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))) (pp "ys" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBinOp "==" (EApp (EVar "sortedEntries") (EApp (EApp (EApp (EVar "HM.intersectionWith") (ELam ((PVar "x") (PVar "y")) (EBinOp "-" (EBinOp "*" (EVar "x") (ELit (LInt 3))) (EVar "y")))) (EApp (EVar "HM.fromList") (EVar "xs"))) (EApp (EVar "HM.fromList") (EVar "ys")))) (EApp (EVar "M.entries") (EApp (EApp (EApp (EVar "M.intersectionWith") (ELam ((PVar "x") (PVar "y")) (EBinOp "-" (EBinOp "*" (EVar "x") (ELit (LInt 3))) (EVar "y")))) (EApp (EVar "M.fromList") (EVar "xs"))) (EApp (EVar "M.fromList") (EVar "ys"))))))
(DTest false "filterWithKey keeps the entries the predicate accepts" (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "i")) (ETuple (EVar "i") (EBinOp "*" (EVar "i") (ELit (LInt 10)))))) (ERangeList (ELit (LInt 1)) (ELit (LInt 20)) true)))) (DoLet false false (PVar "kept") (EApp (EApp (EVar "HM.filterWithKey") (ELam ((PVar "k") (PVar "v")) (EBinOp "&&" (EBinOp "==" (EBinOp "%" (EVar "k") (ELit (LInt 3))) (ELit (LInt 0))) (EBinOp ">" (EVar "v") (ELit (LInt 100)))))) (EVar "m"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 12)) (ELit (LInt 120))) (ETuple (ELit (LInt 15)) (ELit (LInt 150))) (ETuple (ELit (LInt 18)) (ELit (LInt 180))))) (EApp (EVar "sortedEntries") (EVar "kept"))))))
(DTest false "mapWithKey rewrites each value from its key and value" (EApp (EApp (EVar "expectEqual") (ELit (LString "HashMap { 1 => 11, 2 => 22, 3 => 33 }"))) (EApp (EVar "display") (EApp (EApp (EVar "HM.mapWithKey") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))) (EApp (EVar "firstTable") (ELit LUnit))))))
(DTest false "mapWithKey may change the value type" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "2:20")))) (EApp (EApp (EVar "HM.get") (ELit (LInt 2))) (EApp (EApp (EVar "HM.mapWithKey") (ELam ((PVar "k") (PVar "v")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString ""))))) (EApp (EVar "firstTable") (ELit LUnit))))))
(DTest false "filterWithKey draws once per entry and calls the predicate once per entry" (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "i")) (ETuple (EVar "i") (EBinOp "*" (EVar "i") (ELit (LInt 10)))))) (ERangeList (ELit (LInt 1)) (ELit (LInt 50)) true)))) (DoLet false false (PVar "visits") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "kept") (EApp (EApp (EVar "HM.filterWithKey") (ELam ((PVar "k") PWild) (EBlock (DoLet false false (PVar "zero") (EApp (EApp (EVar "randomInt") (ELit (LInt 0))) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "visits")) (EBinOp "::" (EVar "k") (EUnOp "!" (EVar "visits"))))) (DoExpr (EBinOp "==" (EBinOp "%" (EVar "k") (ELit (LInt 2))) (EVar "zero")))))) (EVar "m"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ERangeList (ELit (LInt 1)) (ELit (LInt 50)) true)) (EApp (EVar "sort") (EUnOp "!" (EVar "visits")))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 25))) (EApp (EVar "HM.size") (EVar "kept"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 40)))) (EApp (EApp (EVar "HM.get") (ELit (LInt 4))) (EVar "kept"))) (EApp (EVar "expectNone") (EApp (EApp (EVar "HM.get") (ELit (LInt 5))) (EVar "kept"))))))))
(DTest false "mapWithKey draws once per entry and calls the function once per entry" (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "i")) (ETuple (EVar "i") (EBinOp "*" (EVar "i") (ELit (LInt 10)))))) (ERangeList (ELit (LInt 1)) (ELit (LInt 50)) true)))) (DoLet false false (PVar "visits") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "out") (EApp (EApp (EVar "HM.mapWithKey") (ELam ((PVar "k") (PVar "v")) (EBlock (DoLet false false (PVar "zero") (EApp (EApp (EVar "randomInt") (ELit (LInt 0))) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "visits")) (EBinOp "::" (EVar "k") (EUnOp "!" (EVar "visits"))))) (DoExpr (EBinOp "+" (EVar "v") (EVar "zero")))))) (EVar "m"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ERangeList (ELit (LInt 1)) (ELit (LInt 50)) true)) (EApp (EVar "sort") (EUnOp "!" (EVar "visits")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "sortedEntries") (EVar "m"))) (EApp (EVar "sortedEntries") (EVar "out"))))))))
(DTypeSig false "expectFreshUnary" (TyFun (TyFun (TyApp (TyApp (TyCon "HM.HashMap") (TyCon "Int")) (TyCon "Int")) (TyApp (TyApp (TyCon "HM.HashMap") (TyCon "Int")) (TyCon "Int"))) (TyCon "Expectation")))
(DFunDef false "expectFreshUnary" ((PVar "op")) (EApp (EVar "expectFreshBinary") (ELam ((PVar "a") PWild) (EApp (EVar "op") (EVar "a")))))
(DTest false "filterWithKey shares no mutable cell with its argument" (EApp (EVar "expectFreshUnary") (EApp (EVar "HM.filterWithKey") (ELam ((PVar "k") PWild) (EBinOp ">" (EVar "k") (ELit (LInt 1)))))))
(DTest false "mapWithKey shares no mutable cell with its argument" (EApp (EVar "expectFreshUnary") (EApp (EVar "HM.mapWithKey") (ELam (PWild (PVar "v")) (EBinOp "+" (EVar "v") (ELit (LInt 1)))))))
(DTypeSig false "addBeside" (TyFun (TyApp (TyApp (TyCon "HM.HashMap") (TyCon "Int")) (TyCon "Int")) (TyFun (TyCon "Int") (TyCon "Unit"))))
(DFunDef false "addBeside" ((PVar "m") (PVar "k")) (EApp (EApp (EApp (EVar "HM.insertInPlace") (EBinOp "+" (EVar "k") (ELit (LInt 100)))) (ELit (LInt 0))) (EVar "m")))
(DTypeSig false "addHundred" (TyFun (TyApp (TyApp (TyCon "HM.HashMap") (TyCon "Int")) (TyCon "Int")) (TyCon "Unit")))
(DFunDef false "addHundred" ((PVar "m")) (EApp (EApp (EVar "forEachUpTo") (ELit (LInt 100))) (ELam ((PVar "i")) (EApp (EApp (EApp (EVar "HM.insertInPlace") (EBinOp "+" (ELit (LInt 1000)) (EVar "i"))) (ELit (LInt 0))) (EVar "m")))))
(DTest false "mapWithKey of a callback that writes its argument maps the entries present at the call" (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 1))) (ETuple (ELit (LInt 2)) (ELit (LInt 2))) (ETuple (ELit (LInt 3)) (ELit (LInt 3)))))) (DoLet false false (PVar "visits") (EAnnot (EApp (EVar "Ref") (ELit (LInt 0))) (TyApp (TyCon "Ref") (TyCon "Int")))) (DoLet false false (PVar "r") (EApp (EApp (EVar "HM.mapWithKey") (ELam ((PVar "k") (PVar "v")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "visits")) (EBinOp "+" (EUnOp "!" (EVar "visits")) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "addBeside") (EVar "m")) (EVar "k"))) (DoExpr (EBinOp "*" (EVar "v") (ELit (LInt 10))))))) (EVar "m"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 3)) (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10))) (ETuple (ELit (LInt 2)) (ELit (LInt 20))) (ETuple (ELit (LInt 3)) (ELit (LInt 30)))) (EVar "True") (ELit (LInt 3)))) (ETuple (EApp (EVar "HM.size") (EVar "r")) (EApp (EVar "sortedEntries") (EVar "r")) (EBinOp "==" (EVar "r") (EApp (EVar "HM.fromList") (EApp (EVar "HM.entries") (EVar "r")))) (EUnOp "!" (EVar "visits")))))))
(DTest false "mapWithKey of a callback that resizes its argument maps the entries present at the call" (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 1))) (ETuple (ELit (LInt 2)) (ELit (LInt 2))) (ETuple (ELit (LInt 3)) (ELit (LInt 3)))))) (DoLet false false (PVar "visits") (EAnnot (EApp (EVar "Ref") (ELit (LInt 0))) (TyApp (TyCon "Ref") (TyCon "Int")))) (DoLet false false (PVar "r") (EApp (EApp (EVar "HM.mapWithKey") (ELam (PWild (PVar "v")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "visits")) (EBinOp "+" (EUnOp "!" (EVar "visits")) (ELit (LInt 1))))) (DoExpr (EApp (EVar "addHundred") (EVar "m"))) (DoExpr (EBinOp "*" (EVar "v") (ELit (LInt 10))))))) (EVar "m"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 3)) (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10))) (ETuple (ELit (LInt 2)) (ELit (LInt 20))) (ETuple (ELit (LInt 3)) (ELit (LInt 30)))) (EVar "True") (ELit (LInt 3)))) (ETuple (EApp (EVar "HM.size") (EVar "r")) (EApp (EVar "sortedEntries") (EVar "r")) (EBinOp "==" (EVar "r") (EApp (EVar "HM.fromList") (EApp (EVar "HM.entries") (EVar "r")))) (EUnOp "!" (EVar "visits")))))))
(DTest false "filterWithKey of a callback that writes its argument filters the entries present at the call" (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 1))) (ETuple (ELit (LInt 2)) (ELit (LInt 2))) (ETuple (ELit (LInt 3)) (ELit (LInt 3)))))) (DoLet false false (PVar "visits") (EAnnot (EApp (EVar "Ref") (ELit (LInt 0))) (TyApp (TyCon "Ref") (TyCon "Int")))) (DoLet false false (PVar "r") (EApp (EApp (EVar "HM.filterWithKey") (ELam ((PVar "k") PWild) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "visits")) (EBinOp "+" (EUnOp "!" (EVar "visits")) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "addBeside") (EVar "m")) (EVar "k"))) (DoExpr (EVar "True"))))) (EVar "m"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 3)) (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 1))) (ETuple (ELit (LInt 2)) (ELit (LInt 2))) (ETuple (ELit (LInt 3)) (ELit (LInt 3)))) (EVar "True") (ELit (LInt 3)))) (ETuple (EApp (EVar "HM.size") (EVar "r")) (EApp (EVar "sortedEntries") (EVar "r")) (EBinOp "==" (EVar "r") (EApp (EVar "HM.fromList") (EApp (EVar "HM.entries") (EVar "r")))) (EUnOp "!" (EVar "visits")))))))
(DTest false "filterWithKey of a callback that resizes its argument filters the entries present at the call" (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 1))) (ETuple (ELit (LInt 2)) (ELit (LInt 2))) (ETuple (ELit (LInt 3)) (ELit (LInt 3)))))) (DoLet false false (PVar "visits") (EAnnot (EApp (EVar "Ref") (ELit (LInt 0))) (TyApp (TyCon "Ref") (TyCon "Int")))) (DoLet false false (PVar "r") (EApp (EApp (EVar "HM.filterWithKey") (ELam (PWild PWild) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "visits")) (EBinOp "+" (EUnOp "!" (EVar "visits")) (ELit (LInt 1))))) (DoExpr (EApp (EVar "addHundred") (EVar "m"))) (DoExpr (EVar "True"))))) (EVar "m"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 3)) (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 1))) (ETuple (ELit (LInt 2)) (ELit (LInt 2))) (ETuple (ELit (LInt 3)) (ELit (LInt 3)))) (EVar "True") (ELit (LInt 3)))) (ETuple (EApp (EVar "HM.size") (EVar "r")) (EApp (EVar "sortedEntries") (EVar "r")) (EBinOp "==" (EVar "r") (EApp (EVar "HM.fromList") (EApp (EVar "HM.entries") (EVar "r")))) (EUnOp "!" (EVar "visits")))))))
(DTest false "filterWithKey of nothing and of everything" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "HM.size") (EApp (EApp (EVar "HM.filterWithKey") (ELam (PWild PWild) (EVar "False"))) (EApp (EVar "firstTable") (ELit LUnit))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "display") (EApp (EVar "firstTable") (ELit LUnit)))) (EApp (EVar "display") (EApp (EApp (EVar "HM.filterWithKey") (ELam (PWild PWild) (EVar "True"))) (EApp (EVar "firstTable") (ELit LUnit))))))))
(DProp false "filterWithKey agrees with map.filterWithKey" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBinOp "==" (EApp (EVar "sortedEntries") (EApp (EApp (EVar "HM.filterWithKey") (ELam ((PVar "k") (PVar "v")) (EApp (EVar "isEven") (EBinOp "+" (EVar "k") (EVar "v"))))) (EApp (EVar "HM.fromList") (EVar "xs")))) (EApp (EVar "M.entries") (EApp (EApp (EVar "M.filterWithKey") (ELam ((PVar "k") (PVar "v")) (EApp (EVar "isEven") (EBinOp "+" (EVar "k") (EVar "v"))))) (EApp (EVar "M.fromList") (EVar "xs"))))))
(DProp false "mapWithKey agrees with map.mapWithKey" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBinOp "==" (EApp (EVar "sortedEntries") (EApp (EApp (EVar "HM.mapWithKey") (ELam ((PVar "k") (PVar "v")) (EBinOp "+" (EBinOp "*" (EVar "k") (ELit (LInt 3))) (EVar "v")))) (EApp (EVar "HM.fromList") (EVar "xs")))) (EApp (EVar "M.entries") (EApp (EApp (EVar "M.mapWithKey") (ELam ((PVar "k") (PVar "v")) (EBinOp "+" (EBinOp "*" (EVar "k") (ELit (LInt 3))) (EVar "v")))) (EApp (EVar "M.fromList") (EVar "xs"))))))
(DProp false "a filtered table counts the entries it kept" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "kept") (EApp (EApp (EVar "HM.filterWithKey") (ELam ((PVar "k") PWild) (EBinOp "==" (EBinOp "%" (EVar "k") (ELit (LInt 3))) (ELit (LInt 0))))) (EApp (EVar "HM.fromList") (EVar "xs")))) (DoExpr (EBinOp "==" (EApp (EVar "HM.size") (EVar "kept")) (EApp (EVar "length") (EApp (EVar "HM.entries") (EVar "kept")))))))
(DTypeSig false "big" (TyCon "Int"))
(DFunDef false "big" () (ELit (LInt 12000)))
(DTypeSig false "forEachUpTo" (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "Int") (TyCon "Unit")) (TyCon "Unit"))))
(DFunDef false "forEachUpTo" ((PVar "n") (PVar "f")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp "<=" (EVar "i") (EVar "n")) (EBlock (DoExpr (EApp (EVar "f") (EVar "i"))) (DoExpr (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (ELit LUnit))))) (EApp (EVar "go") (ELit (LInt 1)))))
(DTypeSig false "bigTable" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "HM.HashMap") (TyCon "Int")) (TyCon "Int"))))
(DFunDef false "bigTable" ((PVar "v")) (EApp (EVar "HM.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "i")) (ETuple (EVar "i") (EVar "v")))) (ERangeList (ELit (LInt 1)) (EVar "big") true))))
(DTypeSig false "total" (TyFun (TyApp (TyApp (TyCon "HM.HashMap") (TyCon "Int")) (TyCon "Int")) (TyCon "Int")))
(DFunDef false "total" ((PVar "m")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))) (ELit (LInt 0))) (EVar "m")))
(DTest false "singleton at 12,000 keys returns a table of one entry each time" (EBlock (DoLet false false (PVar "counted") (EAnnot (EApp (EVar "Ref") (ELit (LInt 0))) (TyApp (TyCon "Ref") (TyCon "Int")))) (DoExpr (EApp (EApp (EVar "forEachUpTo") (EVar "big")) (ELam ((PVar "i")) (EApp (EApp (EVar "$setRef") (EVar "counted")) (EBinOp "+" (EUnOp "!" (EVar "counted")) (EApp (EVar "HM.size") (EApp (EApp (EVar "HM.singleton") (EVar "i")) (EVar "i")))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EVar "big")) (EUnOp "!" (EVar "counted"))))))
(DTest false "insertWithInPlace at 12,000 keys combines on the second pass" (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.new") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "forEachUpTo") (EVar "big")) (ELam ((PVar "i")) (EApp (EApp (EApp (EApp (EVar "HM.insertWithInPlace") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))) (EVar "i")) (ELit (LInt 1))) (EVar "m"))))) (DoExpr (EApp (EApp (EVar "forEachUpTo") (EVar "big")) (ELam ((PVar "i")) (EApp (EApp (EApp (EApp (EVar "HM.insertWithInPlace") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))) (EVar "i")) (ELit (LInt 1))) (EVar "m"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "big") (EBinOp "*" (ELit (LInt 2)) (EVar "big")))) (ETuple (EApp (EVar "HM.size") (EVar "m")) (EApp (EVar "total") (EVar "m")))))))
(DTest false "adjustInPlace at 12,000 keys changes every value" (EBlock (DoLet false false (PVar "m") (EApp (EVar "bigTable") (ELit (LInt 1)))) (DoExpr (EApp (EApp (EVar "forEachUpTo") (EVar "big")) (ELam ((PVar "i")) (EApp (EApp (EApp (EVar "HM.adjustInPlace") (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (EVar "i")))) (EVar "i")) (EVar "m"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "big") (EBinOp "+" (EVar "big") (EBinOp "/" (EBinOp "*" (EVar "big") (EBinOp "+" (EVar "big") (ELit (LInt 1)))) (ELit (LInt 2)))))) (ETuple (EApp (EVar "HM.size") (EVar "m")) (EApp (EVar "total") (EVar "m")))))))
(DTest false "union of two tables of 12,000 entries sharing every key" (EBlock (DoLet false false (PVar "u") (EApp (EApp (EVar "HM.union") (EApp (EVar "bigTable") (ELit (LInt 1)))) (EApp (EVar "bigTable") (ELit (LInt 2))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "big") (EVar "big"))) (ETuple (EApp (EVar "HM.size") (EVar "u")) (EApp (EVar "total") (EVar "u")))))))
(DTest false "union of two disjoint halves of 12,000 entries" (EBlock (DoLet false false (PVar "lower") (EApp (EVar "HM.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "i")) (ETuple (EVar "i") (ELit (LInt 1))))) (ERangeList (ELit (LInt 1)) (EBinOp "/" (EVar "big") (ELit (LInt 2))) true)))) (DoLet false false (PVar "upper") (EApp (EVar "HM.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "i")) (ETuple (EVar "i") (ELit (LInt 2))))) (ERangeList (EBinOp "+" (EBinOp "/" (EVar "big") (ELit (LInt 2))) (ELit (LInt 1))) (EVar "big") true)))) (DoLet false false (PVar "u") (EApp (EApp (EVar "HM.union") (EVar "lower")) (EVar "upper"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "big") (EBinOp "*" (EBinOp "/" (EVar "big") (ELit (LInt 2))) (ELit (LInt 3))))) (ETuple (EApp (EVar "HM.size") (EVar "u")) (EApp (EVar "total") (EVar "u")))))))
(DTest false "unionWith of two tables of 12,000 entries sharing every key" (EBlock (DoLet false false (PVar "u") (EApp (EApp (EApp (EVar "HM.unionWith") (ELam ((PVar "x") (PVar "y")) (EBinOp "+" (EBinOp "*" (EVar "x") (ELit (LInt 10))) (EVar "y")))) (EApp (EVar "bigTable") (ELit (LInt 1)))) (EApp (EVar "bigTable") (ELit (LInt 2))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "big") (EBinOp "*" (ELit (LInt 12)) (EVar "big")))) (ETuple (EApp (EVar "HM.size") (EVar "u")) (EApp (EVar "total") (EVar "u")))))))
(DTest false "difference of 12,000 entries by 6,000 of them" (EBlock (DoLet false false (PVar "evens") (EApp (EVar "HM.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "i")) (ETuple (EBinOp "*" (EVar "i") (ELit (LInt 2))) (ELit (LString "even"))))) (ERangeList (ELit (LInt 1)) (EBinOp "/" (EVar "big") (ELit (LInt 2))) true)))) (DoLet false false (PVar "d") (EApp (EApp (EVar "HM.difference") (EApp (EVar "bigTable") (ELit (LInt 1)))) (EVar "evens"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EBinOp "/" (EVar "big") (ELit (LInt 2))) (EBinOp "/" (EVar "big") (ELit (LInt 2))))) (ETuple (EApp (EVar "HM.size") (EVar "d")) (EApp (EVar "total") (EVar "d")))))))
(DTest false "intersectionWith of two tables of 12,000 entries sharing every key" (EBlock (DoLet false false (PVar "r") (EApp (EApp (EApp (EVar "HM.intersectionWith") (ELam ((PVar "x") (PVar "y")) (EBinOp "+" (EBinOp "*" (EVar "x") (ELit (LInt 10))) (EVar "y")))) (EApp (EVar "bigTable") (ELit (LInt 1)))) (EApp (EVar "bigTable") (ELit (LInt 2))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "big") (EBinOp "*" (ELit (LInt 12)) (EVar "big")))) (ETuple (EApp (EVar "HM.size") (EVar "r")) (EApp (EVar "total") (EVar "r")))))))
(DTest false "filterWithKey of 12,000 entries keeps the even keys" (EBlock (DoLet false false (PVar "kept") (EApp (EApp (EVar "HM.filterWithKey") (ELam ((PVar "k") PWild) (EApp (EVar "isEven") (EVar "k")))) (EApp (EVar "bigTable") (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EBinOp "/" (EVar "big") (ELit (LInt 2))) (EBinOp "/" (EVar "big") (ELit (LInt 2))))) (ETuple (EApp (EVar "HM.size") (EVar "kept")) (EApp (EVar "total") (EVar "kept")))))))
(DTest false "mapWithKey of 12,000 entries rewrites every value" (EBlock (DoLet false false (PVar "out") (EApp (EApp (EVar "HM.mapWithKey") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))) (EApp (EVar "bigTable") (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "big") (EBinOp "+" (EVar "big") (EBinOp "/" (EBinOp "*" (EVar "big") (EBinOp "+" (EVar "big") (ELit (LInt 1)))) (ELit (LInt 2)))))) (ETuple (EApp (EVar "HM.size") (EVar "out")) (EApp (EVar "total") (EVar "out")))))))
(DTest false "insertWithInPlace and adjustInPlace run an effectful function once, on the stored value" (EBlock (DoLet false false (PVar "calls") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false true (PVar "noting") (ELam ((PVar "v")) (EBlock (DoExpr (EApp (EVar "sleepMs") (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "::" (EVar "v") (EUnOp "!" (EVar "calls"))))) (DoExpr (EBinOp "+" (EVar "v") (ELit (LInt 1))))))) (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 1)))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "HM.insertWithInPlace") (ELam ((PVar "new") (PVar "old")) (EBinOp "+" (EApp (EVar "noting") (EVar "old")) (EVar "new")))) (ELit (LInt 1))) (ELit (LInt 5))) (EVar "m"))) (DoExpr (EApp (EApp (EApp (EVar "HM.adjustInPlace") (EVar "noting")) (ELit (LInt 1))) (EVar "m"))) (DoExpr (EApp (EApp (EApp (EVar "HM.adjustInPlace") (EVar "noting")) (ELit (LInt 2))) (EVar "m"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 8))) (EListLit (ELit (LInt 7)) (ELit (LInt 1))))) (ETuple (EApp (EApp (EVar "HM.get") (ELit (LInt 1))) (EVar "m")) (EUnOp "!" (EVar "calls")))))))
(DTest false "unionWith and intersectionWith run an effectful function once per shared key" (EBlock (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false true (PVar "noting") (ELam ((PVar "a")) (ELam ((PVar "b")) (EBlock (DoExpr (EApp (EVar "sleepMs") (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "a") (EUnOp "!" (EVar "seen"))))) (DoExpr (EBinOp "+" (EVar "a") (EVar "b"))))))) (DoLet false false (PVar "a") (EApp (EVar "HM.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 1))) (ETuple (ELit (LInt 2)) (ELit (LInt 2))) (ETuple (ELit (LInt 3)) (ELit (LInt 3)))))) (DoLet false false (PVar "b") (EApp (EVar "HM.fromList") (EListLit (ETuple (ELit (LInt 2)) (ELit (LInt 20))) (ETuple (ELit (LInt 3)) (ELit (LInt 30))) (ETuple (ELit (LInt 4)) (ELit (LInt 40)))))) (DoLet false false (PVar "both") (EApp (EApp (EApp (EVar "HM.intersectionWith") (EVar "noting")) (EVar "a")) (EVar "b"))) (DoLet false false (PVar "afterIntersection") (EApp (EVar "sort") (EUnOp "!" (EVar "seen")))) (DoLet false false (PVar "either") (EApp (EApp (EApp (EVar "HM.unionWith") (EVar "noting")) (EVar "a")) (EVar "b"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ETuple (ELit (LInt 2)) (ELit (LInt 22))) (ETuple (ELit (LInt 3)) (ELit (LInt 33)))) (EListLit (ELit (LInt 2)) (ELit (LInt 3))) (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 1))) (ETuple (ELit (LInt 2)) (ELit (LInt 22))) (ETuple (ELit (LInt 3)) (ELit (LInt 33))) (ETuple (ELit (LInt 4)) (ELit (LInt 40)))) (EListLit (ELit (LInt 2)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 3))))) (ETuple (EApp (EVar "sort") (EApp (EVar "HM.entries") (EVar "both"))) (EVar "afterIntersection") (EApp (EVar "sort") (EApp (EVar "HM.entries") (EVar "either"))) (EApp (EVar "sort") (EUnOp "!" (EVar "seen"))))))))
(DTest false "foldWithKey of an empty table is the starting value" (EApp (EApp (EVar "expectEqual") (ELit (LInt 7))) (EApp (EApp (EApp (EVar "HM.foldWithKey") (ELam ((PVar "acc") (PVar "k") (PVar "v")) (EBinOp "+" (EBinOp "+" (EVar "acc") (EVar "k")) (EVar "v")))) (ELit (LInt 7))) (EApp (EVar "HM.fromList") (EListLit)))))
(DTest false "foldWithKey gives each key with its own value" (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10))) (ETuple (ELit (LInt 2)) (ELit (LInt 20))) (ETuple (ELit (LInt 3)) (ELit (LInt 30)))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10))) (ETuple (ELit (LInt 2)) (ELit (LInt 20))) (ETuple (ELit (LInt 3)) (ELit (LInt 30))))) (EApp (EVar "sort") (EApp (EApp (EApp (EVar "HM.foldWithKey") (ELam ((PVar "acc") (PVar "k") (PVar "v")) (EBinOp "::" (ETuple (EVar "k") (EVar "v")) (EVar "acc")))) (EListLit)) (EVar "m")))))))
(DTest false "foldWithKey visits the entries in the order of entries" (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "i")) (ETuple (EBinOp "*" (EVar "i") (ELit (LInt 7919))) (EVar "i")))) (ERangeList (ELit (LInt 0)) (ELit (LInt 200)) false)))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "HM.entries") (EVar "m"))) (EApp (EVar "reverse") (EApp (EApp (EApp (EVar "HM.foldWithKey") (ELam ((PVar "acc") (PVar "k") (PVar "v")) (EBinOp "::" (ETuple (EVar "k") (EVar "v")) (EVar "acc")))) (EListLit)) (EVar "m")))))))
(DProp false "foldWithKey sums what a fold over entries sums" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "x")) (ETuple (EVar "x") (EBinOp "*" (EVar "x") (ELit (LInt 3)))))) (EVar "xs")))) (DoExpr (EBinOp "==" (EApp (EApp (EApp (EVar "HM.foldWithKey") (ELam ((PVar "acc") (PVar "k") (PVar "v")) (EBinOp "-" (EBinOp "+" (EVar "acc") (EVar "k")) (EVar "v")))) (ELit (LInt 0))) (EVar "m")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "k") (PVar "v"))) (EBinOp "-" (EBinOp "+" (EVar "acc") (EVar "k")) (EVar "v")))) (ELit (LInt 0))) (EApp (EVar "HM.entries") (EVar "m")))))))
(DTest false "foldWithKey runs an effectful function once per entry" (EBlock (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false true (PVar "noting") (ELam ((PVar "acc")) (ELam ((PVar "k")) (ELam ((PVar "v")) (EBlock (DoExpr (EApp (EVar "sleepMs") (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "k") (EUnOp "!" (EVar "seen"))))) (DoExpr (EBinOp "+" (EVar "acc") (EVar "v")))))))) (DoLet false false (PVar "total") (EApp (EApp (EApp (EVar "HM.foldWithKey") (EVar "noting")) (ELit (LInt 0))) (EApp (EVar "HM.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10))) (ETuple (ELit (LInt 2)) (ELit (LInt 20))) (ETuple (ELit (LInt 3)) (ELit (LInt 30))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 60)) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (ETuple (EVar "total") (EApp (EVar "sort") (EUnOp "!" (EVar "seen"))))))))
(DTest false "foldWithKey is given the entries the table had when the call began" (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10))) (ETuple (ELit (LInt 2)) (ELit (LInt 20)))))) (DoLet false true (PVar "adding") (ELam ((PVar "acc")) (ELam ((PVar "k")) (ELam ((PVar "v")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "HM.insertInPlace") (EBinOp "+" (EVar "k") (ELit (LInt 100)))) (EVar "v")) (EVar "m"))) (DoExpr (EApp (EApp (EVar "HM.deleteInPlace") (ELit (LInt 2))) (EVar "m"))) (DoExpr (EBinOp "::" (EVar "k") (EVar "acc")))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ELit (LInt 1)) (ELit (LInt 2))) (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10))) (ETuple (ELit (LInt 101)) (ELit (LInt 10))) (ETuple (ELit (LInt 102)) (ELit (LInt 20)))))) (ETuple (EApp (EVar "sort") (EApp (EApp (EApp (EVar "HM.foldWithKey") (EVar "adding")) (EListLit)) (EVar "m"))) (EApp (EVar "sort") (EApp (EVar "HM.entries") (EVar "m"))))))))
(DTest false "alterInPlace on an absent key can insert" (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10)))))) (DoExpr (EApp (EApp (EApp (EVar "HM.alterInPlace") (ELam (PWild) (EApp (EVar "Some") (ELit (LInt 5))))) (ELit (LInt 2))) (EVar "m"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10))) (ETuple (ELit (LInt 2)) (ELit (LInt 5))))) (EApp (EVar "sortedEntries") (EVar "m"))))))
(DTest false "alterInPlace on an absent key with None leaves the table alone" (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10)))))) (DoExpr (EApp (EApp (EApp (EVar "HM.alterInPlace") (ELam (PWild) (EVar "None"))) (ELit (LInt 2))) (EVar "m"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10))))) (EApp (EVar "sortedEntries") (EVar "m"))))))
(DTest false "alterInPlace on a present key can change or delete" (EBlock (DoLet false false (PVar "changed") (EApp (EVar "HM.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10))) (ETuple (ELit (LInt 2)) (ELit (LInt 20)))))) (DoLet false false (PVar "deleted") (EApp (EVar "HM.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10))) (ETuple (ELit (LInt 2)) (ELit (LInt 20)))))) (DoExpr (EApp (EApp (EApp (EVar "HM.alterInPlace") (ELam ((PVar "o")) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (ELit (LInt 1))))) (EVar "o")))) (ELit (LInt 1))) (EVar "changed"))) (DoExpr (EApp (EApp (EApp (EVar "HM.alterInPlace") (ELam (PWild) (EVar "None"))) (ELit (LInt 1))) (EVar "deleted"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 11))) (ETuple (ELit (LInt 2)) (ELit (LInt 20)))) (EListLit (ETuple (ELit (LInt 2)) (ELit (LInt 20)))) (ELit (LInt 1)))) (ETuple (EApp (EVar "sortedEntries") (EVar "changed")) (EApp (EVar "sortedEntries") (EVar "deleted")) (EApp (EVar "HM.size") (EVar "deleted")))))))
(DTest false "alterInPlace on an empty table with None keeps it empty" (EBlock (DoLet false false (PVar "m") (EAnnot (EApp (EVar "HM.new") (ELit LUnit)) (TyApp (TyApp (TyCon "HM.HashMap") (TyCon "Int")) (TyCon "Int")))) (DoExpr (EApp (EApp (EApp (EVar "HM.alterInPlace") (ELam (PWild) (EVar "None"))) (ELit (LInt 1))) (EVar "m"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "HM.size") (EVar "m"))))))
(DTest false "alterInPlace calls the function once, with the old value or None" (EBlock (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Int")))))) (DoLet false true (PVar "step") (ELam ((PVar "o")) (EBlock (DoExpr (EApp (EVar "sleepMs") (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "o") (EUnOp "!" (EVar "seen"))))) (DoExpr (EVar "o"))))) (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10)))))) (DoExpr (EApp (EApp (EApp (EVar "HM.alterInPlace") (EVar "step")) (ELit (LInt 1))) (EVar "m"))) (DoExpr (EApp (EApp (EApp (EVar "HM.alterInPlace") (EVar "step")) (ELit (LInt 2))) (EVar "m"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10)))) (EListLit (EVar "None") (EApp (EVar "Some") (ELit (LInt 10)))))) (ETuple (EApp (EVar "sortedEntries") (EVar "m")) (EUnOp "!" (EVar "seen")))))))
(DProp false "alterInPlace agrees with map.alter" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))) (pp "k" (TyCon "Int")) (pp "v" (TyCon "Int"))) (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EVar "xs"))) (DoExpr (EApp (EApp (EApp (EVar "HM.alterInPlace") (ELam ((PVar "o")) (EIf (EApp (EVar "isSome") (EVar "o")) (EVar "None") (EApp (EVar "Some") (EVar "v"))))) (EVar "k")) (EVar "m"))) (DoExpr (EBinOp "==" (EApp (EVar "sortedEntries") (EVar "m")) (EApp (EVar "M.entries") (EApp (EApp (EApp (EVar "M.alter") (ELam ((PVar "o")) (EIf (EApp (EVar "isSome") (EVar "o")) (EVar "None") (EApp (EVar "Some") (EVar "v"))))) (EVar "k")) (EApp (EVar "M.fromList") (EVar "xs"))))))))
(DTest false "clearInPlace empties a table" (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10))) (ETuple (ELit (LInt 2)) (ELit (LInt 20)))))) (DoExpr (EApp (EVar "HM.clearInPlace") (EVar "m"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 0)) (EVar "True") (EAnnot (EVar "None") (TyApp (TyCon "Option") (TyCon "Int"))))) (ETuple (EApp (EVar "HM.size") (EVar "m")) (EApp (EVar "HM.isEmpty") (EVar "m")) (EApp (EApp (EVar "HM.get") (ELit (LInt 1))) (EVar "m")))))))
(DTest false "clearInPlace on an empty table changes nothing" (EBlock (DoLet false false (PVar "m") (EAnnot (EApp (EVar "HM.new") (ELit LUnit)) (TyApp (TyApp (TyCon "HM.HashMap") (TyCon "Int")) (TyCon "Int")))) (DoExpr (EApp (EVar "HM.clearInPlace") (EVar "m"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "HM.size") (EVar "m"))))))
(DTest false "a table works again after clearInPlace" (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "i")) (ETuple (EVar "i") (EVar "i")))) (ERangeList (ELit (LInt 1)) (ELit (LInt 100)) true)))) (DoExpr (EApp (EVar "HM.clearInPlace") (EVar "m"))) (DoExpr (EApp (EApp (EApp (EVar "HM.insertInPlace") (ELit (LInt 1))) (ELit (LInt 5))) (EVar "m"))) (DoExpr (EApp (EApp (EApp (EVar "HM.insertInPlace") (ELit (LInt 2))) (ELit (LInt 6))) (EVar "m"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 5))) (ETuple (ELit (LInt 2)) (ELit (LInt 6))))) (EApp (EVar "sortedEntries") (EVar "m"))))))
(DTest false "a table grows past its starting capacity after clearInPlace" (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "i")) (ETuple (EVar "i") (EVar "i")))) (ERangeList (ELit (LInt 1)) (ELit (LInt 100)) true)))) (DoExpr (EApp (EVar "HM.clearInPlace") (EVar "m"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "i")) (EApp (EApp (EApp (EVar "HM.insertInPlace") (EVar "i")) (EVar "i")) (EVar "m")))) (ERangeList (ELit (LInt 1)) (ELit (LInt 200)) true))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 200)) (EApp (EVar "Some") (ELit (LInt 150))))) (ETuple (EApp (EVar "HM.size") (EVar "m")) (EApp (EApp (EVar "HM.get") (ELit (LInt 150))) (EVar "m")))))))
(DTest false "clearInPlace leaves a union's result untouched" (EBlock (DoLet false false (PVar "a") (EApp (EVar "HM.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10)))))) (DoLet false false (PVar "u") (EApp (EApp (EVar "HM.union") (EVar "a")) (EApp (EVar "HM.fromList") (EListLit (ETuple (ELit (LInt 2)) (ELit (LInt 20))))))) (DoExpr (EApp (EVar "HM.clearInPlace") (EVar "a"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10))) (ETuple (ELit (LInt 2)) (ELit (LInt 20))))) (EApp (EVar "sortedEntries") (EVar "u"))))))
(DTest false "fromListWith of an empty list is an empty table" (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "HM.size") (EApp (EApp (EVar "HM.fromListWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))) (EAnnot (EListLit) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))))))
(DTest false "fromListWith of one pair is that pair" (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 7))))) (EApp (EVar "sortedEntries") (EApp (EApp (EVar "HM.fromListWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))) (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 7))))))))
(DTest false "fromListWith gives the function the later value first, as insertWithInPlace does" (EBlock (DoLet false false (PVar "m") (EApp (EApp (EVar "HM.fromListWith") (ELam ((PVar "new") (PVar "old")) (EBinOp "+" (EBinOp "*" (EVar "new") (ELit (LInt 100))) (EVar "old")))) (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 1))) (ETuple (ELit (LInt 2)) (ELit (LInt 5))) (ETuple (ELit (LInt 1)) (ELit (LInt 2))) (ETuple (ELit (LInt 1)) (ELit (LInt 3)))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 501))) (ETuple (ELit (LInt 2)) (ELit (LInt 5))))) (EApp (EVar "sortedEntries") (EVar "m"))))))
(DProp false "fromListWith agrees with map.fromListWith" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBinOp "==" (EApp (EVar "sortedEntries") (EApp (EApp (EVar "HM.fromListWith") (ELam ((PVar "n") (PVar "o")) (EBinOp "-" (EBinOp "*" (EVar "n") (ELit (LInt 3))) (EVar "o")))) (EVar "xs"))) (EApp (EVar "M.entries") (EApp (EApp (EVar "M.fromListWith") (ELam ((PVar "n") (PVar "o")) (EBinOp "-" (EBinOp "*" (EVar "n") (ELit (LInt 3))) (EVar "o")))) (EVar "xs")))))
(DTest false "getOrInsertWithInPlace on a present key answers the stored value and does not call the function" (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10)))))) (DoLet false false (PVar "calls") (EAnnot (EApp (EVar "Ref") (ELit (LInt 0))) (TyApp (TyCon "Ref") (TyCon "Int")))) (DoLet false false (PVar "v") (EApp (EApp (EApp (EVar "HM.getOrInsertWithInPlace") (ELam ((PVar "k")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1))))) (DoExpr (EBinOp "*" (EVar "k") (ELit (LInt 100))))))) (ELit (LInt 1))) (EVar "m"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 10)) (ELit (LInt 0)) (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10)))))) (ETuple (EVar "v") (EUnOp "!" (EVar "calls")) (EApp (EVar "sortedEntries") (EVar "m")))))))
(DTest false "getOrInsertWithInPlace on an absent key stores the function's result and answers it" (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10)))))) (DoLet false false (PVar "v") (EApp (EApp (EApp (EVar "HM.getOrInsertWithInPlace") (ELam ((PVar "$sec$s")) (EBinOp "*" (EVar "$sec$s") (ELit (LInt 100))))) (ELit (LInt 2))) (EVar "m"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 200)) (ELit (LInt 2)) (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10))) (ETuple (ELit (LInt 2)) (ELit (LInt 200)))))) (ETuple (EVar "v") (EApp (EVar "HM.size") (EVar "m")) (EApp (EVar "sortedEntries") (EVar "m")))))))
(DTest false "getOrInsertWithInPlace computes a key once across calls" (EBlock (DoLet false false (PVar "m") (EAnnot (EApp (EVar "HM.new") (ELit LUnit)) (TyApp (TyApp (TyCon "HM.HashMap") (TyCon "Int")) (TyCon "Int")))) (DoLet false false (PVar "calls") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false true (PVar "noting") (ELam ((PVar "k")) (EBlock (DoExpr (EApp (EVar "sleepMs") (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "::" (EVar "k") (EUnOp "!" (EVar "calls"))))) (DoExpr (EBinOp "+" (EVar "k") (ELit (LInt 1))))))) (DoLet false false (PVar "first") (EApp (EApp (EApp (EVar "HM.getOrInsertWithInPlace") (EVar "noting")) (ELit (LInt 5))) (EVar "m"))) (DoLet false false (PVar "second") (EApp (EApp (EApp (EVar "HM.getOrInsertWithInPlace") (EVar "noting")) (ELit (LInt 5))) (EVar "m"))) (DoLet false false (PVar "other") (EApp (EApp (EApp (EVar "HM.getOrInsertWithInPlace") (EVar "noting")) (ELit (LInt 6))) (EVar "m"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ELit (LInt 6)) (ELit (LInt 6)) (ELit (LInt 7))) (EListLit (ELit (LInt 6)) (ELit (LInt 5))))) (ETuple (EListLit (EVar "first") (EVar "second") (EVar "other")) (EUnOp "!" (EVar "calls")))))))
(DTest false "getOrInsertWithInPlace keeps its result when the function resizes the table" (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 1))) (ETuple (ELit (LInt 2)) (ELit (LInt 2))) (ETuple (ELit (LInt 3)) (ELit (LInt 3)))))) (DoLet false false (PVar "v") (EApp (EApp (EApp (EVar "HM.getOrInsertWithInPlace") (ELam ((PVar "k")) (EBlock (DoExpr (EApp (EVar "addHundred") (EVar "m"))) (DoExpr (EBinOp "*" (EVar "k") (ELit (LInt 10))))))) (ELit (LInt 4))) (EVar "m"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 40)) (EApp (EVar "Some") (ELit (LInt 40))) (ELit (LInt 104)) (EVar "True"))) (ETuple (EVar "v") (EApp (EApp (EVar "HM.get") (ELit (LInt 4))) (EVar "m")) (EApp (EVar "HM.size") (EVar "m")) (EBinOp "==" (EVar "m") (EApp (EVar "HM.fromList") (EApp (EVar "HM.entries") (EVar "m")))))))))
(DTest false "getOrInsertWithInPlace replaces a value the function stored at the same key" (EBlock (DoLet false false (PVar "m") (EAnnot (EApp (EVar "HM.new") (ELit LUnit)) (TyApp (TyApp (TyCon "HM.HashMap") (TyCon "Int")) (TyCon "Int")))) (DoLet false false (PVar "v") (EApp (EApp (EApp (EVar "HM.getOrInsertWithInPlace") (ELam ((PVar "k")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "HM.insertInPlace") (EVar "k")) (ELit (LInt 1))) (EVar "m"))) (DoExpr (ELit (LInt 2)))))) (ELit (LInt 7))) (EVar "m"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 2)) (EListLit (ETuple (ELit (LInt 7)) (ELit (LInt 2)))))) (ETuple (EVar "v") (EApp (EVar "sortedEntries") (EVar "m")))))))
(DTypeSig false "memoFib" (TyFun (TyApp (TyApp (TyCon "HM.HashMap") (TyCon "Int")) (TyCon "Int")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "memoFib" ((PVar "memo") (PVar "n")) (EIf (EBinOp "<" (EVar "n") (ELit (LInt 2))) (EVar "n") (EApp (EApp (EApp (EVar "HM.getOrInsertWithInPlace") (ELam ((PVar "k")) (EBinOp "+" (EApp (EApp (EVar "memoFib") (EVar "memo")) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EApp (EApp (EVar "memoFib") (EVar "memo")) (EBinOp "-" (EVar "k") (ELit (LInt 2))))))) (EVar "n")) (EVar "memo"))))
(DTest false "getOrInsertWithInPlace memoizes a function that recurs into the same table" (EBlock (DoLet false false (PVar "memo") (EAnnot (EApp (EVar "HM.new") (ELit LUnit)) (TyApp (TyApp (TyCon "HM.HashMap") (TyCon "Int")) (TyCon "Int")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 12586269025)) (ELit (LInt 49)))) (ETuple (EApp (EApp (EVar "memoFib") (EVar "memo")) (ELit (LInt 50))) (EApp (EVar "HM.size") (EVar "memo")))))))
(DProp false "getOrInsertWithInPlace agrees with a map that inserts when the key is absent" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))) (pp "k" (TyCon "Int"))) (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EVar "xs"))) (DoLet false false (PVar "model") (EApp (EVar "M.fromList") (EVar "xs"))) (DoLet false false (PVar "v") (EApp (EApp (EApp (EVar "HM.getOrInsertWithInPlace") (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (ELit (LInt 1))))) (EVar "k")) (EVar "m"))) (DoLet false false (PVar "expected") (EApp (EApp (EApp (EVar "M.getOr") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EVar "k")) (EVar "model"))) (DoExpr (EBinOp "&&" (EBinOp "==" (EVar "v") (EVar "expected")) (EBinOp "==" (EApp (EVar "sortedEntries") (EVar "m")) (EApp (EVar "M.entries") (EApp (EApp (EApp (EVar "M.insert") (EVar "k")) (EVar "expected")) (EVar "model"))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("hash_map") "HM"))
(DUse false (UseGroup ("list") ((mem "reverse" false) (mem "sort" false) (mem "sortOn" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("test") ((mem "Expectation" false) (mem "expectAll" false) (mem "expectEqual" false) (mem "expectNone" false) (mem "expectFalse" false) (mem "fail" false))))
(DProp false "foldUntil on a HashMap calls f on what foldUntil on its toList calls f on" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "limit" (TyCon "Int"))) (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (ETuple (EVar "x") (EBinOp "*" (EVar "x") (ELit (LInt 2)))))) (EVar "xs")))) (DoLet false false (PVar "seenReal") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "seenModel") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "stepWith") (ELam ((PVar "seen") (PVar "acc") (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "seen"))))) (DoExpr (EIf (EBinOp ">" (EBinOp "+" (EVar "acc") (EVar "x")) (EVar "limit")) (EApp (EVar "Break") (EBinOp "+" (EBinOp "*" (EVar "acc") (ELit (LInt 1000))) (EVar "x"))) (EApp (EVar "Continue") (EBinOp "+" (EVar "acc") (EVar "x")))))))) (DoLet false false (PVar "real") (EApp (EApp (EApp (EMethodRef "foldUntil") (EApp (EVar "stepWith") (EVar "seenReal"))) (ELit (LInt 0))) (EVar "m"))) (DoLet false false (PVar "model") (EApp (EApp (EApp (EMethodRef "foldUntil") (EApp (EVar "stepWith") (EVar "seenModel"))) (ELit (LInt 0))) (EApp (EMethodRef "toList") (EVar "m")))) (DoExpr (EBinOp "&&" (EBinOp "==" (EVar "real") (EVar "model")) (EBinOp "==" (EUnOp "!" (EVar "seenReal")) (EUnOp "!" (EVar "seenModel")))))))
(DTest false "foldUntil on a HashMap that never breaks visits every value in toList order" (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (ETuple (EVar "x") (EBinOp "+" (EVar "x") (ELit (LInt 1000)))))) (ERangeList (ELit (LInt 0)) (ELit (LInt 300)) true)))) (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "visit") (ELam ((PVar "n") (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "++" (EUnOp "!" (EVar "seen")) (EListLit (EVar "x"))))) (DoExpr (EApp (EVar "Continue") (EBinOp "+" (EVar "n") (ELit (LInt 1)))))))) (DoLet false false (PVar "count") (EApp (EApp (EApp (EMethodRef "foldUntil") (EVar "visit")) (ELit (LInt 0))) (EVar "m"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 301)) (EApp (EMethodRef "toList") (EVar "m")))) (ETuple (EDictApp "count") (EUnOp "!" (EVar "seen")))))))
(DTest false "foldUntil on a HashMap that breaks at the first element visits exactly one" (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (ETuple (EVar "x") (EBinOp "+" (EVar "x") (ELit (LInt 1000)))))) (ERangeList (ELit (LInt 0)) (ELit (LInt 300)) true)))) (DoExpr (EMatch (EApp (EMethodRef "toList") (EVar "m")) (arm (PList) () (EApp (EVar "fail") (ELit (LString "the table built from [0..=300] has no first value")))) (arm (PCons (PVar "first") PWild) () (EBlock (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "breakFirst") (ELam (PWild (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "seen"))))) (DoExpr (EApp (EVar "Break") (EVar "x")))))) (DoLet false false (PVar "result") (EApp (EApp (EApp (EMethodRef "foldUntil") (EVar "breakFirst")) (ELit (LInt 0))) (EVar "m"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "first") (EListLit (EVar "first")))) (ETuple (EVar "result") (EUnOp "!" (EVar "seen")))))))))))
(DTest false "any on a HashMap of 10,000 elements that misses returns False" (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (ETuple (EVar "x") (EVar "x")))) (ERangeList (ELit (LInt 1)) (ELit (LInt 10000)) false)))) (DoExpr (EApp (EVar "expectFalse") (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EUnOp "-" (ELit (LInt 1)))))) (EVar "m"))))))
(DTest false "foldUntil on an empty HashMap is the seed" (EApp (EApp (EVar "expectEqual") (ELit (LInt 7))) (EApp (EApp (EApp (EMethodRef "foldUntil") (ELam (PWild (PVar "x")) (EApp (EVar "Break") (EVar "x")))) (ELit (LInt 7))) (EApp (EVar "HM.fromList") (EAnnot (EListLit) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))))))
(DTypeSig false "sortedEntries" (TyFun (TyApp (TyApp (TyCon "HM.HashMap") (TyCon "Int")) (TyCon "Int")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "sortedEntries" ((PVar "m")) (EApp (EApp (EVar "sortOn") (EVar "fst")) (EApp (EVar "HM.entries") (EVar "m"))))
(DTypeSig false "firstTable" (TyFun (TyCon "Unit") (TyApp (TyApp (TyCon "HM.HashMap") (TyCon "Int")) (TyCon "Int"))))
(DFunDef false "firstTable" (PWild) (EApp (EVar "HM.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10))) (ETuple (ELit (LInt 2)) (ELit (LInt 20))) (ETuple (ELit (LInt 3)) (ELit (LInt 30))))))
(DTypeSig false "secondTable" (TyFun (TyCon "Unit") (TyApp (TyApp (TyCon "HM.HashMap") (TyCon "Int")) (TyCon "Int"))))
(DFunDef false "secondTable" (PWild) (EApp (EVar "HM.fromList") (EListLit (ETuple (ELit (LInt 2)) (ELit (LInt 200))) (ETuple (ELit (LInt 3)) (ELit (LInt 300))) (ETuple (ELit (LInt 4)) (ELit (LInt 400))))))
(DTypeSig false "scribble" (TyFun (TyApp (TyApp (TyCon "HM.HashMap") (TyCon "Int")) (TyCon "Int")) (TyCon "Unit")))
(DFunDef false "scribble" ((PVar "m")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "HM.insertInPlace") (ELit (LInt 1))) (EUnOp "-" (ELit (LInt 1)))) (EVar "m"))) (DoExpr (EApp (EApp (EApp (EVar "HM.insertInPlace") (ELit (LInt 100))) (ELit (LInt 100))) (EVar "m"))) (DoExpr (EApp (EApp (EVar "HM.deleteInPlace") (ELit (LInt 2))) (EVar "m")))))
(DTest false "insertWithInPlace gives the function the new value first and the old value second" (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EListLit (ETuple (ELit (LInt 2)) (ELit (LInt 200)))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "HM.insertWithInPlace") (ELam ((PVar "new") (PVar "old")) (EBinOp "+" (EBinOp "*" (EVar "new") (ELit (LInt 1000))) (EVar "old")))) (ELit (LInt 2))) (ELit (LInt 7))) (EVar "m"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 7200)))) (EApp (EApp (EVar "HM.get") (ELit (LInt 2))) (EVar "m"))))))
(DTest false "insertWithInPlace on an absent key stores the new value and grows the table" (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EListLit (ETuple (ELit (LInt 2)) (ELit (LInt 200)))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "HM.insertWithInPlace") (ELam ((PVar "new") (PVar "old")) (EBinOp "+" (EBinOp "*" (EVar "new") (ELit (LInt 1000))) (EVar "old")))) (ELit (LInt 5))) (ELit (LInt 7))) (EVar "m"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 2)) (EApp (EVar "Some") (ELit (LInt 7))))) (ETuple (EApp (EVar "HM.size") (EVar "m")) (EApp (EApp (EVar "HM.get") (ELit (LInt 5))) (EVar "m")))))))
(DTest false "insertWithInPlace on a present key leaves the size alone" (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EListLit (ETuple (ELit (LInt 2)) (ELit (LInt 200)))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "HM.insertWithInPlace") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "-" (EVar "$sec$a") (EVar "$sec$b")))) (ELit (LInt 2))) (ELit (LInt 7))) (EVar "m"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 1)) (EApp (EVar "Some") (EUnOp "-" (ELit (LInt 193)))))) (ETuple (EApp (EVar "HM.size") (EVar "m")) (EApp (EApp (EVar "HM.get") (ELit (LInt 2))) (EVar "m")))))))
(DTest false "adjustInPlace replaces the value at a present key" (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10))) (ETuple (ELit (LInt 2)) (ELit (LInt 20)))))) (DoExpr (EApp (EApp (EApp (EVar "HM.adjustInPlace") (ELam ((PVar "$sec$s")) (EBinOp "*" (EVar "$sec$s") (ELit (LInt 3))))) (ELit (LInt 2))) (EVar "m"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ELit (LString "HashMap { 1 => 10, 2 => 60 }"))) (EApp (EMethodRef "display") (EVar "m"))))))
(DTest false "adjustInPlace on an absent key changes neither the size nor the rendering" (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10))) (ETuple (ELit (LInt 2)) (ELit (LInt 20)))))) (DoLet false false (PVar "before") (EApp (EMethodRef "display") (EVar "m"))) (DoExpr (EApp (EApp (EApp (EVar "HM.adjustInPlace") (ELam ((PVar "$sec$s")) (EBinOp "*" (EVar "$sec$s") (ELit (LInt 3))))) (ELit (LInt 9))) (EVar "m"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 2)) (EVar "before"))) (ETuple (EApp (EVar "HM.size") (EVar "m")) (EApp (EMethodRef "display") (EVar "m")))))))
(DProp false "insertWithInPlace agrees with map.insertWith" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))) (pp "k" (TyCon "Int")) (pp "v" (TyCon "Int"))) (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EVar "xs"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "HM.insertWithInPlace") (ELam ((PVar "new") (PVar "old")) (EBinOp "-" (EBinOp "*" (EVar "new") (ELit (LInt 7))) (EVar "old")))) (EVar "k")) (EVar "v")) (EVar "m"))) (DoExpr (EBinOp "==" (EApp (EVar "sortedEntries") (EVar "m")) (EApp (EVar "M.entries") (EApp (EApp (EApp (EApp (EVar "M.insertWith") (ELam ((PVar "new") (PVar "old")) (EBinOp "-" (EBinOp "*" (EVar "new") (ELit (LInt 7))) (EVar "old")))) (EVar "k")) (EVar "v")) (EApp (EVar "M.fromList") (EVar "xs"))))))))
(DProp false "adjustInPlace agrees with map.adjust" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))) (pp "k" (TyCon "Int"))) (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EVar "xs"))) (DoExpr (EApp (EApp (EApp (EVar "HM.adjustInPlace") (ELam ((PVar "v")) (EBinOp "+" (EBinOp "*" (EVar "v") (ELit (LInt 7))) (ELit (LInt 1))))) (EVar "k")) (EVar "m"))) (DoExpr (EBinOp "==" (EApp (EVar "sortedEntries") (EVar "m")) (EApp (EVar "M.entries") (EApp (EApp (EApp (EVar "M.adjust") (ELam ((PVar "v")) (EBinOp "+" (EBinOp "*" (EVar "v") (ELit (LInt 7))) (ELit (LInt 1))))) (EVar "k")) (EApp (EVar "M.fromList") (EVar "xs"))))))))
(DTest false "singleton holds one entry" (EApp (EApp (EVar "expectEqual") (ELit (LString "HashMap { 4 => 40 }"))) (EApp (EMethodRef "display") (EApp (EApp (EVar "HM.singleton") (ELit (LInt 4))) (ELit (LInt 40))))))
(DTest false "two singletons of the same entry share nothing" (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "HM.singleton") (ELit (LInt 4))) (ELit (LInt 40)))) (DoLet false false (PVar "b") (EApp (EApp (EVar "HM.singleton") (ELit (LInt 4))) (ELit (LInt 40)))) (DoExpr (EApp (EVar "scribble") (EVar "a"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ELit (LString "HashMap { 4 => 40 }"))) (EApp (EMethodRef "display") (EVar "b"))))))
(DTest false "union keeps the first table's value on a shared key" (EApp (EApp (EVar "expectEqual") (ELit (LString "HashMap { 1 => 10, 2 => 20, 3 => 30, 4 => 400 }"))) (EApp (EMethodRef "display") (EApp (EApp (EVar "HM.union") (EApp (EVar "firstTable") (ELit LUnit))) (EApp (EVar "secondTable") (ELit LUnit))))))
(DTest false "unionWith calls the function with the first table's value first" (EApp (EApp (EVar "expectEqual") (ELit (LString "HashMap { 1 => 10, 2 => -180, 3 => -270, 4 => 400 }"))) (EApp (EMethodRef "display") (EApp (EApp (EApp (EVar "HM.unionWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "-" (EVar "$sec$a") (EVar "$sec$b")))) (EApp (EVar "firstTable") (ELit LUnit))) (EApp (EVar "secondTable") (ELit LUnit))))))
(DTest false "difference keeps the entries of the first table whose key is absent from the second" (EApp (EApp (EVar "expectEqual") (ELit (LString "HashMap { 1 => 10 }"))) (EApp (EMethodRef "display") (EApp (EApp (EVar "HM.difference") (EApp (EVar "firstTable") (ELit LUnit))) (EApp (EVar "secondTable") (ELit LUnit))))))
(DTest false "difference accepts a second table with another value type" (EBlock (DoLet false false (PVar "names") (EApp (EVar "HM.fromList") (EListLit (ETuple (ELit (LInt 2)) (ELit (LString "two"))) (ETuple (ELit (LInt 9)) (ELit (LString "nine")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ELit (LString "HashMap { 1 => 10, 3 => 30 }"))) (EApp (EMethodRef "display") (EApp (EApp (EVar "HM.difference") (EApp (EVar "firstTable") (ELit LUnit))) (EVar "names")))))))
(DTest false "intersectionWith calls the function with the first table's value first" (EApp (EApp (EVar "expectEqual") (ELit (LString "HashMap { 2 => -180, 3 => -270 }"))) (EApp (EMethodRef "display") (EApp (EApp (EApp (EVar "HM.intersectionWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "-" (EVar "$sec$a") (EVar "$sec$b")))) (EApp (EVar "firstTable") (ELit LUnit))) (EApp (EVar "secondTable") (ELit LUnit))))))
(DTest false "intersectionWith may change the value type" (EBlock (DoLet false false (PVar "names") (EApp (EVar "HM.fromList") (EListLit (ETuple (ELit (LInt 2)) (ELit (LString "two"))) (ETuple (ELit (LInt 9)) (ELit (LString "nine")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "20:two")))) (EApp (EApp (EVar "HM.get") (ELit (LInt 2))) (EApp (EApp (EApp (EVar "HM.intersectionWith") (ELam ((PVar "n") (PVar "s")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "s"))) (ELit (LString ""))))) (EApp (EVar "firstTable") (ELit LUnit))) (EVar "names")))))))
(DTypeSig false "expectFreshBinary" (TyFun (TyFun (TyApp (TyApp (TyCon "HM.HashMap") (TyCon "Int")) (TyCon "Int")) (TyFun (TyApp (TyApp (TyCon "HM.HashMap") (TyCon "Int")) (TyCon "Int")) (TyApp (TyApp (TyCon "HM.HashMap") (TyCon "Int")) (TyCon "Int")))) (TyCon "Expectation")))
(DFunDef false "expectFreshBinary" ((PVar "op")) (EBlock (DoLet false false (PVar "a") (EApp (EVar "firstTable") (ELit LUnit))) (DoLet false false (PVar "b") (EApp (EVar "secondTable") (ELit LUnit))) (DoLet false false (PVar "r") (EApp (EApp (EVar "op") (EVar "a")) (EVar "b"))) (DoLet false false (PVar "before") (EApp (EMethodRef "display") (EVar "r"))) (DoExpr (EApp (EVar "scribble") (EVar "a"))) (DoExpr (EApp (EVar "scribble") (EVar "b"))) (DoLet false false (PVar "a2") (EApp (EVar "firstTable") (ELit LUnit))) (DoLet false false (PVar "b2") (EApp (EVar "secondTable") (ELit LUnit))) (DoLet false false (PVar "r2") (EApp (EApp (EVar "op") (EVar "a2")) (EVar "b2"))) (DoExpr (EApp (EVar "scribble") (EVar "r2"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "before")) (EApp (EMethodRef "display") (EVar "r"))) (EApp (EApp (EVar "expectEqual") (EApp (EMethodRef "display") (EApp (EVar "firstTable") (ELit LUnit)))) (EApp (EMethodRef "display") (EVar "a2"))) (EApp (EApp (EVar "expectEqual") (EApp (EMethodRef "display") (EApp (EVar "secondTable") (ELit LUnit)))) (EApp (EMethodRef "display") (EVar "b2"))))))))
(DTest false "union shares no mutable cell with either argument" (EApp (EVar "expectFreshBinary") (EVar "HM.union")))
(DTest false "unionWith shares no mutable cell with either argument" (EApp (EVar "expectFreshBinary") (EApp (EVar "HM.unionWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b"))))))
(DTest false "difference shares no mutable cell with either argument" (EApp (EVar "expectFreshBinary") (EVar "HM.difference")))
(DTest false "intersectionWith shares no mutable cell with either argument" (EApp (EVar "expectFreshBinary") (EApp (EVar "HM.intersectionWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b"))))))
(DProp false "union agrees with map.union" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))) (pp "ys" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBinOp "==" (EApp (EVar "sortedEntries") (EApp (EApp (EVar "HM.union") (EApp (EVar "HM.fromList") (EVar "xs"))) (EApp (EVar "HM.fromList") (EVar "ys")))) (EApp (EVar "M.entries") (EApp (EApp (EVar "M.union") (EApp (EVar "M.fromList") (EVar "xs"))) (EApp (EVar "M.fromList") (EVar "ys"))))))
(DProp false "unionWith agrees with map.unionWith" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))) (pp "ys" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBinOp "==" (EApp (EVar "sortedEntries") (EApp (EApp (EApp (EVar "HM.unionWith") (ELam ((PVar "x") (PVar "y")) (EBinOp "-" (EBinOp "*" (EVar "x") (ELit (LInt 3))) (EVar "y")))) (EApp (EVar "HM.fromList") (EVar "xs"))) (EApp (EVar "HM.fromList") (EVar "ys")))) (EApp (EVar "M.entries") (EApp (EApp (EApp (EVar "M.unionWith") (ELam ((PVar "x") (PVar "y")) (EBinOp "-" (EBinOp "*" (EVar "x") (ELit (LInt 3))) (EVar "y")))) (EApp (EVar "M.fromList") (EVar "xs"))) (EApp (EVar "M.fromList") (EVar "ys"))))))
(DProp false "difference agrees with map.difference" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))) (pp "ys" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBinOp "==" (EApp (EVar "sortedEntries") (EApp (EApp (EVar "HM.difference") (EApp (EVar "HM.fromList") (EVar "xs"))) (EApp (EVar "HM.fromList") (EVar "ys")))) (EApp (EVar "M.entries") (EApp (EApp (EVar "M.difference") (EApp (EVar "M.fromList") (EVar "xs"))) (EApp (EVar "M.fromList") (EVar "ys"))))))
(DProp false "intersectionWith agrees with map.intersectionWith" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))) (pp "ys" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBinOp "==" (EApp (EVar "sortedEntries") (EApp (EApp (EApp (EVar "HM.intersectionWith") (ELam ((PVar "x") (PVar "y")) (EBinOp "-" (EBinOp "*" (EVar "x") (ELit (LInt 3))) (EVar "y")))) (EApp (EVar "HM.fromList") (EVar "xs"))) (EApp (EVar "HM.fromList") (EVar "ys")))) (EApp (EVar "M.entries") (EApp (EApp (EApp (EVar "M.intersectionWith") (ELam ((PVar "x") (PVar "y")) (EBinOp "-" (EBinOp "*" (EVar "x") (ELit (LInt 3))) (EVar "y")))) (EApp (EVar "M.fromList") (EVar "xs"))) (EApp (EVar "M.fromList") (EVar "ys"))))))
(DTest false "filterWithKey keeps the entries the predicate accepts" (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (ETuple (EVar "i") (EBinOp "*" (EVar "i") (ELit (LInt 10)))))) (ERangeList (ELit (LInt 1)) (ELit (LInt 20)) true)))) (DoLet false false (PVar "kept") (EApp (EApp (EVar "HM.filterWithKey") (ELam ((PVar "k") (PVar "v")) (EBinOp "&&" (EBinOp "==" (EBinOp "%" (EVar "k") (ELit (LInt 3))) (ELit (LInt 0))) (EBinOp ">" (EVar "v") (ELit (LInt 100)))))) (EVar "m"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 12)) (ELit (LInt 120))) (ETuple (ELit (LInt 15)) (ELit (LInt 150))) (ETuple (ELit (LInt 18)) (ELit (LInt 180))))) (EApp (EVar "sortedEntries") (EVar "kept"))))))
(DTest false "mapWithKey rewrites each value from its key and value" (EApp (EApp (EVar "expectEqual") (ELit (LString "HashMap { 1 => 11, 2 => 22, 3 => 33 }"))) (EApp (EMethodRef "display") (EApp (EApp (EVar "HM.mapWithKey") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))) (EApp (EVar "firstTable") (ELit LUnit))))))
(DTest false "mapWithKey may change the value type" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "2:20")))) (EApp (EApp (EVar "HM.get") (ELit (LInt 2))) (EApp (EApp (EVar "HM.mapWithKey") (ELam ((PVar "k") (PVar "v")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString ""))))) (EApp (EVar "firstTable") (ELit LUnit))))))
(DTest false "filterWithKey draws once per entry and calls the predicate once per entry" (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (ETuple (EVar "i") (EBinOp "*" (EVar "i") (ELit (LInt 10)))))) (ERangeList (ELit (LInt 1)) (ELit (LInt 50)) true)))) (DoLet false false (PVar "visits") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "kept") (EApp (EApp (EVar "HM.filterWithKey") (ELam ((PVar "k") PWild) (EBlock (DoLet false false (PVar "zero") (EApp (EApp (EVar "randomInt") (ELit (LInt 0))) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "visits")) (EBinOp "::" (EVar "k") (EUnOp "!" (EVar "visits"))))) (DoExpr (EBinOp "==" (EBinOp "%" (EVar "k") (ELit (LInt 2))) (EVar "zero")))))) (EVar "m"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ERangeList (ELit (LInt 1)) (ELit (LInt 50)) true)) (EApp (EVar "sort") (EUnOp "!" (EVar "visits")))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 25))) (EApp (EVar "HM.size") (EVar "kept"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 40)))) (EApp (EApp (EVar "HM.get") (ELit (LInt 4))) (EVar "kept"))) (EApp (EVar "expectNone") (EApp (EApp (EVar "HM.get") (ELit (LInt 5))) (EVar "kept"))))))))
(DTest false "mapWithKey draws once per entry and calls the function once per entry" (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (ETuple (EVar "i") (EBinOp "*" (EVar "i") (ELit (LInt 10)))))) (ERangeList (ELit (LInt 1)) (ELit (LInt 50)) true)))) (DoLet false false (PVar "visits") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "out") (EApp (EApp (EVar "HM.mapWithKey") (ELam ((PVar "k") (PVar "v")) (EBlock (DoLet false false (PVar "zero") (EApp (EApp (EVar "randomInt") (ELit (LInt 0))) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "visits")) (EBinOp "::" (EVar "k") (EUnOp "!" (EVar "visits"))))) (DoExpr (EBinOp "+" (EVar "v") (EVar "zero")))))) (EVar "m"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ERangeList (ELit (LInt 1)) (ELit (LInt 50)) true)) (EApp (EVar "sort") (EUnOp "!" (EVar "visits")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "sortedEntries") (EVar "m"))) (EApp (EVar "sortedEntries") (EVar "out"))))))))
(DTypeSig false "expectFreshUnary" (TyFun (TyFun (TyApp (TyApp (TyCon "HM.HashMap") (TyCon "Int")) (TyCon "Int")) (TyApp (TyApp (TyCon "HM.HashMap") (TyCon "Int")) (TyCon "Int"))) (TyCon "Expectation")))
(DFunDef false "expectFreshUnary" ((PVar "op")) (EApp (EVar "expectFreshBinary") (ELam ((PVar "a") PWild) (EApp (EVar "op") (EVar "a")))))
(DTest false "filterWithKey shares no mutable cell with its argument" (EApp (EVar "expectFreshUnary") (EApp (EVar "HM.filterWithKey") (ELam ((PVar "k") PWild) (EBinOp ">" (EVar "k") (ELit (LInt 1)))))))
(DTest false "mapWithKey shares no mutable cell with its argument" (EApp (EVar "expectFreshUnary") (EApp (EVar "HM.mapWithKey") (ELam (PWild (PVar "v")) (EBinOp "+" (EVar "v") (ELit (LInt 1)))))))
(DTypeSig false "addBeside" (TyFun (TyApp (TyApp (TyCon "HM.HashMap") (TyCon "Int")) (TyCon "Int")) (TyFun (TyCon "Int") (TyCon "Unit"))))
(DFunDef false "addBeside" ((PVar "m") (PVar "k")) (EApp (EApp (EApp (EVar "HM.insertInPlace") (EBinOp "+" (EVar "k") (ELit (LInt 100)))) (ELit (LInt 0))) (EVar "m")))
(DTypeSig false "addHundred" (TyFun (TyApp (TyApp (TyCon "HM.HashMap") (TyCon "Int")) (TyCon "Int")) (TyCon "Unit")))
(DFunDef false "addHundred" ((PVar "m")) (EApp (EApp (EVar "forEachUpTo") (ELit (LInt 100))) (ELam ((PVar "i")) (EApp (EApp (EApp (EVar "HM.insertInPlace") (EBinOp "+" (ELit (LInt 1000)) (EVar "i"))) (ELit (LInt 0))) (EVar "m")))))
(DTest false "mapWithKey of a callback that writes its argument maps the entries present at the call" (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 1))) (ETuple (ELit (LInt 2)) (ELit (LInt 2))) (ETuple (ELit (LInt 3)) (ELit (LInt 3)))))) (DoLet false false (PVar "visits") (EAnnot (EApp (EVar "Ref") (ELit (LInt 0))) (TyApp (TyCon "Ref") (TyCon "Int")))) (DoLet false false (PVar "r") (EApp (EApp (EVar "HM.mapWithKey") (ELam ((PVar "k") (PVar "v")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "visits")) (EBinOp "+" (EUnOp "!" (EVar "visits")) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "addBeside") (EVar "m")) (EVar "k"))) (DoExpr (EBinOp "*" (EVar "v") (ELit (LInt 10))))))) (EVar "m"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 3)) (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10))) (ETuple (ELit (LInt 2)) (ELit (LInt 20))) (ETuple (ELit (LInt 3)) (ELit (LInt 30)))) (EVar "True") (ELit (LInt 3)))) (ETuple (EApp (EVar "HM.size") (EVar "r")) (EApp (EVar "sortedEntries") (EVar "r")) (EBinOp "==" (EVar "r") (EApp (EVar "HM.fromList") (EApp (EVar "HM.entries") (EVar "r")))) (EUnOp "!" (EVar "visits")))))))
(DTest false "mapWithKey of a callback that resizes its argument maps the entries present at the call" (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 1))) (ETuple (ELit (LInt 2)) (ELit (LInt 2))) (ETuple (ELit (LInt 3)) (ELit (LInt 3)))))) (DoLet false false (PVar "visits") (EAnnot (EApp (EVar "Ref") (ELit (LInt 0))) (TyApp (TyCon "Ref") (TyCon "Int")))) (DoLet false false (PVar "r") (EApp (EApp (EVar "HM.mapWithKey") (ELam (PWild (PVar "v")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "visits")) (EBinOp "+" (EUnOp "!" (EVar "visits")) (ELit (LInt 1))))) (DoExpr (EApp (EVar "addHundred") (EVar "m"))) (DoExpr (EBinOp "*" (EVar "v") (ELit (LInt 10))))))) (EVar "m"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 3)) (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10))) (ETuple (ELit (LInt 2)) (ELit (LInt 20))) (ETuple (ELit (LInt 3)) (ELit (LInt 30)))) (EVar "True") (ELit (LInt 3)))) (ETuple (EApp (EVar "HM.size") (EVar "r")) (EApp (EVar "sortedEntries") (EVar "r")) (EBinOp "==" (EVar "r") (EApp (EVar "HM.fromList") (EApp (EVar "HM.entries") (EVar "r")))) (EUnOp "!" (EVar "visits")))))))
(DTest false "filterWithKey of a callback that writes its argument filters the entries present at the call" (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 1))) (ETuple (ELit (LInt 2)) (ELit (LInt 2))) (ETuple (ELit (LInt 3)) (ELit (LInt 3)))))) (DoLet false false (PVar "visits") (EAnnot (EApp (EVar "Ref") (ELit (LInt 0))) (TyApp (TyCon "Ref") (TyCon "Int")))) (DoLet false false (PVar "r") (EApp (EApp (EVar "HM.filterWithKey") (ELam ((PVar "k") PWild) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "visits")) (EBinOp "+" (EUnOp "!" (EVar "visits")) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "addBeside") (EVar "m")) (EVar "k"))) (DoExpr (EVar "True"))))) (EVar "m"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 3)) (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 1))) (ETuple (ELit (LInt 2)) (ELit (LInt 2))) (ETuple (ELit (LInt 3)) (ELit (LInt 3)))) (EVar "True") (ELit (LInt 3)))) (ETuple (EApp (EVar "HM.size") (EVar "r")) (EApp (EVar "sortedEntries") (EVar "r")) (EBinOp "==" (EVar "r") (EApp (EVar "HM.fromList") (EApp (EVar "HM.entries") (EVar "r")))) (EUnOp "!" (EVar "visits")))))))
(DTest false "filterWithKey of a callback that resizes its argument filters the entries present at the call" (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 1))) (ETuple (ELit (LInt 2)) (ELit (LInt 2))) (ETuple (ELit (LInt 3)) (ELit (LInt 3)))))) (DoLet false false (PVar "visits") (EAnnot (EApp (EVar "Ref") (ELit (LInt 0))) (TyApp (TyCon "Ref") (TyCon "Int")))) (DoLet false false (PVar "r") (EApp (EApp (EVar "HM.filterWithKey") (ELam (PWild PWild) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "visits")) (EBinOp "+" (EUnOp "!" (EVar "visits")) (ELit (LInt 1))))) (DoExpr (EApp (EVar "addHundred") (EVar "m"))) (DoExpr (EVar "True"))))) (EVar "m"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 3)) (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 1))) (ETuple (ELit (LInt 2)) (ELit (LInt 2))) (ETuple (ELit (LInt 3)) (ELit (LInt 3)))) (EVar "True") (ELit (LInt 3)))) (ETuple (EApp (EVar "HM.size") (EVar "r")) (EApp (EVar "sortedEntries") (EVar "r")) (EBinOp "==" (EVar "r") (EApp (EVar "HM.fromList") (EApp (EVar "HM.entries") (EVar "r")))) (EUnOp "!" (EVar "visits")))))))
(DTest false "filterWithKey of nothing and of everything" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "HM.size") (EApp (EApp (EVar "HM.filterWithKey") (ELam (PWild PWild) (EVar "False"))) (EApp (EVar "firstTable") (ELit LUnit))))) (EApp (EApp (EVar "expectEqual") (EApp (EMethodRef "display") (EApp (EVar "firstTable") (ELit LUnit)))) (EApp (EMethodRef "display") (EApp (EApp (EVar "HM.filterWithKey") (ELam (PWild PWild) (EVar "True"))) (EApp (EVar "firstTable") (ELit LUnit))))))))
(DProp false "filterWithKey agrees with map.filterWithKey" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBinOp "==" (EApp (EVar "sortedEntries") (EApp (EApp (EVar "HM.filterWithKey") (ELam ((PVar "k") (PVar "v")) (EApp (EVar "isEven") (EBinOp "+" (EVar "k") (EVar "v"))))) (EApp (EVar "HM.fromList") (EVar "xs")))) (EApp (EVar "M.entries") (EApp (EApp (EVar "M.filterWithKey") (ELam ((PVar "k") (PVar "v")) (EApp (EVar "isEven") (EBinOp "+" (EVar "k") (EVar "v"))))) (EApp (EVar "M.fromList") (EVar "xs"))))))
(DProp false "mapWithKey agrees with map.mapWithKey" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBinOp "==" (EApp (EVar "sortedEntries") (EApp (EApp (EVar "HM.mapWithKey") (ELam ((PVar "k") (PVar "v")) (EBinOp "+" (EBinOp "*" (EVar "k") (ELit (LInt 3))) (EVar "v")))) (EApp (EVar "HM.fromList") (EVar "xs")))) (EApp (EVar "M.entries") (EApp (EApp (EVar "M.mapWithKey") (ELam ((PVar "k") (PVar "v")) (EBinOp "+" (EBinOp "*" (EVar "k") (ELit (LInt 3))) (EVar "v")))) (EApp (EVar "M.fromList") (EVar "xs"))))))
(DProp false "a filtered table counts the entries it kept" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "kept") (EApp (EApp (EVar "HM.filterWithKey") (ELam ((PVar "k") PWild) (EBinOp "==" (EBinOp "%" (EVar "k") (ELit (LInt 3))) (ELit (LInt 0))))) (EApp (EVar "HM.fromList") (EVar "xs")))) (DoExpr (EBinOp "==" (EApp (EVar "HM.size") (EVar "kept")) (EApp (EMethodRef "length") (EApp (EVar "HM.entries") (EVar "kept")))))))
(DTypeSig false "big" (TyCon "Int"))
(DFunDef false "big" () (ELit (LInt 12000)))
(DTypeSig false "forEachUpTo" (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "Int") (TyCon "Unit")) (TyCon "Unit"))))
(DFunDef false "forEachUpTo" ((PVar "n") (PVar "f")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp "<=" (EVar "i") (EVar "n")) (EBlock (DoExpr (EApp (EVar "f") (EVar "i"))) (DoExpr (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (ELit LUnit))))) (EApp (EVar "go") (ELit (LInt 1)))))
(DTypeSig false "bigTable" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "HM.HashMap") (TyCon "Int")) (TyCon "Int"))))
(DFunDef false "bigTable" ((PVar "v")) (EApp (EVar "HM.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (ETuple (EVar "i") (EVar "v")))) (ERangeList (ELit (LInt 1)) (EVar "big") true))))
(DTypeSig false "total" (TyFun (TyApp (TyApp (TyCon "HM.HashMap") (TyCon "Int")) (TyCon "Int")) (TyCon "Int")))
(DFunDef false "total" ((PVar "m")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))) (ELit (LInt 0))) (EVar "m")))
(DTest false "singleton at 12,000 keys returns a table of one entry each time" (EBlock (DoLet false false (PVar "counted") (EAnnot (EApp (EVar "Ref") (ELit (LInt 0))) (TyApp (TyCon "Ref") (TyCon "Int")))) (DoExpr (EApp (EApp (EVar "forEachUpTo") (EVar "big")) (ELam ((PVar "i")) (EApp (EApp (EVar "$setRef") (EVar "counted")) (EBinOp "+" (EUnOp "!" (EVar "counted")) (EApp (EVar "HM.size") (EApp (EApp (EVar "HM.singleton") (EVar "i")) (EVar "i")))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EVar "big")) (EUnOp "!" (EVar "counted"))))))
(DTest false "insertWithInPlace at 12,000 keys combines on the second pass" (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.new") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "forEachUpTo") (EVar "big")) (ELam ((PVar "i")) (EApp (EApp (EApp (EApp (EVar "HM.insertWithInPlace") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))) (EVar "i")) (ELit (LInt 1))) (EVar "m"))))) (DoExpr (EApp (EApp (EVar "forEachUpTo") (EVar "big")) (ELam ((PVar "i")) (EApp (EApp (EApp (EApp (EVar "HM.insertWithInPlace") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))) (EVar "i")) (ELit (LInt 1))) (EVar "m"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "big") (EBinOp "*" (ELit (LInt 2)) (EVar "big")))) (ETuple (EApp (EVar "HM.size") (EVar "m")) (EApp (EVar "total") (EVar "m")))))))
(DTest false "adjustInPlace at 12,000 keys changes every value" (EBlock (DoLet false false (PVar "m") (EApp (EVar "bigTable") (ELit (LInt 1)))) (DoExpr (EApp (EApp (EVar "forEachUpTo") (EVar "big")) (ELam ((PVar "i")) (EApp (EApp (EApp (EVar "HM.adjustInPlace") (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (EVar "i")))) (EVar "i")) (EVar "m"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "big") (EBinOp "+" (EVar "big") (EBinOp "/" (EBinOp "*" (EVar "big") (EBinOp "+" (EVar "big") (ELit (LInt 1)))) (ELit (LInt 2)))))) (ETuple (EApp (EVar "HM.size") (EVar "m")) (EApp (EVar "total") (EVar "m")))))))
(DTest false "union of two tables of 12,000 entries sharing every key" (EBlock (DoLet false false (PVar "u") (EApp (EApp (EVar "HM.union") (EApp (EVar "bigTable") (ELit (LInt 1)))) (EApp (EVar "bigTable") (ELit (LInt 2))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "big") (EVar "big"))) (ETuple (EApp (EVar "HM.size") (EVar "u")) (EApp (EVar "total") (EVar "u")))))))
(DTest false "union of two disjoint halves of 12,000 entries" (EBlock (DoLet false false (PVar "lower") (EApp (EVar "HM.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (ETuple (EVar "i") (ELit (LInt 1))))) (ERangeList (ELit (LInt 1)) (EBinOp "/" (EVar "big") (ELit (LInt 2))) true)))) (DoLet false false (PVar "upper") (EApp (EVar "HM.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (ETuple (EVar "i") (ELit (LInt 2))))) (ERangeList (EBinOp "+" (EBinOp "/" (EVar "big") (ELit (LInt 2))) (ELit (LInt 1))) (EVar "big") true)))) (DoLet false false (PVar "u") (EApp (EApp (EVar "HM.union") (EVar "lower")) (EVar "upper"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "big") (EBinOp "*" (EBinOp "/" (EVar "big") (ELit (LInt 2))) (ELit (LInt 3))))) (ETuple (EApp (EVar "HM.size") (EVar "u")) (EApp (EVar "total") (EVar "u")))))))
(DTest false "unionWith of two tables of 12,000 entries sharing every key" (EBlock (DoLet false false (PVar "u") (EApp (EApp (EApp (EVar "HM.unionWith") (ELam ((PVar "x") (PVar "y")) (EBinOp "+" (EBinOp "*" (EVar "x") (ELit (LInt 10))) (EVar "y")))) (EApp (EVar "bigTable") (ELit (LInt 1)))) (EApp (EVar "bigTable") (ELit (LInt 2))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "big") (EBinOp "*" (ELit (LInt 12)) (EVar "big")))) (ETuple (EApp (EVar "HM.size") (EVar "u")) (EApp (EVar "total") (EVar "u")))))))
(DTest false "difference of 12,000 entries by 6,000 of them" (EBlock (DoLet false false (PVar "evens") (EApp (EVar "HM.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (ETuple (EBinOp "*" (EVar "i") (ELit (LInt 2))) (ELit (LString "even"))))) (ERangeList (ELit (LInt 1)) (EBinOp "/" (EVar "big") (ELit (LInt 2))) true)))) (DoLet false false (PVar "d") (EApp (EApp (EVar "HM.difference") (EApp (EVar "bigTable") (ELit (LInt 1)))) (EVar "evens"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EBinOp "/" (EVar "big") (ELit (LInt 2))) (EBinOp "/" (EVar "big") (ELit (LInt 2))))) (ETuple (EApp (EVar "HM.size") (EVar "d")) (EApp (EVar "total") (EVar "d")))))))
(DTest false "intersectionWith of two tables of 12,000 entries sharing every key" (EBlock (DoLet false false (PVar "r") (EApp (EApp (EApp (EVar "HM.intersectionWith") (ELam ((PVar "x") (PVar "y")) (EBinOp "+" (EBinOp "*" (EVar "x") (ELit (LInt 10))) (EVar "y")))) (EApp (EVar "bigTable") (ELit (LInt 1)))) (EApp (EVar "bigTable") (ELit (LInt 2))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "big") (EBinOp "*" (ELit (LInt 12)) (EVar "big")))) (ETuple (EApp (EVar "HM.size") (EVar "r")) (EApp (EVar "total") (EVar "r")))))))
(DTest false "filterWithKey of 12,000 entries keeps the even keys" (EBlock (DoLet false false (PVar "kept") (EApp (EApp (EVar "HM.filterWithKey") (ELam ((PVar "k") PWild) (EApp (EVar "isEven") (EVar "k")))) (EApp (EVar "bigTable") (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EBinOp "/" (EVar "big") (ELit (LInt 2))) (EBinOp "/" (EVar "big") (ELit (LInt 2))))) (ETuple (EApp (EVar "HM.size") (EVar "kept")) (EApp (EVar "total") (EVar "kept")))))))
(DTest false "mapWithKey of 12,000 entries rewrites every value" (EBlock (DoLet false false (PVar "out") (EApp (EApp (EVar "HM.mapWithKey") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))) (EApp (EVar "bigTable") (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "big") (EBinOp "+" (EVar "big") (EBinOp "/" (EBinOp "*" (EVar "big") (EBinOp "+" (EVar "big") (ELit (LInt 1)))) (ELit (LInt 2)))))) (ETuple (EApp (EVar "HM.size") (EVar "out")) (EApp (EVar "total") (EVar "out")))))))
(DTest false "insertWithInPlace and adjustInPlace run an effectful function once, on the stored value" (EBlock (DoLet false false (PVar "calls") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false true (PVar "noting") (ELam ((PVar "v")) (EBlock (DoExpr (EApp (EVar "sleepMs") (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "::" (EVar "v") (EUnOp "!" (EVar "calls"))))) (DoExpr (EBinOp "+" (EVar "v") (ELit (LInt 1))))))) (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 1)))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "HM.insertWithInPlace") (ELam ((PVar "new") (PVar "old")) (EBinOp "+" (EApp (EVar "noting") (EVar "old")) (EVar "new")))) (ELit (LInt 1))) (ELit (LInt 5))) (EVar "m"))) (DoExpr (EApp (EApp (EApp (EVar "HM.adjustInPlace") (EVar "noting")) (ELit (LInt 1))) (EVar "m"))) (DoExpr (EApp (EApp (EApp (EVar "HM.adjustInPlace") (EVar "noting")) (ELit (LInt 2))) (EVar "m"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 8))) (EListLit (ELit (LInt 7)) (ELit (LInt 1))))) (ETuple (EApp (EApp (EVar "HM.get") (ELit (LInt 1))) (EVar "m")) (EUnOp "!" (EVar "calls")))))))
(DTest false "unionWith and intersectionWith run an effectful function once per shared key" (EBlock (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false true (PVar "noting") (ELam ((PVar "a")) (ELam ((PVar "b")) (EBlock (DoExpr (EApp (EVar "sleepMs") (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "a") (EUnOp "!" (EVar "seen"))))) (DoExpr (EBinOp "+" (EVar "a") (EVar "b"))))))) (DoLet false false (PVar "a") (EApp (EVar "HM.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 1))) (ETuple (ELit (LInt 2)) (ELit (LInt 2))) (ETuple (ELit (LInt 3)) (ELit (LInt 3)))))) (DoLet false false (PVar "b") (EApp (EVar "HM.fromList") (EListLit (ETuple (ELit (LInt 2)) (ELit (LInt 20))) (ETuple (ELit (LInt 3)) (ELit (LInt 30))) (ETuple (ELit (LInt 4)) (ELit (LInt 40)))))) (DoLet false false (PVar "both") (EApp (EApp (EApp (EVar "HM.intersectionWith") (EVar "noting")) (EVar "a")) (EVar "b"))) (DoLet false false (PVar "afterIntersection") (EApp (EVar "sort") (EUnOp "!" (EVar "seen")))) (DoLet false false (PVar "either") (EApp (EApp (EApp (EVar "HM.unionWith") (EVar "noting")) (EVar "a")) (EVar "b"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ETuple (ELit (LInt 2)) (ELit (LInt 22))) (ETuple (ELit (LInt 3)) (ELit (LInt 33)))) (EListLit (ELit (LInt 2)) (ELit (LInt 3))) (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 1))) (ETuple (ELit (LInt 2)) (ELit (LInt 22))) (ETuple (ELit (LInt 3)) (ELit (LInt 33))) (ETuple (ELit (LInt 4)) (ELit (LInt 40)))) (EListLit (ELit (LInt 2)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 3))))) (ETuple (EApp (EVar "sort") (EApp (EVar "HM.entries") (EVar "both"))) (EVar "afterIntersection") (EApp (EVar "sort") (EApp (EVar "HM.entries") (EVar "either"))) (EApp (EVar "sort") (EUnOp "!" (EVar "seen"))))))))
(DTest false "foldWithKey of an empty table is the starting value" (EApp (EApp (EVar "expectEqual") (ELit (LInt 7))) (EApp (EApp (EApp (EVar "HM.foldWithKey") (ELam ((PVar "acc") (PVar "k") (PVar "v")) (EBinOp "+" (EBinOp "+" (EVar "acc") (EVar "k")) (EVar "v")))) (ELit (LInt 7))) (EApp (EVar "HM.fromList") (EListLit)))))
(DTest false "foldWithKey gives each key with its own value" (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10))) (ETuple (ELit (LInt 2)) (ELit (LInt 20))) (ETuple (ELit (LInt 3)) (ELit (LInt 30)))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10))) (ETuple (ELit (LInt 2)) (ELit (LInt 20))) (ETuple (ELit (LInt 3)) (ELit (LInt 30))))) (EApp (EVar "sort") (EApp (EApp (EApp (EVar "HM.foldWithKey") (ELam ((PVar "acc") (PVar "k") (PVar "v")) (EBinOp "::" (ETuple (EVar "k") (EVar "v")) (EVar "acc")))) (EListLit)) (EVar "m")))))))
(DTest false "foldWithKey visits the entries in the order of entries" (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (ETuple (EBinOp "*" (EVar "i") (ELit (LInt 7919))) (EVar "i")))) (ERangeList (ELit (LInt 0)) (ELit (LInt 200)) false)))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "HM.entries") (EVar "m"))) (EApp (EVar "reverse") (EApp (EApp (EApp (EVar "HM.foldWithKey") (ELam ((PVar "acc") (PVar "k") (PVar "v")) (EBinOp "::" (ETuple (EVar "k") (EVar "v")) (EVar "acc")))) (EListLit)) (EVar "m")))))))
(DProp false "foldWithKey sums what a fold over entries sums" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (ETuple (EVar "x") (EBinOp "*" (EVar "x") (ELit (LInt 3)))))) (EVar "xs")))) (DoExpr (EBinOp "==" (EApp (EApp (EApp (EVar "HM.foldWithKey") (ELam ((PVar "acc") (PVar "k") (PVar "v")) (EBinOp "-" (EBinOp "+" (EVar "acc") (EVar "k")) (EVar "v")))) (ELit (LInt 0))) (EVar "m")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "k") (PVar "v"))) (EBinOp "-" (EBinOp "+" (EVar "acc") (EVar "k")) (EVar "v")))) (ELit (LInt 0))) (EApp (EVar "HM.entries") (EVar "m")))))))
(DTest false "foldWithKey runs an effectful function once per entry" (EBlock (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false true (PVar "noting") (ELam ((PVar "acc")) (ELam ((PVar "k")) (ELam ((PVar "v")) (EBlock (DoExpr (EApp (EVar "sleepMs") (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "k") (EUnOp "!" (EVar "seen"))))) (DoExpr (EBinOp "+" (EVar "acc") (EVar "v")))))))) (DoLet false false (PVar "total") (EApp (EApp (EApp (EVar "HM.foldWithKey") (EVar "noting")) (ELit (LInt 0))) (EApp (EVar "HM.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10))) (ETuple (ELit (LInt 2)) (ELit (LInt 20))) (ETuple (ELit (LInt 3)) (ELit (LInt 30))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 60)) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (ETuple (EVar "total") (EApp (EVar "sort") (EUnOp "!" (EVar "seen"))))))))
(DTest false "foldWithKey is given the entries the table had when the call began" (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10))) (ETuple (ELit (LInt 2)) (ELit (LInt 20)))))) (DoLet false true (PVar "adding") (ELam ((PVar "acc")) (ELam ((PVar "k")) (ELam ((PVar "v")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "HM.insertInPlace") (EBinOp "+" (EVar "k") (ELit (LInt 100)))) (EVar "v")) (EVar "m"))) (DoExpr (EApp (EApp (EVar "HM.deleteInPlace") (ELit (LInt 2))) (EVar "m"))) (DoExpr (EBinOp "::" (EVar "k") (EVar "acc")))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ELit (LInt 1)) (ELit (LInt 2))) (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10))) (ETuple (ELit (LInt 101)) (ELit (LInt 10))) (ETuple (ELit (LInt 102)) (ELit (LInt 20)))))) (ETuple (EApp (EVar "sort") (EApp (EApp (EApp (EVar "HM.foldWithKey") (EVar "adding")) (EListLit)) (EVar "m"))) (EApp (EVar "sort") (EApp (EVar "HM.entries") (EVar "m"))))))))
(DTest false "alterInPlace on an absent key can insert" (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10)))))) (DoExpr (EApp (EApp (EApp (EVar "HM.alterInPlace") (ELam (PWild) (EApp (EVar "Some") (ELit (LInt 5))))) (ELit (LInt 2))) (EVar "m"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10))) (ETuple (ELit (LInt 2)) (ELit (LInt 5))))) (EApp (EVar "sortedEntries") (EVar "m"))))))
(DTest false "alterInPlace on an absent key with None leaves the table alone" (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10)))))) (DoExpr (EApp (EApp (EApp (EVar "HM.alterInPlace") (ELam (PWild) (EVar "None"))) (ELit (LInt 2))) (EVar "m"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10))))) (EApp (EVar "sortedEntries") (EVar "m"))))))
(DTest false "alterInPlace on a present key can change or delete" (EBlock (DoLet false false (PVar "changed") (EApp (EVar "HM.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10))) (ETuple (ELit (LInt 2)) (ELit (LInt 20)))))) (DoLet false false (PVar "deleted") (EApp (EVar "HM.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10))) (ETuple (ELit (LInt 2)) (ELit (LInt 20)))))) (DoExpr (EApp (EApp (EApp (EVar "HM.alterInPlace") (ELam ((PVar "o")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (ELit (LInt 1))))) (EVar "o")))) (ELit (LInt 1))) (EVar "changed"))) (DoExpr (EApp (EApp (EApp (EVar "HM.alterInPlace") (ELam (PWild) (EVar "None"))) (ELit (LInt 1))) (EVar "deleted"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 11))) (ETuple (ELit (LInt 2)) (ELit (LInt 20)))) (EListLit (ETuple (ELit (LInt 2)) (ELit (LInt 20)))) (ELit (LInt 1)))) (ETuple (EApp (EVar "sortedEntries") (EVar "changed")) (EApp (EVar "sortedEntries") (EVar "deleted")) (EApp (EVar "HM.size") (EVar "deleted")))))))
(DTest false "alterInPlace on an empty table with None keeps it empty" (EBlock (DoLet false false (PVar "m") (EAnnot (EApp (EVar "HM.new") (ELit LUnit)) (TyApp (TyApp (TyCon "HM.HashMap") (TyCon "Int")) (TyCon "Int")))) (DoExpr (EApp (EApp (EApp (EVar "HM.alterInPlace") (ELam (PWild) (EVar "None"))) (ELit (LInt 1))) (EVar "m"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "HM.size") (EVar "m"))))))
(DTest false "alterInPlace calls the function once, with the old value or None" (EBlock (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Int")))))) (DoLet false true (PVar "step") (ELam ((PVar "o")) (EBlock (DoExpr (EApp (EVar "sleepMs") (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "o") (EUnOp "!" (EVar "seen"))))) (DoExpr (EVar "o"))))) (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10)))))) (DoExpr (EApp (EApp (EApp (EVar "HM.alterInPlace") (EVar "step")) (ELit (LInt 1))) (EVar "m"))) (DoExpr (EApp (EApp (EApp (EVar "HM.alterInPlace") (EVar "step")) (ELit (LInt 2))) (EVar "m"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10)))) (EListLit (EVar "None") (EApp (EVar "Some") (ELit (LInt 10)))))) (ETuple (EApp (EVar "sortedEntries") (EVar "m")) (EUnOp "!" (EVar "seen")))))))
(DProp false "alterInPlace agrees with map.alter" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))) (pp "k" (TyCon "Int")) (pp "v" (TyCon "Int"))) (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EVar "xs"))) (DoExpr (EApp (EApp (EApp (EVar "HM.alterInPlace") (ELam ((PVar "o")) (EIf (EApp (EVar "isSome") (EVar "o")) (EVar "None") (EApp (EVar "Some") (EVar "v"))))) (EVar "k")) (EVar "m"))) (DoExpr (EBinOp "==" (EApp (EVar "sortedEntries") (EVar "m")) (EApp (EVar "M.entries") (EApp (EApp (EApp (EVar "M.alter") (ELam ((PVar "o")) (EIf (EApp (EVar "isSome") (EVar "o")) (EVar "None") (EApp (EVar "Some") (EVar "v"))))) (EVar "k")) (EApp (EVar "M.fromList") (EVar "xs"))))))))
(DTest false "clearInPlace empties a table" (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10))) (ETuple (ELit (LInt 2)) (ELit (LInt 20)))))) (DoExpr (EApp (EVar "HM.clearInPlace") (EVar "m"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 0)) (EVar "True") (EAnnot (EVar "None") (TyApp (TyCon "Option") (TyCon "Int"))))) (ETuple (EApp (EVar "HM.size") (EVar "m")) (EApp (EVar "HM.isEmpty") (EVar "m")) (EApp (EApp (EVar "HM.get") (ELit (LInt 1))) (EVar "m")))))))
(DTest false "clearInPlace on an empty table changes nothing" (EBlock (DoLet false false (PVar "m") (EAnnot (EApp (EVar "HM.new") (ELit LUnit)) (TyApp (TyApp (TyCon "HM.HashMap") (TyCon "Int")) (TyCon "Int")))) (DoExpr (EApp (EVar "HM.clearInPlace") (EVar "m"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "HM.size") (EVar "m"))))))
(DTest false "a table works again after clearInPlace" (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (ETuple (EVar "i") (EVar "i")))) (ERangeList (ELit (LInt 1)) (ELit (LInt 100)) true)))) (DoExpr (EApp (EVar "HM.clearInPlace") (EVar "m"))) (DoExpr (EApp (EApp (EApp (EVar "HM.insertInPlace") (ELit (LInt 1))) (ELit (LInt 5))) (EVar "m"))) (DoExpr (EApp (EApp (EApp (EVar "HM.insertInPlace") (ELit (LInt 2))) (ELit (LInt 6))) (EVar "m"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 5))) (ETuple (ELit (LInt 2)) (ELit (LInt 6))))) (EApp (EVar "sortedEntries") (EVar "m"))))))
(DTest false "a table grows past its starting capacity after clearInPlace" (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (ETuple (EVar "i") (EVar "i")))) (ERangeList (ELit (LInt 1)) (ELit (LInt 100)) true)))) (DoExpr (EApp (EVar "HM.clearInPlace") (EVar "m"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "i")) (EApp (EApp (EApp (EVar "HM.insertInPlace") (EVar "i")) (EVar "i")) (EVar "m")))) (ERangeList (ELit (LInt 1)) (ELit (LInt 200)) true))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 200)) (EApp (EVar "Some") (ELit (LInt 150))))) (ETuple (EApp (EVar "HM.size") (EVar "m")) (EApp (EApp (EVar "HM.get") (ELit (LInt 150))) (EVar "m")))))))
(DTest false "clearInPlace leaves a union's result untouched" (EBlock (DoLet false false (PVar "a") (EApp (EVar "HM.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10)))))) (DoLet false false (PVar "u") (EApp (EApp (EVar "HM.union") (EVar "a")) (EApp (EVar "HM.fromList") (EListLit (ETuple (ELit (LInt 2)) (ELit (LInt 20))))))) (DoExpr (EApp (EVar "HM.clearInPlace") (EVar "a"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10))) (ETuple (ELit (LInt 2)) (ELit (LInt 20))))) (EApp (EVar "sortedEntries") (EVar "u"))))))
(DTest false "fromListWith of an empty list is an empty table" (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "HM.size") (EApp (EApp (EVar "HM.fromListWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))) (EAnnot (EListLit) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))))))
(DTest false "fromListWith of one pair is that pair" (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 7))))) (EApp (EVar "sortedEntries") (EApp (EApp (EVar "HM.fromListWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))) (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 7))))))))
(DTest false "fromListWith gives the function the later value first, as insertWithInPlace does" (EBlock (DoLet false false (PVar "m") (EApp (EApp (EVar "HM.fromListWith") (ELam ((PVar "new") (PVar "old")) (EBinOp "+" (EBinOp "*" (EVar "new") (ELit (LInt 100))) (EVar "old")))) (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 1))) (ETuple (ELit (LInt 2)) (ELit (LInt 5))) (ETuple (ELit (LInt 1)) (ELit (LInt 2))) (ETuple (ELit (LInt 1)) (ELit (LInt 3)))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 501))) (ETuple (ELit (LInt 2)) (ELit (LInt 5))))) (EApp (EVar "sortedEntries") (EVar "m"))))))
(DProp false "fromListWith agrees with map.fromListWith" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBinOp "==" (EApp (EVar "sortedEntries") (EApp (EApp (EVar "HM.fromListWith") (ELam ((PVar "n") (PVar "o")) (EBinOp "-" (EBinOp "*" (EVar "n") (ELit (LInt 3))) (EVar "o")))) (EVar "xs"))) (EApp (EVar "M.entries") (EApp (EApp (EVar "M.fromListWith") (ELam ((PVar "n") (PVar "o")) (EBinOp "-" (EBinOp "*" (EVar "n") (ELit (LInt 3))) (EVar "o")))) (EVar "xs")))))
(DTest false "getOrInsertWithInPlace on a present key answers the stored value and does not call the function" (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10)))))) (DoLet false false (PVar "calls") (EAnnot (EApp (EVar "Ref") (ELit (LInt 0))) (TyApp (TyCon "Ref") (TyCon "Int")))) (DoLet false false (PVar "v") (EApp (EApp (EApp (EVar "HM.getOrInsertWithInPlace") (ELam ((PVar "k")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1))))) (DoExpr (EBinOp "*" (EVar "k") (ELit (LInt 100))))))) (ELit (LInt 1))) (EVar "m"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 10)) (ELit (LInt 0)) (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10)))))) (ETuple (EVar "v") (EUnOp "!" (EVar "calls")) (EApp (EVar "sortedEntries") (EVar "m")))))))
(DTest false "getOrInsertWithInPlace on an absent key stores the function's result and answers it" (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10)))))) (DoLet false false (PVar "v") (EApp (EApp (EApp (EVar "HM.getOrInsertWithInPlace") (ELam ((PVar "$sec$s")) (EBinOp "*" (EVar "$sec$s") (ELit (LInt 100))))) (ELit (LInt 2))) (EVar "m"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 200)) (ELit (LInt 2)) (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10))) (ETuple (ELit (LInt 2)) (ELit (LInt 200)))))) (ETuple (EVar "v") (EApp (EVar "HM.size") (EVar "m")) (EApp (EVar "sortedEntries") (EVar "m")))))))
(DTest false "getOrInsertWithInPlace computes a key once across calls" (EBlock (DoLet false false (PVar "m") (EAnnot (EApp (EVar "HM.new") (ELit LUnit)) (TyApp (TyApp (TyCon "HM.HashMap") (TyCon "Int")) (TyCon "Int")))) (DoLet false false (PVar "calls") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false true (PVar "noting") (ELam ((PVar "k")) (EBlock (DoExpr (EApp (EVar "sleepMs") (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "::" (EVar "k") (EUnOp "!" (EVar "calls"))))) (DoExpr (EBinOp "+" (EVar "k") (ELit (LInt 1))))))) (DoLet false false (PVar "first") (EApp (EApp (EApp (EVar "HM.getOrInsertWithInPlace") (EVar "noting")) (ELit (LInt 5))) (EVar "m"))) (DoLet false false (PVar "second") (EApp (EApp (EApp (EVar "HM.getOrInsertWithInPlace") (EVar "noting")) (ELit (LInt 5))) (EVar "m"))) (DoLet false false (PVar "other") (EApp (EApp (EApp (EVar "HM.getOrInsertWithInPlace") (EVar "noting")) (ELit (LInt 6))) (EVar "m"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ELit (LInt 6)) (ELit (LInt 6)) (ELit (LInt 7))) (EListLit (ELit (LInt 6)) (ELit (LInt 5))))) (ETuple (EListLit (EVar "first") (EVar "second") (EVar "other")) (EUnOp "!" (EVar "calls")))))))
(DTest false "getOrInsertWithInPlace keeps its result when the function resizes the table" (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 1))) (ETuple (ELit (LInt 2)) (ELit (LInt 2))) (ETuple (ELit (LInt 3)) (ELit (LInt 3)))))) (DoLet false false (PVar "v") (EApp (EApp (EApp (EVar "HM.getOrInsertWithInPlace") (ELam ((PVar "k")) (EBlock (DoExpr (EApp (EVar "addHundred") (EVar "m"))) (DoExpr (EBinOp "*" (EVar "k") (ELit (LInt 10))))))) (ELit (LInt 4))) (EVar "m"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 40)) (EApp (EVar "Some") (ELit (LInt 40))) (ELit (LInt 104)) (EVar "True"))) (ETuple (EVar "v") (EApp (EApp (EVar "HM.get") (ELit (LInt 4))) (EVar "m")) (EApp (EVar "HM.size") (EVar "m")) (EBinOp "==" (EVar "m") (EApp (EVar "HM.fromList") (EApp (EVar "HM.entries") (EVar "m")))))))))
(DTest false "getOrInsertWithInPlace replaces a value the function stored at the same key" (EBlock (DoLet false false (PVar "m") (EAnnot (EApp (EVar "HM.new") (ELit LUnit)) (TyApp (TyApp (TyCon "HM.HashMap") (TyCon "Int")) (TyCon "Int")))) (DoLet false false (PVar "v") (EApp (EApp (EApp (EVar "HM.getOrInsertWithInPlace") (ELam ((PVar "k")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "HM.insertInPlace") (EVar "k")) (ELit (LInt 1))) (EVar "m"))) (DoExpr (ELit (LInt 2)))))) (ELit (LInt 7))) (EVar "m"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 2)) (EListLit (ETuple (ELit (LInt 7)) (ELit (LInt 2)))))) (ETuple (EVar "v") (EApp (EVar "sortedEntries") (EVar "m")))))))
(DTypeSig false "memoFib" (TyFun (TyApp (TyApp (TyCon "HM.HashMap") (TyCon "Int")) (TyCon "Int")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "memoFib" ((PVar "memo") (PVar "n")) (EIf (EBinOp "<" (EVar "n") (ELit (LInt 2))) (EVar "n") (EApp (EApp (EApp (EVar "HM.getOrInsertWithInPlace") (ELam ((PVar "k")) (EBinOp "+" (EApp (EApp (EVar "memoFib") (EVar "memo")) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EApp (EApp (EVar "memoFib") (EVar "memo")) (EBinOp "-" (EVar "k") (ELit (LInt 2))))))) (EVar "n")) (EVar "memo"))))
(DTest false "getOrInsertWithInPlace memoizes a function that recurs into the same table" (EBlock (DoLet false false (PVar "memo") (EAnnot (EApp (EVar "HM.new") (ELit LUnit)) (TyApp (TyApp (TyCon "HM.HashMap") (TyCon "Int")) (TyCon "Int")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 12586269025)) (ELit (LInt 49)))) (ETuple (EApp (EApp (EVar "memoFib") (EVar "memo")) (ELit (LInt 50))) (EApp (EVar "HM.size") (EVar "memo")))))))
(DProp false "getOrInsertWithInPlace agrees with a map that inserts when the key is absent" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))) (pp "k" (TyCon "Int"))) (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EVar "xs"))) (DoLet false false (PVar "model") (EApp (EVar "M.fromList") (EVar "xs"))) (DoLet false false (PVar "v") (EApp (EApp (EApp (EVar "HM.getOrInsertWithInPlace") (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (ELit (LInt 1))))) (EVar "k")) (EVar "m"))) (DoLet false false (PVar "expected") (EApp (EApp (EApp (EVar "M.getOr") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EVar "k")) (EVar "model"))) (DoExpr (EBinOp "&&" (EBinOp "==" (EVar "v") (EVar "expected")) (EBinOp "==" (EApp (EVar "sortedEntries") (EVar "m")) (EApp (EVar "M.entries") (EApp (EApp (EApp (EVar "M.insert") (EVar "k")) (EVar "expected")) (EVar "model"))))))))
