# META
source_lines=714
stages=DESUGAR,MARK
# SOURCE
import seq as S
import array as A
import list as L
import map as M
import test.{
  Expectation,
  expectAll,
  expectEqual,
  expectFalse,
  expectNone,
  expectTrue,
  fail,
}

test "fromList preserves empty and finite inputs" = expectAll [
  expectEqual ([] : List Int) (S.toList (S.fromList [])),
  expectEqual [3, 1, 3, 2] (S.toList (S.fromList [3, 1, 3, 2])),
]

test "next returns one value and a usable remaining sequence" =
  let calls = Ref 0
  let source =
    S.unfold
      (n =>
        calls := !calls + 1
        if n < 2 then Some (n, n + 1) else None)
      0
  match S.next source
    None => fail "first value missing"
    Some (first, rest) =>
      let firstCalls = !calls
      let tail = S.toList rest
      expectAll [
        expectEqual 0 first,
        expectEqual 1 firstCalls,
        expectEqual [1] tail,
        expectEqual 3 !calls,
      ]

test "take handles nonpositive and oversized counts" =
  let source = S.fromList [1, 2, 3]
  expectAll [
    expectEqual ([] : List Int) (S.toList (S.take (-1) source)),
    expectEqual ([] : List Int) (S.toList (S.take 0 source)),
    expectEqual [1, 2, 3] (S.toList (S.take 5 source)),
  ]

test "take leaves its source untouched until consumed and stops at its limit" =
  let calls = Ref 0
  let source = countingFrom 0 calls
  let limited = S.take 3 source
  let before = !calls
  let result = S.toList limited
  let after = !calls
  let empty = S.toList (S.take 0 source)
  expectAll [
    expectEqual 0 before,
    expectEqual [0, 1, 2] result,
    expectEqual 3 after,
    expectEqual ([] : List Int) empty,
    expectEqual 3 !calls,
  ]

test "finding a match stops before the following element" =
  let visited = Ref []
  let source =
    S.unfold
      (n =>
        visited := n :: !visited
        Some (n, n + 1))
      0
  let found = S.find (== 3) source
  expectAll [expectEqual (Some 3) found, expectEqual [3, 2, 1, 0] !visited]

test "a sequence can be traversed again from the same value" =
  let calls = Ref 0
  let source =
    S.unfold
      (n =>
        calls := !calls + 1
        if n < 3 then Some (n, n + 1) else None)
      0
  let first = S.toList source
  let firstCalls = !calls
  let second = S.toList source
  expectAll [
    expectEqual [0, 1, 2] first,
    expectEqual first second,
    expectEqual 4 firstCalls,
    expectEqual 8 !calls,
  ]

test "map and filter remain lazy and run in element order" =
  let mapped = Ref []
  let tested = Ref []
  let source =
    S.fromList [1, 2, 3, 4, 5]
      |> S.map (x =>
        mapped := x :: !mapped
        x * 2)
      |> S.filter (x =>
        tested := x :: !tested
        x >= 6)
  let before = (!mapped, !tested)
  let found = S.find (> 0) source
  expectAll [
    expectEqual ([] : List Int, [] : List Int) before,
    expectEqual (Some 6) found,
    expectEqual [3, 2, 1] !mapped,
    expectEqual [6, 4, 2] !tested,
  ]

test "find returns None when no element matches" =
  expectNone (S.find (> 9) (S.fromList [1, 2, 3]))

test "filter can skip a long rejected prefix" =
  let source = S.iterate (+ 1) 0
  expectEqual (Some 30000) (S.find (_ => True) (S.filter (>= 30000) source))

test "a long finite sequence folds and materializes in order" =
  let source = S.take 30000 (S.iterate (+ 1) 1)
  let values = arrayFromList (S.toList source)
  expectAll [
    expectEqual 30000 (arrayLength values),
    expectEqual (Some 1) (A.get 0 values),
    expectEqual (Some 30000) (A.get 29999 values),
    expectEqual 450015000 (S.fold (+) 0 source),
  ]

test "fold visits elements in order with the provided seed" =
  expectEqual
    "seed:1:2:3"
    (S.fold (acc n => "\{acc}:\{intToString n}") "seed" (S.fromList [1, 2, 3]))

prop "mapping over a sequence agrees with mapping over a list" (xs : List Int) =
  S.toList (S.map (+ 1) (S.fromList xs)) == map (+ 1) xs

prop "filtering a sequence agrees with filtering a list" (xs : List Int) =
  S.toList (S.filter (> 0) (S.fromList xs)) == filter (> 0) xs

-- # Foldable, Semigroup and Monoid instances

bigN : Int
bigN = 100000

-- The first and last element of the `bigN` integers from 0, and their count.
expectEnds : Array Int -> Expectation
expectEnds values = expectAll [
  expectEqual bigN (arrayLength values),
  expectEqual (Some 0) (A.get 0 values),
  expectEqual (Some (bigN - 1)) (A.get (bigN - 1) values),
]

test "find, append and empty work through the instances" = expectAll [
  expectEqual (Some 16) (find (> 10) (S.iterate (* 2) 1)),
  expectEqual [1, 2, 3] (toList (S.fromList [1, 2] ++ S.fromList [3])),
  expectEqual [1, 2] (toList (append (S.fromList [1]) (S.fromList [2]))),
  expectEqual
    (toList fiveElements)
    (toList ((empty : S.Seq Int) ++ fiveElements)),
  expectEqual
    (toList fiveElements)
    (toList (fiveElements ++ (empty : S.Seq Int))),
  expectFalse (isEmpty (S.iterate (+ 1) 0)),
  expectTrue (isEmpty (empty : S.Seq Int)),
  expectFalse (all (< 3) (S.iterate (+ 1) 0)),
]

test "the defaulted consumers agree with the list instance" = expectAll [
  expectEqual 15 (sum fiveElements),
  expectEqual 5 (length fiveElements),
  expectEqual [1, 2, 3, 4, 5] (toList fiveElements),
  expectTrue (any (== 4) fiveElements),
  expectTrue (all (> 0) fiveElements),
  expectTrue (elem 4 fiveElements),
  expectFalse (elem 9 fiveElements),
  expectEqual (Some 5) (maximum fiveElements),
  expectEqual (-15) (fold (-) 0 fiveElements),
  expectEqual [1, 2, 3, 4, 5] (foldRight (::) [] fiveElements),
  expectEqual [1, 1, 2, 2] (foldMap (x => [x, x]) (S.take 2 fiveElements)),
  expectEqual
    3
    (foldUntil
      (acc x => if x > 2 then Break acc else Continue (acc + x))
      0
      fiveElements),
]

test "any finds a late element of an unbounded sequence" =
  expectTrue (any (== 7) (S.range 0 1000000))

test "sum of a long sequence" = expectEqual 4999950000 (sum (S.range 0 bigN))

test "length of a long sequence" = expectEqual bigN (length (S.range 0 bigN))

test "toList of a long sequence" =
  expectEnds (arrayFromList (toList (S.range 0 bigN)))

test "any, all and elem scan a long sequence" = expectAll [
  expectTrue (any (== bigN - 1) (S.range 0 bigN)),
  expectTrue (all (>= 0) (S.range 0 bigN)),
  expectTrue (elem (bigN - 1) (S.range 0 bigN)),
]

test "find and maximum scan a long sequence" = expectAll [
  expectEqual (Some (bigN - 1)) (find (== bigN - 1) (S.range 0 bigN)),
  expectEqual (Some (bigN - 1)) (maximum (S.range 0 bigN)),
]

test "fold and foldUntil to the end visit a long sequence" = expectAll [
  expectEqual 4999950000 (fold (+) 0 (S.range 0 bigN)),
  expectEqual
    4999950000
    (foldUntil (acc x => Continue (acc + x)) 0 (S.range 0 bigN)),
]

test "foldRight over a long sequence" =
  expectEqual 4999950000 (foldRight (+) 0 (S.range 0 bigN))

test "foldMap over a long sequence into a Map" =
  expectEqual bigN (M.size (foldMap (x => M.singleton x x) (S.range 0 bigN)))

test "foldMap over a long sequence into a list" =
  expectEnds (arrayFromList (foldMap (x => [x]) (S.range 0 bigN)))

test "isEmpty of a long sequence reads one element" =
  expectFalse (isEmpty (S.range 0 bigN))

-- A source that counts the elements it hands out; element i is start + i.
countingFrom : Int -> Ref Int -> S.Seq Int
countingFrom start visited =
  S.unfold
    (i =>
      visited := !visited + 1
      Some (i, i + 1))
    start

breakAt : Int -> Int -> Int -> ControlFlow Int
breakAt stop acc x = if x == stop then Break acc else Continue (acc + x)

test "foldUntil breaking on the 16th element visits 16 elements" =
  let visited = Ref 0
  let total = foldUntil (breakAt 16) 0 (countingFrom 1 visited)
  expectAll [expectEqual 120 total, expectEqual 16 !visited]

test "foldUntil breaking on the 17th element visits 17 elements" =
  let visited = Ref 0
  let total = foldUntil (breakAt 17) 0 (countingFrom 1 visited)
  expectAll [expectEqual 136 total, expectEqual 17 !visited]

foldTrace : Foldable t => t Int -> (Int, List Int)
foldTrace xs =
  let seen = Ref []
  let total =
    fold
      (acc x =>
        seen := x :: !seen
        acc + x)
      0
      xs
  (total, !seen)

foldUntilTrace : Foldable t => t Int -> (Int, List Int)
foldUntilTrace xs =
  let seen = Ref []
  let total =
    foldUntil
      (acc x =>
        seen := x :: !seen
        if x == 3 then Break acc else Continue (acc + x))
      0
      xs
  (total, !seen)

foldMapTrace : Foldable t => t Int -> (List Int, List Int)
foldMapTrace xs =
  let seen = Ref []
  let total =
    foldMap
      (x =>
        seen := x :: !seen
        [x, x])
      xs
  (total, !seen)

foldRightTrace : Foldable t => t Int -> (Int, List Int)
foldRightTrace xs =
  let seen = Ref []
  let total =
    foldRight
      (x acc =>
        seen := x :: !seen
        acc * 2 + x)
      0
      xs
  (total, !seen)

test "fold, foldUntil, foldMap and foldRight call back in the order the list instance does" = expectAll
  [
    expectEqual
      (foldTrace [1, 2, 3, 4, 5])
      (foldTrace (S.fromList [1, 2, 3, 4, 5])),
    expectEqual
      (foldUntilTrace [1, 2, 3, 4, 5])
      (foldUntilTrace (S.fromList [1, 2, 3, 4, 5])),
    expectEqual
      (foldMapTrace [1, 2, 3, 4, 5])
      (foldMapTrace (S.fromList [1, 2, 3, 4, 5])),
    expectEqual
      (foldRightTrace [1, 2, 3, 4, 5])
      (foldRightTrace (S.fromList [1, 2, 3, 4, 5])),
  ]

test "find through the instance visits exactly what seq.find visits" =
  let viaInstance = Ref []
  let viaModule = Ref []
  let counting =
    visited =>
      S.unfold
        (n =>
          visited := n :: !visited
          Some (n, n + 1))
        0
  let found = find (== 3) (counting viaInstance)
  let foundDirect = S.find (== 3) (counting viaModule)
  expectAll [
    expectEqual (Some 3) found,
    expectEqual (Some 3) foundDirect,
    expectEqual [3, 2, 1, 0] !viaInstance,
    expectEqual !viaModule !viaInstance,
  ]

test "appending steps neither sequence until the result is stepped" =
  let leftCalls = Ref 0
  let rightCalls = Ref 0
  let left = countingFrom 0 leftCalls
  let right = countingFrom 100 rightCalls
  let both = left ++ right
  let beforeLeft = !leftCalls
  let beforeRight = !rightCalls
  let first = map fst (S.next both)
  expectAll [
    expectEqual 0 beforeLeft,
    expectEqual 0 beforeRight,
    expectEqual (Some 0) first,
    expectEqual 1 !leftCalls,
    expectEqual 0 !rightCalls,
  ]

prop "the instance's fold agrees with seq.fold" (xs : List Int) =
  S.fold (acc x => acc * 3 - x) 7 (S.fromList xs)
    == fold (acc x => acc * 3 - x) 7 (S.fromList xs)

prop "the instance's find agrees with seq.find" (xs : List Int) =
  S.find (> 2) (S.fromList xs) == find (> 2) (S.fromList xs)

prop "the instance's toList agrees with seq.toList" (xs : List Int) =
  S.toList (S.fromList xs) == toList (S.fromList xs)

prop "the instance's fold agrees with the list's" (xs : List Int) =
  fold (acc x => acc * 3 - x) 7 (S.fromList xs)
    == fold (acc x => acc * 3 - x) 7 xs

prop "the instance's foldRight agrees with the list's" (xs : List Int) =
  foldRight (x acc => acc * 3 - x) 7 (S.fromList xs)
    == foldRight (x acc => acc * 3 - x) 7 xs

prop "the instance's foldMap agrees with the list's" (xs : List Int) =
  foldMap (x => [x, x + 1]) (S.fromList xs) == foldMap (x => [x, x + 1]) xs

-- # Generators

test "range, iterate, repeat and cycle produce the approved prefixes" = expectAll
  [
    expectEqual [2, 3, 4] (S.toList (S.range 2 5)),
    expectEqual ([] : List Int) (S.toList (S.range 5 2)),
    expectEqual ([] : List Int) (S.toList (S.range 3 3)),
    expectEqual [-2, -1, 0] (S.toList (S.range (-2) 1)),
    expectEqual [1, 2, 4, 8] (S.toList (S.take 4 (S.iterate (* 2) 1))),
    expectEqual ['x', 'x', 'x'] (S.toList (S.take 3 (S.repeat 'x'))),
    expectEqual
      [1, 2, 1, 2, 1]
      (S.toList (S.take 5 (S.cycle (S.fromList [1, 2])))),
    expectEqual [7, 7, 7] (S.toList (S.take 3 (S.cycle (S.fromList [7])))),
    expectEqual ([] : List Int) (S.toList (S.cycle (empty : S.Seq Int))),
  ]

test "cycle and iterate give the same prefix when traversed twice" =
  let cycled = S.take 5 (S.cycle (S.fromList [1, 2]))
  let iterated = S.take 4 (S.iterate (* 2) 1)
  let cycleFirst = S.toList cycled
  let cycleSecond = S.toList cycled
  let iterateFirst = S.toList iterated
  let iterateSecond = S.toList iterated
  expectAll [
    expectEqual [1, 2, 1, 2, 1] cycleFirst,
    expectEqual cycleFirst cycleSecond,
    expectEqual [1, 2, 4, 8] iterateFirst,
    expectEqual iterateFirst iterateSecond,
  ]

-- Five elements of the cycle take five source steps. The two-element source
-- ends once per pass, and each end is one more step: 5 + 2 = 7.
test "cycle steps its source only as far as its elements need" =
  let calls = Ref 0
  let source =
    S.unfold
      (i =>
        calls := !calls + 1
        if i >= 2 then None else Some (i + 1, i + 1))
      0
  let cycled = S.cycle source
  let before = !calls
  let prefix = S.toList (S.take 5 cycled)
  let after = !calls
  expectAll [
    expectEqual 0 before,
    expectEqual [1, 2, 1, 2, 1] prefix,
    expectEqual 7 after,
  ]

test "range sums a hundred thousand elements" =
  expectEqual 4999950000 (sum (S.range 0 bigN))

test "iterate takes a hundred thousand elements" =
  expectEqual bigN (length (S.take bigN (S.iterate (+ 1) 0)))

test "repeat takes a hundred thousand elements" =
  expectEqual bigN (length (S.take bigN (S.repeat 1)))

test "cycle takes a hundred thousand elements" =
  expectEqual bigN (length (S.take bigN (S.cycle (S.fromList [1, 2]))))

-- # Transformers

fiveElements : S.Seq Int
fiveElements = S.fromList [1, 2, 3, 4, 5]

test "drop skips a prefix and clamps its count" = expectAll [
  expectEqual [3, 4, 5] (S.toList (S.drop 2 fiveElements)),
  expectEqual ([] : List Int) (S.toList (S.drop 9 fiveElements)),
  expectEqual ([] : List Int) (S.toList (S.drop 5 fiveElements)),
  expectEqual [1, 2, 3, 4, 5] (S.toList (S.drop 0 fiveElements)),
  expectEqual [1, 2, 3, 4, 5] (S.toList (S.drop (-1) fiveElements)),
]

test "takeWhile stops at the first failure, even on an infinite source" = expectAll
  [
    expectEqual [1, 2] (S.toList (S.takeWhile (< 3) fiveElements)),
    expectEqual [0, 1, 2] (S.toList (S.takeWhile (< 3) (S.iterate (+ 1) 0))),
    expectEqual [1] (S.toList (S.takeWhile (< 3) (S.fromList [1, 5, 1]))),
    expectEqual ([] : List Int) (S.toList (S.takeWhile (< 0) fiveElements)),
  ]

test "dropWhile skips the passing prefix only" = expectAll [
  expectEqual [3, 4, 5] (S.toList (S.dropWhile (< 3) fiveElements)),
  expectEqual [5, 1] (S.toList (S.dropWhile (< 3) (S.fromList [1, 5, 1]))),
  expectEqual ([] : List Int) (S.toList (S.dropWhile (< 9) fiveElements)),
  expectEqual [1, 2, 3, 4, 5] (S.toList (S.dropWhile (< 0) fiveElements)),
]

test "zip is as long as the shorter side" = expectAll [
  expectEqual
    [(1, 'a'), (2, 'a'), (3, 'a'), (4, 'a'), (5, 'a')]
    (S.toList (S.zip fiveElements (S.repeat 'a'))),
  expectEqual 5 (length (S.zip fiveElements (S.repeat 'a'))),
  expectEqual 5 (length (S.zip (S.repeat 'a') fiveElements)),
  expectEqual
    [(1, "x"), (2, "y")]
    (S.toList (S.zip fiveElements (S.fromList ["x", "y"]))),
  expectEqual 0 (length (S.zip fiveElements (S.fromList ([] : List Int)))),
]

test "indexed counts from zero" = expectAll [
  expectEqual
    [(0, "a"), (1, "b")]
    (S.toList (S.indexed (S.fromList ["a", "b"]))),
  expectEqual ([] : List (Int, Int)) (S.toList (S.indexed (S.fromList []))),
]

test "scanLeft yields the seed and each running value" = expectAll [
  expectEqual [0, 1, 3, 6] (S.toList (S.scanLeft (+) 0 (S.fromList [1, 2, 3]))),
  expectEqual [7] (S.toList (S.scanLeft (+) 7 (S.fromList []))),
  expectEqual [0, 1, 2, 3] (S.toList (S.take 4 (S.scanLeft (+) 0 (S.repeat 1)))),
]

test "chunks groups in source order and the last group is shorter" = expectAll [
  expectEqual [[1, 2], [3, 4], [5]] (S.toList (S.chunks 2 fiveElements)),
  expectEqual [[1, 2, 3], [4, 5]] (S.toList (S.chunks 3 fiveElements)),
  expectEqual [[1, 2, 3, 4, 5]] (S.toList (S.chunks 9 fiveElements)),
  expectEqual [[1], [2], [3], [4], [5]] (S.toList (S.chunks 1 fiveElements)),
  expectEqual ([] : List (List Int)) (S.toList (S.chunks 2 (S.fromList []))),
  expectEqual ([] : List (List Int)) (S.toList (S.chunks 0 fiveElements)),
  expectEqual ([] : List (List Int)) (S.toList (S.chunks (-1) fiveElements)),
]

test "flatMap concatenates in order" =
  expectEqual
    [1, 1, 2, 2]
    (S.toList (S.flatMap (x => S.fromList [x, x]) (S.fromList [1, 2])))

test "flatMap skips empty inner sequences first, last and throughout" =
  let pair = x => S.fromList [x, x]
  let none = (_ : Int) => S.fromList [] : S.Seq Int
  expectAll [
    expectEqual
      [3, 3]
      (S.toList
        (S.flatMap (x => if x < 3 then none x else pair x) fiveElements
          |> S.take 2)),
    expectEqual
      [1, 1]
      (S.toList
        (S.flatMap (x => if x > 1 then none x else pair x) fiveElements)),
    expectEqual ([] : List Int) (S.toList (S.flatMap none fiveElements)),
    expectEqual
      [1, 1, 3, 3, 5, 5]
      (S.toList
        (S.flatMap (x => if isEven x then none x else pair x) fiveElements)),
    expectEqual ([] : List Int) (S.toList (S.flatMap pair (S.fromList []))),
  ]

-- Expected groups from the definition: [0..k-1], [k..2k-1], ... over 0..total-1.
expectedGroups : Int -> Int -> List (List Int)
expectedGroups total k = go 0
  where
    go start =
      if start >= total then
        []
      else
        [start..=min (start + k - 1) (total - 1)] :: go (start + k)

test "drop and chunks agree with the definition around chunk boundaries" =
  let forK =
    k => expectAll [
      expectEqual [k..=39] (S.toList (S.drop k (S.range 0 40))),
      expectEqual (expectedGroups 40 k) (S.toList (S.chunks k (S.range 0 40))),
      expectEqual (expectedGroups 200 k) (S.toList (S.chunks k (S.range 0 200))),
    ]
  expectAll (map forK [15, 16, 17, 31, 32, 33, 64, 65])

test "dropping a hundred thousand skipped elements" =
  expectEqual
    [bigN - 2, bigN - 1]
    (S.toList (S.drop (bigN - 2) (S.range 0 bigN)))

test "dropWhile skips a hundred thousand elements" =
  expectEqual
    [bigN - 2, bigN - 1]
    (S.toList (S.dropWhile (< bigN - 2) (S.range 0 bigN)))

test "takeWhile passes a hundred thousand elements" =
  expectEqual bigN (length (S.takeWhile (< bigN) (S.range 0 bigN)))

test "zip pairs a hundred thousand elements" =
  expectEqual bigN (length (S.zip (S.range 0 bigN) (S.range 0 bigN)))

test "indexed numbers a hundred thousand elements" =
  expectEqual bigN (length (S.indexed (S.range 0 bigN)))

test "scanLeft runs over a hundred thousand elements" =
  expectEqual
    (bigN + 1)
    (length (S.scanLeft (acc _ => acc + 1) 0 (S.range 0 bigN)))

test "chunks collects a hundred thousand groups of one thousand" =
  expectEqual 100 (length (S.chunks 1000 (S.range 0 bigN)))

test "chunks collects one group of a hundred thousand elements" =
  match S.next (S.chunks bigN (S.range 0 bigN))
    None => fail "group missing"
    Some (group, rest) =>
      expectAll [expectEnds (arrayFromList group), expectTrue (isEmpty rest)]

test "flatMap skips ninety-nine thousand empty inner sequences" =
  expectEqual
    [bigN - 1, bigN - 1]
    (S.toList
      (S.flatMap
        (x => if x < bigN - 1 then S.fromList [] else S.fromList [x, x])
        (S.range 0 bigN)))

test "flatMap concatenates a hundred thousand pairs" =
  expectEqual
    (2 * bigN)
    (length (S.flatMap (x => S.fromList [x, x]) (S.range 0 bigN)))

-- A flatMap callback that counts its calls. Its inner sequence holds `x`, `x % 3`
-- times, so 0, 3, 6 and 9 give empty ones.
repeatedByThree : Ref Int -> Int -> S.Seq Int
repeatedByThree calls x =
  calls := !calls + 1
  S.take (x % 3) (S.repeat x)

test "flatMap runs its function once per element, with empty inner sequences first, last and throughout" =
  let calls = Ref 0
  let result = S.toList (S.flatMap (repeatedByThree calls) (S.range 0 10))
  expectAll [
    expectEqual [1, 2, 2, 4, 5, 5, 7, 8, 8] result,
    expectEqual 10 !calls,
  ]

test "one next of a flatMap runs its function once" =
  let calls = Ref 0
  match S.next (S.flatMap (repeatedByThree calls) (S.range 1 10))
    None => fail "first value missing"
    Some (first, _) => expectAll [expectEqual 1 first, expectEqual 1 !calls]

test "a three-deep flatMap runs its innermost function once per element" =
  let calls = Ref 0
  let digits = S.range 0 10
  let nested =
    S.flatMap
      (a =>
        S.flatMap
          (b =>
            S.flatMap
              (c =>
                calls := !calls + 1
                S.fromList [100 * a + 10 * b + c])
              digits)
          digits)
      digits
  let total = length nested
  expectAll [expectEqual 1000 total, expectEqual 1000 !calls]

-- The elements pulled and the callbacks run once a transformer is built, not
-- stepped. `build` gets a counting callback and a counting source.
costOfBuilding : ((Int -> Int) -> S.Seq Int -> S.Seq b) -> (Int, Int)
costOfBuilding build =
  let pulled = Ref 0
  let called = Ref 0
  let note =
    x =>
      called := !called + 1
      x
  match build note (countingFrom 1 pulled)
    _ => (!pulled, !called)

test "building a transformer pulls nothing and runs no callback" = expectAll [
  expectEqual (0, 0) (costOfBuilding (_ src => S.drop 3 src)),
  expectEqual
    (0, 0)
    (costOfBuilding (note src => S.takeWhile (x => note x < 5) src)),
  expectEqual
    (0, 0)
    (costOfBuilding (note src => S.dropWhile (x => note x < 5) src)),
  expectEqual (0, 0) (costOfBuilding (_ src => S.zip src src)),
  expectEqual (0, 0) (costOfBuilding (_ src => S.indexed src)),
  expectEqual
    (0, 0)
    (costOfBuilding (note src => S.scanLeft (acc x => note (acc + x)) 0 src)),
  expectEqual (0, 0) (costOfBuilding (_ src => S.chunks 2 src)),
  expectEqual
    (0, 0)
    (costOfBuilding (note src => S.flatMap (x => S.fromList [note x]) src)),
]

-- The elements a counting source hands out while one `next` steps the
-- sequence `transform` builds from it.
pullsForOneNext : (S.Seq Int -> S.Seq b) -> Int
pullsForOneNext transform =
  let pulled = Ref 0
  match S.next (transform (countingFrom 1 pulled))
    _ => !pulled

test "one next pulls only what that step needs" = expectAll [
  expectEqual 4 (pullsForOneNext (S.drop 3)),
  expectEqual 2 (pullsForOneNext (S.chunks 2)),
  expectEqual 1 (pullsForOneNext (S.flatMap (x => S.fromList [x, x]))),
  expectEqual 1 (pullsForOneNext (S.takeWhile (< 9))),
  expectEqual 1 (pullsForOneNext (src => S.zip src (S.repeat 'a'))),
  expectEqual 0 (pullsForOneNext (S.scanLeft (+) 0)),
]

test "each transformer gives the same list when traversed twice" =
  let twice = xs => (S.toList xs, S.toList xs)
  let agree = pair => expectEqual (fst pair) (snd pair)
  expectAll [
    agree (twice (S.drop 2 fiveElements)),
    agree (twice (S.takeWhile (< 4) fiveElements)),
    agree (twice (S.dropWhile (< 4) fiveElements)),
    agree (twice (S.zip fiveElements fiveElements)),
    agree (twice (S.indexed fiveElements)),
    agree (twice (S.scanLeft (+) 0 fiveElements)),
    agree (twice (S.chunks 2 fiveElements)),
    agree (twice (S.flatMap (x => S.fromList [x, x]) fiveElements)),
  ]

prop "drop agrees with the list's" (n : Int) (xs : List Int) =
  S.toList (S.drop n (S.fromList xs)) == L.drop n xs

prop "takeWhile agrees with the list's" (xs : List Int) =
  S.toList (S.takeWhile (> 0) (S.fromList xs)) == L.takeWhile (> 0) xs

prop "dropWhile agrees with the list's" (xs : List Int) =
  S.toList (S.dropWhile (> 0) (S.fromList xs)) == L.dropWhile (> 0) xs

prop "zip agrees with the list's" (xs : List Int) (ys : List Int) =
  S.toList (S.zip (S.fromList xs) (S.fromList ys)) == L.zip xs ys

prop "indexed agrees with the list's" (xs : List Int) =
  S.toList (S.indexed (S.fromList xs)) == L.indexed xs

prop "scanLeft agrees with the list's" (xs : List Int) =
  S.toList (S.scanLeft (acc x => acc * 3 - x) 7 (S.fromList xs))
    == L.scanLeft (acc x => acc * 3 - x) 7 xs

prop "chunks agrees with the list's" (n : Int) (xs : List Int) =
  S.toList (S.chunks n (S.fromList xs)) == L.chunks n xs

prop "flatMap agrees with concatenating the mapped lists" (xs : List Int) =
  S.toList (S.flatMap (x => S.fromList [x, x + 1]) (S.fromList xs))
    == foldMap (x => [x, x + 1]) xs
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("seq") "S"))
(DUse false (UseAlias ("array") "A"))
(DUse false (UseAlias ("list") "L"))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("test") ((mem "Expectation" false) (mem "expectAll" false) (mem "expectEqual" false) (mem "expectFalse" false) (mem "expectNone" false) (mem "expectTrue" false) (mem "fail" false))))
(DTest false "fromList preserves empty and finite inputs" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EVar "S.toList") (EApp (EVar "S.fromList") (EListLit)))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 3)) (ELit (LInt 1)) (ELit (LInt 3)) (ELit (LInt 2)))) (EApp (EVar "S.toList") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 3)) (ELit (LInt 1)) (ELit (LInt 3)) (ELit (LInt 2)))))))))
(DTest false "next returns one value and a usable remaining sequence" (EBlock (DoLet false false (PVar "calls") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "source") (EApp (EApp (EVar "S.unfold") (ELam ((PVar "n")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1))))) (DoExpr (EIf (EBinOp "<" (EVar "n") (ELit (LInt 2))) (EApp (EVar "Some") (ETuple (EVar "n") (EBinOp "+" (EVar "n") (ELit (LInt 1))))) (EVar "None")))))) (ELit (LInt 0)))) (DoExpr (EMatch (EApp (EVar "S.next") (EVar "source")) (arm (PCon "None") () (EApp (EVar "fail") (ELit (LString "first value missing")))) (arm (PCon "Some" (PTuple (PVar "first") (PVar "rest"))) () (EBlock (DoLet false false (PVar "firstCalls") (EUnOp "!" (EVar "calls"))) (DoLet false false (PVar "tail") (EApp (EVar "S.toList") (EVar "rest"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EVar "first")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EVar "firstCalls")) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)))) (EVar "tail")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 3))) (EUnOp "!" (EVar "calls"))))))))))))
(DTest false "take handles nonpositive and oversized counts" (EBlock (DoLet false false (PVar "source") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.take") (EUnOp "-" (ELit (LInt 1)))) (EVar "source")))) (EApp (EApp (EVar "expectEqual") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.take") (ELit (LInt 0))) (EVar "source")))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.take") (ELit (LInt 5))) (EVar "source")))))))))
(DTest false "take leaves its source untouched until consumed and stops at its limit" (EBlock (DoLet false false (PVar "calls") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "source") (EApp (EApp (EVar "countingFrom") (ELit (LInt 0))) (EVar "calls"))) (DoLet false false (PVar "limited") (EApp (EApp (EVar "S.take") (ELit (LInt 3))) (EVar "source"))) (DoLet false false (PVar "before") (EUnOp "!" (EVar "calls"))) (DoLet false false (PVar "result") (EApp (EVar "S.toList") (EVar "limited"))) (DoLet false false (PVar "after") (EUnOp "!" (EVar "calls"))) (DoLet false false (PVar "empty") (EApp (EVar "S.toList") (EApp (EApp (EVar "S.take") (ELit (LInt 0))) (EVar "source")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EVar "before")) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)))) (EVar "result")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 3))) (EVar "after")) (EApp (EApp (EVar "expectEqual") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (EVar "empty")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 3))) (EUnOp "!" (EVar "calls"))))))))
(DTest false "finding a match stops before the following element" (EBlock (DoLet false false (PVar "visited") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "source") (EApp (EApp (EVar "S.unfold") (ELam ((PVar "n")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "visited")) (EBinOp "::" (EVar "n") (EUnOp "!" (EVar "visited"))))) (DoExpr (EApp (EVar "Some") (ETuple (EVar "n") (EBinOp "+" (EVar "n") (ELit (LInt 1))))))))) (ELit (LInt 0)))) (DoLet false false (PVar "found") (EApp (EApp (EVar "S.find") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LInt 3))))) (EVar "source"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 3)))) (EVar "found")) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 3)) (ELit (LInt 2)) (ELit (LInt 1)) (ELit (LInt 0)))) (EUnOp "!" (EVar "visited"))))))))
(DTest false "a sequence can be traversed again from the same value" (EBlock (DoLet false false (PVar "calls") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "source") (EApp (EApp (EVar "S.unfold") (ELam ((PVar "n")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1))))) (DoExpr (EIf (EBinOp "<" (EVar "n") (ELit (LInt 3))) (EApp (EVar "Some") (ETuple (EVar "n") (EBinOp "+" (EVar "n") (ELit (LInt 1))))) (EVar "None")))))) (ELit (LInt 0)))) (DoLet false false (PVar "first") (EApp (EVar "S.toList") (EVar "source"))) (DoLet false false (PVar "firstCalls") (EUnOp "!" (EVar "calls"))) (DoLet false false (PVar "second") (EApp (EVar "S.toList") (EVar "source"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)))) (EVar "first")) (EApp (EApp (EVar "expectEqual") (EVar "first")) (EVar "second")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 4))) (EVar "firstCalls")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 8))) (EUnOp "!" (EVar "calls"))))))))
(DTest false "map and filter remain lazy and run in element order" (EBlock (DoLet false false (PVar "mapped") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "tested") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "source") (EBinOp "|>" (EBinOp "|>" (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)))) (EApp (EVar "S.map") (ELam ((PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "mapped")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "mapped"))))) (DoExpr (EBinOp "*" (EVar "x") (ELit (LInt 2)))))))) (EApp (EVar "S.filter") (ELam ((PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "tested")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "tested"))))) (DoExpr (EBinOp ">=" (EVar "x") (ELit (LInt 6))))))))) (DoLet false false (PVar "before") (ETuple (EUnOp "!" (EVar "mapped")) (EUnOp "!" (EVar "tested")))) (DoLet false false (PVar "found") (EApp (EApp (EVar "S.find") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 0))))) (EVar "source"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ETuple (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int"))) (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int"))))) (EVar "before")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 6)))) (EVar "found")) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 3)) (ELit (LInt 2)) (ELit (LInt 1)))) (EUnOp "!" (EVar "mapped"))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 6)) (ELit (LInt 4)) (ELit (LInt 2)))) (EUnOp "!" (EVar "tested"))))))))
(DTest false "find returns None when no element matches" (EApp (EVar "expectNone") (EApp (EApp (EVar "S.find") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 9))))) (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))))))
(DTest false "filter can skip a long rejected prefix" (EBlock (DoLet false false (PVar "source") (EApp (EApp (EVar "S.iterate") (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (ELit (LInt 1))))) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 30000)))) (EApp (EApp (EVar "S.find") (ELam (PWild) (EVar "True"))) (EApp (EApp (EVar "S.filter") (ELam ((PVar "$sec$s")) (EBinOp ">=" (EVar "$sec$s") (ELit (LInt 30000))))) (EVar "source")))))))
(DTest false "a long finite sequence folds and materializes in order" (EBlock (DoLet false false (PVar "source") (EApp (EApp (EVar "S.take") (ELit (LInt 30000))) (EApp (EApp (EVar "S.iterate") (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (ELit (LInt 1))))) (ELit (LInt 1))))) (DoLet false false (PVar "values") (EApp (EVar "arrayFromList") (EApp (EVar "S.toList") (EVar "source")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 30000))) (EApp (EVar "arrayLength") (EVar "values"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 1)))) (EApp (EApp (EVar "A.get") (ELit (LInt 0))) (EVar "values"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 30000)))) (EApp (EApp (EVar "A.get") (ELit (LInt 29999))) (EVar "values"))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 450015000))) (EApp (EApp (EApp (EVar "S.fold") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))) (ELit (LInt 0))) (EVar "source"))))))))
(DTest false "fold visits elements in order with the provided seed" (EApp (EApp (EVar "expectEqual") (ELit (LString "seed:1:2:3"))) (EApp (EApp (EApp (EVar "S.fold") (ELam ((PVar "acc") (PVar "n")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "acc"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ""))))) (ELit (LString "seed"))) (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))))))
(DProp false "mapping over a sequence agrees with mapping over a list" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "S.toList") (EApp (EApp (EVar "S.map") (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (ELit (LInt 1))))) (EApp (EVar "S.fromList") (EVar "xs")))) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (ELit (LInt 1))))) (EVar "xs"))))
(DProp false "filtering a sequence agrees with filtering a list" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "S.toList") (EApp (EApp (EVar "S.filter") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 0))))) (EApp (EVar "S.fromList") (EVar "xs")))) (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 0))))) (EVar "xs"))))
(DTypeSig false "bigN" (TyCon "Int"))
(DFunDef false "bigN" () (ELit (LInt 100000)))
(DTypeSig false "expectEnds" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyCon "Expectation")))
(DFunDef false "expectEnds" ((PVar "values")) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "bigN")) (EApp (EVar "arrayLength") (EVar "values"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 0)))) (EApp (EApp (EVar "A.get") (ELit (LInt 0))) (EVar "values"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EBinOp "-" (EVar "bigN") (ELit (LInt 1))))) (EApp (EApp (EVar "A.get") (EBinOp "-" (EVar "bigN") (ELit (LInt 1)))) (EVar "values"))))))
(DTest false "find, append and empty work through the instances" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 16)))) (EApp (EApp (EVar "find") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 10))))) (EApp (EApp (EVar "S.iterate") (ELam ((PVar "$sec$s")) (EBinOp "*" (EVar "$sec$s") (ELit (LInt 2))))) (ELit (LInt 1))))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EVar "toList") (EBinOp "++" (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (EApp (EVar "S.fromList") (EListLit (ELit (LInt 3))))))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (EApp (EVar "toList") (EApp (EApp (EVar "append") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1))))) (EApp (EVar "S.fromList") (EListLit (ELit (LInt 2))))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "toList") (EVar "fiveElements"))) (EApp (EVar "toList") (EBinOp "++" (EAnnot (EVar "empty") (TyApp (TyCon "S.Seq") (TyCon "Int"))) (EVar "fiveElements")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "toList") (EVar "fiveElements"))) (EApp (EVar "toList") (EBinOp "++" (EVar "fiveElements") (EAnnot (EVar "empty") (TyApp (TyCon "S.Seq") (TyCon "Int")))))) (EApp (EVar "expectFalse") (EApp (EVar "isEmpty") (EApp (EApp (EVar "S.iterate") (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (ELit (LInt 1))))) (ELit (LInt 0))))) (EApp (EVar "expectTrue") (EApp (EVar "isEmpty") (EAnnot (EVar "empty") (TyApp (TyCon "S.Seq") (TyCon "Int"))))) (EApp (EVar "expectFalse") (EApp (EApp (EVar "all") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 3))))) (EApp (EApp (EVar "S.iterate") (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (ELit (LInt 1))))) (ELit (LInt 0))))))))
(DTest false "the defaulted consumers agree with the list instance" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 15))) (EApp (EVar "sum") (EVar "fiveElements"))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 5))) (EApp (EVar "length") (EVar "fiveElements"))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)))) (EApp (EVar "toList") (EVar "fiveElements"))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LInt 4))))) (EVar "fiveElements"))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "all") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 0))))) (EVar "fiveElements"))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "elem") (ELit (LInt 4))) (EVar "fiveElements"))) (EApp (EVar "expectFalse") (EApp (EApp (EVar "elem") (ELit (LInt 9))) (EVar "fiveElements"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 5)))) (EApp (EVar "maximum") (EVar "fiveElements"))) (EApp (EApp (EVar "expectEqual") (EUnOp "-" (ELit (LInt 15)))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "-" (EVar "$sec$a") (EVar "$sec$b")))) (ELit (LInt 0))) (EVar "fiveElements"))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)))) (EApp (EApp (EApp (EVar "foldRight") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "::" (EVar "$sec$a") (EVar "$sec$b")))) (EListLit)) (EVar "fiveElements"))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 2)))) (EApp (EApp (EVar "foldMap") (ELam ((PVar "x")) (EListLit (EVar "x") (EVar "x")))) (EApp (EApp (EVar "S.take") (ELit (LInt 2))) (EVar "fiveElements")))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 3))) (EApp (EApp (EApp (EVar "foldUntil") (ELam ((PVar "acc") (PVar "x")) (EIf (EBinOp ">" (EVar "x") (ELit (LInt 2))) (EApp (EVar "Break") (EVar "acc")) (EApp (EVar "Continue") (EBinOp "+" (EVar "acc") (EVar "x")))))) (ELit (LInt 0))) (EVar "fiveElements"))))))
(DTest false "any finds a late element of an unbounded sequence" (EApp (EVar "expectTrue") (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LInt 7))))) (EApp (EApp (EVar "S.range") (ELit (LInt 0))) (ELit (LInt 1000000))))))
(DTest false "sum of a long sequence" (EApp (EApp (EVar "expectEqual") (ELit (LInt 4999950000))) (EApp (EVar "sum") (EApp (EApp (EVar "S.range") (ELit (LInt 0))) (EVar "bigN")))))
(DTest false "length of a long sequence" (EApp (EApp (EVar "expectEqual") (EVar "bigN")) (EApp (EVar "length") (EApp (EApp (EVar "S.range") (ELit (LInt 0))) (EVar "bigN")))))
(DTest false "toList of a long sequence" (EApp (EVar "expectEnds") (EApp (EVar "arrayFromList") (EApp (EVar "toList") (EApp (EApp (EVar "S.range") (ELit (LInt 0))) (EVar "bigN"))))))
(DTest false "any, all and elem scan a long sequence" (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectTrue") (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EBinOp "-" (EVar "bigN") (ELit (LInt 1)))))) (EApp (EApp (EVar "S.range") (ELit (LInt 0))) (EVar "bigN")))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "all") (ELam ((PVar "$sec$s")) (EBinOp ">=" (EVar "$sec$s") (ELit (LInt 0))))) (EApp (EApp (EVar "S.range") (ELit (LInt 0))) (EVar "bigN")))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "elem") (EBinOp "-" (EVar "bigN") (ELit (LInt 1)))) (EApp (EApp (EVar "S.range") (ELit (LInt 0))) (EVar "bigN")))))))
(DTest false "find and maximum scan a long sequence" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EBinOp "-" (EVar "bigN") (ELit (LInt 1))))) (EApp (EApp (EVar "find") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EBinOp "-" (EVar "bigN") (ELit (LInt 1)))))) (EApp (EApp (EVar "S.range") (ELit (LInt 0))) (EVar "bigN")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EBinOp "-" (EVar "bigN") (ELit (LInt 1))))) (EApp (EVar "maximum") (EApp (EApp (EVar "S.range") (ELit (LInt 0))) (EVar "bigN")))))))
(DTest false "fold and foldUntil to the end visit a long sequence" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 4999950000))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))) (ELit (LInt 0))) (EApp (EApp (EVar "S.range") (ELit (LInt 0))) (EVar "bigN")))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 4999950000))) (EApp (EApp (EApp (EVar "foldUntil") (ELam ((PVar "acc") (PVar "x")) (EApp (EVar "Continue") (EBinOp "+" (EVar "acc") (EVar "x"))))) (ELit (LInt 0))) (EApp (EApp (EVar "S.range") (ELit (LInt 0))) (EVar "bigN")))))))
(DTest false "foldRight over a long sequence" (EApp (EApp (EVar "expectEqual") (ELit (LInt 4999950000))) (EApp (EApp (EApp (EVar "foldRight") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))) (ELit (LInt 0))) (EApp (EApp (EVar "S.range") (ELit (LInt 0))) (EVar "bigN")))))
(DTest false "foldMap over a long sequence into a Map" (EApp (EApp (EVar "expectEqual") (EVar "bigN")) (EApp (EVar "M.size") (EApp (EApp (EVar "foldMap") (ELam ((PVar "x")) (EApp (EApp (EVar "M.singleton") (EVar "x")) (EVar "x")))) (EApp (EApp (EVar "S.range") (ELit (LInt 0))) (EVar "bigN"))))))
(DTest false "foldMap over a long sequence into a list" (EApp (EVar "expectEnds") (EApp (EVar "arrayFromList") (EApp (EApp (EVar "foldMap") (ELam ((PVar "x")) (EListLit (EVar "x")))) (EApp (EApp (EVar "S.range") (ELit (LInt 0))) (EVar "bigN"))))))
(DTest false "isEmpty of a long sequence reads one element" (EApp (EVar "expectFalse") (EApp (EVar "isEmpty") (EApp (EApp (EVar "S.range") (ELit (LInt 0))) (EVar "bigN")))))
(DTypeSig false "countingFrom" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyApp (TyCon "S.Seq") (TyCon "Int")))))
(DFunDef false "countingFrom" ((PVar "start") (PVar "visited")) (EApp (EApp (EVar "S.unfold") (ELam ((PVar "i")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "visited")) (EBinOp "+" (EUnOp "!" (EVar "visited")) (ELit (LInt 1))))) (DoExpr (EApp (EVar "Some") (ETuple (EVar "i") (EBinOp "+" (EVar "i") (ELit (LInt 1))))))))) (EVar "start")))
(DTypeSig false "breakAt" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "ControlFlow") (TyCon "Int"))))))
(DFunDef false "breakAt" ((PVar "stop") (PVar "acc") (PVar "x")) (EIf (EBinOp "==" (EVar "x") (EVar "stop")) (EApp (EVar "Break") (EVar "acc")) (EApp (EVar "Continue") (EBinOp "+" (EVar "acc") (EVar "x")))))
(DTest false "foldUntil breaking on the 16th element visits 16 elements" (EBlock (DoLet false false (PVar "visited") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "total") (EApp (EApp (EApp (EVar "foldUntil") (EApp (EVar "breakAt") (ELit (LInt 16)))) (ELit (LInt 0))) (EApp (EApp (EVar "countingFrom") (ELit (LInt 1))) (EVar "visited")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 120))) (EVar "total")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 16))) (EUnOp "!" (EVar "visited"))))))))
(DTest false "foldUntil breaking on the 17th element visits 17 elements" (EBlock (DoLet false false (PVar "visited") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "total") (EApp (EApp (EApp (EVar "foldUntil") (EApp (EVar "breakAt") (ELit (LInt 17)))) (ELit (LInt 0))) (EApp (EApp (EVar "countingFrom") (ELit (LInt 1))) (EVar "visited")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 136))) (EVar "total")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 17))) (EUnOp "!" (EVar "visited"))))))))
(DTypeSig false "foldTrace" (TyConstrained ((cstr "Foldable" (TyVar "t"))) (TyFun (TyApp (TyVar "t") (TyCon "Int")) (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "foldTrace" ((PVar "xs")) (EBlock (DoLet false false (PVar "seen") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "total") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "seen"))))) (DoExpr (EBinOp "+" (EVar "acc") (EVar "x")))))) (ELit (LInt 0))) (EVar "xs"))) (DoExpr (ETuple (EVar "total") (EUnOp "!" (EVar "seen"))))))
(DTypeSig false "foldUntilTrace" (TyConstrained ((cstr "Foldable" (TyVar "t"))) (TyFun (TyApp (TyVar "t") (TyCon "Int")) (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "foldUntilTrace" ((PVar "xs")) (EBlock (DoLet false false (PVar "seen") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "total") (EApp (EApp (EApp (EVar "foldUntil") (ELam ((PVar "acc") (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "seen"))))) (DoExpr (EIf (EBinOp "==" (EVar "x") (ELit (LInt 3))) (EApp (EVar "Break") (EVar "acc")) (EApp (EVar "Continue") (EBinOp "+" (EVar "acc") (EVar "x")))))))) (ELit (LInt 0))) (EVar "xs"))) (DoExpr (ETuple (EVar "total") (EUnOp "!" (EVar "seen"))))))
(DTypeSig false "foldMapTrace" (TyConstrained ((cstr "Foldable" (TyVar "t"))) (TyFun (TyApp (TyVar "t") (TyCon "Int")) (TyTuple (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "foldMapTrace" ((PVar "xs")) (EBlock (DoLet false false (PVar "seen") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "total") (EApp (EApp (EVar "foldMap") (ELam ((PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "seen"))))) (DoExpr (EListLit (EVar "x") (EVar "x")))))) (EVar "xs"))) (DoExpr (ETuple (EVar "total") (EUnOp "!" (EVar "seen"))))))
(DTypeSig false "foldRightTrace" (TyConstrained ((cstr "Foldable" (TyVar "t"))) (TyFun (TyApp (TyVar "t") (TyCon "Int")) (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "foldRightTrace" ((PVar "xs")) (EBlock (DoLet false false (PVar "seen") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "total") (EApp (EApp (EApp (EVar "foldRight") (ELam ((PVar "x") (PVar "acc")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "seen"))))) (DoExpr (EBinOp "+" (EBinOp "*" (EVar "acc") (ELit (LInt 2))) (EVar "x")))))) (ELit (LInt 0))) (EVar "xs"))) (DoExpr (ETuple (EVar "total") (EUnOp "!" (EVar "seen"))))))
(DTest false "fold, foldUntil, foldMap and foldRight call back in the order the list instance does" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "foldTrace") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5))))) (EApp (EVar "foldTrace") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "foldUntilTrace") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5))))) (EApp (EVar "foldUntilTrace") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "foldMapTrace") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5))))) (EApp (EVar "foldMapTrace") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "foldRightTrace") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5))))) (EApp (EVar "foldRightTrace") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)))))))))
(DTest false "find through the instance visits exactly what seq.find visits" (EBlock (DoLet false false (PVar "viaInstance") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "viaModule") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "counting") (ELam ((PVar "visited")) (EApp (EApp (EVar "S.unfold") (ELam ((PVar "n")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "visited")) (EBinOp "::" (EVar "n") (EUnOp "!" (EVar "visited"))))) (DoExpr (EApp (EVar "Some") (ETuple (EVar "n") (EBinOp "+" (EVar "n") (ELit (LInt 1))))))))) (ELit (LInt 0))))) (DoLet false false (PVar "found") (EApp (EApp (EVar "find") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LInt 3))))) (EApp (EVar "counting") (EVar "viaInstance")))) (DoLet false false (PVar "foundDirect") (EApp (EApp (EVar "S.find") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LInt 3))))) (EApp (EVar "counting") (EVar "viaModule")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 3)))) (EVar "found")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 3)))) (EVar "foundDirect")) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 3)) (ELit (LInt 2)) (ELit (LInt 1)) (ELit (LInt 0)))) (EUnOp "!" (EVar "viaInstance"))) (EApp (EApp (EVar "expectEqual") (EUnOp "!" (EVar "viaModule"))) (EUnOp "!" (EVar "viaInstance"))))))))
(DTest false "appending steps neither sequence until the result is stepped" (EBlock (DoLet false false (PVar "leftCalls") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "rightCalls") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "left") (EApp (EApp (EVar "countingFrom") (ELit (LInt 0))) (EVar "leftCalls"))) (DoLet false false (PVar "right") (EApp (EApp (EVar "countingFrom") (ELit (LInt 100))) (EVar "rightCalls"))) (DoLet false false (PVar "both") (EBinOp "++" (EVar "left") (EVar "right"))) (DoLet false false (PVar "beforeLeft") (EUnOp "!" (EVar "leftCalls"))) (DoLet false false (PVar "beforeRight") (EUnOp "!" (EVar "rightCalls"))) (DoLet false false (PVar "first") (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EVar "S.next") (EVar "both")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EVar "beforeLeft")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EVar "beforeRight")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 0)))) (EVar "first")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EUnOp "!" (EVar "leftCalls"))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EUnOp "!" (EVar "rightCalls"))))))))
(DProp false "the instance's fold agrees with seq.fold" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EApp (EApp (EVar "S.fold") (ELam ((PVar "acc") (PVar "x")) (EBinOp "-" (EBinOp "*" (EVar "acc") (ELit (LInt 3))) (EVar "x")))) (ELit (LInt 7))) (EApp (EVar "S.fromList") (EVar "xs"))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "x")) (EBinOp "-" (EBinOp "*" (EVar "acc") (ELit (LInt 3))) (EVar "x")))) (ELit (LInt 7))) (EApp (EVar "S.fromList") (EVar "xs")))))
(DProp false "the instance's find agrees with seq.find" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EApp (EVar "S.find") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 2))))) (EApp (EVar "S.fromList") (EVar "xs"))) (EApp (EApp (EVar "find") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 2))))) (EApp (EVar "S.fromList") (EVar "xs")))))
(DProp false "the instance's toList agrees with seq.toList" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "S.toList") (EApp (EVar "S.fromList") (EVar "xs"))) (EApp (EVar "toList") (EApp (EVar "S.fromList") (EVar "xs")))))
(DProp false "the instance's fold agrees with the list's" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "x")) (EBinOp "-" (EBinOp "*" (EVar "acc") (ELit (LInt 3))) (EVar "x")))) (ELit (LInt 7))) (EApp (EVar "S.fromList") (EVar "xs"))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "x")) (EBinOp "-" (EBinOp "*" (EVar "acc") (ELit (LInt 3))) (EVar "x")))) (ELit (LInt 7))) (EVar "xs"))))
(DProp false "the instance's foldRight agrees with the list's" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EApp (EApp (EVar "foldRight") (ELam ((PVar "x") (PVar "acc")) (EBinOp "-" (EBinOp "*" (EVar "acc") (ELit (LInt 3))) (EVar "x")))) (ELit (LInt 7))) (EApp (EVar "S.fromList") (EVar "xs"))) (EApp (EApp (EApp (EVar "foldRight") (ELam ((PVar "x") (PVar "acc")) (EBinOp "-" (EBinOp "*" (EVar "acc") (ELit (LInt 3))) (EVar "x")))) (ELit (LInt 7))) (EVar "xs"))))
(DProp false "the instance's foldMap agrees with the list's" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EApp (EVar "foldMap") (ELam ((PVar "x")) (EListLit (EVar "x") (EBinOp "+" (EVar "x") (ELit (LInt 1)))))) (EApp (EVar "S.fromList") (EVar "xs"))) (EApp (EApp (EVar "foldMap") (ELam ((PVar "x")) (EListLit (EVar "x") (EBinOp "+" (EVar "x") (ELit (LInt 1)))))) (EVar "xs"))))
(DTest false "range, iterate, repeat and cycle produce the approved prefixes" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.range") (ELit (LInt 2))) (ELit (LInt 5))))) (EApp (EApp (EVar "expectEqual") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.range") (ELit (LInt 5))) (ELit (LInt 2))))) (EApp (EApp (EVar "expectEqual") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.range") (ELit (LInt 3))) (ELit (LInt 3))))) (EApp (EApp (EVar "expectEqual") (EListLit (EUnOp "-" (ELit (LInt 2))) (EUnOp "-" (ELit (LInt 1))) (ELit (LInt 0)))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.range") (EUnOp "-" (ELit (LInt 2)))) (ELit (LInt 1))))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 4)) (ELit (LInt 8)))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.take") (ELit (LInt 4))) (EApp (EApp (EVar "S.iterate") (ELam ((PVar "$sec$s")) (EBinOp "*" (EVar "$sec$s") (ELit (LInt 2))))) (ELit (LInt 1)))))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LChar "x")) (ELit (LChar "x")) (ELit (LChar "x")))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.take") (ELit (LInt 3))) (EApp (EVar "S.repeat") (ELit (LChar "x")))))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 1)))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.take") (ELit (LInt 5))) (EApp (EVar "S.cycle") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))))))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 7)) (ELit (LInt 7)) (ELit (LInt 7)))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.take") (ELit (LInt 3))) (EApp (EVar "S.cycle") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 7)))))))) (EApp (EApp (EVar "expectEqual") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EVar "S.toList") (EApp (EVar "S.cycle") (EAnnot (EVar "empty") (TyApp (TyCon "S.Seq") (TyCon "Int")))))))))
(DTest false "cycle and iterate give the same prefix when traversed twice" (EBlock (DoLet false false (PVar "cycled") (EApp (EApp (EVar "S.take") (ELit (LInt 5))) (EApp (EVar "S.cycle") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2))))))) (DoLet false false (PVar "iterated") (EApp (EApp (EVar "S.take") (ELit (LInt 4))) (EApp (EApp (EVar "S.iterate") (ELam ((PVar "$sec$s")) (EBinOp "*" (EVar "$sec$s") (ELit (LInt 2))))) (ELit (LInt 1))))) (DoLet false false (PVar "cycleFirst") (EApp (EVar "S.toList") (EVar "cycled"))) (DoLet false false (PVar "cycleSecond") (EApp (EVar "S.toList") (EVar "cycled"))) (DoLet false false (PVar "iterateFirst") (EApp (EVar "S.toList") (EVar "iterated"))) (DoLet false false (PVar "iterateSecond") (EApp (EVar "S.toList") (EVar "iterated"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 1)))) (EVar "cycleFirst")) (EApp (EApp (EVar "expectEqual") (EVar "cycleFirst")) (EVar "cycleSecond")) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 4)) (ELit (LInt 8)))) (EVar "iterateFirst")) (EApp (EApp (EVar "expectEqual") (EVar "iterateFirst")) (EVar "iterateSecond")))))))
(DTest false "cycle steps its source only as far as its elements need" (EBlock (DoLet false false (PVar "calls") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "source") (EApp (EApp (EVar "S.unfold") (ELam ((PVar "i")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1))))) (DoExpr (EIf (EBinOp ">=" (EVar "i") (ELit (LInt 2))) (EVar "None") (EApp (EVar "Some") (ETuple (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))))))) (ELit (LInt 0)))) (DoLet false false (PVar "cycled") (EApp (EVar "S.cycle") (EVar "source"))) (DoLet false false (PVar "before") (EUnOp "!" (EVar "calls"))) (DoLet false false (PVar "prefix") (EApp (EVar "S.toList") (EApp (EApp (EVar "S.take") (ELit (LInt 5))) (EVar "cycled")))) (DoLet false false (PVar "after") (EUnOp "!" (EVar "calls"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EVar "before")) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 1)))) (EVar "prefix")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 7))) (EVar "after")))))))
(DTest false "range sums a hundred thousand elements" (EApp (EApp (EVar "expectEqual") (ELit (LInt 4999950000))) (EApp (EVar "sum") (EApp (EApp (EVar "S.range") (ELit (LInt 0))) (EVar "bigN")))))
(DTest false "iterate takes a hundred thousand elements" (EApp (EApp (EVar "expectEqual") (EVar "bigN")) (EApp (EVar "length") (EApp (EApp (EVar "S.take") (EVar "bigN")) (EApp (EApp (EVar "S.iterate") (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (ELit (LInt 1))))) (ELit (LInt 0)))))))
(DTest false "repeat takes a hundred thousand elements" (EApp (EApp (EVar "expectEqual") (EVar "bigN")) (EApp (EVar "length") (EApp (EApp (EVar "S.take") (EVar "bigN")) (EApp (EVar "S.repeat") (ELit (LInt 1)))))))
(DTest false "cycle takes a hundred thousand elements" (EApp (EApp (EVar "expectEqual") (EVar "bigN")) (EApp (EVar "length") (EApp (EApp (EVar "S.take") (EVar "bigN")) (EApp (EVar "S.cycle") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))))))))
(DTypeSig false "fiveElements" (TyApp (TyCon "S.Seq") (TyCon "Int")))
(DFunDef false "fiveElements" () (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)))))
(DTest false "drop skips a prefix and clamps its count" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.drop") (ELit (LInt 2))) (EVar "fiveElements")))) (EApp (EApp (EVar "expectEqual") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.drop") (ELit (LInt 9))) (EVar "fiveElements")))) (EApp (EApp (EVar "expectEqual") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.drop") (ELit (LInt 5))) (EVar "fiveElements")))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.drop") (ELit (LInt 0))) (EVar "fiveElements")))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.drop") (EUnOp "-" (ELit (LInt 1)))) (EVar "fiveElements")))))))
(DTest false "takeWhile stops at the first failure, even on an infinite source" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.takeWhile") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 3))))) (EVar "fiveElements")))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.takeWhile") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 3))))) (EApp (EApp (EVar "S.iterate") (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (ELit (LInt 1))))) (ELit (LInt 0)))))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.takeWhile") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 3))))) (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 5)) (ELit (LInt 1))))))) (EApp (EApp (EVar "expectEqual") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.takeWhile") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 0))))) (EVar "fiveElements")))))))
(DTest false "dropWhile skips the passing prefix only" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.dropWhile") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 3))))) (EVar "fiveElements")))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 5)) (ELit (LInt 1)))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.dropWhile") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 3))))) (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 5)) (ELit (LInt 1))))))) (EApp (EApp (EVar "expectEqual") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.dropWhile") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 9))))) (EVar "fiveElements")))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.dropWhile") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 0))))) (EVar "fiveElements")))))))
(DTest false "zip is as long as the shorter side" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 1)) (ELit (LChar "a"))) (ETuple (ELit (LInt 2)) (ELit (LChar "a"))) (ETuple (ELit (LInt 3)) (ELit (LChar "a"))) (ETuple (ELit (LInt 4)) (ELit (LChar "a"))) (ETuple (ELit (LInt 5)) (ELit (LChar "a"))))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.zip") (EVar "fiveElements")) (EApp (EVar "S.repeat") (ELit (LChar "a")))))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 5))) (EApp (EVar "length") (EApp (EApp (EVar "S.zip") (EVar "fiveElements")) (EApp (EVar "S.repeat") (ELit (LChar "a")))))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 5))) (EApp (EVar "length") (EApp (EApp (EVar "S.zip") (EApp (EVar "S.repeat") (ELit (LChar "a")))) (EVar "fiveElements")))) (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 1)) (ELit (LString "x"))) (ETuple (ELit (LInt 2)) (ELit (LString "y"))))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.zip") (EVar "fiveElements")) (EApp (EVar "S.fromList") (EListLit (ELit (LString "x")) (ELit (LString "y"))))))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "length") (EApp (EApp (EVar "S.zip") (EVar "fiveElements")) (EApp (EVar "S.fromList") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int"))))))))))
(DTest false "indexed counts from zero" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 0)) (ELit (LString "a"))) (ETuple (ELit (LInt 1)) (ELit (LString "b"))))) (EApp (EVar "S.toList") (EApp (EVar "S.indexed") (EApp (EVar "S.fromList") (EListLit (ELit (LString "a")) (ELit (LString "b"))))))) (EApp (EApp (EVar "expectEqual") (EAnnot (EListLit) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EApp (EVar "S.toList") (EApp (EVar "S.indexed") (EApp (EVar "S.fromList") (EListLit))))))))
(DTest false "scanLeft yields the seed and each running value" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 3)) (ELit (LInt 6)))) (EApp (EVar "S.toList") (EApp (EApp (EApp (EVar "S.scanLeft") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))) (ELit (LInt 0))) (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 7)))) (EApp (EVar "S.toList") (EApp (EApp (EApp (EVar "S.scanLeft") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))) (ELit (LInt 7))) (EApp (EVar "S.fromList") (EListLit))))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.take") (ELit (LInt 4))) (EApp (EApp (EApp (EVar "S.scanLeft") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))) (ELit (LInt 0))) (EApp (EVar "S.repeat") (ELit (LInt 1))))))))))
(DTest false "chunks groups in source order and the last group is shorter" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (EListLit (ELit (LInt 1)) (ELit (LInt 2))) (EListLit (ELit (LInt 3)) (ELit (LInt 4))) (EListLit (ELit (LInt 5))))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.chunks") (ELit (LInt 2))) (EVar "fiveElements")))) (EApp (EApp (EVar "expectEqual") (EListLit (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))) (EListLit (ELit (LInt 4)) (ELit (LInt 5))))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.chunks") (ELit (LInt 3))) (EVar "fiveElements")))) (EApp (EApp (EVar "expectEqual") (EListLit (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5))))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.chunks") (ELit (LInt 9))) (EVar "fiveElements")))) (EApp (EApp (EVar "expectEqual") (EListLit (EListLit (ELit (LInt 1))) (EListLit (ELit (LInt 2))) (EListLit (ELit (LInt 3))) (EListLit (ELit (LInt 4))) (EListLit (ELit (LInt 5))))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.chunks") (ELit (LInt 1))) (EVar "fiveElements")))) (EApp (EApp (EVar "expectEqual") (EAnnot (EListLit) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int"))))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.chunks") (ELit (LInt 2))) (EApp (EVar "S.fromList") (EListLit))))) (EApp (EApp (EVar "expectEqual") (EAnnot (EListLit) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int"))))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.chunks") (ELit (LInt 0))) (EVar "fiveElements")))) (EApp (EApp (EVar "expectEqual") (EAnnot (EListLit) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int"))))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.chunks") (EUnOp "-" (ELit (LInt 1)))) (EVar "fiveElements")))))))
(DTest false "flatMap concatenates in order" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 2)))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.flatMap") (ELam ((PVar "x")) (EApp (EVar "S.fromList") (EListLit (EVar "x") (EVar "x"))))) (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2))))))))
(DTest false "flatMap skips empty inner sequences first, last and throughout" (EBlock (DoLet false false (PVar "pair") (ELam ((PVar "x")) (EApp (EVar "S.fromList") (EListLit (EVar "x") (EVar "x"))))) (DoLet false false (PVar "none") (ELam ((PAs "$annot$0$" PWild)) (ELet false PWild (EAnnot (EVar "$annot$0$") (TyCon "Int")) (EAnnot (EApp (EVar "S.fromList") (EListLit)) (TyApp (TyCon "S.Seq") (TyCon "Int")))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 3)) (ELit (LInt 3)))) (EApp (EVar "S.toList") (EBinOp "|>" (EApp (EApp (EVar "S.flatMap") (ELam ((PVar "x")) (EIf (EBinOp "<" (EVar "x") (ELit (LInt 3))) (EApp (EVar "none") (EVar "x")) (EApp (EVar "pair") (EVar "x"))))) (EVar "fiveElements")) (EApp (EVar "S.take") (ELit (LInt 2)))))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 1)))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.flatMap") (ELam ((PVar "x")) (EIf (EBinOp ">" (EVar "x") (ELit (LInt 1))) (EApp (EVar "none") (EVar "x")) (EApp (EVar "pair") (EVar "x"))))) (EVar "fiveElements")))) (EApp (EApp (EVar "expectEqual") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.flatMap") (EVar "none")) (EVar "fiveElements")))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 3)) (ELit (LInt 3)) (ELit (LInt 5)) (ELit (LInt 5)))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.flatMap") (ELam ((PVar "x")) (EIf (EApp (EVar "isEven") (EVar "x")) (EApp (EVar "none") (EVar "x")) (EApp (EVar "pair") (EVar "x"))))) (EVar "fiveElements")))) (EApp (EApp (EVar "expectEqual") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.flatMap") (EVar "pair")) (EApp (EVar "S.fromList") (EListLit))))))))))
(DTypeSig false "expectedGroups" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "expectedGroups" ((PVar "total") (PVar "k")) (ELetGroup ((lgb "go" (clause ((PVar "start")) (EIf (EBinOp ">=" (EVar "start") (EVar "total")) (EListLit) (EBinOp "::" (ERangeList (EVar "start") (EApp (EApp (EVar "min") (EBinOp "-" (EBinOp "+" (EVar "start") (EVar "k")) (ELit (LInt 1)))) (EBinOp "-" (EVar "total") (ELit (LInt 1)))) true) (EApp (EVar "go") (EBinOp "+" (EVar "start") (EVar "k")))))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTest false "drop and chunks agree with the definition around chunk boundaries" (EBlock (DoLet false false (PVar "forK") (ELam ((PVar "k")) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ERangeList (EVar "k") (ELit (LInt 39)) true)) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.drop") (EVar "k")) (EApp (EApp (EVar "S.range") (ELit (LInt 0))) (ELit (LInt 40)))))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "expectedGroups") (ELit (LInt 40))) (EVar "k"))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.chunks") (EVar "k")) (EApp (EApp (EVar "S.range") (ELit (LInt 0))) (ELit (LInt 40)))))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "expectedGroups") (ELit (LInt 200))) (EVar "k"))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.chunks") (EVar "k")) (EApp (EApp (EVar "S.range") (ELit (LInt 0))) (ELit (LInt 200)))))))))) (DoExpr (EApp (EVar "expectAll") (EApp (EApp (EVar "map") (EVar "forK")) (EListLit (ELit (LInt 15)) (ELit (LInt 16)) (ELit (LInt 17)) (ELit (LInt 31)) (ELit (LInt 32)) (ELit (LInt 33)) (ELit (LInt 64)) (ELit (LInt 65))))))))
(DTest false "dropping a hundred thousand skipped elements" (EApp (EApp (EVar "expectEqual") (EListLit (EBinOp "-" (EVar "bigN") (ELit (LInt 2))) (EBinOp "-" (EVar "bigN") (ELit (LInt 1))))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.drop") (EBinOp "-" (EVar "bigN") (ELit (LInt 2)))) (EApp (EApp (EVar "S.range") (ELit (LInt 0))) (EVar "bigN"))))))
(DTest false "dropWhile skips a hundred thousand elements" (EApp (EApp (EVar "expectEqual") (EListLit (EBinOp "-" (EVar "bigN") (ELit (LInt 2))) (EBinOp "-" (EVar "bigN") (ELit (LInt 1))))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.dropWhile") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (EBinOp "-" (EVar "bigN") (ELit (LInt 2)))))) (EApp (EApp (EVar "S.range") (ELit (LInt 0))) (EVar "bigN"))))))
(DTest false "takeWhile passes a hundred thousand elements" (EApp (EApp (EVar "expectEqual") (EVar "bigN")) (EApp (EVar "length") (EApp (EApp (EVar "S.takeWhile") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (EVar "bigN")))) (EApp (EApp (EVar "S.range") (ELit (LInt 0))) (EVar "bigN"))))))
(DTest false "zip pairs a hundred thousand elements" (EApp (EApp (EVar "expectEqual") (EVar "bigN")) (EApp (EVar "length") (EApp (EApp (EVar "S.zip") (EApp (EApp (EVar "S.range") (ELit (LInt 0))) (EVar "bigN"))) (EApp (EApp (EVar "S.range") (ELit (LInt 0))) (EVar "bigN"))))))
(DTest false "indexed numbers a hundred thousand elements" (EApp (EApp (EVar "expectEqual") (EVar "bigN")) (EApp (EVar "length") (EApp (EVar "S.indexed") (EApp (EApp (EVar "S.range") (ELit (LInt 0))) (EVar "bigN"))))))
(DTest false "scanLeft runs over a hundred thousand elements" (EApp (EApp (EVar "expectEqual") (EBinOp "+" (EVar "bigN") (ELit (LInt 1)))) (EApp (EVar "length") (EApp (EApp (EApp (EVar "S.scanLeft") (ELam ((PVar "acc") PWild) (EBinOp "+" (EVar "acc") (ELit (LInt 1))))) (ELit (LInt 0))) (EApp (EApp (EVar "S.range") (ELit (LInt 0))) (EVar "bigN"))))))
(DTest false "chunks collects a hundred thousand groups of one thousand" (EApp (EApp (EVar "expectEqual") (ELit (LInt 100))) (EApp (EVar "length") (EApp (EApp (EVar "S.chunks") (ELit (LInt 1000))) (EApp (EApp (EVar "S.range") (ELit (LInt 0))) (EVar "bigN"))))))
(DTest false "chunks collects one group of a hundred thousand elements" (EMatch (EApp (EVar "S.next") (EApp (EApp (EVar "S.chunks") (EVar "bigN")) (EApp (EApp (EVar "S.range") (ELit (LInt 0))) (EVar "bigN")))) (arm (PCon "None") () (EApp (EVar "fail") (ELit (LString "group missing")))) (arm (PCon "Some" (PTuple (PVar "group") (PVar "rest"))) () (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectEnds") (EApp (EVar "arrayFromList") (EVar "group"))) (EApp (EVar "expectTrue") (EApp (EVar "isEmpty") (EVar "rest"))))))))
(DTest false "flatMap skips ninety-nine thousand empty inner sequences" (EApp (EApp (EVar "expectEqual") (EListLit (EBinOp "-" (EVar "bigN") (ELit (LInt 1))) (EBinOp "-" (EVar "bigN") (ELit (LInt 1))))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.flatMap") (ELam ((PVar "x")) (EIf (EBinOp "<" (EVar "x") (EBinOp "-" (EVar "bigN") (ELit (LInt 1)))) (EApp (EVar "S.fromList") (EListLit)) (EApp (EVar "S.fromList") (EListLit (EVar "x") (EVar "x")))))) (EApp (EApp (EVar "S.range") (ELit (LInt 0))) (EVar "bigN"))))))
(DTest false "flatMap concatenates a hundred thousand pairs" (EApp (EApp (EVar "expectEqual") (EBinOp "*" (ELit (LInt 2)) (EVar "bigN"))) (EApp (EVar "length") (EApp (EApp (EVar "S.flatMap") (ELam ((PVar "x")) (EApp (EVar "S.fromList") (EListLit (EVar "x") (EVar "x"))))) (EApp (EApp (EVar "S.range") (ELit (LInt 0))) (EVar "bigN"))))))
(DTypeSig false "repeatedByThree" (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "Int") (TyApp (TyCon "S.Seq") (TyCon "Int")))))
(DFunDef false "repeatedByThree" ((PVar "calls") (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "S.take") (EBinOp "%" (EVar "x") (ELit (LInt 3)))) (EApp (EVar "S.repeat") (EVar "x"))))))
(DTest false "flatMap runs its function once per element, with empty inner sequences first, last and throughout" (EBlock (DoLet false false (PVar "calls") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "result") (EApp (EVar "S.toList") (EApp (EApp (EVar "S.flatMap") (EApp (EVar "repeatedByThree") (EVar "calls"))) (EApp (EApp (EVar "S.range") (ELit (LInt 0))) (ELit (LInt 10)))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 2)) (ELit (LInt 4)) (ELit (LInt 5)) (ELit (LInt 5)) (ELit (LInt 7)) (ELit (LInt 8)) (ELit (LInt 8)))) (EVar "result")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 10))) (EUnOp "!" (EVar "calls"))))))))
(DTest false "one next of a flatMap runs its function once" (EBlock (DoLet false false (PVar "calls") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoExpr (EMatch (EApp (EVar "S.next") (EApp (EApp (EVar "S.flatMap") (EApp (EVar "repeatedByThree") (EVar "calls"))) (EApp (EApp (EVar "S.range") (ELit (LInt 1))) (ELit (LInt 10))))) (arm (PCon "None") () (EApp (EVar "fail") (ELit (LString "first value missing")))) (arm (PCon "Some" (PTuple (PVar "first") PWild)) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EVar "first")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EUnOp "!" (EVar "calls"))))))))))
(DTest false "a three-deep flatMap runs its innermost function once per element" (EBlock (DoLet false false (PVar "calls") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "digits") (EApp (EApp (EVar "S.range") (ELit (LInt 0))) (ELit (LInt 10)))) (DoLet false false (PVar "nested") (EApp (EApp (EVar "S.flatMap") (ELam ((PVar "a")) (EApp (EApp (EVar "S.flatMap") (ELam ((PVar "b")) (EApp (EApp (EVar "S.flatMap") (ELam ((PVar "c")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1))))) (DoExpr (EApp (EVar "S.fromList") (EListLit (EBinOp "+" (EBinOp "+" (EBinOp "*" (ELit (LInt 100)) (EVar "a")) (EBinOp "*" (ELit (LInt 10)) (EVar "b"))) (EVar "c")))))))) (EVar "digits")))) (EVar "digits")))) (EVar "digits"))) (DoLet false false (PVar "total") (EApp (EVar "length") (EVar "nested"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 1000))) (EVar "total")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1000))) (EUnOp "!" (EVar "calls"))))))))
(DTypeSig false "costOfBuilding" (TyFun (TyFun (TyFun (TyCon "Int") (TyCon "Int")) (TyFun (TyApp (TyCon "S.Seq") (TyCon "Int")) (TyApp (TyCon "S.Seq") (TyVar "b")))) (TyTuple (TyCon "Int") (TyCon "Int"))))
(DFunDef false "costOfBuilding" ((PVar "build")) (EBlock (DoLet false false (PVar "pulled") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "called") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "note") (ELam ((PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "called")) (EBinOp "+" (EUnOp "!" (EVar "called")) (ELit (LInt 1))))) (DoExpr (EVar "x"))))) (DoExpr (EMatch (EApp (EApp (EVar "build") (EVar "note")) (EApp (EApp (EVar "countingFrom") (ELit (LInt 1))) (EVar "pulled"))) (arm PWild () (ETuple (EUnOp "!" (EVar "pulled")) (EUnOp "!" (EVar "called"))))))))
(DTest false "building a transformer pulls nothing and runs no callback" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 0)) (ELit (LInt 0)))) (EApp (EVar "costOfBuilding") (ELam (PWild (PVar "src")) (EApp (EApp (EVar "S.drop") (ELit (LInt 3))) (EVar "src"))))) (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 0)) (ELit (LInt 0)))) (EApp (EVar "costOfBuilding") (ELam ((PVar "note") (PVar "src")) (EApp (EApp (EVar "S.takeWhile") (ELam ((PVar "x")) (EBinOp "<" (EApp (EVar "note") (EVar "x")) (ELit (LInt 5))))) (EVar "src"))))) (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 0)) (ELit (LInt 0)))) (EApp (EVar "costOfBuilding") (ELam ((PVar "note") (PVar "src")) (EApp (EApp (EVar "S.dropWhile") (ELam ((PVar "x")) (EBinOp "<" (EApp (EVar "note") (EVar "x")) (ELit (LInt 5))))) (EVar "src"))))) (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 0)) (ELit (LInt 0)))) (EApp (EVar "costOfBuilding") (ELam (PWild (PVar "src")) (EApp (EApp (EVar "S.zip") (EVar "src")) (EVar "src"))))) (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 0)) (ELit (LInt 0)))) (EApp (EVar "costOfBuilding") (ELam (PWild (PVar "src")) (EApp (EVar "S.indexed") (EVar "src"))))) (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 0)) (ELit (LInt 0)))) (EApp (EVar "costOfBuilding") (ELam ((PVar "note") (PVar "src")) (EApp (EApp (EApp (EVar "S.scanLeft") (ELam ((PVar "acc") (PVar "x")) (EApp (EVar "note") (EBinOp "+" (EVar "acc") (EVar "x"))))) (ELit (LInt 0))) (EVar "src"))))) (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 0)) (ELit (LInt 0)))) (EApp (EVar "costOfBuilding") (ELam (PWild (PVar "src")) (EApp (EApp (EVar "S.chunks") (ELit (LInt 2))) (EVar "src"))))) (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 0)) (ELit (LInt 0)))) (EApp (EVar "costOfBuilding") (ELam ((PVar "note") (PVar "src")) (EApp (EApp (EVar "S.flatMap") (ELam ((PVar "x")) (EApp (EVar "S.fromList") (EListLit (EApp (EVar "note") (EVar "x")))))) (EVar "src"))))))))
(DTypeSig false "pullsForOneNext" (TyFun (TyFun (TyApp (TyCon "S.Seq") (TyCon "Int")) (TyApp (TyCon "S.Seq") (TyVar "b"))) (TyCon "Int")))
(DFunDef false "pullsForOneNext" ((PVar "transform")) (EBlock (DoLet false false (PVar "pulled") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoExpr (EMatch (EApp (EVar "S.next") (EApp (EVar "transform") (EApp (EApp (EVar "countingFrom") (ELit (LInt 1))) (EVar "pulled")))) (arm PWild () (EUnOp "!" (EVar "pulled")))))))
(DTest false "one next pulls only what that step needs" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 4))) (EApp (EVar "pullsForOneNext") (EApp (EVar "S.drop") (ELit (LInt 3))))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 2))) (EApp (EVar "pullsForOneNext") (EApp (EVar "S.chunks") (ELit (LInt 2))))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EApp (EVar "pullsForOneNext") (EApp (EVar "S.flatMap") (ELam ((PVar "x")) (EApp (EVar "S.fromList") (EListLit (EVar "x") (EVar "x"))))))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EApp (EVar "pullsForOneNext") (EApp (EVar "S.takeWhile") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 9))))))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EApp (EVar "pullsForOneNext") (ELam ((PVar "src")) (EApp (EApp (EVar "S.zip") (EVar "src")) (EApp (EVar "S.repeat") (ELit (LChar "a"))))))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "pullsForOneNext") (EApp (EApp (EVar "S.scanLeft") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))) (ELit (LInt 0))))))))
(DTest false "each transformer gives the same list when traversed twice" (EBlock (DoLet false false (PVar "twice") (ELam ((PVar "xs")) (ETuple (EApp (EVar "S.toList") (EVar "xs")) (EApp (EVar "S.toList") (EVar "xs"))))) (DoLet false false (PVar "agree") (ELam ((PVar "pair")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "fst") (EVar "pair"))) (EApp (EVar "snd") (EVar "pair"))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EVar "agree") (EApp (EVar "twice") (EApp (EApp (EVar "S.drop") (ELit (LInt 2))) (EVar "fiveElements")))) (EApp (EVar "agree") (EApp (EVar "twice") (EApp (EApp (EVar "S.takeWhile") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 4))))) (EVar "fiveElements")))) (EApp (EVar "agree") (EApp (EVar "twice") (EApp (EApp (EVar "S.dropWhile") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 4))))) (EVar "fiveElements")))) (EApp (EVar "agree") (EApp (EVar "twice") (EApp (EApp (EVar "S.zip") (EVar "fiveElements")) (EVar "fiveElements")))) (EApp (EVar "agree") (EApp (EVar "twice") (EApp (EVar "S.indexed") (EVar "fiveElements")))) (EApp (EVar "agree") (EApp (EVar "twice") (EApp (EApp (EApp (EVar "S.scanLeft") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))) (ELit (LInt 0))) (EVar "fiveElements")))) (EApp (EVar "agree") (EApp (EVar "twice") (EApp (EApp (EVar "S.chunks") (ELit (LInt 2))) (EVar "fiveElements")))) (EApp (EVar "agree") (EApp (EVar "twice") (EApp (EApp (EVar "S.flatMap") (ELam ((PVar "x")) (EApp (EVar "S.fromList") (EListLit (EVar "x") (EVar "x"))))) (EVar "fiveElements")))))))))
(DProp false "drop agrees with the list's" ((pp "n" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "S.toList") (EApp (EApp (EVar "S.drop") (EVar "n")) (EApp (EVar "S.fromList") (EVar "xs")))) (EApp (EApp (EVar "L.drop") (EVar "n")) (EVar "xs"))))
(DProp false "takeWhile agrees with the list's" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "S.toList") (EApp (EApp (EVar "S.takeWhile") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 0))))) (EApp (EVar "S.fromList") (EVar "xs")))) (EApp (EApp (EVar "L.takeWhile") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 0))))) (EVar "xs"))))
(DProp false "dropWhile agrees with the list's" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "S.toList") (EApp (EApp (EVar "S.dropWhile") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 0))))) (EApp (EVar "S.fromList") (EVar "xs")))) (EApp (EApp (EVar "L.dropWhile") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 0))))) (EVar "xs"))))
(DProp false "zip agrees with the list's" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "S.toList") (EApp (EApp (EVar "S.zip") (EApp (EVar "S.fromList") (EVar "xs"))) (EApp (EVar "S.fromList") (EVar "ys")))) (EApp (EApp (EVar "L.zip") (EVar "xs")) (EVar "ys"))))
(DProp false "indexed agrees with the list's" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "S.toList") (EApp (EVar "S.indexed") (EApp (EVar "S.fromList") (EVar "xs")))) (EApp (EVar "L.indexed") (EVar "xs"))))
(DProp false "scanLeft agrees with the list's" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "S.toList") (EApp (EApp (EApp (EVar "S.scanLeft") (ELam ((PVar "acc") (PVar "x")) (EBinOp "-" (EBinOp "*" (EVar "acc") (ELit (LInt 3))) (EVar "x")))) (ELit (LInt 7))) (EApp (EVar "S.fromList") (EVar "xs")))) (EApp (EApp (EApp (EVar "L.scanLeft") (ELam ((PVar "acc") (PVar "x")) (EBinOp "-" (EBinOp "*" (EVar "acc") (ELit (LInt 3))) (EVar "x")))) (ELit (LInt 7))) (EVar "xs"))))
(DProp false "chunks agrees with the list's" ((pp "n" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "S.toList") (EApp (EApp (EVar "S.chunks") (EVar "n")) (EApp (EVar "S.fromList") (EVar "xs")))) (EApp (EApp (EVar "L.chunks") (EVar "n")) (EVar "xs"))))
(DProp false "flatMap agrees with concatenating the mapped lists" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "S.toList") (EApp (EApp (EVar "S.flatMap") (ELam ((PVar "x")) (EApp (EVar "S.fromList") (EListLit (EVar "x") (EBinOp "+" (EVar "x") (ELit (LInt 1))))))) (EApp (EVar "S.fromList") (EVar "xs")))) (EApp (EApp (EVar "foldMap") (ELam ((PVar "x")) (EListLit (EVar "x") (EBinOp "+" (EVar "x") (ELit (LInt 1)))))) (EVar "xs"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("seq") "S"))
(DUse false (UseAlias ("array") "A"))
(DUse false (UseAlias ("list") "L"))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("test") ((mem "Expectation" false) (mem "expectAll" false) (mem "expectEqual" false) (mem "expectFalse" false) (mem "expectNone" false) (mem "expectTrue" false) (mem "fail" false))))
(DTest false "fromList preserves empty and finite inputs" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EVar "S.toList") (EApp (EVar "S.fromList") (EListLit)))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 3)) (ELit (LInt 1)) (ELit (LInt 3)) (ELit (LInt 2)))) (EApp (EVar "S.toList") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 3)) (ELit (LInt 1)) (ELit (LInt 3)) (ELit (LInt 2)))))))))
(DTest false "next returns one value and a usable remaining sequence" (EBlock (DoLet false false (PVar "calls") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "source") (EApp (EApp (EVar "S.unfold") (ELam ((PVar "n")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1))))) (DoExpr (EIf (EBinOp "<" (EVar "n") (ELit (LInt 2))) (EApp (EVar "Some") (ETuple (EVar "n") (EBinOp "+" (EVar "n") (ELit (LInt 1))))) (EVar "None")))))) (ELit (LInt 0)))) (DoExpr (EMatch (EApp (EVar "S.next") (EVar "source")) (arm (PCon "None") () (EApp (EVar "fail") (ELit (LString "first value missing")))) (arm (PCon "Some" (PTuple (PVar "first") (PVar "rest"))) () (EBlock (DoLet false false (PVar "firstCalls") (EUnOp "!" (EVar "calls"))) (DoLet false false (PVar "tail") (EApp (EVar "S.toList") (EVar "rest"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EVar "first")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EVar "firstCalls")) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)))) (EVar "tail")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 3))) (EUnOp "!" (EVar "calls"))))))))))))
(DTest false "take handles nonpositive and oversized counts" (EBlock (DoLet false false (PVar "source") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.take") (EUnOp "-" (ELit (LInt 1)))) (EVar "source")))) (EApp (EApp (EVar "expectEqual") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.take") (ELit (LInt 0))) (EVar "source")))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.take") (ELit (LInt 5))) (EVar "source")))))))))
(DTest false "take leaves its source untouched until consumed and stops at its limit" (EBlock (DoLet false false (PVar "calls") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "source") (EApp (EApp (EVar "countingFrom") (ELit (LInt 0))) (EVar "calls"))) (DoLet false false (PVar "limited") (EApp (EApp (EVar "S.take") (ELit (LInt 3))) (EVar "source"))) (DoLet false false (PVar "before") (EUnOp "!" (EVar "calls"))) (DoLet false false (PVar "result") (EApp (EVar "S.toList") (EVar "limited"))) (DoLet false false (PVar "after") (EUnOp "!" (EVar "calls"))) (DoLet false false (PVar "empty") (EApp (EVar "S.toList") (EApp (EApp (EVar "S.take") (ELit (LInt 0))) (EVar "source")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EVar "before")) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)))) (EVar "result")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 3))) (EVar "after")) (EApp (EApp (EVar "expectEqual") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (EMethodRef "empty")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 3))) (EUnOp "!" (EVar "calls"))))))))
(DTest false "finding a match stops before the following element" (EBlock (DoLet false false (PVar "visited") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "source") (EApp (EApp (EVar "S.unfold") (ELam ((PVar "n")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "visited")) (EBinOp "::" (EVar "n") (EUnOp "!" (EVar "visited"))))) (DoExpr (EApp (EVar "Some") (ETuple (EVar "n") (EBinOp "+" (EVar "n") (ELit (LInt 1))))))))) (ELit (LInt 0)))) (DoLet false false (PVar "found") (EApp (EApp (EVar "S.find") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LInt 3))))) (EVar "source"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 3)))) (EVar "found")) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 3)) (ELit (LInt 2)) (ELit (LInt 1)) (ELit (LInt 0)))) (EUnOp "!" (EVar "visited"))))))))
(DTest false "a sequence can be traversed again from the same value" (EBlock (DoLet false false (PVar "calls") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "source") (EApp (EApp (EVar "S.unfold") (ELam ((PVar "n")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1))))) (DoExpr (EIf (EBinOp "<" (EVar "n") (ELit (LInt 3))) (EApp (EVar "Some") (ETuple (EVar "n") (EBinOp "+" (EVar "n") (ELit (LInt 1))))) (EVar "None")))))) (ELit (LInt 0)))) (DoLet false false (PVar "first") (EApp (EVar "S.toList") (EVar "source"))) (DoLet false false (PVar "firstCalls") (EUnOp "!" (EVar "calls"))) (DoLet false false (PVar "second") (EApp (EVar "S.toList") (EVar "source"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)))) (EVar "first")) (EApp (EApp (EVar "expectEqual") (EVar "first")) (EVar "second")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 4))) (EVar "firstCalls")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 8))) (EUnOp "!" (EVar "calls"))))))))
(DTest false "map and filter remain lazy and run in element order" (EBlock (DoLet false false (PVar "mapped") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "tested") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "source") (EBinOp "|>" (EBinOp "|>" (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)))) (EApp (EVar "S.map") (ELam ((PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "mapped")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "mapped"))))) (DoExpr (EBinOp "*" (EVar "x") (ELit (LInt 2)))))))) (EApp (EVar "S.filter") (ELam ((PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "tested")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "tested"))))) (DoExpr (EBinOp ">=" (EVar "x") (ELit (LInt 6))))))))) (DoLet false false (PVar "before") (ETuple (EUnOp "!" (EVar "mapped")) (EUnOp "!" (EVar "tested")))) (DoLet false false (PVar "found") (EApp (EApp (EVar "S.find") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 0))))) (EVar "source"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ETuple (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int"))) (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int"))))) (EVar "before")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 6)))) (EVar "found")) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 3)) (ELit (LInt 2)) (ELit (LInt 1)))) (EUnOp "!" (EVar "mapped"))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 6)) (ELit (LInt 4)) (ELit (LInt 2)))) (EUnOp "!" (EVar "tested"))))))))
(DTest false "find returns None when no element matches" (EApp (EVar "expectNone") (EApp (EApp (EVar "S.find") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 9))))) (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))))))
(DTest false "filter can skip a long rejected prefix" (EBlock (DoLet false false (PVar "source") (EApp (EApp (EVar "S.iterate") (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (ELit (LInt 1))))) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 30000)))) (EApp (EApp (EVar "S.find") (ELam (PWild) (EVar "True"))) (EApp (EApp (EVar "S.filter") (ELam ((PVar "$sec$s")) (EBinOp ">=" (EVar "$sec$s") (ELit (LInt 30000))))) (EVar "source")))))))
(DTest false "a long finite sequence folds and materializes in order" (EBlock (DoLet false false (PVar "source") (EApp (EApp (EVar "S.take") (ELit (LInt 30000))) (EApp (EApp (EVar "S.iterate") (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (ELit (LInt 1))))) (ELit (LInt 1))))) (DoLet false false (PVar "values") (EApp (EVar "arrayFromList") (EApp (EVar "S.toList") (EVar "source")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 30000))) (EApp (EVar "arrayLength") (EVar "values"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 1)))) (EApp (EApp (EVar "A.get") (ELit (LInt 0))) (EVar "values"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 30000)))) (EApp (EApp (EVar "A.get") (ELit (LInt 29999))) (EVar "values"))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 450015000))) (EApp (EApp (EApp (EVar "S.fold") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))) (ELit (LInt 0))) (EVar "source"))))))))
(DTest false "fold visits elements in order with the provided seed" (EApp (EApp (EVar "expectEqual") (ELit (LString "seed:1:2:3"))) (EApp (EApp (EApp (EVar "S.fold") (ELam ((PVar "acc") (PVar "n")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "acc"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ""))))) (ELit (LString "seed"))) (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))))))
(DProp false "mapping over a sequence agrees with mapping over a list" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "S.toList") (EApp (EApp (EVar "S.map") (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (ELit (LInt 1))))) (EApp (EVar "S.fromList") (EVar "xs")))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (ELit (LInt 1))))) (EVar "xs"))))
(DProp false "filtering a sequence agrees with filtering a list" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "S.toList") (EApp (EApp (EVar "S.filter") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 0))))) (EApp (EVar "S.fromList") (EVar "xs")))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 0))))) (EVar "xs"))))
(DTypeSig false "bigN" (TyCon "Int"))
(DFunDef false "bigN" () (ELit (LInt 100000)))
(DTypeSig false "expectEnds" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyCon "Expectation")))
(DFunDef false "expectEnds" ((PVar "values")) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "bigN")) (EApp (EVar "arrayLength") (EVar "values"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 0)))) (EApp (EApp (EVar "A.get") (ELit (LInt 0))) (EVar "values"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EBinOp "-" (EVar "bigN") (ELit (LInt 1))))) (EApp (EApp (EVar "A.get") (EBinOp "-" (EVar "bigN") (ELit (LInt 1)))) (EVar "values"))))))
(DTest false "find, append and empty work through the instances" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 16)))) (EApp (EApp (EDictApp "find") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 10))))) (EApp (EApp (EVar "S.iterate") (ELam ((PVar "$sec$s")) (EBinOp "*" (EVar "$sec$s") (ELit (LInt 2))))) (ELit (LInt 1))))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EMethodRef "toList") (EBinOp "++" (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (EApp (EVar "S.fromList") (EListLit (ELit (LInt 3))))))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (EApp (EMethodRef "toList") (EApp (EApp (EMethodRef "append") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1))))) (EApp (EVar "S.fromList") (EListLit (ELit (LInt 2))))))) (EApp (EApp (EVar "expectEqual") (EApp (EMethodRef "toList") (EVar "fiveElements"))) (EApp (EMethodRef "toList") (EBinOp "++" (EAnnot (EMethodRef "empty") (TyApp (TyCon "S.Seq") (TyCon "Int"))) (EVar "fiveElements")))) (EApp (EApp (EVar "expectEqual") (EApp (EMethodRef "toList") (EVar "fiveElements"))) (EApp (EMethodRef "toList") (EBinOp "++" (EVar "fiveElements") (EAnnot (EMethodRef "empty") (TyApp (TyCon "S.Seq") (TyCon "Int")))))) (EApp (EVar "expectFalse") (EApp (EMethodRef "isEmpty") (EApp (EApp (EVar "S.iterate") (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (ELit (LInt 1))))) (ELit (LInt 0))))) (EApp (EVar "expectTrue") (EApp (EMethodRef "isEmpty") (EAnnot (EMethodRef "empty") (TyApp (TyCon "S.Seq") (TyCon "Int"))))) (EApp (EVar "expectFalse") (EApp (EApp (EDictApp "all") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 3))))) (EApp (EApp (EVar "S.iterate") (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (ELit (LInt 1))))) (ELit (LInt 0))))))))
(DTest false "the defaulted consumers agree with the list instance" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 15))) (EApp (EDictApp "sum") (EVar "fiveElements"))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 5))) (EApp (EMethodRef "length") (EVar "fiveElements"))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)))) (EApp (EMethodRef "toList") (EVar "fiveElements"))) (EApp (EVar "expectTrue") (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LInt 4))))) (EVar "fiveElements"))) (EApp (EVar "expectTrue") (EApp (EApp (EDictApp "all") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 0))))) (EVar "fiveElements"))) (EApp (EVar "expectTrue") (EApp (EApp (EDictApp "elem") (ELit (LInt 4))) (EVar "fiveElements"))) (EApp (EVar "expectFalse") (EApp (EApp (EDictApp "elem") (ELit (LInt 9))) (EVar "fiveElements"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 5)))) (EApp (EDictApp "maximum") (EVar "fiveElements"))) (EApp (EApp (EVar "expectEqual") (EUnOp "-" (ELit (LInt 15)))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "-" (EVar "$sec$a") (EVar "$sec$b")))) (ELit (LInt 0))) (EVar "fiveElements"))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)))) (EApp (EApp (EApp (EMethodRef "foldRight") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "::" (EVar "$sec$a") (EVar "$sec$b")))) (EListLit)) (EVar "fiveElements"))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 2)))) (EApp (EApp (EMethodRef "foldMap") (ELam ((PVar "x")) (EListLit (EVar "x") (EVar "x")))) (EApp (EApp (EVar "S.take") (ELit (LInt 2))) (EVar "fiveElements")))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 3))) (EApp (EApp (EApp (EMethodRef "foldUntil") (ELam ((PVar "acc") (PVar "x")) (EIf (EBinOp ">" (EVar "x") (ELit (LInt 2))) (EApp (EVar "Break") (EVar "acc")) (EApp (EVar "Continue") (EBinOp "+" (EVar "acc") (EVar "x")))))) (ELit (LInt 0))) (EVar "fiveElements"))))))
(DTest false "any finds a late element of an unbounded sequence" (EApp (EVar "expectTrue") (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LInt 7))))) (EApp (EApp (EVar "S.range") (ELit (LInt 0))) (ELit (LInt 1000000))))))
(DTest false "sum of a long sequence" (EApp (EApp (EVar "expectEqual") (ELit (LInt 4999950000))) (EApp (EDictApp "sum") (EApp (EApp (EVar "S.range") (ELit (LInt 0))) (EVar "bigN")))))
(DTest false "length of a long sequence" (EApp (EApp (EVar "expectEqual") (EVar "bigN")) (EApp (EMethodRef "length") (EApp (EApp (EVar "S.range") (ELit (LInt 0))) (EVar "bigN")))))
(DTest false "toList of a long sequence" (EApp (EVar "expectEnds") (EApp (EVar "arrayFromList") (EApp (EMethodRef "toList") (EApp (EApp (EVar "S.range") (ELit (LInt 0))) (EVar "bigN"))))))
(DTest false "any, all and elem scan a long sequence" (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectTrue") (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EBinOp "-" (EVar "bigN") (ELit (LInt 1)))))) (EApp (EApp (EVar "S.range") (ELit (LInt 0))) (EVar "bigN")))) (EApp (EVar "expectTrue") (EApp (EApp (EDictApp "all") (ELam ((PVar "$sec$s")) (EBinOp ">=" (EVar "$sec$s") (ELit (LInt 0))))) (EApp (EApp (EVar "S.range") (ELit (LInt 0))) (EVar "bigN")))) (EApp (EVar "expectTrue") (EApp (EApp (EDictApp "elem") (EBinOp "-" (EVar "bigN") (ELit (LInt 1)))) (EApp (EApp (EVar "S.range") (ELit (LInt 0))) (EVar "bigN")))))))
(DTest false "find and maximum scan a long sequence" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EBinOp "-" (EVar "bigN") (ELit (LInt 1))))) (EApp (EApp (EDictApp "find") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EBinOp "-" (EVar "bigN") (ELit (LInt 1)))))) (EApp (EApp (EVar "S.range") (ELit (LInt 0))) (EVar "bigN")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EBinOp "-" (EVar "bigN") (ELit (LInt 1))))) (EApp (EDictApp "maximum") (EApp (EApp (EVar "S.range") (ELit (LInt 0))) (EVar "bigN")))))))
(DTest false "fold and foldUntil to the end visit a long sequence" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 4999950000))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))) (ELit (LInt 0))) (EApp (EApp (EVar "S.range") (ELit (LInt 0))) (EVar "bigN")))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 4999950000))) (EApp (EApp (EApp (EMethodRef "foldUntil") (ELam ((PVar "acc") (PVar "x")) (EApp (EVar "Continue") (EBinOp "+" (EVar "acc") (EVar "x"))))) (ELit (LInt 0))) (EApp (EApp (EVar "S.range") (ELit (LInt 0))) (EVar "bigN")))))))
(DTest false "foldRight over a long sequence" (EApp (EApp (EVar "expectEqual") (ELit (LInt 4999950000))) (EApp (EApp (EApp (EMethodRef "foldRight") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))) (ELit (LInt 0))) (EApp (EApp (EVar "S.range") (ELit (LInt 0))) (EVar "bigN")))))
(DTest false "foldMap over a long sequence into a Map" (EApp (EApp (EVar "expectEqual") (EVar "bigN")) (EApp (EVar "M.size") (EApp (EApp (EMethodRef "foldMap") (ELam ((PVar "x")) (EApp (EApp (EVar "M.singleton") (EVar "x")) (EVar "x")))) (EApp (EApp (EVar "S.range") (ELit (LInt 0))) (EVar "bigN"))))))
(DTest false "foldMap over a long sequence into a list" (EApp (EVar "expectEnds") (EApp (EVar "arrayFromList") (EApp (EApp (EMethodRef "foldMap") (ELam ((PVar "x")) (EListLit (EVar "x")))) (EApp (EApp (EVar "S.range") (ELit (LInt 0))) (EVar "bigN"))))))
(DTest false "isEmpty of a long sequence reads one element" (EApp (EVar "expectFalse") (EApp (EMethodRef "isEmpty") (EApp (EApp (EVar "S.range") (ELit (LInt 0))) (EVar "bigN")))))
(DTypeSig false "countingFrom" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyApp (TyCon "S.Seq") (TyCon "Int")))))
(DFunDef false "countingFrom" ((PVar "start") (PVar "visited")) (EApp (EApp (EVar "S.unfold") (ELam ((PVar "i")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "visited")) (EBinOp "+" (EUnOp "!" (EVar "visited")) (ELit (LInt 1))))) (DoExpr (EApp (EVar "Some") (ETuple (EVar "i") (EBinOp "+" (EVar "i") (ELit (LInt 1))))))))) (EVar "start")))
(DTypeSig false "breakAt" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "ControlFlow") (TyCon "Int"))))))
(DFunDef false "breakAt" ((PVar "stop") (PVar "acc") (PVar "x")) (EIf (EBinOp "==" (EVar "x") (EVar "stop")) (EApp (EVar "Break") (EVar "acc")) (EApp (EVar "Continue") (EBinOp "+" (EVar "acc") (EVar "x")))))
(DTest false "foldUntil breaking on the 16th element visits 16 elements" (EBlock (DoLet false false (PVar "visited") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "total") (EApp (EApp (EApp (EMethodRef "foldUntil") (EApp (EVar "breakAt") (ELit (LInt 16)))) (ELit (LInt 0))) (EApp (EApp (EVar "countingFrom") (ELit (LInt 1))) (EVar "visited")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 120))) (EVar "total")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 16))) (EUnOp "!" (EVar "visited"))))))))
(DTest false "foldUntil breaking on the 17th element visits 17 elements" (EBlock (DoLet false false (PVar "visited") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "total") (EApp (EApp (EApp (EMethodRef "foldUntil") (EApp (EVar "breakAt") (ELit (LInt 17)))) (ELit (LInt 0))) (EApp (EApp (EVar "countingFrom") (ELit (LInt 1))) (EVar "visited")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 136))) (EVar "total")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 17))) (EUnOp "!" (EVar "visited"))))))))
(DTypeSig false "foldTrace" (TyConstrained ((cstr "Foldable" (TyVar "t"))) (TyFun (TyApp (TyVar "t") (TyCon "Int")) (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "foldTrace" ((PVar "xs")) (EBlock (DoLet false false (PVar "seen") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "total") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "seen"))))) (DoExpr (EBinOp "+" (EVar "acc") (EVar "x")))))) (ELit (LInt 0))) (EVar "xs"))) (DoExpr (ETuple (EVar "total") (EUnOp "!" (EVar "seen"))))))
(DTypeSig false "foldUntilTrace" (TyConstrained ((cstr "Foldable" (TyVar "t"))) (TyFun (TyApp (TyVar "t") (TyCon "Int")) (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "foldUntilTrace" ((PVar "xs")) (EBlock (DoLet false false (PVar "seen") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "total") (EApp (EApp (EApp (EMethodRef "foldUntil") (ELam ((PVar "acc") (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "seen"))))) (DoExpr (EIf (EBinOp "==" (EVar "x") (ELit (LInt 3))) (EApp (EVar "Break") (EVar "acc")) (EApp (EVar "Continue") (EBinOp "+" (EVar "acc") (EVar "x")))))))) (ELit (LInt 0))) (EVar "xs"))) (DoExpr (ETuple (EVar "total") (EUnOp "!" (EVar "seen"))))))
(DTypeSig false "foldMapTrace" (TyConstrained ((cstr "Foldable" (TyVar "t"))) (TyFun (TyApp (TyVar "t") (TyCon "Int")) (TyTuple (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "foldMapTrace" ((PVar "xs")) (EBlock (DoLet false false (PVar "seen") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "total") (EApp (EApp (EMethodRef "foldMap") (ELam ((PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "seen"))))) (DoExpr (EListLit (EVar "x") (EVar "x")))))) (EVar "xs"))) (DoExpr (ETuple (EVar "total") (EUnOp "!" (EVar "seen"))))))
(DTypeSig false "foldRightTrace" (TyConstrained ((cstr "Foldable" (TyVar "t"))) (TyFun (TyApp (TyVar "t") (TyCon "Int")) (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "foldRightTrace" ((PVar "xs")) (EBlock (DoLet false false (PVar "seen") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "total") (EApp (EApp (EApp (EMethodRef "foldRight") (ELam ((PVar "x") (PVar "acc")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "seen"))))) (DoExpr (EBinOp "+" (EBinOp "*" (EVar "acc") (ELit (LInt 2))) (EVar "x")))))) (ELit (LInt 0))) (EVar "xs"))) (DoExpr (ETuple (EVar "total") (EUnOp "!" (EVar "seen"))))))
(DTest false "fold, foldUntil, foldMap and foldRight call back in the order the list instance does" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EDictApp "foldTrace") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5))))) (EApp (EDictApp "foldTrace") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)))))) (EApp (EApp (EVar "expectEqual") (EApp (EDictApp "foldUntilTrace") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5))))) (EApp (EDictApp "foldUntilTrace") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)))))) (EApp (EApp (EVar "expectEqual") (EApp (EDictApp "foldMapTrace") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5))))) (EApp (EDictApp "foldMapTrace") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)))))) (EApp (EApp (EVar "expectEqual") (EApp (EDictApp "foldRightTrace") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5))))) (EApp (EDictApp "foldRightTrace") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)))))))))
(DTest false "find through the instance visits exactly what seq.find visits" (EBlock (DoLet false false (PVar "viaInstance") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "viaModule") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "counting") (ELam ((PVar "visited")) (EApp (EApp (EVar "S.unfold") (ELam ((PVar "n")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "visited")) (EBinOp "::" (EVar "n") (EUnOp "!" (EVar "visited"))))) (DoExpr (EApp (EVar "Some") (ETuple (EVar "n") (EBinOp "+" (EVar "n") (ELit (LInt 1))))))))) (ELit (LInt 0))))) (DoLet false false (PVar "found") (EApp (EApp (EDictApp "find") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LInt 3))))) (EApp (EVar "counting") (EVar "viaInstance")))) (DoLet false false (PVar "foundDirect") (EApp (EApp (EVar "S.find") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LInt 3))))) (EApp (EVar "counting") (EVar "viaModule")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 3)))) (EVar "found")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 3)))) (EVar "foundDirect")) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 3)) (ELit (LInt 2)) (ELit (LInt 1)) (ELit (LInt 0)))) (EUnOp "!" (EVar "viaInstance"))) (EApp (EApp (EVar "expectEqual") (EUnOp "!" (EVar "viaModule"))) (EUnOp "!" (EVar "viaInstance"))))))))
(DTest false "appending steps neither sequence until the result is stepped" (EBlock (DoLet false false (PVar "leftCalls") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "rightCalls") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "left") (EApp (EApp (EVar "countingFrom") (ELit (LInt 0))) (EVar "leftCalls"))) (DoLet false false (PVar "right") (EApp (EApp (EVar "countingFrom") (ELit (LInt 100))) (EVar "rightCalls"))) (DoLet false false (PVar "both") (EBinOp "++" (EVar "left") (EVar "right"))) (DoLet false false (PVar "beforeLeft") (EUnOp "!" (EVar "leftCalls"))) (DoLet false false (PVar "beforeRight") (EUnOp "!" (EVar "rightCalls"))) (DoLet false false (PVar "first") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EVar "S.next") (EVar "both")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EVar "beforeLeft")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EVar "beforeRight")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 0)))) (EVar "first")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EUnOp "!" (EVar "leftCalls"))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EUnOp "!" (EVar "rightCalls"))))))))
(DProp false "the instance's fold agrees with seq.fold" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EApp (EApp (EVar "S.fold") (ELam ((PVar "acc") (PVar "x")) (EBinOp "-" (EBinOp "*" (EVar "acc") (ELit (LInt 3))) (EVar "x")))) (ELit (LInt 7))) (EApp (EVar "S.fromList") (EVar "xs"))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "x")) (EBinOp "-" (EBinOp "*" (EVar "acc") (ELit (LInt 3))) (EVar "x")))) (ELit (LInt 7))) (EApp (EVar "S.fromList") (EVar "xs")))))
(DProp false "the instance's find agrees with seq.find" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EApp (EVar "S.find") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 2))))) (EApp (EVar "S.fromList") (EVar "xs"))) (EApp (EApp (EDictApp "find") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 2))))) (EApp (EVar "S.fromList") (EVar "xs")))))
(DProp false "the instance's toList agrees with seq.toList" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "S.toList") (EApp (EVar "S.fromList") (EVar "xs"))) (EApp (EMethodRef "toList") (EApp (EVar "S.fromList") (EVar "xs")))))
(DProp false "the instance's fold agrees with the list's" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "x")) (EBinOp "-" (EBinOp "*" (EVar "acc") (ELit (LInt 3))) (EVar "x")))) (ELit (LInt 7))) (EApp (EVar "S.fromList") (EVar "xs"))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "x")) (EBinOp "-" (EBinOp "*" (EVar "acc") (ELit (LInt 3))) (EVar "x")))) (ELit (LInt 7))) (EVar "xs"))))
(DProp false "the instance's foldRight agrees with the list's" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EApp (EApp (EMethodRef "foldRight") (ELam ((PVar "x") (PVar "acc")) (EBinOp "-" (EBinOp "*" (EVar "acc") (ELit (LInt 3))) (EVar "x")))) (ELit (LInt 7))) (EApp (EVar "S.fromList") (EVar "xs"))) (EApp (EApp (EApp (EMethodRef "foldRight") (ELam ((PVar "x") (PVar "acc")) (EBinOp "-" (EBinOp "*" (EVar "acc") (ELit (LInt 3))) (EVar "x")))) (ELit (LInt 7))) (EVar "xs"))))
(DProp false "the instance's foldMap agrees with the list's" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EApp (EMethodRef "foldMap") (ELam ((PVar "x")) (EListLit (EVar "x") (EBinOp "+" (EVar "x") (ELit (LInt 1)))))) (EApp (EVar "S.fromList") (EVar "xs"))) (EApp (EApp (EMethodRef "foldMap") (ELam ((PVar "x")) (EListLit (EVar "x") (EBinOp "+" (EVar "x") (ELit (LInt 1)))))) (EVar "xs"))))
(DTest false "range, iterate, repeat and cycle produce the approved prefixes" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.range") (ELit (LInt 2))) (ELit (LInt 5))))) (EApp (EApp (EVar "expectEqual") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.range") (ELit (LInt 5))) (ELit (LInt 2))))) (EApp (EApp (EVar "expectEqual") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.range") (ELit (LInt 3))) (ELit (LInt 3))))) (EApp (EApp (EVar "expectEqual") (EListLit (EUnOp "-" (ELit (LInt 2))) (EUnOp "-" (ELit (LInt 1))) (ELit (LInt 0)))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.range") (EUnOp "-" (ELit (LInt 2)))) (ELit (LInt 1))))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 4)) (ELit (LInt 8)))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.take") (ELit (LInt 4))) (EApp (EApp (EVar "S.iterate") (ELam ((PVar "$sec$s")) (EBinOp "*" (EVar "$sec$s") (ELit (LInt 2))))) (ELit (LInt 1)))))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LChar "x")) (ELit (LChar "x")) (ELit (LChar "x")))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.take") (ELit (LInt 3))) (EApp (EVar "S.repeat") (ELit (LChar "x")))))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 1)))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.take") (ELit (LInt 5))) (EApp (EVar "S.cycle") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))))))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 7)) (ELit (LInt 7)) (ELit (LInt 7)))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.take") (ELit (LInt 3))) (EApp (EVar "S.cycle") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 7)))))))) (EApp (EApp (EVar "expectEqual") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EVar "S.toList") (EApp (EVar "S.cycle") (EAnnot (EMethodRef "empty") (TyApp (TyCon "S.Seq") (TyCon "Int")))))))))
(DTest false "cycle and iterate give the same prefix when traversed twice" (EBlock (DoLet false false (PVar "cycled") (EApp (EApp (EVar "S.take") (ELit (LInt 5))) (EApp (EVar "S.cycle") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2))))))) (DoLet false false (PVar "iterated") (EApp (EApp (EVar "S.take") (ELit (LInt 4))) (EApp (EApp (EVar "S.iterate") (ELam ((PVar "$sec$s")) (EBinOp "*" (EVar "$sec$s") (ELit (LInt 2))))) (ELit (LInt 1))))) (DoLet false false (PVar "cycleFirst") (EApp (EVar "S.toList") (EVar "cycled"))) (DoLet false false (PVar "cycleSecond") (EApp (EVar "S.toList") (EVar "cycled"))) (DoLet false false (PVar "iterateFirst") (EApp (EVar "S.toList") (EVar "iterated"))) (DoLet false false (PVar "iterateSecond") (EApp (EVar "S.toList") (EVar "iterated"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 1)))) (EVar "cycleFirst")) (EApp (EApp (EVar "expectEqual") (EVar "cycleFirst")) (EVar "cycleSecond")) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 4)) (ELit (LInt 8)))) (EVar "iterateFirst")) (EApp (EApp (EVar "expectEqual") (EVar "iterateFirst")) (EVar "iterateSecond")))))))
(DTest false "cycle steps its source only as far as its elements need" (EBlock (DoLet false false (PVar "calls") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "source") (EApp (EApp (EVar "S.unfold") (ELam ((PVar "i")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1))))) (DoExpr (EIf (EBinOp ">=" (EVar "i") (ELit (LInt 2))) (EVar "None") (EApp (EVar "Some") (ETuple (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))))))) (ELit (LInt 0)))) (DoLet false false (PVar "cycled") (EApp (EVar "S.cycle") (EVar "source"))) (DoLet false false (PVar "before") (EUnOp "!" (EVar "calls"))) (DoLet false false (PVar "prefix") (EApp (EVar "S.toList") (EApp (EApp (EVar "S.take") (ELit (LInt 5))) (EVar "cycled")))) (DoLet false false (PVar "after") (EUnOp "!" (EVar "calls"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EVar "before")) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 1)))) (EVar "prefix")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 7))) (EVar "after")))))))
(DTest false "range sums a hundred thousand elements" (EApp (EApp (EVar "expectEqual") (ELit (LInt 4999950000))) (EApp (EDictApp "sum") (EApp (EApp (EVar "S.range") (ELit (LInt 0))) (EVar "bigN")))))
(DTest false "iterate takes a hundred thousand elements" (EApp (EApp (EVar "expectEqual") (EVar "bigN")) (EApp (EMethodRef "length") (EApp (EApp (EVar "S.take") (EVar "bigN")) (EApp (EApp (EVar "S.iterate") (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (ELit (LInt 1))))) (ELit (LInt 0)))))))
(DTest false "repeat takes a hundred thousand elements" (EApp (EApp (EVar "expectEqual") (EVar "bigN")) (EApp (EMethodRef "length") (EApp (EApp (EVar "S.take") (EVar "bigN")) (EApp (EVar "S.repeat") (ELit (LInt 1)))))))
(DTest false "cycle takes a hundred thousand elements" (EApp (EApp (EVar "expectEqual") (EVar "bigN")) (EApp (EMethodRef "length") (EApp (EApp (EVar "S.take") (EVar "bigN")) (EApp (EVar "S.cycle") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))))))))
(DTypeSig false "fiveElements" (TyApp (TyCon "S.Seq") (TyCon "Int")))
(DFunDef false "fiveElements" () (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)))))
(DTest false "drop skips a prefix and clamps its count" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.drop") (ELit (LInt 2))) (EVar "fiveElements")))) (EApp (EApp (EVar "expectEqual") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.drop") (ELit (LInt 9))) (EVar "fiveElements")))) (EApp (EApp (EVar "expectEqual") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.drop") (ELit (LInt 5))) (EVar "fiveElements")))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.drop") (ELit (LInt 0))) (EVar "fiveElements")))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.drop") (EUnOp "-" (ELit (LInt 1)))) (EVar "fiveElements")))))))
(DTest false "takeWhile stops at the first failure, even on an infinite source" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.takeWhile") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 3))))) (EVar "fiveElements")))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.takeWhile") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 3))))) (EApp (EApp (EVar "S.iterate") (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (ELit (LInt 1))))) (ELit (LInt 0)))))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.takeWhile") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 3))))) (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 5)) (ELit (LInt 1))))))) (EApp (EApp (EVar "expectEqual") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.takeWhile") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 0))))) (EVar "fiveElements")))))))
(DTest false "dropWhile skips the passing prefix only" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.dropWhile") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 3))))) (EVar "fiveElements")))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 5)) (ELit (LInt 1)))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.dropWhile") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 3))))) (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 5)) (ELit (LInt 1))))))) (EApp (EApp (EVar "expectEqual") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.dropWhile") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 9))))) (EVar "fiveElements")))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.dropWhile") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 0))))) (EVar "fiveElements")))))))
(DTest false "zip is as long as the shorter side" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 1)) (ELit (LChar "a"))) (ETuple (ELit (LInt 2)) (ELit (LChar "a"))) (ETuple (ELit (LInt 3)) (ELit (LChar "a"))) (ETuple (ELit (LInt 4)) (ELit (LChar "a"))) (ETuple (ELit (LInt 5)) (ELit (LChar "a"))))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.zip") (EVar "fiveElements")) (EApp (EVar "S.repeat") (ELit (LChar "a")))))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 5))) (EApp (EMethodRef "length") (EApp (EApp (EVar "S.zip") (EVar "fiveElements")) (EApp (EVar "S.repeat") (ELit (LChar "a")))))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 5))) (EApp (EMethodRef "length") (EApp (EApp (EVar "S.zip") (EApp (EVar "S.repeat") (ELit (LChar "a")))) (EVar "fiveElements")))) (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 1)) (ELit (LString "x"))) (ETuple (ELit (LInt 2)) (ELit (LString "y"))))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.zip") (EVar "fiveElements")) (EApp (EVar "S.fromList") (EListLit (ELit (LString "x")) (ELit (LString "y"))))))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EMethodRef "length") (EApp (EApp (EVar "S.zip") (EVar "fiveElements")) (EApp (EVar "S.fromList") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int"))))))))))
(DTest false "indexed counts from zero" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 0)) (ELit (LString "a"))) (ETuple (ELit (LInt 1)) (ELit (LString "b"))))) (EApp (EVar "S.toList") (EApp (EVar "S.indexed") (EApp (EVar "S.fromList") (EListLit (ELit (LString "a")) (ELit (LString "b"))))))) (EApp (EApp (EVar "expectEqual") (EAnnot (EListLit) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EApp (EVar "S.toList") (EApp (EVar "S.indexed") (EApp (EVar "S.fromList") (EListLit))))))))
(DTest false "scanLeft yields the seed and each running value" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 3)) (ELit (LInt 6)))) (EApp (EVar "S.toList") (EApp (EApp (EApp (EVar "S.scanLeft") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))) (ELit (LInt 0))) (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 7)))) (EApp (EVar "S.toList") (EApp (EApp (EApp (EVar "S.scanLeft") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))) (ELit (LInt 7))) (EApp (EVar "S.fromList") (EListLit))))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.take") (ELit (LInt 4))) (EApp (EApp (EApp (EVar "S.scanLeft") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))) (ELit (LInt 0))) (EApp (EVar "S.repeat") (ELit (LInt 1))))))))))
(DTest false "chunks groups in source order and the last group is shorter" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (EListLit (ELit (LInt 1)) (ELit (LInt 2))) (EListLit (ELit (LInt 3)) (ELit (LInt 4))) (EListLit (ELit (LInt 5))))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.chunks") (ELit (LInt 2))) (EVar "fiveElements")))) (EApp (EApp (EVar "expectEqual") (EListLit (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))) (EListLit (ELit (LInt 4)) (ELit (LInt 5))))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.chunks") (ELit (LInt 3))) (EVar "fiveElements")))) (EApp (EApp (EVar "expectEqual") (EListLit (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5))))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.chunks") (ELit (LInt 9))) (EVar "fiveElements")))) (EApp (EApp (EVar "expectEqual") (EListLit (EListLit (ELit (LInt 1))) (EListLit (ELit (LInt 2))) (EListLit (ELit (LInt 3))) (EListLit (ELit (LInt 4))) (EListLit (ELit (LInt 5))))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.chunks") (ELit (LInt 1))) (EVar "fiveElements")))) (EApp (EApp (EVar "expectEqual") (EAnnot (EListLit) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int"))))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.chunks") (ELit (LInt 2))) (EApp (EVar "S.fromList") (EListLit))))) (EApp (EApp (EVar "expectEqual") (EAnnot (EListLit) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int"))))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.chunks") (ELit (LInt 0))) (EVar "fiveElements")))) (EApp (EApp (EVar "expectEqual") (EAnnot (EListLit) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int"))))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.chunks") (EUnOp "-" (ELit (LInt 1)))) (EVar "fiveElements")))))))
(DTest false "flatMap concatenates in order" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 2)))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.flatMap") (ELam ((PVar "x")) (EApp (EVar "S.fromList") (EListLit (EVar "x") (EVar "x"))))) (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2))))))))
(DTest false "flatMap skips empty inner sequences first, last and throughout" (EBlock (DoLet false false (PVar "pair") (ELam ((PVar "x")) (EApp (EVar "S.fromList") (EListLit (EVar "x") (EVar "x"))))) (DoLet false false (PVar "none") (ELam ((PAs "$annot$0$" PWild)) (ELet false PWild (EAnnot (EVar "$annot$0$") (TyCon "Int")) (EAnnot (EApp (EVar "S.fromList") (EListLit)) (TyApp (TyCon "S.Seq") (TyCon "Int")))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 3)) (ELit (LInt 3)))) (EApp (EVar "S.toList") (EBinOp "|>" (EApp (EApp (EVar "S.flatMap") (ELam ((PVar "x")) (EIf (EBinOp "<" (EVar "x") (ELit (LInt 3))) (EApp (EVar "none") (EVar "x")) (EApp (EVar "pair") (EVar "x"))))) (EVar "fiveElements")) (EApp (EVar "S.take") (ELit (LInt 2)))))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 1)))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.flatMap") (ELam ((PVar "x")) (EIf (EBinOp ">" (EVar "x") (ELit (LInt 1))) (EApp (EVar "none") (EVar "x")) (EApp (EVar "pair") (EVar "x"))))) (EVar "fiveElements")))) (EApp (EApp (EVar "expectEqual") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.flatMap") (EVar "none")) (EVar "fiveElements")))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 3)) (ELit (LInt 3)) (ELit (LInt 5)) (ELit (LInt 5)))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.flatMap") (ELam ((PVar "x")) (EIf (EApp (EVar "isEven") (EVar "x")) (EApp (EVar "none") (EVar "x")) (EApp (EVar "pair") (EVar "x"))))) (EVar "fiveElements")))) (EApp (EApp (EVar "expectEqual") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.flatMap") (EVar "pair")) (EApp (EVar "S.fromList") (EListLit))))))))))
(DTypeSig false "expectedGroups" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "expectedGroups" ((PVar "total") (PVar "k")) (ELetGroup ((lgb "go" (clause ((PVar "start")) (EIf (EBinOp ">=" (EVar "start") (EVar "total")) (EListLit) (EBinOp "::" (ERangeList (EVar "start") (EApp (EApp (EMethodRef "min") (EBinOp "-" (EBinOp "+" (EVar "start") (EVar "k")) (ELit (LInt 1)))) (EBinOp "-" (EVar "total") (ELit (LInt 1)))) true) (EApp (EVar "go") (EBinOp "+" (EVar "start") (EVar "k")))))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTest false "drop and chunks agree with the definition around chunk boundaries" (EBlock (DoLet false false (PVar "forK") (ELam ((PVar "k")) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ERangeList (EVar "k") (ELit (LInt 39)) true)) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.drop") (EVar "k")) (EApp (EApp (EVar "S.range") (ELit (LInt 0))) (ELit (LInt 40)))))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "expectedGroups") (ELit (LInt 40))) (EVar "k"))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.chunks") (EVar "k")) (EApp (EApp (EVar "S.range") (ELit (LInt 0))) (ELit (LInt 40)))))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "expectedGroups") (ELit (LInt 200))) (EVar "k"))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.chunks") (EVar "k")) (EApp (EApp (EVar "S.range") (ELit (LInt 0))) (ELit (LInt 200)))))))))) (DoExpr (EApp (EVar "expectAll") (EApp (EApp (EMethodRef "map") (EVar "forK")) (EListLit (ELit (LInt 15)) (ELit (LInt 16)) (ELit (LInt 17)) (ELit (LInt 31)) (ELit (LInt 32)) (ELit (LInt 33)) (ELit (LInt 64)) (ELit (LInt 65))))))))
(DTest false "dropping a hundred thousand skipped elements" (EApp (EApp (EVar "expectEqual") (EListLit (EBinOp "-" (EVar "bigN") (ELit (LInt 2))) (EBinOp "-" (EVar "bigN") (ELit (LInt 1))))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.drop") (EBinOp "-" (EVar "bigN") (ELit (LInt 2)))) (EApp (EApp (EVar "S.range") (ELit (LInt 0))) (EVar "bigN"))))))
(DTest false "dropWhile skips a hundred thousand elements" (EApp (EApp (EVar "expectEqual") (EListLit (EBinOp "-" (EVar "bigN") (ELit (LInt 2))) (EBinOp "-" (EVar "bigN") (ELit (LInt 1))))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.dropWhile") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (EBinOp "-" (EVar "bigN") (ELit (LInt 2)))))) (EApp (EApp (EVar "S.range") (ELit (LInt 0))) (EVar "bigN"))))))
(DTest false "takeWhile passes a hundred thousand elements" (EApp (EApp (EVar "expectEqual") (EVar "bigN")) (EApp (EMethodRef "length") (EApp (EApp (EVar "S.takeWhile") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (EVar "bigN")))) (EApp (EApp (EVar "S.range") (ELit (LInt 0))) (EVar "bigN"))))))
(DTest false "zip pairs a hundred thousand elements" (EApp (EApp (EVar "expectEqual") (EVar "bigN")) (EApp (EMethodRef "length") (EApp (EApp (EVar "S.zip") (EApp (EApp (EVar "S.range") (ELit (LInt 0))) (EVar "bigN"))) (EApp (EApp (EVar "S.range") (ELit (LInt 0))) (EVar "bigN"))))))
(DTest false "indexed numbers a hundred thousand elements" (EApp (EApp (EVar "expectEqual") (EVar "bigN")) (EApp (EMethodRef "length") (EApp (EVar "S.indexed") (EApp (EApp (EVar "S.range") (ELit (LInt 0))) (EVar "bigN"))))))
(DTest false "scanLeft runs over a hundred thousand elements" (EApp (EApp (EVar "expectEqual") (EBinOp "+" (EVar "bigN") (ELit (LInt 1)))) (EApp (EMethodRef "length") (EApp (EApp (EApp (EVar "S.scanLeft") (ELam ((PVar "acc") PWild) (EBinOp "+" (EVar "acc") (ELit (LInt 1))))) (ELit (LInt 0))) (EApp (EApp (EVar "S.range") (ELit (LInt 0))) (EVar "bigN"))))))
(DTest false "chunks collects a hundred thousand groups of one thousand" (EApp (EApp (EVar "expectEqual") (ELit (LInt 100))) (EApp (EMethodRef "length") (EApp (EApp (EVar "S.chunks") (ELit (LInt 1000))) (EApp (EApp (EVar "S.range") (ELit (LInt 0))) (EVar "bigN"))))))
(DTest false "chunks collects one group of a hundred thousand elements" (EMatch (EApp (EVar "S.next") (EApp (EApp (EVar "S.chunks") (EVar "bigN")) (EApp (EApp (EVar "S.range") (ELit (LInt 0))) (EVar "bigN")))) (arm (PCon "None") () (EApp (EVar "fail") (ELit (LString "group missing")))) (arm (PCon "Some" (PTuple (PVar "group") (PVar "rest"))) () (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectEnds") (EApp (EVar "arrayFromList") (EVar "group"))) (EApp (EVar "expectTrue") (EApp (EMethodRef "isEmpty") (EVar "rest"))))))))
(DTest false "flatMap skips ninety-nine thousand empty inner sequences" (EApp (EApp (EVar "expectEqual") (EListLit (EBinOp "-" (EVar "bigN") (ELit (LInt 1))) (EBinOp "-" (EVar "bigN") (ELit (LInt 1))))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.flatMap") (ELam ((PVar "x")) (EIf (EBinOp "<" (EVar "x") (EBinOp "-" (EVar "bigN") (ELit (LInt 1)))) (EApp (EVar "S.fromList") (EListLit)) (EApp (EVar "S.fromList") (EListLit (EVar "x") (EVar "x")))))) (EApp (EApp (EVar "S.range") (ELit (LInt 0))) (EVar "bigN"))))))
(DTest false "flatMap concatenates a hundred thousand pairs" (EApp (EApp (EVar "expectEqual") (EBinOp "*" (ELit (LInt 2)) (EVar "bigN"))) (EApp (EMethodRef "length") (EApp (EApp (EVar "S.flatMap") (ELam ((PVar "x")) (EApp (EVar "S.fromList") (EListLit (EVar "x") (EVar "x"))))) (EApp (EApp (EVar "S.range") (ELit (LInt 0))) (EVar "bigN"))))))
(DTypeSig false "repeatedByThree" (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "Int") (TyApp (TyCon "S.Seq") (TyCon "Int")))))
(DFunDef false "repeatedByThree" ((PVar "calls") (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "S.take") (EBinOp "%" (EVar "x") (ELit (LInt 3)))) (EApp (EVar "S.repeat") (EVar "x"))))))
(DTest false "flatMap runs its function once per element, with empty inner sequences first, last and throughout" (EBlock (DoLet false false (PVar "calls") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "result") (EApp (EVar "S.toList") (EApp (EApp (EVar "S.flatMap") (EApp (EVar "repeatedByThree") (EVar "calls"))) (EApp (EApp (EVar "S.range") (ELit (LInt 0))) (ELit (LInt 10)))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 2)) (ELit (LInt 4)) (ELit (LInt 5)) (ELit (LInt 5)) (ELit (LInt 7)) (ELit (LInt 8)) (ELit (LInt 8)))) (EVar "result")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 10))) (EUnOp "!" (EVar "calls"))))))))
(DTest false "one next of a flatMap runs its function once" (EBlock (DoLet false false (PVar "calls") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoExpr (EMatch (EApp (EVar "S.next") (EApp (EApp (EVar "S.flatMap") (EApp (EVar "repeatedByThree") (EVar "calls"))) (EApp (EApp (EVar "S.range") (ELit (LInt 1))) (ELit (LInt 10))))) (arm (PCon "None") () (EApp (EVar "fail") (ELit (LString "first value missing")))) (arm (PCon "Some" (PTuple (PVar "first") PWild)) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EVar "first")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EUnOp "!" (EVar "calls"))))))))))
(DTest false "a three-deep flatMap runs its innermost function once per element" (EBlock (DoLet false false (PVar "calls") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "digits") (EApp (EApp (EVar "S.range") (ELit (LInt 0))) (ELit (LInt 10)))) (DoLet false false (PVar "nested") (EApp (EApp (EVar "S.flatMap") (ELam ((PVar "a")) (EApp (EApp (EVar "S.flatMap") (ELam ((PVar "b")) (EApp (EApp (EVar "S.flatMap") (ELam ((PVar "c")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1))))) (DoExpr (EApp (EVar "S.fromList") (EListLit (EBinOp "+" (EBinOp "+" (EBinOp "*" (ELit (LInt 100)) (EVar "a")) (EBinOp "*" (ELit (LInt 10)) (EVar "b"))) (EVar "c")))))))) (EVar "digits")))) (EVar "digits")))) (EVar "digits"))) (DoLet false false (PVar "total") (EApp (EMethodRef "length") (EVar "nested"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 1000))) (EVar "total")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1000))) (EUnOp "!" (EVar "calls"))))))))
(DTypeSig false "costOfBuilding" (TyFun (TyFun (TyFun (TyCon "Int") (TyCon "Int")) (TyFun (TyApp (TyCon "S.Seq") (TyCon "Int")) (TyApp (TyCon "S.Seq") (TyVar "b")))) (TyTuple (TyCon "Int") (TyCon "Int"))))
(DFunDef false "costOfBuilding" ((PVar "build")) (EBlock (DoLet false false (PVar "pulled") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "called") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "note") (ELam ((PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "called")) (EBinOp "+" (EUnOp "!" (EVar "called")) (ELit (LInt 1))))) (DoExpr (EVar "x"))))) (DoExpr (EMatch (EApp (EApp (EVar "build") (EVar "note")) (EApp (EApp (EVar "countingFrom") (ELit (LInt 1))) (EVar "pulled"))) (arm PWild () (ETuple (EUnOp "!" (EVar "pulled")) (EUnOp "!" (EVar "called"))))))))
(DTest false "building a transformer pulls nothing and runs no callback" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 0)) (ELit (LInt 0)))) (EApp (EVar "costOfBuilding") (ELam (PWild (PVar "src")) (EApp (EApp (EVar "S.drop") (ELit (LInt 3))) (EVar "src"))))) (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 0)) (ELit (LInt 0)))) (EApp (EVar "costOfBuilding") (ELam ((PVar "note") (PVar "src")) (EApp (EApp (EVar "S.takeWhile") (ELam ((PVar "x")) (EBinOp "<" (EApp (EVar "note") (EVar "x")) (ELit (LInt 5))))) (EVar "src"))))) (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 0)) (ELit (LInt 0)))) (EApp (EVar "costOfBuilding") (ELam ((PVar "note") (PVar "src")) (EApp (EApp (EVar "S.dropWhile") (ELam ((PVar "x")) (EBinOp "<" (EApp (EVar "note") (EVar "x")) (ELit (LInt 5))))) (EVar "src"))))) (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 0)) (ELit (LInt 0)))) (EApp (EVar "costOfBuilding") (ELam (PWild (PVar "src")) (EApp (EApp (EVar "S.zip") (EVar "src")) (EVar "src"))))) (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 0)) (ELit (LInt 0)))) (EApp (EVar "costOfBuilding") (ELam (PWild (PVar "src")) (EApp (EVar "S.indexed") (EVar "src"))))) (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 0)) (ELit (LInt 0)))) (EApp (EVar "costOfBuilding") (ELam ((PVar "note") (PVar "src")) (EApp (EApp (EApp (EVar "S.scanLeft") (ELam ((PVar "acc") (PVar "x")) (EApp (EVar "note") (EBinOp "+" (EVar "acc") (EVar "x"))))) (ELit (LInt 0))) (EVar "src"))))) (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 0)) (ELit (LInt 0)))) (EApp (EVar "costOfBuilding") (ELam (PWild (PVar "src")) (EApp (EApp (EVar "S.chunks") (ELit (LInt 2))) (EVar "src"))))) (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 0)) (ELit (LInt 0)))) (EApp (EVar "costOfBuilding") (ELam ((PVar "note") (PVar "src")) (EApp (EApp (EVar "S.flatMap") (ELam ((PVar "x")) (EApp (EVar "S.fromList") (EListLit (EApp (EVar "note") (EVar "x")))))) (EVar "src"))))))))
(DTypeSig false "pullsForOneNext" (TyFun (TyFun (TyApp (TyCon "S.Seq") (TyCon "Int")) (TyApp (TyCon "S.Seq") (TyVar "b"))) (TyCon "Int")))
(DFunDef false "pullsForOneNext" ((PVar "transform")) (EBlock (DoLet false false (PVar "pulled") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoExpr (EMatch (EApp (EVar "S.next") (EApp (EVar "transform") (EApp (EApp (EVar "countingFrom") (ELit (LInt 1))) (EVar "pulled")))) (arm PWild () (EUnOp "!" (EVar "pulled")))))))
(DTest false "one next pulls only what that step needs" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 4))) (EApp (EVar "pullsForOneNext") (EApp (EVar "S.drop") (ELit (LInt 3))))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 2))) (EApp (EVar "pullsForOneNext") (EApp (EVar "S.chunks") (ELit (LInt 2))))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EApp (EVar "pullsForOneNext") (EApp (EVar "S.flatMap") (ELam ((PVar "x")) (EApp (EVar "S.fromList") (EListLit (EVar "x") (EVar "x"))))))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EApp (EVar "pullsForOneNext") (EApp (EVar "S.takeWhile") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 9))))))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EApp (EVar "pullsForOneNext") (ELam ((PVar "src")) (EApp (EApp (EVar "S.zip") (EVar "src")) (EApp (EVar "S.repeat") (ELit (LChar "a"))))))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "pullsForOneNext") (EApp (EApp (EVar "S.scanLeft") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))) (ELit (LInt 0))))))))
(DTest false "each transformer gives the same list when traversed twice" (EBlock (DoLet false false (PVar "twice") (ELam ((PVar "xs")) (ETuple (EApp (EVar "S.toList") (EVar "xs")) (EApp (EVar "S.toList") (EVar "xs"))))) (DoLet false false (PVar "agree") (ELam ((PVar "pair")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "fst") (EVar "pair"))) (EApp (EVar "snd") (EVar "pair"))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EVar "agree") (EApp (EVar "twice") (EApp (EApp (EVar "S.drop") (ELit (LInt 2))) (EVar "fiveElements")))) (EApp (EVar "agree") (EApp (EVar "twice") (EApp (EApp (EVar "S.takeWhile") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 4))))) (EVar "fiveElements")))) (EApp (EVar "agree") (EApp (EVar "twice") (EApp (EApp (EVar "S.dropWhile") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 4))))) (EVar "fiveElements")))) (EApp (EVar "agree") (EApp (EVar "twice") (EApp (EApp (EVar "S.zip") (EVar "fiveElements")) (EVar "fiveElements")))) (EApp (EVar "agree") (EApp (EVar "twice") (EApp (EVar "S.indexed") (EVar "fiveElements")))) (EApp (EVar "agree") (EApp (EVar "twice") (EApp (EApp (EApp (EVar "S.scanLeft") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))) (ELit (LInt 0))) (EVar "fiveElements")))) (EApp (EVar "agree") (EApp (EVar "twice") (EApp (EApp (EVar "S.chunks") (ELit (LInt 2))) (EVar "fiveElements")))) (EApp (EVar "agree") (EApp (EVar "twice") (EApp (EApp (EVar "S.flatMap") (ELam ((PVar "x")) (EApp (EVar "S.fromList") (EListLit (EVar "x") (EVar "x"))))) (EVar "fiveElements")))))))))
(DProp false "drop agrees with the list's" ((pp "n" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "S.toList") (EApp (EApp (EVar "S.drop") (EVar "n")) (EApp (EVar "S.fromList") (EVar "xs")))) (EApp (EApp (EVar "L.drop") (EVar "n")) (EVar "xs"))))
(DProp false "takeWhile agrees with the list's" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "S.toList") (EApp (EApp (EVar "S.takeWhile") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 0))))) (EApp (EVar "S.fromList") (EVar "xs")))) (EApp (EApp (EVar "L.takeWhile") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 0))))) (EVar "xs"))))
(DProp false "dropWhile agrees with the list's" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "S.toList") (EApp (EApp (EVar "S.dropWhile") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 0))))) (EApp (EVar "S.fromList") (EVar "xs")))) (EApp (EApp (EVar "L.dropWhile") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 0))))) (EVar "xs"))))
(DProp false "zip agrees with the list's" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "S.toList") (EApp (EApp (EVar "S.zip") (EApp (EVar "S.fromList") (EVar "xs"))) (EApp (EVar "S.fromList") (EVar "ys")))) (EApp (EApp (EVar "L.zip") (EVar "xs")) (EVar "ys"))))
(DProp false "indexed agrees with the list's" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "S.toList") (EApp (EVar "S.indexed") (EApp (EVar "S.fromList") (EVar "xs")))) (EApp (EVar "L.indexed") (EVar "xs"))))
(DProp false "scanLeft agrees with the list's" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "S.toList") (EApp (EApp (EApp (EVar "S.scanLeft") (ELam ((PVar "acc") (PVar "x")) (EBinOp "-" (EBinOp "*" (EVar "acc") (ELit (LInt 3))) (EVar "x")))) (ELit (LInt 7))) (EApp (EVar "S.fromList") (EVar "xs")))) (EApp (EApp (EApp (EVar "L.scanLeft") (ELam ((PVar "acc") (PVar "x")) (EBinOp "-" (EBinOp "*" (EVar "acc") (ELit (LInt 3))) (EVar "x")))) (ELit (LInt 7))) (EVar "xs"))))
(DProp false "chunks agrees with the list's" ((pp "n" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "S.toList") (EApp (EApp (EVar "S.chunks") (EVar "n")) (EApp (EVar "S.fromList") (EVar "xs")))) (EApp (EApp (EVar "L.chunks") (EVar "n")) (EVar "xs"))))
(DProp false "flatMap agrees with concatenating the mapped lists" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "S.toList") (EApp (EApp (EVar "S.flatMap") (ELam ((PVar "x")) (EApp (EVar "S.fromList") (EListLit (EVar "x") (EBinOp "+" (EVar "x") (ELit (LInt 1))))))) (EApp (EVar "S.fromList") (EVar "xs")))) (EApp (EApp (EMethodRef "foldMap") (ELam ((PVar "x")) (EListLit (EVar "x") (EBinOp "+" (EVar "x") (ELit (LInt 1)))))) (EVar "xs"))))
