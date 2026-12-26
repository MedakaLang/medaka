# META
source_lines=876
stages=DESUGAR,MARK
# SOURCE
-- Tests for `countOn`, `groupOn`, the `Hashable`, `Foldable`, `Eq` and `Ord` instances and
-- the visit order of the walkers in `stdlib/map.mdk`.

import list.{reverse, take}
import map.{countOn, entries, groupOn}
import test.{
  Expectation, expectAll, expectEqual, expectGreaterThan, expectNotEqual,
  expectTrue
}
import map as M
import hash_map as HM
import seq as Q
import set as S

-- A map with a key type that has no `Ord`: only `M.empty` can make one.
data Opaque = Opaque Int

emptyOf : List k -> M.Map k Int
emptyOf _ = M.empty

test "empty has no entries and needs no Ord" =
  expectEqual
    (0, True)
    (M.size (emptyOf [Opaque 1]), M.isEmpty (emptyOf [Opaque 1]))

test "empty is the prelude's empty at an ordered key" =
  expectEqual (M.empty : M.Map Int String) (empty : M.Map Int String)

test "empty is the identity of union on either side" =
  let m : M.Map Int String = M.fromList [(1, "a"), (2, "b")]
  expectEqual (m, m) (M.union M.empty m, M.union m M.empty)

test "inserting into empty gives a well-formed singleton" =
  let m = M.insert 3 "c" M.empty
  expectEqual (True, [(3, "c")]) (M.wellFormed m, entries m)

test "countOn of an empty list is empty" =
  expectEqual [] (entries (countOn (x => x) ([] : List Int)))

test "countOn counts each key" =
  expectEqual [(0, 2), (1, 3)] (entries (countOn (x => x % 2) [1, 2, 3, 4, 5]))

test "groupOn of an empty list is empty" =
  expectEqual [] (entries (groupOn (x => x) ([] : List Int)))

test "groupOn keeps input order inside a group" =
  expectEqual
    [(0, [4, 2, 6]), (1, [5, 1, 3])]
    (entries (groupOn (x => x % 2) [5, 4, 1, 2, 3, 6]))

test "groupOn on a long list stays linear and ordered" =
  let xs = [1..=20000]
  expectEqual
    [(0, 10000), (1, 10000)]
    (entries (map length (groupOn (x => x % 2) xs)))

-- Keys that compare by `rank` alone, told apart by `tag`.
data Ranked = Ranked { rank : Int, tag : Int } deriving (Debug)

impl Eq Ranked where
  eq a b = a.rank == b.rank

impl Ord Ranked where
  compare a b = compare a.rank b.rank

test "countOn and groupOn keep the first of equal keys" =
  let input = [(2, 0), (1, 1), (2, 2), (1, 3)]
  let ranked (r, t) = Ranked { rank = r, tag = t }
  expectAll [
    expectEqual [1, 0] (map (r => r.tag) (M.keys (countOn ranked input))),
    expectEqual [1, 0] (map (r => r.tag) (M.keys (groupOn ranked input))),
  ]

test "a map countOn returned is not changed by a later count or insert" =
  let first = countOn (x => x) [1, 1, 2]
  let changed = M.insertWith (+) 1 5 first
  let again = countOn (x => x) [1, 1, 1, 2]
  expectEqual
    ([(1, 2), (2, 1)], [(1, 7), (2, 1)], [(1, 3), (2, 1)])
    (entries first, entries changed, entries again)

prop "countOn and groupOn are folds of insertWith" (xs : List Int) =
  let key x = x % 7
  let counted = fold (m x => M.insertWith (+) (key x) 1 m) M.empty xs
  let grouped =
    fold (m x => M.insertWith (new old => old ++ new) (key x) [x] m) M.empty xs
  countOn key xs == counted
    && groupOn key xs == grouped
    && M.wellFormed (countOn key xs)

test "Hashable Map: equal maps built in different orders hash equal" =
  expectEqual
    (hash (M.fromList [(1, 10), (2, 20), (3, 30)]))
    (hash (M.fromList [(3, 30), (1, 10), (2, 20)]))

test "Hashable Map: different values hash differently" =
  expectNotEqual (hash (M.fromList [(1, 10)])) (hash (M.fromList [(1, 11)]))

test "Hashable Map: a Map is a usable HashMap key" =
  let k = M.fromList [(1, "a"), (2, "b")]
  let t = HM.fromList [(k, 7)]
  expectEqual (Some 7) (HM.get (M.fromList [(2, "b"), (1, "a")]) t)

-- # foldUntil

prop "foldUntil on a Map calls f on what foldUntil on its toList calls f on" (xs : List Int) (limit : Int) =
  let m = M.fromList (map (x => (x, x * 2)) xs)
  let seenReal : Ref (List Int) = Ref []
  let seenModel : Ref (List Int) = Ref []
  let stepWith =
    seen acc x =>
      seen := x :: !seen
      if acc + x > limit then Break (acc * 1000 + x) else Continue (acc + x)
  let real = foldUntil (stepWith seenReal) 0 m
  let model = foldUntil (stepWith seenModel) 0 (toList m)
  real == model && !seenReal == !seenModel

test "foldUntil on a Map that breaks at the first element visits exactly one" =
  let m : M.Map Int Int = M.fromList [(3, 30), (1, 10), (2, 20)]
  let seen : Ref (List Int) = Ref []
  let breakFirst =
    _ x =>
      seen := x :: !seen
      Break x
  let result = foldUntil breakFirst 0 m
  expectEqual (10, [10]) (result, !seen)

test "foldUntil on an empty Map is the seed" =
  expectEqual
    7
    (foldUntil (_ x => Break x) 7 (M.fromList ([] : List (Int, Int))))

-- # Walk order

-- Each walker calls its function once per entry, in ascending key order, for
-- any shape of the map. A walker row hands the callback a Ref to record the
-- keys it sees; the result is bound first, so the walk has run by the time the
-- Ref is read.

ascending : Int -> M.Map Int Int
ascending n = M.fromList (map (k => (k, k)) [1..=n])

-- The same keys inserted one at a time. For thirteen keys this tree's
-- pre-order differs from `ascending 13`'s, which `fromList` builds balanced.
insertedOneByOne : Int -> M.Map Int Int
insertedOneByOne n =
  fold (m k => M.insert k k m) (M.fromList ([] : List (Int, Int))) [1..=n]

type Walker = Ref (List Int) -> M.Map Int Int -> M.Map Int Int

-- The result of the walk and the keys it visited, in visit order.
visiting : Walker -> M.Map Int Int -> (M.Map Int Int, List Int)
visiting walker m =
  let seen : Ref (List Int) = Ref []
  let out = walker seen m
  (out, reverse !seen)

record : Ref (List Int) -> Int -> a -> a
record seen k x =
  seen := k :: !seen
  x

-- The walker run over `ascending 5`: the entries it returns, and that it
-- visited each key once, ascending.
onceEach : Walker -> List (Int, Int) -> Expectation
onceEach walker expected =
  let (out, visited) = visiting walker (ascending 5)
  expectAll [
    expectEqual expected (M.entries out),
    expectEqual [1..=5] visited,
  ]

-- The walker run over two thirteen-entry maps of different tree shape: each
-- visits the keys ascending, and both return the same entries.
twoShapes : Walker -> List (Int, Int) -> Expectation
twoShapes walker expected =
  let (outA, visitedA) = visiting walker (ascending 13)
  let (outB, visitedB) = visiting walker (insertedOneByOne 13)
  expectAll [
    expectEqual expected (M.entries outA),
    expectEqual (M.entries outA) (M.entries outB),
    expectEqual ([1..=13], [1..=13]) (visitedA, visitedB),
  ]

mapWithKeyWalker : Walker
mapWithKeyWalker seen m = M.mapWithKey (k v => record seen k (k * 10 + v)) m

filterWithKeyWalker : Walker
filterWithKeyWalker seen m =
  M.filterWithKey (k _ => record seen k (k % 2 == 1)) m

mapWalker : Walker
mapWalker seen m = map (v => record seen v (v * 10)) m

filterMapWalker : Walker
filterMapWalker seen m =
  filterMap (v => record seen v (if isEven v then Some (v * 10) else None)) m

filterWalker : Walker
filterWalker seen m = filter (v => record seen v (v > 2)) m

test "the two builders hold the same entries" =
  expectEqual (M.entries (ascending 13)) (M.entries (insertedOneByOne 13))

-- `fromList` sorts an unsorted list in runs of eight pairs and merges the runs,
-- so the lengths below cross one run, an odd run left over by a merge pass and
-- several passes. Key `i * 7 % m` repeats once `i` passes `m`, and the value is
-- the pair's position, so a wrong winner among equal keys shows in the entries.
scrambled : Int -> Int -> List (Int, Int)
scrambled m n = map (i => (i * 7 % m, i)) [1..=n]

insertedInOrder : List (Int, Int) -> M.Map Int Int
insertedInOrder xs =
  fold (m (k, v) => M.insert k v m) (M.fromList ([] : List (Int, Int))) xs

builtLikeInserts : Int -> Int -> Expectation
builtLikeInserts m n =
  let built = M.fromList (scrambled m n)
  expectAll [
    expectEqual (M.entries (insertedInOrder (scrambled m n))) (M.entries built),
    expectTrue (M.wellFormed built),
  ]

test "fromList of an unsorted list holds what inserting each pair in order holds, for 2 to 70 pairs" =
  expectAll (map (builtLikeInserts 1000) [2..=70])

test "fromList keeps the last value of a repeated key, for 2 to 70 pairs on 5 keys" =
  expectAll (map (builtLikeInserts 5) [2..=70])

test "fromList of 100000 unsorted pairs on 30000 keys" =
  builtLikeInserts 30000 100000

prop "fromList holds what inserting each pair in order holds" (xs : List (Int, Int)) =
  let narrow = map ((k, v) => (k % 16, v)) xs
  M.entries (M.fromList narrow) == M.entries (insertedInOrder narrow)
    && M.entries (M.fromList xs) == M.entries (insertedInOrder xs)
    && M.wellFormed (M.fromList narrow)

test "mapWithKey calls the function once per entry in ascending key order" =
  onceEach mapWithKeyWalker [(1, 11), (2, 22), (3, 33), (4, 44), (5, 55)]

test "mapWithKey walks two shapes of one map in ascending key order" =
  twoShapes mapWithKeyWalker (map (k => (k, k * 11)) [1..=13])

test "filterWithKey calls the predicate once per entry in ascending key order" =
  onceEach filterWithKeyWalker [(1, 1), (3, 3), (5, 5)]

test "filterWithKey walks two shapes of one map in ascending key order" =
  twoShapes filterWithKeyWalker (map (k => (k, k)) [1, 3, 5, 7, 9, 11, 13])

test "map calls the function once per value in ascending key order" =
  onceEach mapWalker [(1, 10), (2, 20), (3, 30), (4, 40), (5, 50)]

test "map walks two shapes of one map in ascending key order" =
  twoShapes mapWalker (map (k => (k, k * 10)) [1..=13])

test "filterMap calls the function once per value in ascending key order" =
  onceEach filterMapWalker [(2, 20), (4, 40)]

test "filterMap walks two shapes of one map in ascending key order" =
  twoShapes filterMapWalker (map (k => (k, k * 10)) [2, 4, 6, 8, 10, 12])

test "filter calls the predicate once per value in ascending key order" =
  onceEach filterWalker [(3, 3), (4, 4), (5, 5)]

test "filter walks two shapes of one map in ascending key order" =
  twoShapes filterWalker (map (k => (k, k)) [3..=13])

-- # unions

test "unions of no maps is empty" =
  expectEqual [] (M.entries (M.unions ([] : List (M.Map Int Int))))

test "unions of one map is that map" =
  let a : M.Map Int Int = M.fromList [(3, 30), (1, 10), (2, 20)]
  expectEqual (M.entries a) (M.entries (M.unions [a]))

prop "unions of two maps is union" (xs : List (Int, Int)) (ys : List (Int, Int)) =
  let a = M.fromList xs
  let b = M.fromList ys
  M.entries (M.unions [a, b]) == M.entries (M.union a b)

prop "unions of three maps is union nested to the right" (xs : List (Int, Int)) (ys : List (Int, Int)) (zs : List (Int, Int)) =
  let a = M.fromList xs
  let b = M.fromList ys
  let c = M.fromList zs
  M.entries (M.unions [a, b, c]) == M.entries (M.union a (M.union b c))

prop "unions of three maps is well formed" (xs : List (Int, Int)) (ys : List (Int, Int)) (zs : List (Int, Int)) =
  M.wellFormed (M.unions [M.fromList xs, M.fromList ys, M.fromList zs])

-- The same chunked builder as `tabulate` in `heap_test.mdk` and `list_test.mdk`,
-- with its own chunk size.
chunk : Int
chunk = 250

-- The list `[f 0, ..., f (n - 1)]`, built in chunks so no call goes deeper
-- than one chunk and the chunk loop. Identical to `heap_test.mdk`'s copy apart
-- from the chunk size: one shared copy would need a new stdlib export, because
-- no module both test files import can hold it.
tabulate : Int -> (Int -> a) -> List a
-- lint-disable-next-line rule-duplicate-body
tabulate n f = chunksFrom ((n - 1) / chunk * chunk) []
  where
    chunksFrom lo acc
      | lo < 0 = acc
      | otherwise =
        chunksFrom (lo - chunk) (fillDown lo (min n (lo + chunk)) acc)
    fillDown lo hi acc =
      if hi <= lo then acc else fillDown lo (hi - 1) (f (hi - 1) :: acc)

-- `n` overlapping singleton maps, `i` on key `i % 700`: the earliest map
-- holding a key is the one whose index is that key.
overlapAt : Int -> Expectation
overlapAt n =
  let ms = tabulate n (i => M.singleton (i % 700) i)
  let u = M.unions ms
  expectAll [
    expectEqual (M.entries (fold M.union (M.fromList []) ms)) (M.entries u),
    expectEqual (min n 700) (M.size u),
    expectEqual (Some 0) (M.get 0 u),
    expectEqual (Some (min n 700 - 1)) (M.get (min n 700 - 1) u),
    expectTrue (M.wellFormed u),
  ]

test "unions keeps the earliest value across 1023 maps" = overlapAt 1023

test "unions keeps the earliest value across 1024 maps" = overlapAt 1024

test "unions keeps the earliest value across 1025 maps" = overlapAt 1025

test "unions keeps the earliest value across 2048 maps" = overlapAt 2048

-- # One hundred thousand maps

big : Int
big = 100000

test "unions of 100000 singletons" =
  let u = M.unions (tabulate big (i => M.singleton i i))
  expectEqual
    (big, Some 0, Some (big - 1))
    (M.size u, M.get 0 u, M.get (big - 1) u)

test "unions of 100000 maps on 1000 keys keeps the earliest" =
  let w = M.unions (tabulate big (i => M.singleton (i % 1000) i))
  expectEqual (1000, Some 7, Some 999) (M.size w, M.get 7 w, M.get 999 w)

-- # toSeq and toSeqFrom

-- The first n even keys 0, 2, ..., 2n - 2, each paired with 10 times its index.
evenEntries : Int -> List (Int, Int)
evenEntries n = map (i => (2 * i, 10 * i)) [0..=n - 1]

evenMap : Int -> M.Map Int Int
evenMap n = M.fromList (evenEntries n)

-- The entries of `evenMap n` whose key is at least k, in ascending key order.
evenEntriesAtLeast : Int -> Int -> List (Int, Int)
evenEntriesAtLeast n k = filter (entry => fst entry >= k) (evenEntries n)

-- A key whose `compare` counts its calls on the counter it carries.
data CountedKey = CountedKey (Ref Int) Int

impl Eq CountedKey where
  eq (CountedKey _ a) (CountedKey _ b) = a == b

impl Ord CountedKey where
  compare (CountedKey calls a) (CountedKey _ b) =
    calls := !calls + 1
    compare a b

keyNumber : CountedKey -> Int
keyNumber (CountedKey _ n) = n

test "map toSeq and toSeqFrom compare no keys until the first entry is requested" =
  let calls = Ref 0
  let m = M.fromList (map (i => (CountedKey calls i, i)) [0..=1000])
  calls := 0
  let whole = M.toSeq m
  let fromMiddle = M.toSeqFrom (CountedKey calls 500) m
  let builtCalls = !calls
  let firstFrom = map (entry => keyNumber (fst (fst entry))) (Q.next fromMiddle)
  let fromCalls = !calls
  let keys = map (entry => keyNumber (fst entry)) (toList whole)
  expectAll [
    expectEqual 0 builtCalls,
    expectEqual (Some 500) firstFrom,
    expectGreaterThan 0 fromCalls,
    expectEqual [0..=1000] keys,
    expectEqual fromCalls !calls,
  ]

test "map toSeq walks the entries in ascending key order" =
  let m = M.fromList [(3, "c"), (1, "a"), (2, "b"), (5, "e")]
  expectAll [
    expectEqual [(1, "a"), (2, "b"), (3, "c"), (5, "e")] (toList (M.toSeq m)),
    expectEqual [] (toList (M.toSeq (M.fromList ([] : List (Int, String))))),
  ]

test "map toSeqFrom: present, absent, below every key and above every key" =
  let m = M.fromList [(3, "c"), (1, "a"), (2, "b"), (5, "e")]
  expectAll [
    expectEqual [(2, "b"), (3, "c"), (5, "e")] (toList (M.toSeqFrom 2 m)),
    expectEqual [(5, "e")] (toList (M.toSeqFrom 4 m)),
    expectEqual [] (toList (M.toSeqFrom 9 m)),
    expectEqual
      [(1, "a"), (2, "b"), (3, "c"), (5, "e")]
      (toList (M.toSeqFrom 0 m)),
  ]

test "map toSeqFrom agrees with the even entries at or above the key on trees of 0 to 17 entries" =
  expectAll
    (map
      (n =>
        expectAll
          (map
            (k =>
              expectEqual
                (evenEntriesAtLeast n k)
                (toList (M.toSeqFrom k (evenMap n))))
            [-1, 0, 1, 2, 2 * n - 1, 2 * n]))
      [0, 1, 2, 3, 15, 16, 17])

test "map toSeq over a map of 100000 entries" =
  let m = M.unions (tabulate big (i => M.singleton i i))
  expectAll [
    expectEqual big (length (M.toSeq m)),
    expectEqual
      [(99998, 99998), (99999, 99999)]
      (toList (M.toSeqFrom (big - 2) m)),
    expectEqual [(0, 0), (1, 1)] (toList (Q.take 2 (M.toSeq m))),
  ]

prop "map toSeq yields the entries that entries does" (xs : List (Int, Int)) =
  toList (M.toSeq (M.fromList xs)) == M.entries (M.fromList xs)

prop "map toSeqFrom yields the entries that entriesFrom does" (xs : List (Int, Int)) (k : Int) =
  toList (M.toSeqFrom k (M.fromList xs))
    == M.entriesFrom (Some k) None (M.fromList xs)

-- # Eq and Ord walk both maps in lockstep

-- The verdicts the entry lists give, which is what the instances must agree with.
-- A copy of `sameVerdicts` in set_test.mdk: a test sibling cannot import another test file.
sameVerdicts : M.Map Int Int -> M.Map Int Int -> Expectation
sameVerdicts a b = expectAll [
  expectEqual (eq (entries a) (entries b)) (a == b),
  expectEqual (compare (entries a) (entries b)) (compare a b),
  expectEqual (eq (entries b) (entries a)) (b == a),
  expectEqual (compare (entries b) (entries a)) (compare b a),
]

-- Sizes on both sides of each chunk boundary of the walk (16, then 32, 64, ...).
-- A copy of `lockstepSizes` in set_test.mdk: a test sibling cannot import another test file.
lockstepSizes : List Int
lockstepSizes = [0, 1, 2, 15, 16, 17, 31, 32, 33, 47, 48, 49, 100]

test "map Eq and Ord agree with the entry lists when equal, a prefix or a proper extension" =
  expectAll
    (map
      (n =>
        let a = evenMap n
        expectAll [
          sameVerdicts a (M.fromList (reverse (entries a))),
          sameVerdicts a (M.fromList (take (n / 2) (entries a))),
          sameVerdicts a (M.insert (2 * n) 0 a),
          sameVerdicts a (M.fromList (take (n - 1) (entries a))),
        ])
      lockstepSizes)

test "map Eq and Ord agree with the entry lists when one value or the first key differs" =
  expectAll
    (map
      (n =>
        let a = evenMap n
        expectAll [
          sameVerdicts a (M.insert (2 * (n - 1)) (-1) a),
          sameVerdicts a (M.insert (2 * (n - 1)) 1000000 a),
          sameVerdicts a (M.insert 0 (-1) a),
          sameVerdicts a (M.insert (-2) 0 (M.delete 0 a)),
          sameVerdicts a (M.insert 1 0 (M.delete 0 a)),
        ])
      lockstepSizes)

test "map Eq and Ord of empty maps" =
  let e = M.fromList ([] : List (Int, Int))
  expectAll [
    expectEqual e e,
    expectEqual Eq (compare e e),
    expectEqual Lt (compare e (M.singleton 1 1)),
    expectEqual Gt (compare (M.singleton 1 1) e),
    expectNotEqual e (M.singleton 1 1),
  ]

test "map Eq and Ord of two maps of 100000 entries" =
  let a = Q.fold (acc i => M.insert i i acc) (M.fromList []) (Q.range 0 big)
  let b = M.unions (tabulate big (i => M.singleton i i))
  expectAll [expectEqual a b, expectEqual Eq (compare a b)]

prop "map Eq agrees with the entry lists" (xs : List (Int, Int)) (ys : List (Int, Int)) =
  M.fromList xs
    == M.fromList ys
    == (entries (M.fromList xs) == entries (M.fromList ys))

prop "map Ord agrees with the entry lists" (xs : List (Int, Int)) (ys : List (Int, Int)) =
  compare (M.fromList xs) (M.fromList ys)
    == compare (entries (M.fromList xs)) (entries (M.fromList ys))

-- Whether `==` and `compare` on two maps give the verdicts of the entry lists.
agreesAfter : M.Map Int Int -> M.Map Int Int -> Bool
agreesAfter a b =
  a == b == (entries a == entries b)
    && compare a b == compare (entries a) (entries b)
    && compare b a == compare (entries b) (entries a)

prop "map Eq and Ord agree with the entry lists after one insert" (xs : List (Int, Int)) (k : Int) (v : Int) =
  let a = M.fromList xs
  agreesAfter a (M.insert k v a)

prop "map Eq and Ord agree with the entry lists on a prefix" (xs : List (Int, Int)) (n : Int) =
  let a = M.fromList xs
  agreesAfter a (M.fromList (take n (entries a)))

-- # Effectful callbacks

-- The keys a combining walk handed to its callback, in call order. The values
-- of both maps are their keys, so the callback's first argument is the key.
-- Each callback in this section sleeps for no time, which gives it an effect
-- its type shows.
combinedKeys : ((Int -> Int -> <Clock> Int) -> <Clock> M.Map Int Int) ->
  <Clock> List Int
combinedKeys walk =
  let seen : Ref (List Int) = Ref []
  let noting k v =
    sleepMs 0
    seen := k :: !seen
    k + v
  let _ = walk noting
  reverse !seen

keyed : List Int -> M.Map Int Int
keyed ks = M.fromList (map (k => (k, k)) ks)

test "unionWith runs its function once per shared key, in ascending key order" =
  let evens = map (2 * _) [1..=200]
  expectAll
    [
      -- Maps of similar size take the splitting path.
      expectEqual
        evens
        (combinedKeys (f => M.unionWith f (keyed [1..=400]) (keyed evens))),
      -- A second map 16 times smaller is folded into the first.
      expectEqual
        [100, 200, 300]
        (combinedKeys
          (f => M.unionWith f (keyed [1..=400]) (keyed [300, 100, 200, 999]))),
      -- A first map 16 times smaller is folded into the second.
      expectEqual
        [100, 200, 300]
        (combinedKeys (f =>
          M.unionWith f (keyed [300, 100, 200, 999]) (keyed [1..=400]))),
    ]

test "intersectionWith runs its function once per shared key, in ascending key order" =
  let evens = map (2 * _) [1..=200]
  expectEqual
    evens
    (combinedKeys (f => M.intersectionWith f (keyed [1..=400]) (keyed evens)))

test "insertWith and adjust run an effectful function once, on the stored value" =
  let calls : Ref (List Int) = Ref []
  let noting v =
    sleepMs 0
    calls := v :: !calls
    v + 1
  let m =
    M.adjust
      noting
      1
      (M.insertWith (new old => noting old + new) 1 5 (keyed [1]))
  expectEqual ([(1, 8)], [7, 1]) (entries m, !calls)

test "countOn and groupOn call the key function once per element, in list order" =
  let seen : Ref (List Int) = Ref []
  let key x =
    sleepMs 0
    seen := x :: !seen
    x % 2
  let counted = countOn key [5, 4, 1]
  let grouped = groupOn key [2, 3]
  expectEqual
    ([(0, 1), (1, 2)], [(0, [2]), (1, [3])], [5, 4, 1, 2, 3])
    (entries counted, entries grouped, reverse !seen)

-- # alter

test "alter inserts, changes and deletes through one function" =
  let m = M.fromList [(1, 10), (2, 20)]
  expectEqual
    ([(1, 10), (2, 20), (3, 0)], [(1, 11), (2, 20)], [(2, 20)])
    (
      entries (M.alter (_ => Some 0) 3 m),
      entries (M.alter (o => map (+ 1) o) 1 m),
      entries (M.alter (_ => None) 1 m),
    )

test "alter on an empty map and on an absent key with None leaves the map alone" =
  expectEqual
    ([(5, 1)], [(1, 10)])
    (
      entries (M.alter (_ => Some 1) 5 (M.fromList [])),
      entries (M.alter (_ => None) 9 (M.fromList [(1, 10)])),
    )

test "alter calls the function once, with the old value or None" =
  let seen : Ref (List (Option Int)) = Ref []
  let step o =
    sleepMs 0
    seen := o :: !seen
    o
  let m = M.fromList [(1, 10)]
  let a = M.alter step 1 m
  let b = M.alter step 2 m
  expectEqual
    ([(1, 10)], [(1, 10)], [None, Some 10])
    (entries a, entries b, !seen)

prop "alter keeps the map well formed and agrees with insert and delete" (k : Int) (v : Int) (xs : List (Int, Int)) =
  let m = M.fromList xs
  let ins = M.alter (_ => Some v) k m
  let del = M.alter (_ => None) k m
  M.wellFormed ins
    && M.wellFormed del
    && entries ins == entries (M.insert k v m)
    && entries del == entries (M.delete k m)

-- # mapKeys

test "mapKeys of an empty map is empty" =
  expectEqual [] (entries (M.mapKeys (+ 1) (M.fromList [] : M.Map Int Int)))

test "mapKeys renames every key" =
  expectEqual
    [(11, "a"), (12, "b")]
    (entries (M.mapKeys (+ 10) (M.fromList [(1, "a"), (2, "b")])))

test "mapKeys keeps the value of the greater original key when two keys collide" =
  expectEqual
    [(0, "b"), (1, "d")]
    (entries
      (M.mapKeys (/ 2) (M.fromList [(0, "a"), (1, "b"), (2, "c"), (3, "d")])))

test "mapKeys with a decreasing function still yields an ordered map" =
  let got = M.mapKeys (0 - _) (M.fromList (map (i => (i, i)) [1..=40]))
  expectEqual (True, [-40, -39, -38]) (M.wellFormed got, take 3 (M.keys got))

test "mapKeys runs its function once per entry, in ascending key order" =
  let seen : Ref (List Int) = Ref []
  let rename k =
    sleepMs 0
    seen := k :: !seen
    k % 2
  let got = M.mapKeys rename (M.fromList [(3, "c"), (1, "a"), (2, "b")])
  expectEqual ([(0, "b"), (1, "c")], [1, 2, 3]) (entries got, reverse !seen)

prop "mapKeys keeps the map well formed and sorted" (xs : List (Int, Int)) =
  let got = M.mapKeys (k => k % 5) (M.fromList xs)
  M.wellFormed got && M.size got <= 9

-- # partition and partitionWithKey

test "partition of an empty map is two empty maps" =
  let (a, b) = M.partition (> 0) (M.fromList [] : M.Map Int Int)
  expectEqual ([], []) (entries a, entries b)

test "partition of a single entry puts it on the side the predicate names" =
  let one = M.fromList [(1, 5)]
  let (yes, no) = M.partition (> 0) one
  let (yes2, no2) = M.partition (> 9) one
  expectEqual
    ([(1, 5)], [], [], [(1, 5)])
    (entries yes, entries no, entries yes2, entries no2)

test "partition splits the entries by value" =
  let (yes, no) = M.partition isEven (M.fromList [(1, 10), (2, 11), (3, 12)])
  expectEqual ([(1, 10), (3, 12)], [(2, 11)]) (entries yes, entries no)

test "partitionWithKey splits the entries by key and value" =
  let (yes, no) =
    M.partitionWithKey
      (k v => k + v > 12)
      (M.fromList [(1, 10), (2, 11), (3, 12)])
  expectEqual ([(2, 11), (3, 12)], [(1, 10)]) (entries yes, entries no)

test "partitionWithKey runs its predicate once per entry, in ascending key order" =
  let seen : Ref (List Int) = Ref []
  let p k _ =
    sleepMs 0
    seen := k :: !seen
    k > 2
  let (yes, no) =
    M.partitionWithKey p (M.fromList (map (i => (i, i)) [4, 1, 3, 2]))
  expectEqual
    ([3, 4], [1, 2], [1, 2, 3, 4])
    (M.keys yes, M.keys no, reverse !seen)

prop "partition halves are well formed and agree with filter" (xs : List (Int, Int)) =
  let m = M.fromList xs
  let (yes, no) = M.partition (> 0) m
  M.wellFormed yes
    && M.wellFormed no
    && entries yes == entries (M.filterWithKey (_ v => v > 0) m)
    && entries no == entries (M.filterWithKey (_ v => not (v > 0)) m)
    && M.size yes + M.size no == M.size m

-- # fromListWith

test "fromListWith of an empty list is empty" =
  expectEqual [] (entries (M.fromListWith (+) ([] : List (Int, Int))))

test "fromListWith of a single pair is that pair" =
  expectEqual [(1, 7)] (entries (M.fromListWith (+) [(1, 7)]))

test "fromListWith gives the function the later value first, as insertWith does" =
  expectEqual
    [("a", "zyx"), ("b", "w")]
    (entries
      (M.fromListWith (++) [("a", "x"), ("b", "w"), ("a", "y"), ("a", "z")]))

prop "fromListWith agrees with a fold of insertWith and stays well formed" (xs : List (Int, Int)) =
  let got = M.fromListWith (n o => n * 3 - o) xs
  let model =
    fold (m (k, v) => M.insertWith (n o => n * 3 - o) k v m) M.empty xs
  M.wellFormed got && entries got == entries model

-- # split

test "split of an empty map is two empty maps and None" =
  let (below, found, above) = M.split 1 (M.fromList [] : M.Map Int Int)
  expectEqual ([], None, []) (entries below, found, entries above)

test "split around a present key returns its value" =
  let (below, found, above) =
    M.split 2 (M.fromList [(1, "a"), (2, "b"), (3, "c")])
  expectEqual
    ([(1, "a")], Some "b", [(3, "c")])
    (entries below, found, entries above)

test "split around an absent key keeps every entry" =
  let (below, found, above) = M.split 2 (M.fromList [(1, "a"), (3, "c")])
  expectEqual
    ([(1, "a")], None, [(3, "c")])
    (entries below, found, entries above)

prop "split halves are well formed and partition around the key" (k : Int) (xs : List (Int, Int)) =
  let m = M.fromList xs
  let (below, found, above) = M.split k m
  M.wellFormed below
    && M.wellFormed above
    && eq found (M.get k m)
    && all (< k) (M.keys below)
    && all (> k) (M.keys above)
    && M.size below + M.size above + (if isSome found then 1 else 0) == M.size m

-- # Neighbours

test "neighbour lookups on an empty map are None" =
  let m : M.Map Int Int = M.fromList []
  expectEqual
    (None, None, None, None)
    (M.getBelow 1 m, M.getAtMost 1 m, M.getAtLeast 1 m, M.getAbove 1 m)

test "neighbour lookups on a single entry" =
  let m = M.fromList [(5, "e")]
  expectEqual
    (
      [None, None, Some (5, "e"), Some (5, "e")],
      [Some (5, "e"), Some (5, "e"), Some (5, "e"), None],
    )
    (
      [M.getBelow 5 m, M.getBelow 1 m, M.getAtMost 5 m, M.getAtMost 9 m],
      [M.getAtLeast 5 m, M.getAtLeast 1 m, M.getAbove 1 m, M.getAbove 5 m],
    )

test "neighbour lookups distinguish a present key from an absent one" =
  let m = M.fromList [(1, "a"), (3, "c"), (5, "e")]
  expectEqual
    [
      Some (1, "a"),
      Some (3, "c"),
      Some (3, "c"),
      Some (3, "c"),
      Some (3, "c"),
      Some (5, "e"),
      Some (5, "e"),
      Some (5, "e"),
    ]
    [
      M.getBelow 3 m,
      M.getBelow 4 m,
      M.getAtMost 3 m,
      M.getAtMost 4 m,
      M.getAtLeast 3 m,
      M.getAtLeast 4 m,
      M.getAbove 3 m,
      M.getAbove 4 m,
    ]

test "neighbour lookups past either end are None or the extreme entry" =
  let m = M.fromList [(1, "a"), (3, "c")]
  expectEqual
    (None, Some (3, "c"), Some (1, "a"), None)
    (M.getBelow 1 m, M.getBelow 9 m, M.getAbove 0 m, M.getAbove 3 m)

prop "neighbour lookups agree with the entry list" (k : Int) (xs : List (Int, Int)) =
  let m = M.fromList xs
  let es = entries m
  let lastOf =
    ys => match reverse ys
      [] => None
      y :: _ => Some y
  let firstOf =
    ys => match ys
      [] => None
      y :: _ => Some y
  eq (M.getBelow k m) (lastOf (filter ((a, _) => a < k) es))
    && eq (M.getAtMost k m) (lastOf (filter ((a, _) => a <= k) es))
    && eq (M.getAtLeast k m) (firstOf (filter ((a, _) => a >= k) es))
    && eq (M.getAbove k m) (firstOf (filter ((a, _) => a > k) es))

-- # restrictKeys and withoutKeys

test "restrictKeys and withoutKeys on an empty map are empty" =
  let m : M.Map Int Int = M.fromList []
  expectEqual
    ([], [])
    (
      entries (M.restrictKeys (S.fromList [1, 2]) m),
      entries (M.withoutKeys (S.fromList [1, 2]) m),
    )

test "restrictKeys with an empty set is empty and withoutKeys with an empty set is the map" =
  let m = M.fromList [(1, "a"), (2, "b")]
  expectEqual
    ([], [(1, "a"), (2, "b")])
    (
      entries (M.restrictKeys (S.fromList [] : S.Set Int) m),
      entries (M.withoutKeys (S.fromList [] : S.Set Int) m),
    )

test "restrictKeys keeps only the keys in the set, ignoring set elements the map lacks" =
  let m = M.fromList [(1, "a"), (2, "b"), (3, "c")]
  expectEqual
    [(1, "a"), (3, "c")]
    (entries (M.restrictKeys (S.fromList [3, 9, 1]) m))

test "withoutKeys drops the keys in the set, ignoring set elements the map lacks" =
  let m = M.fromList [(1, "a"), (2, "b"), (3, "c")]
  expectEqual [(2, "b")] (entries (M.withoutKeys (S.fromList [3, 9, 1]) m))

test "restrictKeys and withoutKeys take a list, repeated keys included" =
  let m = M.fromList [(1, "a"), (2, "b"), (3, "c")]
  expectEqual
    ([(1, "a"), (3, "c")], [(2, "b")])
    (entries (M.restrictKeys [3, 1, 3] m), entries (M.withoutKeys [3, 1, 3] m))

prop "restrictKeys and withoutKeys split a map and stay well formed" (xs : List (Int, Int)) (ks : List Int) =
  let m = M.fromList xs
  let s = S.fromList ks
  let kept = M.restrictKeys s m
  let dropped = M.withoutKeys s m
  M.wellFormed kept
    && M.wellFormed dropped
    && entries kept == filter ((k, _) => S.has k s) (entries m)
    && entries dropped == filter ((k, _) => not (S.has k s)) (entries m)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("list") ((mem "reverse" false) (mem "take" false))))
(DUse false (UseGroup ("map") ((mem "countOn" false) (mem "entries" false) (mem "groupOn" false))))
(DUse false (UseGroup ("test") ((mem "Expectation" false) (mem "expectAll" false) (mem "expectEqual" false) (mem "expectGreaterThan" false) (mem "expectNotEqual" false) (mem "expectTrue" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseAlias ("hash_map") "HM"))
(DUse false (UseAlias ("seq") "Q"))
(DUse false (UseAlias ("set") "S"))
(DData Private "Opaque" () ((variant "Opaque" (ConPos (TyCon "Int")))) ())
(DTypeSig false "emptyOf" (TyFun (TyApp (TyCon "List") (TyVar "k")) (TyApp (TyApp (TyCon "M.Map") (TyVar "k")) (TyCon "Int"))))
(DFunDef false "emptyOf" (PWild) (EVar "M.empty"))
(DTest false "empty has no entries and needs no Ord" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 0)) (EVar "True"))) (ETuple (EApp (EVar "M.size") (EApp (EVar "emptyOf") (EListLit (EApp (EVar "Opaque") (ELit (LInt 1)))))) (EApp (EVar "M.isEmpty") (EApp (EVar "emptyOf") (EListLit (EApp (EVar "Opaque") (ELit (LInt 1)))))))))
(DTest false "empty is the prelude's empty at an ordered key" (EApp (EApp (EVar "expectEqual") (EAnnot (EVar "M.empty") (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "String")))) (EAnnot (EVar "empty") (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "String")))))
(DTest false "empty is the identity of union on either side" (EBlock (DoLet false false (PVar "m") (EAnnot (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LString "a"))) (ETuple (ELit (LInt 2)) (ELit (LString "b"))))) (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "String")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "m") (EVar "m"))) (ETuple (EApp (EApp (EVar "M.union") (EVar "M.empty")) (EVar "m")) (EApp (EApp (EVar "M.union") (EVar "m")) (EVar "M.empty")))))))
(DTest false "inserting into empty gives a well-formed singleton" (EBlock (DoLet false false (PVar "m") (EApp (EApp (EApp (EVar "M.insert") (ELit (LInt 3))) (ELit (LString "c"))) (EVar "M.empty"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "True") (EListLit (ETuple (ELit (LInt 3)) (ELit (LString "c")))))) (ETuple (EApp (EVar "M.wellFormed") (EVar "m")) (EApp (EVar "entries") (EVar "m")))))))
(DTest false "countOn of an empty list is empty" (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EVar "entries") (EApp (EApp (EVar "countOn") (ELam ((PVar "x")) (EVar "x"))) (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))))))
(DTest false "countOn counts each key" (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 0)) (ELit (LInt 2))) (ETuple (ELit (LInt 1)) (ELit (LInt 3))))) (EApp (EVar "entries") (EApp (EApp (EVar "countOn") (ELam ((PVar "x")) (EBinOp "%" (EVar "x") (ELit (LInt 2))))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)))))))
(DTest false "groupOn of an empty list is empty" (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EVar "entries") (EApp (EApp (EVar "groupOn") (ELam ((PVar "x")) (EVar "x"))) (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))))))
(DTest false "groupOn keeps input order inside a group" (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 0)) (EListLit (ELit (LInt 4)) (ELit (LInt 2)) (ELit (LInt 6)))) (ETuple (ELit (LInt 1)) (EListLit (ELit (LInt 5)) (ELit (LInt 1)) (ELit (LInt 3)))))) (EApp (EVar "entries") (EApp (EApp (EVar "groupOn") (ELam ((PVar "x")) (EBinOp "%" (EVar "x") (ELit (LInt 2))))) (EListLit (ELit (LInt 5)) (ELit (LInt 4)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 6)))))))
(DTest false "groupOn on a long list stays linear and ordered" (EBlock (DoLet false false (PVar "xs") (ERangeList (ELit (LInt 1)) (ELit (LInt 20000)) true)) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 0)) (ELit (LInt 10000))) (ETuple (ELit (LInt 1)) (ELit (LInt 10000))))) (EApp (EVar "entries") (EApp (EApp (EVar "map") (EVar "length")) (EApp (EApp (EVar "groupOn") (ELam ((PVar "x")) (EBinOp "%" (EVar "x") (ELit (LInt 2))))) (EVar "xs"))))))))
(DData Private "Ranked" () ((variant "Ranked" (ConNamed (field "rank" (TyCon "Int")) (field "tag" (TyCon "Int"))))) ())
(DImpl true "Debug" ((TyCon "Ranked")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "Ranked" ((rf "rank" (PVar "$der$a0")) (rf "tag" (PVar "$der$a1"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Ranked {")) (ELit (LString " rank = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", tag = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString " }"))))))))
(DImpl false "Eq" ((TyCon "Ranked")) () ((im "eq" ((PVar "a") (PVar "b")) (EBinOp "==" (EFieldAccess (EVar "a") "rank") (EFieldAccess (EVar "b") "rank")))))
(DImpl false "Ord" ((TyCon "Ranked")) () ((im "compare" ((PVar "a") (PVar "b")) (EApp (EApp (EVar "compare") (EFieldAccess (EVar "a") "rank")) (EFieldAccess (EVar "b") "rank")))))
(DTest false "countOn and groupOn keep the first of equal keys" (EBlock (DoLet false false (PVar "input") (EListLit (ETuple (ELit (LInt 2)) (ELit (LInt 0))) (ETuple (ELit (LInt 1)) (ELit (LInt 1))) (ETuple (ELit (LInt 2)) (ELit (LInt 2))) (ETuple (ELit (LInt 1)) (ELit (LInt 3))))) (DoLet false true (PVar "ranked") (ELam ((PTuple (PVar "r") (PVar "t"))) (ERecordCreate "Ranked" ((fa "rank" (EVar "r")) (fa "tag" (EVar "t")))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 0)))) (EApp (EApp (EVar "map") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "tag"))) (EApp (EVar "M.keys") (EApp (EApp (EVar "countOn") (EVar "ranked")) (EVar "input"))))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 0)))) (EApp (EApp (EVar "map") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "tag"))) (EApp (EVar "M.keys") (EApp (EApp (EVar "groupOn") (EVar "ranked")) (EVar "input"))))))))))
(DTest false "a map countOn returned is not changed by a later count or insert" (EBlock (DoLet false false (PVar "first") (EApp (EApp (EVar "countOn") (ELam ((PVar "x")) (EVar "x"))) (EListLit (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 2))))) (DoLet false false (PVar "changed") (EApp (EApp (EApp (EApp (EVar "M.insertWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))) (ELit (LInt 1))) (ELit (LInt 5))) (EVar "first"))) (DoLet false false (PVar "again") (EApp (EApp (EVar "countOn") (ELam ((PVar "x")) (EVar "x"))) (EListLit (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 2))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 2))) (ETuple (ELit (LInt 2)) (ELit (LInt 1)))) (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 7))) (ETuple (ELit (LInt 2)) (ELit (LInt 1)))) (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 3))) (ETuple (ELit (LInt 2)) (ELit (LInt 1)))))) (ETuple (EApp (EVar "entries") (EVar "first")) (EApp (EVar "entries") (EVar "changed")) (EApp (EVar "entries") (EVar "again")))))))
(DProp false "countOn and groupOn are folds of insertWith" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false true (PVar "key") (ELam ((PVar "x")) (EBinOp "%" (EVar "x") (ELit (LInt 7))))) (DoLet false false (PVar "counted") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PVar "x")) (EApp (EApp (EApp (EApp (EVar "M.insertWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))) (EApp (EVar "key") (EVar "x"))) (ELit (LInt 1))) (EVar "m")))) (EVar "M.empty")) (EVar "xs"))) (DoLet false false (PVar "grouped") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PVar "x")) (EApp (EApp (EApp (EApp (EVar "M.insertWith") (ELam ((PVar "new") (PVar "old")) (EBinOp "++" (EVar "old") (EVar "new")))) (EApp (EVar "key") (EVar "x"))) (EListLit (EVar "x"))) (EVar "m")))) (EVar "M.empty")) (EVar "xs"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "countOn") (EVar "key")) (EVar "xs")) (EVar "counted")) (EBinOp "==" (EApp (EApp (EVar "groupOn") (EVar "key")) (EVar "xs")) (EVar "grouped"))) (EApp (EVar "M.wellFormed") (EApp (EApp (EVar "countOn") (EVar "key")) (EVar "xs")))))))
(DTest false "Hashable Map: equal maps built in different orders hash equal" (EApp (EApp (EVar "expectEqual") (EApp (EVar "hash") (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10))) (ETuple (ELit (LInt 2)) (ELit (LInt 20))) (ETuple (ELit (LInt 3)) (ELit (LInt 30))))))) (EApp (EVar "hash") (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 3)) (ELit (LInt 30))) (ETuple (ELit (LInt 1)) (ELit (LInt 10))) (ETuple (ELit (LInt 2)) (ELit (LInt 20))))))))
(DTest false "Hashable Map: different values hash differently" (EApp (EApp (EVar "expectNotEqual") (EApp (EVar "hash") (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10))))))) (EApp (EVar "hash") (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 11))))))))
(DTest false "Hashable Map: a Map is a usable HashMap key" (EBlock (DoLet false false (PVar "k") (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LString "a"))) (ETuple (ELit (LInt 2)) (ELit (LString "b")))))) (DoLet false false (PVar "t") (EApp (EVar "HM.fromList") (EListLit (ETuple (EVar "k") (ELit (LInt 7)))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 7)))) (EApp (EApp (EVar "HM.get") (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 2)) (ELit (LString "b"))) (ETuple (ELit (LInt 1)) (ELit (LString "a")))))) (EVar "t"))))))
(DProp false "foldUntil on a Map calls f on what foldUntil on its toList calls f on" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "limit" (TyCon "Int"))) (EBlock (DoLet false false (PVar "m") (EApp (EVar "M.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "x")) (ETuple (EVar "x") (EBinOp "*" (EVar "x") (ELit (LInt 2)))))) (EVar "xs")))) (DoLet false false (PVar "seenReal") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "seenModel") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "stepWith") (ELam ((PVar "seen") (PVar "acc") (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "seen"))))) (DoExpr (EIf (EBinOp ">" (EBinOp "+" (EVar "acc") (EVar "x")) (EVar "limit")) (EApp (EVar "Break") (EBinOp "+" (EBinOp "*" (EVar "acc") (ELit (LInt 1000))) (EVar "x"))) (EApp (EVar "Continue") (EBinOp "+" (EVar "acc") (EVar "x")))))))) (DoLet false false (PVar "real") (EApp (EApp (EApp (EVar "foldUntil") (EApp (EVar "stepWith") (EVar "seenReal"))) (ELit (LInt 0))) (EVar "m"))) (DoLet false false (PVar "model") (EApp (EApp (EApp (EVar "foldUntil") (EApp (EVar "stepWith") (EVar "seenModel"))) (ELit (LInt 0))) (EApp (EVar "toList") (EVar "m")))) (DoExpr (EBinOp "&&" (EBinOp "==" (EVar "real") (EVar "model")) (EBinOp "==" (EUnOp "!" (EVar "seenReal")) (EUnOp "!" (EVar "seenModel")))))))
(DTest false "foldUntil on a Map that breaks at the first element visits exactly one" (EBlock (DoLet false false (PVar "m") (EAnnot (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 3)) (ELit (LInt 30))) (ETuple (ELit (LInt 1)) (ELit (LInt 10))) (ETuple (ELit (LInt 2)) (ELit (LInt 20))))) (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int")))) (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "breakFirst") (ELam (PWild (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "seen"))))) (DoExpr (EApp (EVar "Break") (EVar "x")))))) (DoLet false false (PVar "result") (EApp (EApp (EApp (EVar "foldUntil") (EVar "breakFirst")) (ELit (LInt 0))) (EVar "m"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 10)) (EListLit (ELit (LInt 10))))) (ETuple (EVar "result") (EUnOp "!" (EVar "seen")))))))
(DTest false "foldUntil on an empty Map is the seed" (EApp (EApp (EVar "expectEqual") (ELit (LInt 7))) (EApp (EApp (EApp (EVar "foldUntil") (ELam (PWild (PVar "x")) (EApp (EVar "Break") (EVar "x")))) (ELit (LInt 7))) (EApp (EVar "M.fromList") (EAnnot (EListLit) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))))))
(DTypeSig false "ascending" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int"))))
(DFunDef false "ascending" ((PVar "n")) (EApp (EVar "M.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "k")) (ETuple (EVar "k") (EVar "k")))) (ERangeList (ELit (LInt 1)) (EVar "n") true))))
(DTypeSig false "insertedOneByOne" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int"))))
(DFunDef false "insertedOneByOne" ((PVar "n")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PVar "k")) (EApp (EApp (EApp (EVar "M.insert") (EVar "k")) (EVar "k")) (EVar "m")))) (EApp (EVar "M.fromList") (EAnnot (EListLit) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))))) (ERangeList (ELit (LInt 1)) (EVar "n") true)))
(DTypeAlias false "Walker" () (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int")) (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int")))))
(DTypeSig false "visiting" (TyFun (TyCon "Walker") (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int")) (TyTuple (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "visiting" ((PVar "walker") (PVar "m")) (EBlock (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "out") (EApp (EApp (EVar "walker") (EVar "seen")) (EVar "m"))) (DoExpr (ETuple (EVar "out") (EApp (EVar "reverse") (EUnOp "!" (EVar "seen")))))))
(DTypeSig false "record" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyCon "Int") (TyFun (TyVar "a") (TyVar "a")))))
(DFunDef false "record" ((PVar "seen") (PVar "k") (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "k") (EUnOp "!" (EVar "seen"))))) (DoExpr (EVar "x"))))
(DTypeSig false "onceEach" (TyFun (TyCon "Walker") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyCon "Expectation"))))
(DFunDef false "onceEach" ((PVar "walker") (PVar "expected")) (EBlock (DoLet false false (PTuple (PVar "out") (PVar "visited")) (EApp (EApp (EVar "visiting") (EVar "walker")) (EApp (EVar "ascending") (ELit (LInt 5))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "expected")) (EApp (EVar "M.entries") (EVar "out"))) (EApp (EApp (EVar "expectEqual") (ERangeList (ELit (LInt 1)) (ELit (LInt 5)) true)) (EVar "visited")))))))
(DTypeSig false "twoShapes" (TyFun (TyCon "Walker") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyCon "Expectation"))))
(DFunDef false "twoShapes" ((PVar "walker") (PVar "expected")) (EBlock (DoLet false false (PTuple (PVar "outA") (PVar "visitedA")) (EApp (EApp (EVar "visiting") (EVar "walker")) (EApp (EVar "ascending") (ELit (LInt 13))))) (DoLet false false (PTuple (PVar "outB") (PVar "visitedB")) (EApp (EApp (EVar "visiting") (EVar "walker")) (EApp (EVar "insertedOneByOne") (ELit (LInt 13))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "expected")) (EApp (EVar "M.entries") (EVar "outA"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "M.entries") (EVar "outA"))) (EApp (EVar "M.entries") (EVar "outB"))) (EApp (EApp (EVar "expectEqual") (ETuple (ERangeList (ELit (LInt 1)) (ELit (LInt 13)) true) (ERangeList (ELit (LInt 1)) (ELit (LInt 13)) true))) (ETuple (EVar "visitedA") (EVar "visitedB"))))))))
(DTypeSig false "mapWithKeyWalker" (TyCon "Walker"))
(DFunDef false "mapWithKeyWalker" ((PVar "seen") (PVar "m")) (EApp (EApp (EVar "M.mapWithKey") (ELam ((PVar "k") (PVar "v")) (EApp (EApp (EApp (EVar "record") (EVar "seen")) (EVar "k")) (EBinOp "+" (EBinOp "*" (EVar "k") (ELit (LInt 10))) (EVar "v"))))) (EVar "m")))
(DTypeSig false "filterWithKeyWalker" (TyCon "Walker"))
(DFunDef false "filterWithKeyWalker" ((PVar "seen") (PVar "m")) (EApp (EApp (EVar "M.filterWithKey") (ELam ((PVar "k") PWild) (EApp (EApp (EApp (EVar "record") (EVar "seen")) (EVar "k")) (EBinOp "==" (EBinOp "%" (EVar "k") (ELit (LInt 2))) (ELit (LInt 1)))))) (EVar "m")))
(DTypeSig false "mapWalker" (TyCon "Walker"))
(DFunDef false "mapWalker" ((PVar "seen") (PVar "m")) (EApp (EApp (EVar "map") (ELam ((PVar "v")) (EApp (EApp (EApp (EVar "record") (EVar "seen")) (EVar "v")) (EBinOp "*" (EVar "v") (ELit (LInt 10)))))) (EVar "m")))
(DTypeSig false "filterMapWalker" (TyCon "Walker"))
(DFunDef false "filterMapWalker" ((PVar "seen") (PVar "m")) (EApp (EApp (EVar "filterMap") (ELam ((PVar "v")) (EApp (EApp (EApp (EVar "record") (EVar "seen")) (EVar "v")) (EIf (EApp (EVar "isEven") (EVar "v")) (EApp (EVar "Some") (EBinOp "*" (EVar "v") (ELit (LInt 10)))) (EVar "None"))))) (EVar "m")))
(DTypeSig false "filterWalker" (TyCon "Walker"))
(DFunDef false "filterWalker" ((PVar "seen") (PVar "m")) (EApp (EApp (EVar "filter") (ELam ((PVar "v")) (EApp (EApp (EApp (EVar "record") (EVar "seen")) (EVar "v")) (EBinOp ">" (EVar "v") (ELit (LInt 2)))))) (EVar "m")))
(DTest false "the two builders hold the same entries" (EApp (EApp (EVar "expectEqual") (EApp (EVar "M.entries") (EApp (EVar "ascending") (ELit (LInt 13))))) (EApp (EVar "M.entries") (EApp (EVar "insertedOneByOne") (ELit (LInt 13))))))
(DTypeSig false "scrambled" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "scrambled" ((PVar "m") (PVar "n")) (EApp (EApp (EVar "map") (ELam ((PVar "i")) (ETuple (EBinOp "%" (EBinOp "*" (EVar "i") (ELit (LInt 7))) (EVar "m")) (EVar "i")))) (ERangeList (ELit (LInt 1)) (EVar "n") true)))
(DTypeSig false "insertedInOrder" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int"))))
(DFunDef false "insertedInOrder" ((PVar "xs")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PTuple (PVar "k") (PVar "v"))) (EApp (EApp (EApp (EVar "M.insert") (EVar "k")) (EVar "v")) (EVar "m")))) (EApp (EVar "M.fromList") (EAnnot (EListLit) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))))) (EVar "xs")))
(DTypeSig false "builtLikeInserts" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Expectation"))))
(DFunDef false "builtLikeInserts" ((PVar "m") (PVar "n")) (EBlock (DoLet false false (PVar "built") (EApp (EVar "M.fromList") (EApp (EApp (EVar "scrambled") (EVar "m")) (EVar "n")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "M.entries") (EApp (EVar "insertedInOrder") (EApp (EApp (EVar "scrambled") (EVar "m")) (EVar "n"))))) (EApp (EVar "M.entries") (EVar "built"))) (EApp (EVar "expectTrue") (EApp (EVar "M.wellFormed") (EVar "built"))))))))
(DTest false "fromList of an unsorted list holds what inserting each pair in order holds, for 2 to 70 pairs" (EApp (EVar "expectAll") (EApp (EApp (EVar "map") (EApp (EVar "builtLikeInserts") (ELit (LInt 1000)))) (ERangeList (ELit (LInt 2)) (ELit (LInt 70)) true))))
(DTest false "fromList keeps the last value of a repeated key, for 2 to 70 pairs on 5 keys" (EApp (EVar "expectAll") (EApp (EApp (EVar "map") (EApp (EVar "builtLikeInserts") (ELit (LInt 5)))) (ERangeList (ELit (LInt 2)) (ELit (LInt 70)) true))))
(DTest false "fromList of 100000 unsorted pairs on 30000 keys" (EApp (EApp (EVar "builtLikeInserts") (ELit (LInt 30000))) (ELit (LInt 100000))))
(DProp false "fromList holds what inserting each pair in order holds" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "narrow") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "k") (PVar "v"))) (ETuple (EBinOp "%" (EVar "k") (ELit (LInt 16))) (EVar "v")))) (EVar "xs"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "M.entries") (EApp (EVar "M.fromList") (EVar "narrow"))) (EApp (EVar "M.entries") (EApp (EVar "insertedInOrder") (EVar "narrow")))) (EBinOp "==" (EApp (EVar "M.entries") (EApp (EVar "M.fromList") (EVar "xs"))) (EApp (EVar "M.entries") (EApp (EVar "insertedInOrder") (EVar "xs"))))) (EApp (EVar "M.wellFormed") (EApp (EVar "M.fromList") (EVar "narrow")))))))
(DTest false "mapWithKey calls the function once per entry in ascending key order" (EApp (EApp (EVar "onceEach") (EVar "mapWithKeyWalker")) (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 11))) (ETuple (ELit (LInt 2)) (ELit (LInt 22))) (ETuple (ELit (LInt 3)) (ELit (LInt 33))) (ETuple (ELit (LInt 4)) (ELit (LInt 44))) (ETuple (ELit (LInt 5)) (ELit (LInt 55))))))
(DTest false "mapWithKey walks two shapes of one map in ascending key order" (EApp (EApp (EVar "twoShapes") (EVar "mapWithKeyWalker")) (EApp (EApp (EVar "map") (ELam ((PVar "k")) (ETuple (EVar "k") (EBinOp "*" (EVar "k") (ELit (LInt 11)))))) (ERangeList (ELit (LInt 1)) (ELit (LInt 13)) true))))
(DTest false "filterWithKey calls the predicate once per entry in ascending key order" (EApp (EApp (EVar "onceEach") (EVar "filterWithKeyWalker")) (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 1))) (ETuple (ELit (LInt 3)) (ELit (LInt 3))) (ETuple (ELit (LInt 5)) (ELit (LInt 5))))))
(DTest false "filterWithKey walks two shapes of one map in ascending key order" (EApp (EApp (EVar "twoShapes") (EVar "filterWithKeyWalker")) (EApp (EApp (EVar "map") (ELam ((PVar "k")) (ETuple (EVar "k") (EVar "k")))) (EListLit (ELit (LInt 1)) (ELit (LInt 3)) (ELit (LInt 5)) (ELit (LInt 7)) (ELit (LInt 9)) (ELit (LInt 11)) (ELit (LInt 13))))))
(DTest false "map calls the function once per value in ascending key order" (EApp (EApp (EVar "onceEach") (EVar "mapWalker")) (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10))) (ETuple (ELit (LInt 2)) (ELit (LInt 20))) (ETuple (ELit (LInt 3)) (ELit (LInt 30))) (ETuple (ELit (LInt 4)) (ELit (LInt 40))) (ETuple (ELit (LInt 5)) (ELit (LInt 50))))))
(DTest false "map walks two shapes of one map in ascending key order" (EApp (EApp (EVar "twoShapes") (EVar "mapWalker")) (EApp (EApp (EVar "map") (ELam ((PVar "k")) (ETuple (EVar "k") (EBinOp "*" (EVar "k") (ELit (LInt 10)))))) (ERangeList (ELit (LInt 1)) (ELit (LInt 13)) true))))
(DTest false "filterMap calls the function once per value in ascending key order" (EApp (EApp (EVar "onceEach") (EVar "filterMapWalker")) (EListLit (ETuple (ELit (LInt 2)) (ELit (LInt 20))) (ETuple (ELit (LInt 4)) (ELit (LInt 40))))))
(DTest false "filterMap walks two shapes of one map in ascending key order" (EApp (EApp (EVar "twoShapes") (EVar "filterMapWalker")) (EApp (EApp (EVar "map") (ELam ((PVar "k")) (ETuple (EVar "k") (EBinOp "*" (EVar "k") (ELit (LInt 10)))))) (EListLit (ELit (LInt 2)) (ELit (LInt 4)) (ELit (LInt 6)) (ELit (LInt 8)) (ELit (LInt 10)) (ELit (LInt 12))))))
(DTest false "filter calls the predicate once per value in ascending key order" (EApp (EApp (EVar "onceEach") (EVar "filterWalker")) (EListLit (ETuple (ELit (LInt 3)) (ELit (LInt 3))) (ETuple (ELit (LInt 4)) (ELit (LInt 4))) (ETuple (ELit (LInt 5)) (ELit (LInt 5))))))
(DTest false "filter walks two shapes of one map in ascending key order" (EApp (EApp (EVar "twoShapes") (EVar "filterWalker")) (EApp (EApp (EVar "map") (ELam ((PVar "k")) (ETuple (EVar "k") (EVar "k")))) (ERangeList (ELit (LInt 3)) (ELit (LInt 13)) true))))
(DTest false "unions of no maps is empty" (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EVar "M.entries") (EApp (EVar "M.unions") (EAnnot (EListLit) (TyApp (TyCon "List") (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int"))))))))
(DTest false "unions of one map is that map" (EBlock (DoLet false false (PVar "a") (EAnnot (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 3)) (ELit (LInt 30))) (ETuple (ELit (LInt 1)) (ELit (LInt 10))) (ETuple (ELit (LInt 2)) (ELit (LInt 20))))) (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int")))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "M.entries") (EVar "a"))) (EApp (EVar "M.entries") (EApp (EVar "M.unions") (EListLit (EVar "a"))))))))
(DProp false "unions of two maps is union" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))) (pp "ys" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "a") (EApp (EVar "M.fromList") (EVar "xs"))) (DoLet false false (PVar "b") (EApp (EVar "M.fromList") (EVar "ys"))) (DoExpr (EBinOp "==" (EApp (EVar "M.entries") (EApp (EVar "M.unions") (EListLit (EVar "a") (EVar "b")))) (EApp (EVar "M.entries") (EApp (EApp (EVar "M.union") (EVar "a")) (EVar "b")))))))
(DProp false "unions of three maps is union nested to the right" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))) (pp "ys" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))) (pp "zs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "a") (EApp (EVar "M.fromList") (EVar "xs"))) (DoLet false false (PVar "b") (EApp (EVar "M.fromList") (EVar "ys"))) (DoLet false false (PVar "c") (EApp (EVar "M.fromList") (EVar "zs"))) (DoExpr (EBinOp "==" (EApp (EVar "M.entries") (EApp (EVar "M.unions") (EListLit (EVar "a") (EVar "b") (EVar "c")))) (EApp (EVar "M.entries") (EApp (EApp (EVar "M.union") (EVar "a")) (EApp (EApp (EVar "M.union") (EVar "b")) (EVar "c"))))))))
(DProp false "unions of three maps is well formed" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))) (pp "ys" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))) (pp "zs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EApp (EVar "M.wellFormed") (EApp (EVar "M.unions") (EListLit (EApp (EVar "M.fromList") (EVar "xs")) (EApp (EVar "M.fromList") (EVar "ys")) (EApp (EVar "M.fromList") (EVar "zs"))))))
(DTypeSig false "chunk" (TyCon "Int"))
(DFunDef false "chunk" () (ELit (LInt 250)))
(DTypeSig false "tabulate" (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "Int") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "tabulate" ((PVar "n") (PVar "f")) (ELetGroup ((lgb "chunksFrom" (clause ((PVar "lo") (PVar "acc")) (EIf (EBinOp "<" (EVar "lo") (ELit (LInt 0))) (EVar "acc") (EIf (EVar "otherwise") (EApp (EApp (EVar "chunksFrom") (EBinOp "-" (EVar "lo") (EVar "chunk"))) (EApp (EApp (EApp (EVar "fillDown") (EVar "lo")) (EApp (EApp (EVar "min") (EVar "n")) (EBinOp "+" (EVar "lo") (EVar "chunk")))) (EVar "acc"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))) (lgb "fillDown" (clause ((PVar "lo") (PVar "hi") (PVar "acc")) (EIf (EBinOp "<=" (EVar "hi") (EVar "lo")) (EVar "acc") (EApp (EApp (EApp (EVar "fillDown") (EVar "lo")) (EBinOp "-" (EVar "hi") (ELit (LInt 1)))) (EBinOp "::" (EApp (EVar "f") (EBinOp "-" (EVar "hi") (ELit (LInt 1)))) (EVar "acc"))))))) (EApp (EApp (EVar "chunksFrom") (EBinOp "*" (EBinOp "/" (EBinOp "-" (EVar "n") (ELit (LInt 1))) (EVar "chunk")) (EVar "chunk"))) (EListLit))))
(DTypeSig false "overlapAt" (TyFun (TyCon "Int") (TyCon "Expectation")))
(DFunDef false "overlapAt" ((PVar "n")) (EBlock (DoLet false false (PVar "ms") (EApp (EApp (EVar "tabulate") (EVar "n")) (ELam ((PVar "i")) (EApp (EApp (EVar "M.singleton") (EBinOp "%" (EVar "i") (ELit (LInt 700)))) (EVar "i"))))) (DoLet false false (PVar "u") (EApp (EVar "M.unions") (EVar "ms"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "M.entries") (EApp (EApp (EApp (EVar "fold") (EVar "M.union")) (EApp (EVar "M.fromList") (EListLit))) (EVar "ms")))) (EApp (EVar "M.entries") (EVar "u"))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "min") (EVar "n")) (ELit (LInt 700)))) (EApp (EVar "M.size") (EVar "u"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 0)))) (EApp (EApp (EVar "M.get") (ELit (LInt 0))) (EVar "u"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EBinOp "-" (EApp (EApp (EVar "min") (EVar "n")) (ELit (LInt 700))) (ELit (LInt 1))))) (EApp (EApp (EVar "M.get") (EBinOp "-" (EApp (EApp (EVar "min") (EVar "n")) (ELit (LInt 700))) (ELit (LInt 1)))) (EVar "u"))) (EApp (EVar "expectTrue") (EApp (EVar "M.wellFormed") (EVar "u"))))))))
(DTest false "unions keeps the earliest value across 1023 maps" (EApp (EVar "overlapAt") (ELit (LInt 1023))))
(DTest false "unions keeps the earliest value across 1024 maps" (EApp (EVar "overlapAt") (ELit (LInt 1024))))
(DTest false "unions keeps the earliest value across 1025 maps" (EApp (EVar "overlapAt") (ELit (LInt 1025))))
(DTest false "unions keeps the earliest value across 2048 maps" (EApp (EVar "overlapAt") (ELit (LInt 2048))))
(DTypeSig false "big" (TyCon "Int"))
(DFunDef false "big" () (ELit (LInt 100000)))
(DTest false "unions of 100000 singletons" (EBlock (DoLet false false (PVar "u") (EApp (EVar "M.unions") (EApp (EApp (EVar "tabulate") (EVar "big")) (ELam ((PVar "i")) (EApp (EApp (EVar "M.singleton") (EVar "i")) (EVar "i")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "big") (EApp (EVar "Some") (ELit (LInt 0))) (EApp (EVar "Some") (EBinOp "-" (EVar "big") (ELit (LInt 1)))))) (ETuple (EApp (EVar "M.size") (EVar "u")) (EApp (EApp (EVar "M.get") (ELit (LInt 0))) (EVar "u")) (EApp (EApp (EVar "M.get") (EBinOp "-" (EVar "big") (ELit (LInt 1)))) (EVar "u")))))))
(DTest false "unions of 100000 maps on 1000 keys keeps the earliest" (EBlock (DoLet false false (PVar "w") (EApp (EVar "M.unions") (EApp (EApp (EVar "tabulate") (EVar "big")) (ELam ((PVar "i")) (EApp (EApp (EVar "M.singleton") (EBinOp "%" (EVar "i") (ELit (LInt 1000)))) (EVar "i")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 1000)) (EApp (EVar "Some") (ELit (LInt 7))) (EApp (EVar "Some") (ELit (LInt 999))))) (ETuple (EApp (EVar "M.size") (EVar "w")) (EApp (EApp (EVar "M.get") (ELit (LInt 7))) (EVar "w")) (EApp (EApp (EVar "M.get") (ELit (LInt 999))) (EVar "w")))))))
(DTypeSig false "evenEntries" (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "evenEntries" ((PVar "n")) (EApp (EApp (EVar "map") (ELam ((PVar "i")) (ETuple (EBinOp "*" (ELit (LInt 2)) (EVar "i")) (EBinOp "*" (ELit (LInt 10)) (EVar "i"))))) (ERangeList (ELit (LInt 0)) (EBinOp "-" (EVar "n") (ELit (LInt 1))) true)))
(DTypeSig false "evenMap" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int"))))
(DFunDef false "evenMap" ((PVar "n")) (EApp (EVar "M.fromList") (EApp (EVar "evenEntries") (EVar "n"))))
(DTypeSig false "evenEntriesAtLeast" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "evenEntriesAtLeast" ((PVar "n") (PVar "k")) (EApp (EApp (EVar "filter") (ELam ((PVar "entry")) (EBinOp ">=" (EApp (EVar "fst") (EVar "entry")) (EVar "k")))) (EApp (EVar "evenEntries") (EVar "n"))))
(DData Private "CountedKey" () ((variant "CountedKey" (ConPos (TyApp (TyCon "Ref") (TyCon "Int")) (TyCon "Int")))) ())
(DImpl false "Eq" ((TyCon "CountedKey")) () ((im "eq" ((PCon "CountedKey" PWild (PVar "a")) (PCon "CountedKey" PWild (PVar "b"))) (EBinOp "==" (EVar "a") (EVar "b")))))
(DImpl false "Ord" ((TyCon "CountedKey")) () ((im "compare" ((PCon "CountedKey" (PVar "calls") (PVar "a")) (PCon "CountedKey" PWild (PVar "b"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "compare") (EVar "a")) (EVar "b")))))))
(DTypeSig false "keyNumber" (TyFun (TyCon "CountedKey") (TyCon "Int")))
(DFunDef false "keyNumber" ((PCon "CountedKey" PWild (PVar "n"))) (EVar "n"))
(DTest false "map toSeq and toSeqFrom compare no keys until the first entry is requested" (EBlock (DoLet false false (PVar "calls") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "m") (EApp (EVar "M.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "i")) (ETuple (EApp (EApp (EVar "CountedKey") (EVar "calls")) (EVar "i")) (EVar "i")))) (ERangeList (ELit (LInt 0)) (ELit (LInt 1000)) true)))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "calls")) (ELit (LInt 0)))) (DoLet false false (PVar "whole") (EApp (EVar "M.toSeq") (EVar "m"))) (DoLet false false (PVar "fromMiddle") (EApp (EApp (EVar "M.toSeqFrom") (EApp (EApp (EVar "CountedKey") (EVar "calls")) (ELit (LInt 500)))) (EVar "m"))) (DoLet false false (PVar "builtCalls") (EUnOp "!" (EVar "calls"))) (DoLet false false (PVar "firstFrom") (EApp (EApp (EVar "map") (ELam ((PVar "entry")) (EApp (EVar "keyNumber") (EApp (EVar "fst") (EApp (EVar "fst") (EVar "entry")))))) (EApp (EVar "Q.next") (EVar "fromMiddle")))) (DoLet false false (PVar "fromCalls") (EUnOp "!" (EVar "calls"))) (DoLet false false (PVar "keys") (EApp (EApp (EVar "map") (ELam ((PVar "entry")) (EApp (EVar "keyNumber") (EApp (EVar "fst") (EVar "entry"))))) (EApp (EVar "toList") (EVar "whole")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EVar "builtCalls")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 500)))) (EVar "firstFrom")) (EApp (EApp (EVar "expectGreaterThan") (ELit (LInt 0))) (EVar "fromCalls")) (EApp (EApp (EVar "expectEqual") (ERangeList (ELit (LInt 0)) (ELit (LInt 1000)) true)) (EVar "keys")) (EApp (EApp (EVar "expectEqual") (EVar "fromCalls")) (EUnOp "!" (EVar "calls"))))))))
(DTest false "map toSeq walks the entries in ascending key order" (EBlock (DoLet false false (PVar "m") (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 3)) (ELit (LString "c"))) (ETuple (ELit (LInt 1)) (ELit (LString "a"))) (ETuple (ELit (LInt 2)) (ELit (LString "b"))) (ETuple (ELit (LInt 5)) (ELit (LString "e")))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 1)) (ELit (LString "a"))) (ETuple (ELit (LInt 2)) (ELit (LString "b"))) (ETuple (ELit (LInt 3)) (ELit (LString "c"))) (ETuple (ELit (LInt 5)) (ELit (LString "e"))))) (EApp (EVar "toList") (EApp (EVar "M.toSeq") (EVar "m")))) (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EVar "toList") (EApp (EVar "M.toSeq") (EApp (EVar "M.fromList") (EAnnot (EListLit) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String")))))))))))))
(DTest false "map toSeqFrom: present, absent, below every key and above every key" (EBlock (DoLet false false (PVar "m") (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 3)) (ELit (LString "c"))) (ETuple (ELit (LInt 1)) (ELit (LString "a"))) (ETuple (ELit (LInt 2)) (ELit (LString "b"))) (ETuple (ELit (LInt 5)) (ELit (LString "e")))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 2)) (ELit (LString "b"))) (ETuple (ELit (LInt 3)) (ELit (LString "c"))) (ETuple (ELit (LInt 5)) (ELit (LString "e"))))) (EApp (EVar "toList") (EApp (EApp (EVar "M.toSeqFrom") (ELit (LInt 2))) (EVar "m")))) (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 5)) (ELit (LString "e"))))) (EApp (EVar "toList") (EApp (EApp (EVar "M.toSeqFrom") (ELit (LInt 4))) (EVar "m")))) (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EVar "toList") (EApp (EApp (EVar "M.toSeqFrom") (ELit (LInt 9))) (EVar "m")))) (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 1)) (ELit (LString "a"))) (ETuple (ELit (LInt 2)) (ELit (LString "b"))) (ETuple (ELit (LInt 3)) (ELit (LString "c"))) (ETuple (ELit (LInt 5)) (ELit (LString "e"))))) (EApp (EVar "toList") (EApp (EApp (EVar "M.toSeqFrom") (ELit (LInt 0))) (EVar "m")))))))))
(DTest false "map toSeqFrom agrees with the even entries at or above the key on trees of 0 to 17 entries" (EApp (EVar "expectAll") (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EApp (EVar "expectAll") (EApp (EApp (EVar "map") (ELam ((PVar "k")) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "evenEntriesAtLeast") (EVar "n")) (EVar "k"))) (EApp (EVar "toList") (EApp (EApp (EVar "M.toSeqFrom") (EVar "k")) (EApp (EVar "evenMap") (EVar "n"))))))) (EListLit (EUnOp "-" (ELit (LInt 1))) (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)) (EBinOp "-" (EBinOp "*" (ELit (LInt 2)) (EVar "n")) (ELit (LInt 1))) (EBinOp "*" (ELit (LInt 2)) (EVar "n"))))))) (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 15)) (ELit (LInt 16)) (ELit (LInt 17))))))
(DTest false "map toSeq over a map of 100000 entries" (EBlock (DoLet false false (PVar "m") (EApp (EVar "M.unions") (EApp (EApp (EVar "tabulate") (EVar "big")) (ELam ((PVar "i")) (EApp (EApp (EVar "M.singleton") (EVar "i")) (EVar "i")))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "big")) (EApp (EVar "length") (EApp (EVar "M.toSeq") (EVar "m")))) (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 99998)) (ELit (LInt 99998))) (ETuple (ELit (LInt 99999)) (ELit (LInt 99999))))) (EApp (EVar "toList") (EApp (EApp (EVar "M.toSeqFrom") (EBinOp "-" (EVar "big") (ELit (LInt 2)))) (EVar "m")))) (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 0)) (ELit (LInt 0))) (ETuple (ELit (LInt 1)) (ELit (LInt 1))))) (EApp (EVar "toList") (EApp (EApp (EVar "Q.take") (ELit (LInt 2))) (EApp (EVar "M.toSeq") (EVar "m"))))))))))
(DProp false "map toSeq yields the entries that entries does" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBinOp "==" (EApp (EVar "toList") (EApp (EVar "M.toSeq") (EApp (EVar "M.fromList") (EVar "xs")))) (EApp (EVar "M.entries") (EApp (EVar "M.fromList") (EVar "xs")))))
(DProp false "map toSeqFrom yields the entries that entriesFrom does" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))) (pp "k" (TyCon "Int"))) (EBinOp "==" (EApp (EVar "toList") (EApp (EApp (EVar "M.toSeqFrom") (EVar "k")) (EApp (EVar "M.fromList") (EVar "xs")))) (EApp (EApp (EApp (EVar "M.entriesFrom") (EApp (EVar "Some") (EVar "k"))) (EVar "None")) (EApp (EVar "M.fromList") (EVar "xs")))))
(DTypeSig false "sameVerdicts" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int")) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int")) (TyCon "Expectation"))))
(DFunDef false "sameVerdicts" ((PVar "a") (PVar "b")) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "eq") (EApp (EVar "entries") (EVar "a"))) (EApp (EVar "entries") (EVar "b")))) (EBinOp "==" (EVar "a") (EVar "b"))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "compare") (EApp (EVar "entries") (EVar "a"))) (EApp (EVar "entries") (EVar "b")))) (EApp (EApp (EVar "compare") (EVar "a")) (EVar "b"))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "eq") (EApp (EVar "entries") (EVar "b"))) (EApp (EVar "entries") (EVar "a")))) (EBinOp "==" (EVar "b") (EVar "a"))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "compare") (EApp (EVar "entries") (EVar "b"))) (EApp (EVar "entries") (EVar "a")))) (EApp (EApp (EVar "compare") (EVar "b")) (EVar "a"))))))
(DTypeSig false "lockstepSizes" (TyApp (TyCon "List") (TyCon "Int")))
(DFunDef false "lockstepSizes" () (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 15)) (ELit (LInt 16)) (ELit (LInt 17)) (ELit (LInt 31)) (ELit (LInt 32)) (ELit (LInt 33)) (ELit (LInt 47)) (ELit (LInt 48)) (ELit (LInt 49)) (ELit (LInt 100))))
(DTest false "map Eq and Ord agree with the entry lists when equal, a prefix or a proper extension" (EApp (EVar "expectAll") (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EBlock (DoLet false false (PVar "a") (EApp (EVar "evenMap") (EVar "n"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "sameVerdicts") (EVar "a")) (EApp (EVar "M.fromList") (EApp (EVar "reverse") (EApp (EVar "entries") (EVar "a"))))) (EApp (EApp (EVar "sameVerdicts") (EVar "a")) (EApp (EVar "M.fromList") (EApp (EApp (EVar "take") (EBinOp "/" (EVar "n") (ELit (LInt 2)))) (EApp (EVar "entries") (EVar "a"))))) (EApp (EApp (EVar "sameVerdicts") (EVar "a")) (EApp (EApp (EApp (EVar "M.insert") (EBinOp "*" (ELit (LInt 2)) (EVar "n"))) (ELit (LInt 0))) (EVar "a"))) (EApp (EApp (EVar "sameVerdicts") (EVar "a")) (EApp (EVar "M.fromList") (EApp (EApp (EVar "take") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EApp (EVar "entries") (EVar "a"))))))))))) (EVar "lockstepSizes"))))
(DTest false "map Eq and Ord agree with the entry lists when one value or the first key differs" (EApp (EVar "expectAll") (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EBlock (DoLet false false (PVar "a") (EApp (EVar "evenMap") (EVar "n"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "sameVerdicts") (EVar "a")) (EApp (EApp (EApp (EVar "M.insert") (EBinOp "*" (ELit (LInt 2)) (EBinOp "-" (EVar "n") (ELit (LInt 1))))) (EUnOp "-" (ELit (LInt 1)))) (EVar "a"))) (EApp (EApp (EVar "sameVerdicts") (EVar "a")) (EApp (EApp (EApp (EVar "M.insert") (EBinOp "*" (ELit (LInt 2)) (EBinOp "-" (EVar "n") (ELit (LInt 1))))) (ELit (LInt 1000000))) (EVar "a"))) (EApp (EApp (EVar "sameVerdicts") (EVar "a")) (EApp (EApp (EApp (EVar "M.insert") (ELit (LInt 0))) (EUnOp "-" (ELit (LInt 1)))) (EVar "a"))) (EApp (EApp (EVar "sameVerdicts") (EVar "a")) (EApp (EApp (EApp (EVar "M.insert") (EUnOp "-" (ELit (LInt 2)))) (ELit (LInt 0))) (EApp (EApp (EVar "M.delete") (ELit (LInt 0))) (EVar "a")))) (EApp (EApp (EVar "sameVerdicts") (EVar "a")) (EApp (EApp (EApp (EVar "M.insert") (ELit (LInt 1))) (ELit (LInt 0))) (EApp (EApp (EVar "M.delete") (ELit (LInt 0))) (EVar "a")))))))))) (EVar "lockstepSizes"))))
(DTest false "map Eq and Ord of empty maps" (EBlock (DoLet false false (PVar "e") (EApp (EVar "M.fromList") (EAnnot (EListLit) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "e")) (EVar "e")) (EApp (EApp (EVar "expectEqual") (EVar "Eq")) (EApp (EApp (EVar "compare") (EVar "e")) (EVar "e"))) (EApp (EApp (EVar "expectEqual") (EVar "Lt")) (EApp (EApp (EVar "compare") (EVar "e")) (EApp (EApp (EVar "M.singleton") (ELit (LInt 1))) (ELit (LInt 1))))) (EApp (EApp (EVar "expectEqual") (EVar "Gt")) (EApp (EApp (EVar "compare") (EApp (EApp (EVar "M.singleton") (ELit (LInt 1))) (ELit (LInt 1)))) (EVar "e"))) (EApp (EApp (EVar "expectNotEqual") (EVar "e")) (EApp (EApp (EVar "M.singleton") (ELit (LInt 1))) (ELit (LInt 1)))))))))
(DTest false "map Eq and Ord of two maps of 100000 entries" (EBlock (DoLet false false (PVar "a") (EApp (EApp (EApp (EVar "Q.fold") (ELam ((PVar "acc") (PVar "i")) (EApp (EApp (EApp (EVar "M.insert") (EVar "i")) (EVar "i")) (EVar "acc")))) (EApp (EVar "M.fromList") (EListLit))) (EApp (EApp (EVar "Q.range") (ELit (LInt 0))) (EVar "big")))) (DoLet false false (PVar "b") (EApp (EVar "M.unions") (EApp (EApp (EVar "tabulate") (EVar "big")) (ELam ((PVar "i")) (EApp (EApp (EVar "M.singleton") (EVar "i")) (EVar "i")))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "a")) (EVar "b")) (EApp (EApp (EVar "expectEqual") (EVar "Eq")) (EApp (EApp (EVar "compare") (EVar "a")) (EVar "b"))))))))
(DProp false "map Eq agrees with the entry lists" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))) (pp "ys" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBinOp "==" (EBinOp "==" (EApp (EVar "M.fromList") (EVar "xs")) (EApp (EVar "M.fromList") (EVar "ys"))) (EBinOp "==" (EApp (EVar "entries") (EApp (EVar "M.fromList") (EVar "xs"))) (EApp (EVar "entries") (EApp (EVar "M.fromList") (EVar "ys"))))))
(DProp false "map Ord agrees with the entry lists" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))) (pp "ys" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBinOp "==" (EApp (EApp (EVar "compare") (EApp (EVar "M.fromList") (EVar "xs"))) (EApp (EVar "M.fromList") (EVar "ys"))) (EApp (EApp (EVar "compare") (EApp (EVar "entries") (EApp (EVar "M.fromList") (EVar "xs")))) (EApp (EVar "entries") (EApp (EVar "M.fromList") (EVar "ys"))))))
(DTypeSig false "agreesAfter" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int")) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int")) (TyCon "Bool"))))
(DFunDef false "agreesAfter" ((PVar "a") (PVar "b")) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EBinOp "==" (EVar "a") (EVar "b")) (EBinOp "==" (EApp (EVar "entries") (EVar "a")) (EApp (EVar "entries") (EVar "b")))) (EBinOp "==" (EApp (EApp (EVar "compare") (EVar "a")) (EVar "b")) (EApp (EApp (EVar "compare") (EApp (EVar "entries") (EVar "a"))) (EApp (EVar "entries") (EVar "b"))))) (EBinOp "==" (EApp (EApp (EVar "compare") (EVar "b")) (EVar "a")) (EApp (EApp (EVar "compare") (EApp (EVar "entries") (EVar "b"))) (EApp (EVar "entries") (EVar "a"))))))
(DProp false "map Eq and Ord agree with the entry lists after one insert" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))) (pp "k" (TyCon "Int")) (pp "v" (TyCon "Int"))) (EBlock (DoLet false false (PVar "a") (EApp (EVar "M.fromList") (EVar "xs"))) (DoExpr (EApp (EApp (EVar "agreesAfter") (EVar "a")) (EApp (EApp (EApp (EVar "M.insert") (EVar "k")) (EVar "v")) (EVar "a"))))))
(DProp false "map Eq and Ord agree with the entry lists on a prefix" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))) (pp "n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "a") (EApp (EVar "M.fromList") (EVar "xs"))) (DoExpr (EApp (EApp (EVar "agreesAfter") (EVar "a")) (EApp (EVar "M.fromList") (EApp (EApp (EVar "take") (EVar "n")) (EApp (EVar "entries") (EVar "a"))))))))
(DTypeSig false "combinedKeys" (TyFun (TyFun (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect ("Clock") None (TyCon "Int")))) (TyEffect ("Clock") None (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int")))) (TyEffect ("Clock") None (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "combinedKeys" ((PVar "walk")) (EBlock (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false true (PVar "noting") (ELam ((PVar "k")) (ELam ((PVar "v")) (EBlock (DoExpr (EApp (EVar "sleepMs") (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "k") (EUnOp "!" (EVar "seen"))))) (DoExpr (EBinOp "+" (EVar "k") (EVar "v"))))))) (DoLet false false PWild (EApp (EVar "walk") (EVar "noting"))) (DoExpr (EApp (EVar "reverse") (EUnOp "!" (EVar "seen"))))))
(DTypeSig false "keyed" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int"))))
(DFunDef false "keyed" ((PVar "ks")) (EApp (EVar "M.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "k")) (ETuple (EVar "k") (EVar "k")))) (EVar "ks"))))
(DTest false "unionWith runs its function once per shared key, in ascending key order" (EBlock (DoLet false false (PVar "evens") (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "*" (ELit (LInt 2)) (EVar "$sec$s")))) (ERangeList (ELit (LInt 1)) (ELit (LInt 200)) true))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "evens")) (EApp (EVar "combinedKeys") (ELam ((PVar "f")) (EApp (EApp (EApp (EVar "M.unionWith") (EVar "f")) (EApp (EVar "keyed") (ERangeList (ELit (LInt 1)) (ELit (LInt 400)) true))) (EApp (EVar "keyed") (EVar "evens")))))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 100)) (ELit (LInt 200)) (ELit (LInt 300)))) (EApp (EVar "combinedKeys") (ELam ((PVar "f")) (EApp (EApp (EApp (EVar "M.unionWith") (EVar "f")) (EApp (EVar "keyed") (ERangeList (ELit (LInt 1)) (ELit (LInt 400)) true))) (EApp (EVar "keyed") (EListLit (ELit (LInt 300)) (ELit (LInt 100)) (ELit (LInt 200)) (ELit (LInt 999)))))))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 100)) (ELit (LInt 200)) (ELit (LInt 300)))) (EApp (EVar "combinedKeys") (ELam ((PVar "f")) (EApp (EApp (EApp (EVar "M.unionWith") (EVar "f")) (EApp (EVar "keyed") (EListLit (ELit (LInt 300)) (ELit (LInt 100)) (ELit (LInt 200)) (ELit (LInt 999))))) (EApp (EVar "keyed") (ERangeList (ELit (LInt 1)) (ELit (LInt 400)) true)))))))))))
(DTest false "intersectionWith runs its function once per shared key, in ascending key order" (EBlock (DoLet false false (PVar "evens") (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "*" (ELit (LInt 2)) (EVar "$sec$s")))) (ERangeList (ELit (LInt 1)) (ELit (LInt 200)) true))) (DoExpr (EApp (EApp (EVar "expectEqual") (EVar "evens")) (EApp (EVar "combinedKeys") (ELam ((PVar "f")) (EApp (EApp (EApp (EVar "M.intersectionWith") (EVar "f")) (EApp (EVar "keyed") (ERangeList (ELit (LInt 1)) (ELit (LInt 400)) true))) (EApp (EVar "keyed") (EVar "evens")))))))))
(DTest false "insertWith and adjust run an effectful function once, on the stored value" (EBlock (DoLet false false (PVar "calls") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false true (PVar "noting") (ELam ((PVar "v")) (EBlock (DoExpr (EApp (EVar "sleepMs") (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "::" (EVar "v") (EUnOp "!" (EVar "calls"))))) (DoExpr (EBinOp "+" (EVar "v") (ELit (LInt 1))))))) (DoLet false false (PVar "m") (EApp (EApp (EApp (EVar "M.adjust") (EVar "noting")) (ELit (LInt 1))) (EApp (EApp (EApp (EApp (EVar "M.insertWith") (ELam ((PVar "new") (PVar "old")) (EBinOp "+" (EApp (EVar "noting") (EVar "old")) (EVar "new")))) (ELit (LInt 1))) (ELit (LInt 5))) (EApp (EVar "keyed") (EListLit (ELit (LInt 1))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 8)))) (EListLit (ELit (LInt 7)) (ELit (LInt 1))))) (ETuple (EApp (EVar "entries") (EVar "m")) (EUnOp "!" (EVar "calls")))))))
(DTest false "countOn and groupOn call the key function once per element, in list order" (EBlock (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false true (PVar "key") (ELam ((PVar "x")) (EBlock (DoExpr (EApp (EVar "sleepMs") (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "seen"))))) (DoExpr (EBinOp "%" (EVar "x") (ELit (LInt 2))))))) (DoLet false false (PVar "counted") (EApp (EApp (EVar "countOn") (EVar "key")) (EListLit (ELit (LInt 5)) (ELit (LInt 4)) (ELit (LInt 1))))) (DoLet false false (PVar "grouped") (EApp (EApp (EVar "groupOn") (EVar "key")) (EListLit (ELit (LInt 2)) (ELit (LInt 3))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ETuple (ELit (LInt 0)) (ELit (LInt 1))) (ETuple (ELit (LInt 1)) (ELit (LInt 2)))) (EListLit (ETuple (ELit (LInt 0)) (EListLit (ELit (LInt 2)))) (ETuple (ELit (LInt 1)) (EListLit (ELit (LInt 3))))) (EListLit (ELit (LInt 5)) (ELit (LInt 4)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (ETuple (EApp (EVar "entries") (EVar "counted")) (EApp (EVar "entries") (EVar "grouped")) (EApp (EVar "reverse") (EUnOp "!" (EVar "seen"))))))))
(DTest false "alter inserts, changes and deletes through one function" (EBlock (DoLet false false (PVar "m") (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10))) (ETuple (ELit (LInt 2)) (ELit (LInt 20)))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10))) (ETuple (ELit (LInt 2)) (ELit (LInt 20))) (ETuple (ELit (LInt 3)) (ELit (LInt 0)))) (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 11))) (ETuple (ELit (LInt 2)) (ELit (LInt 20)))) (EListLit (ETuple (ELit (LInt 2)) (ELit (LInt 20)))))) (ETuple (EApp (EVar "entries") (EApp (EApp (EApp (EVar "M.alter") (ELam (PWild) (EApp (EVar "Some") (ELit (LInt 0))))) (ELit (LInt 3))) (EVar "m"))) (EApp (EVar "entries") (EApp (EApp (EApp (EVar "M.alter") (ELam ((PVar "o")) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (ELit (LInt 1))))) (EVar "o")))) (ELit (LInt 1))) (EVar "m"))) (EApp (EVar "entries") (EApp (EApp (EApp (EVar "M.alter") (ELam (PWild) (EVar "None"))) (ELit (LInt 1))) (EVar "m"))))))))
(DTest false "alter on an empty map and on an absent key with None leaves the map alone" (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ETuple (ELit (LInt 5)) (ELit (LInt 1)))) (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10)))))) (ETuple (EApp (EVar "entries") (EApp (EApp (EApp (EVar "M.alter") (ELam (PWild) (EApp (EVar "Some") (ELit (LInt 1))))) (ELit (LInt 5))) (EApp (EVar "M.fromList") (EListLit)))) (EApp (EVar "entries") (EApp (EApp (EApp (EVar "M.alter") (ELam (PWild) (EVar "None"))) (ELit (LInt 9))) (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10))))))))))
(DTest false "alter calls the function once, with the old value or None" (EBlock (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Int")))))) (DoLet false true (PVar "step") (ELam ((PVar "o")) (EBlock (DoExpr (EApp (EVar "sleepMs") (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "o") (EUnOp "!" (EVar "seen"))))) (DoExpr (EVar "o"))))) (DoLet false false (PVar "m") (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10)))))) (DoLet false false (PVar "a") (EApp (EApp (EApp (EVar "M.alter") (EVar "step")) (ELit (LInt 1))) (EVar "m"))) (DoLet false false (PVar "b") (EApp (EApp (EApp (EVar "M.alter") (EVar "step")) (ELit (LInt 2))) (EVar "m"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10)))) (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10)))) (EListLit (EVar "None") (EApp (EVar "Some") (ELit (LInt 10)))))) (ETuple (EApp (EVar "entries") (EVar "a")) (EApp (EVar "entries") (EVar "b")) (EUnOp "!" (EVar "seen")))))))
(DProp false "alter keeps the map well formed and agrees with insert and delete" ((pp "k" (TyCon "Int")) (pp "v" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "m") (EApp (EVar "M.fromList") (EVar "xs"))) (DoLet false false (PVar "ins") (EApp (EApp (EApp (EVar "M.alter") (ELam (PWild) (EApp (EVar "Some") (EVar "v")))) (EVar "k")) (EVar "m"))) (DoLet false false (PVar "del") (EApp (EApp (EApp (EVar "M.alter") (ELam (PWild) (EVar "None"))) (EVar "k")) (EVar "m"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "M.wellFormed") (EVar "ins")) (EApp (EVar "M.wellFormed") (EVar "del"))) (EBinOp "==" (EApp (EVar "entries") (EVar "ins")) (EApp (EVar "entries") (EApp (EApp (EApp (EVar "M.insert") (EVar "k")) (EVar "v")) (EVar "m"))))) (EBinOp "==" (EApp (EVar "entries") (EVar "del")) (EApp (EVar "entries") (EApp (EApp (EVar "M.delete") (EVar "k")) (EVar "m"))))))))
(DTest false "mapKeys of an empty map is empty" (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EVar "entries") (EApp (EApp (EVar "M.mapKeys") (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (ELit (LInt 1))))) (EAnnot (EApp (EVar "M.fromList") (EListLit)) (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int")))))))
(DTest false "mapKeys renames every key" (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 11)) (ELit (LString "a"))) (ETuple (ELit (LInt 12)) (ELit (LString "b"))))) (EApp (EVar "entries") (EApp (EApp (EVar "M.mapKeys") (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (ELit (LInt 10))))) (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LString "a"))) (ETuple (ELit (LInt 2)) (ELit (LString "b")))))))))
(DTest false "mapKeys keeps the value of the greater original key when two keys collide" (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 0)) (ELit (LString "b"))) (ETuple (ELit (LInt 1)) (ELit (LString "d"))))) (EApp (EVar "entries") (EApp (EApp (EVar "M.mapKeys") (ELam ((PVar "$sec$s")) (EBinOp "/" (EVar "$sec$s") (ELit (LInt 2))))) (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 0)) (ELit (LString "a"))) (ETuple (ELit (LInt 1)) (ELit (LString "b"))) (ETuple (ELit (LInt 2)) (ELit (LString "c"))) (ETuple (ELit (LInt 3)) (ELit (LString "d")))))))))
(DTest false "mapKeys with a decreasing function still yields an ordered map" (EBlock (DoLet false false (PVar "got") (EApp (EApp (EVar "M.mapKeys") (ELam ((PVar "$sec$s")) (EBinOp "-" (ELit (LInt 0)) (EVar "$sec$s")))) (EApp (EVar "M.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "i")) (ETuple (EVar "i") (EVar "i")))) (ERangeList (ELit (LInt 1)) (ELit (LInt 40)) true))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "True") (EListLit (EUnOp "-" (ELit (LInt 40))) (EUnOp "-" (ELit (LInt 39))) (EUnOp "-" (ELit (LInt 38)))))) (ETuple (EApp (EVar "M.wellFormed") (EVar "got")) (EApp (EApp (EVar "take") (ELit (LInt 3))) (EApp (EVar "M.keys") (EVar "got"))))))))
(DTest false "mapKeys runs its function once per entry, in ascending key order" (EBlock (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false true (PVar "rename") (ELam ((PVar "k")) (EBlock (DoExpr (EApp (EVar "sleepMs") (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "k") (EUnOp "!" (EVar "seen"))))) (DoExpr (EBinOp "%" (EVar "k") (ELit (LInt 2))))))) (DoLet false false (PVar "got") (EApp (EApp (EVar "M.mapKeys") (EVar "rename")) (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 3)) (ELit (LString "c"))) (ETuple (ELit (LInt 1)) (ELit (LString "a"))) (ETuple (ELit (LInt 2)) (ELit (LString "b"))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ETuple (ELit (LInt 0)) (ELit (LString "b"))) (ETuple (ELit (LInt 1)) (ELit (LString "c")))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (ETuple (EApp (EVar "entries") (EVar "got")) (EApp (EVar "reverse") (EUnOp "!" (EVar "seen"))))))))
(DProp false "mapKeys keeps the map well formed and sorted" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "got") (EApp (EApp (EVar "M.mapKeys") (ELam ((PVar "k")) (EBinOp "%" (EVar "k") (ELit (LInt 5))))) (EApp (EVar "M.fromList") (EVar "xs")))) (DoExpr (EBinOp "&&" (EApp (EVar "M.wellFormed") (EVar "got")) (EBinOp "<=" (EApp (EVar "M.size") (EVar "got")) (ELit (LInt 9)))))))
(DTest false "partition of an empty map is two empty maps" (EBlock (DoLet false false (PTuple (PVar "a") (PVar "b")) (EApp (EApp (EVar "M.partition") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 0))))) (EAnnot (EApp (EVar "M.fromList") (EListLit)) (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit) (EListLit))) (ETuple (EApp (EVar "entries") (EVar "a")) (EApp (EVar "entries") (EVar "b")))))))
(DTest false "partition of a single entry puts it on the side the predicate names" (EBlock (DoLet false false (PVar "one") (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 5)))))) (DoLet false false (PTuple (PVar "yes") (PVar "no")) (EApp (EApp (EVar "M.partition") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 0))))) (EVar "one"))) (DoLet false false (PTuple (PVar "yes2") (PVar "no2")) (EApp (EApp (EVar "M.partition") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 9))))) (EVar "one"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 5)))) (EListLit) (EListLit) (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 5)))))) (ETuple (EApp (EVar "entries") (EVar "yes")) (EApp (EVar "entries") (EVar "no")) (EApp (EVar "entries") (EVar "yes2")) (EApp (EVar "entries") (EVar "no2")))))))
(DTest false "partition splits the entries by value" (EBlock (DoLet false false (PTuple (PVar "yes") (PVar "no")) (EApp (EApp (EVar "M.partition") (EVar "isEven")) (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10))) (ETuple (ELit (LInt 2)) (ELit (LInt 11))) (ETuple (ELit (LInt 3)) (ELit (LInt 12))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10))) (ETuple (ELit (LInt 3)) (ELit (LInt 12)))) (EListLit (ETuple (ELit (LInt 2)) (ELit (LInt 11)))))) (ETuple (EApp (EVar "entries") (EVar "yes")) (EApp (EVar "entries") (EVar "no")))))))
(DTest false "partitionWithKey splits the entries by key and value" (EBlock (DoLet false false (PTuple (PVar "yes") (PVar "no")) (EApp (EApp (EVar "M.partitionWithKey") (ELam ((PVar "k") (PVar "v")) (EBinOp ">" (EBinOp "+" (EVar "k") (EVar "v")) (ELit (LInt 12))))) (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10))) (ETuple (ELit (LInt 2)) (ELit (LInt 11))) (ETuple (ELit (LInt 3)) (ELit (LInt 12))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ETuple (ELit (LInt 2)) (ELit (LInt 11))) (ETuple (ELit (LInt 3)) (ELit (LInt 12)))) (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10)))))) (ETuple (EApp (EVar "entries") (EVar "yes")) (EApp (EVar "entries") (EVar "no")))))))
(DTest false "partitionWithKey runs its predicate once per entry, in ascending key order" (EBlock (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false true (PVar "p") (ELam ((PVar "k")) (ELam (PWild) (EBlock (DoExpr (EApp (EVar "sleepMs") (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "k") (EUnOp "!" (EVar "seen"))))) (DoExpr (EBinOp ">" (EVar "k") (ELit (LInt 2)))))))) (DoLet false false (PTuple (PVar "yes") (PVar "no")) (EApp (EApp (EVar "M.partitionWithKey") (EVar "p")) (EApp (EVar "M.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "i")) (ETuple (EVar "i") (EVar "i")))) (EListLit (ELit (LInt 4)) (ELit (LInt 1)) (ELit (LInt 3)) (ELit (LInt 2))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ELit (LInt 3)) (ELit (LInt 4))) (EListLit (ELit (LInt 1)) (ELit (LInt 2))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4))))) (ETuple (EApp (EVar "M.keys") (EVar "yes")) (EApp (EVar "M.keys") (EVar "no")) (EApp (EVar "reverse") (EUnOp "!" (EVar "seen"))))))))
(DProp false "partition halves are well formed and agree with filter" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "m") (EApp (EVar "M.fromList") (EVar "xs"))) (DoLet false false (PTuple (PVar "yes") (PVar "no")) (EApp (EApp (EVar "M.partition") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 0))))) (EVar "m"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "M.wellFormed") (EVar "yes")) (EApp (EVar "M.wellFormed") (EVar "no"))) (EBinOp "==" (EApp (EVar "entries") (EVar "yes")) (EApp (EVar "entries") (EApp (EApp (EVar "M.filterWithKey") (ELam (PWild (PVar "v")) (EBinOp ">" (EVar "v") (ELit (LInt 0))))) (EVar "m"))))) (EBinOp "==" (EApp (EVar "entries") (EVar "no")) (EApp (EVar "entries") (EApp (EApp (EVar "M.filterWithKey") (ELam (PWild (PVar "v")) (EApp (EVar "not") (EBinOp ">" (EVar "v") (ELit (LInt 0)))))) (EVar "m"))))) (EBinOp "==" (EBinOp "+" (EApp (EVar "M.size") (EVar "yes")) (EApp (EVar "M.size") (EVar "no"))) (EApp (EVar "M.size") (EVar "m")))))))
(DTest false "fromListWith of an empty list is empty" (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EVar "entries") (EApp (EApp (EVar "M.fromListWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))) (EAnnot (EListLit) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))))))
(DTest false "fromListWith of a single pair is that pair" (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 7))))) (EApp (EVar "entries") (EApp (EApp (EVar "M.fromListWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))) (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 7))))))))
(DTest false "fromListWith gives the function the later value first, as insertWith does" (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LString "a")) (ELit (LString "zyx"))) (ETuple (ELit (LString "b")) (ELit (LString "w"))))) (EApp (EVar "entries") (EApp (EApp (EVar "M.fromListWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "++" (EVar "$sec$a") (EVar "$sec$b")))) (EListLit (ETuple (ELit (LString "a")) (ELit (LString "x"))) (ETuple (ELit (LString "b")) (ELit (LString "w"))) (ETuple (ELit (LString "a")) (ELit (LString "y"))) (ETuple (ELit (LString "a")) (ELit (LString "z"))))))))
(DProp false "fromListWith agrees with a fold of insertWith and stays well formed" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "got") (EApp (EApp (EVar "M.fromListWith") (ELam ((PVar "n") (PVar "o")) (EBinOp "-" (EBinOp "*" (EVar "n") (ELit (LInt 3))) (EVar "o")))) (EVar "xs"))) (DoLet false false (PVar "model") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PTuple (PVar "k") (PVar "v"))) (EApp (EApp (EApp (EApp (EVar "M.insertWith") (ELam ((PVar "n") (PVar "o")) (EBinOp "-" (EBinOp "*" (EVar "n") (ELit (LInt 3))) (EVar "o")))) (EVar "k")) (EVar "v")) (EVar "m")))) (EVar "M.empty")) (EVar "xs"))) (DoExpr (EBinOp "&&" (EApp (EVar "M.wellFormed") (EVar "got")) (EBinOp "==" (EApp (EVar "entries") (EVar "got")) (EApp (EVar "entries") (EVar "model")))))))
(DTest false "split of an empty map is two empty maps and None" (EBlock (DoLet false false (PTuple (PVar "below") (PVar "found") (PVar "above")) (EApp (EApp (EVar "M.split") (ELit (LInt 1))) (EAnnot (EApp (EVar "M.fromList") (EListLit)) (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit) (EVar "None") (EListLit))) (ETuple (EApp (EVar "entries") (EVar "below")) (EVar "found") (EApp (EVar "entries") (EVar "above")))))))
(DTest false "split around a present key returns its value" (EBlock (DoLet false false (PTuple (PVar "below") (PVar "found") (PVar "above")) (EApp (EApp (EVar "M.split") (ELit (LInt 2))) (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LString "a"))) (ETuple (ELit (LInt 2)) (ELit (LString "b"))) (ETuple (ELit (LInt 3)) (ELit (LString "c"))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ETuple (ELit (LInt 1)) (ELit (LString "a")))) (EApp (EVar "Some") (ELit (LString "b"))) (EListLit (ETuple (ELit (LInt 3)) (ELit (LString "c")))))) (ETuple (EApp (EVar "entries") (EVar "below")) (EVar "found") (EApp (EVar "entries") (EVar "above")))))))
(DTest false "split around an absent key keeps every entry" (EBlock (DoLet false false (PTuple (PVar "below") (PVar "found") (PVar "above")) (EApp (EApp (EVar "M.split") (ELit (LInt 2))) (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LString "a"))) (ETuple (ELit (LInt 3)) (ELit (LString "c"))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ETuple (ELit (LInt 1)) (ELit (LString "a")))) (EVar "None") (EListLit (ETuple (ELit (LInt 3)) (ELit (LString "c")))))) (ETuple (EApp (EVar "entries") (EVar "below")) (EVar "found") (EApp (EVar "entries") (EVar "above")))))))
(DProp false "split halves are well formed and partition around the key" ((pp "k" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "m") (EApp (EVar "M.fromList") (EVar "xs"))) (DoLet false false (PTuple (PVar "below") (PVar "found") (PVar "above")) (EApp (EApp (EVar "M.split") (EVar "k")) (EVar "m"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "M.wellFormed") (EVar "below")) (EApp (EVar "M.wellFormed") (EVar "above"))) (EApp (EApp (EVar "eq") (EVar "found")) (EApp (EApp (EVar "M.get") (EVar "k")) (EVar "m")))) (EApp (EApp (EVar "all") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (EVar "k")))) (EApp (EVar "M.keys") (EVar "below")))) (EApp (EApp (EVar "all") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (EVar "k")))) (EApp (EVar "M.keys") (EVar "above")))) (EBinOp "==" (EBinOp "+" (EBinOp "+" (EApp (EVar "M.size") (EVar "below")) (EApp (EVar "M.size") (EVar "above"))) (EIf (EApp (EVar "isSome") (EVar "found")) (ELit (LInt 1)) (ELit (LInt 0)))) (EApp (EVar "M.size") (EVar "m")))))))
(DTest false "neighbour lookups on an empty map are None" (EBlock (DoLet false false (PVar "m") (EAnnot (EApp (EVar "M.fromList") (EListLit)) (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EVar "None") (EVar "None") (EVar "None"))) (ETuple (EApp (EApp (EVar "M.getBelow") (ELit (LInt 1))) (EVar "m")) (EApp (EApp (EVar "M.getAtMost") (ELit (LInt 1))) (EVar "m")) (EApp (EApp (EVar "M.getAtLeast") (ELit (LInt 1))) (EVar "m")) (EApp (EApp (EVar "M.getAbove") (ELit (LInt 1))) (EVar "m")))))))
(DTest false "neighbour lookups on a single entry" (EBlock (DoLet false false (PVar "m") (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 5)) (ELit (LString "e")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (EVar "None") (EVar "None") (EApp (EVar "Some") (ETuple (ELit (LInt 5)) (ELit (LString "e")))) (EApp (EVar "Some") (ETuple (ELit (LInt 5)) (ELit (LString "e"))))) (EListLit (EApp (EVar "Some") (ETuple (ELit (LInt 5)) (ELit (LString "e")))) (EApp (EVar "Some") (ETuple (ELit (LInt 5)) (ELit (LString "e")))) (EApp (EVar "Some") (ETuple (ELit (LInt 5)) (ELit (LString "e")))) (EVar "None")))) (ETuple (EListLit (EApp (EApp (EVar "M.getBelow") (ELit (LInt 5))) (EVar "m")) (EApp (EApp (EVar "M.getBelow") (ELit (LInt 1))) (EVar "m")) (EApp (EApp (EVar "M.getAtMost") (ELit (LInt 5))) (EVar "m")) (EApp (EApp (EVar "M.getAtMost") (ELit (LInt 9))) (EVar "m"))) (EListLit (EApp (EApp (EVar "M.getAtLeast") (ELit (LInt 5))) (EVar "m")) (EApp (EApp (EVar "M.getAtLeast") (ELit (LInt 1))) (EVar "m")) (EApp (EApp (EVar "M.getAbove") (ELit (LInt 1))) (EVar "m")) (EApp (EApp (EVar "M.getAbove") (ELit (LInt 5))) (EVar "m"))))))))
(DTest false "neighbour lookups distinguish a present key from an absent one" (EBlock (DoLet false false (PVar "m") (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LString "a"))) (ETuple (ELit (LInt 3)) (ELit (LString "c"))) (ETuple (ELit (LInt 5)) (ELit (LString "e")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Some") (ETuple (ELit (LInt 1)) (ELit (LString "a")))) (EApp (EVar "Some") (ETuple (ELit (LInt 3)) (ELit (LString "c")))) (EApp (EVar "Some") (ETuple (ELit (LInt 3)) (ELit (LString "c")))) (EApp (EVar "Some") (ETuple (ELit (LInt 3)) (ELit (LString "c")))) (EApp (EVar "Some") (ETuple (ELit (LInt 3)) (ELit (LString "c")))) (EApp (EVar "Some") (ETuple (ELit (LInt 5)) (ELit (LString "e")))) (EApp (EVar "Some") (ETuple (ELit (LInt 5)) (ELit (LString "e")))) (EApp (EVar "Some") (ETuple (ELit (LInt 5)) (ELit (LString "e")))))) (EListLit (EApp (EApp (EVar "M.getBelow") (ELit (LInt 3))) (EVar "m")) (EApp (EApp (EVar "M.getBelow") (ELit (LInt 4))) (EVar "m")) (EApp (EApp (EVar "M.getAtMost") (ELit (LInt 3))) (EVar "m")) (EApp (EApp (EVar "M.getAtMost") (ELit (LInt 4))) (EVar "m")) (EApp (EApp (EVar "M.getAtLeast") (ELit (LInt 3))) (EVar "m")) (EApp (EApp (EVar "M.getAtLeast") (ELit (LInt 4))) (EVar "m")) (EApp (EApp (EVar "M.getAbove") (ELit (LInt 3))) (EVar "m")) (EApp (EApp (EVar "M.getAbove") (ELit (LInt 4))) (EVar "m")))))))
(DTest false "neighbour lookups past either end are None or the extreme entry" (EBlock (DoLet false false (PVar "m") (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LString "a"))) (ETuple (ELit (LInt 3)) (ELit (LString "c")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EApp (EVar "Some") (ETuple (ELit (LInt 3)) (ELit (LString "c")))) (EApp (EVar "Some") (ETuple (ELit (LInt 1)) (ELit (LString "a")))) (EVar "None"))) (ETuple (EApp (EApp (EVar "M.getBelow") (ELit (LInt 1))) (EVar "m")) (EApp (EApp (EVar "M.getBelow") (ELit (LInt 9))) (EVar "m")) (EApp (EApp (EVar "M.getAbove") (ELit (LInt 0))) (EVar "m")) (EApp (EApp (EVar "M.getAbove") (ELit (LInt 3))) (EVar "m")))))))
(DProp false "neighbour lookups agree with the entry list" ((pp "k" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "m") (EApp (EVar "M.fromList") (EVar "xs"))) (DoLet false false (PVar "es") (EApp (EVar "entries") (EVar "m"))) (DoLet false false (PVar "lastOf") (ELam ((PVar "ys")) (EMatch (EApp (EVar "reverse") (EVar "ys")) (arm (PList) () (EVar "None")) (arm (PCons (PVar "y") PWild) () (EApp (EVar "Some") (EVar "y")))))) (DoLet false false (PVar "firstOf") (ELam ((PVar "ys")) (EMatch (EVar "ys") (arm (PList) () (EVar "None")) (arm (PCons (PVar "y") PWild) () (EApp (EVar "Some") (EVar "y")))))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "eq") (EApp (EApp (EVar "M.getBelow") (EVar "k")) (EVar "m"))) (EApp (EVar "lastOf") (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "a") PWild)) (EBinOp "<" (EVar "a") (EVar "k")))) (EVar "es")))) (EApp (EApp (EVar "eq") (EApp (EApp (EVar "M.getAtMost") (EVar "k")) (EVar "m"))) (EApp (EVar "lastOf") (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "a") PWild)) (EBinOp "<=" (EVar "a") (EVar "k")))) (EVar "es"))))) (EApp (EApp (EVar "eq") (EApp (EApp (EVar "M.getAtLeast") (EVar "k")) (EVar "m"))) (EApp (EVar "firstOf") (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "a") PWild)) (EBinOp ">=" (EVar "a") (EVar "k")))) (EVar "es"))))) (EApp (EApp (EVar "eq") (EApp (EApp (EVar "M.getAbove") (EVar "k")) (EVar "m"))) (EApp (EVar "firstOf") (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "a") PWild)) (EBinOp ">" (EVar "a") (EVar "k")))) (EVar "es"))))))))
(DTest false "restrictKeys and withoutKeys on an empty map are empty" (EBlock (DoLet false false (PVar "m") (EAnnot (EApp (EVar "M.fromList") (EListLit)) (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit) (EListLit))) (ETuple (EApp (EVar "entries") (EApp (EApp (EVar "M.restrictKeys") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2))))) (EVar "m"))) (EApp (EVar "entries") (EApp (EApp (EVar "M.withoutKeys") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2))))) (EVar "m"))))))))
(DTest false "restrictKeys with an empty set is empty and withoutKeys with an empty set is the map" (EBlock (DoLet false false (PVar "m") (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LString "a"))) (ETuple (ELit (LInt 2)) (ELit (LString "b")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit) (EListLit (ETuple (ELit (LInt 1)) (ELit (LString "a"))) (ETuple (ELit (LInt 2)) (ELit (LString "b")))))) (ETuple (EApp (EVar "entries") (EApp (EApp (EVar "M.restrictKeys") (EAnnot (EApp (EVar "S.fromList") (EListLit)) (TyApp (TyCon "S.Set") (TyCon "Int")))) (EVar "m"))) (EApp (EVar "entries") (EApp (EApp (EVar "M.withoutKeys") (EAnnot (EApp (EVar "S.fromList") (EListLit)) (TyApp (TyCon "S.Set") (TyCon "Int")))) (EVar "m"))))))))
(DTest false "restrictKeys keeps only the keys in the set, ignoring set elements the map lacks" (EBlock (DoLet false false (PVar "m") (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LString "a"))) (ETuple (ELit (LInt 2)) (ELit (LString "b"))) (ETuple (ELit (LInt 3)) (ELit (LString "c")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 1)) (ELit (LString "a"))) (ETuple (ELit (LInt 3)) (ELit (LString "c"))))) (EApp (EVar "entries") (EApp (EApp (EVar "M.restrictKeys") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 3)) (ELit (LInt 9)) (ELit (LInt 1))))) (EVar "m")))))))
(DTest false "withoutKeys drops the keys in the set, ignoring set elements the map lacks" (EBlock (DoLet false false (PVar "m") (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LString "a"))) (ETuple (ELit (LInt 2)) (ELit (LString "b"))) (ETuple (ELit (LInt 3)) (ELit (LString "c")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 2)) (ELit (LString "b"))))) (EApp (EVar "entries") (EApp (EApp (EVar "M.withoutKeys") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 3)) (ELit (LInt 9)) (ELit (LInt 1))))) (EVar "m")))))))
(DTest false "restrictKeys and withoutKeys take a list, repeated keys included" (EBlock (DoLet false false (PVar "m") (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LString "a"))) (ETuple (ELit (LInt 2)) (ELit (LString "b"))) (ETuple (ELit (LInt 3)) (ELit (LString "c")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ETuple (ELit (LInt 1)) (ELit (LString "a"))) (ETuple (ELit (LInt 3)) (ELit (LString "c")))) (EListLit (ETuple (ELit (LInt 2)) (ELit (LString "b")))))) (ETuple (EApp (EVar "entries") (EApp (EApp (EVar "M.restrictKeys") (EListLit (ELit (LInt 3)) (ELit (LInt 1)) (ELit (LInt 3)))) (EVar "m"))) (EApp (EVar "entries") (EApp (EApp (EVar "M.withoutKeys") (EListLit (ELit (LInt 3)) (ELit (LInt 1)) (ELit (LInt 3)))) (EVar "m"))))))))
(DProp false "restrictKeys and withoutKeys split a map and stay well formed" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))) (pp "ks" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "m") (EApp (EVar "M.fromList") (EVar "xs"))) (DoLet false false (PVar "s") (EApp (EVar "S.fromList") (EVar "ks"))) (DoLet false false (PVar "kept") (EApp (EApp (EVar "M.restrictKeys") (EVar "s")) (EVar "m"))) (DoLet false false (PVar "dropped") (EApp (EApp (EVar "M.withoutKeys") (EVar "s")) (EVar "m"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "M.wellFormed") (EVar "kept")) (EApp (EVar "M.wellFormed") (EVar "dropped"))) (EBinOp "==" (EApp (EVar "entries") (EVar "kept")) (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "k") PWild)) (EApp (EApp (EVar "S.has") (EVar "k")) (EVar "s")))) (EApp (EVar "entries") (EVar "m"))))) (EBinOp "==" (EApp (EVar "entries") (EVar "dropped")) (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "k") PWild)) (EApp (EVar "not") (EApp (EApp (EVar "S.has") (EVar "k")) (EVar "s"))))) (EApp (EVar "entries") (EVar "m"))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("list") ((mem "reverse" false) (mem "take" false))))
(DUse false (UseGroup ("map") ((mem "countOn" false) (mem "entries" false) (mem "groupOn" false))))
(DUse false (UseGroup ("test") ((mem "Expectation" false) (mem "expectAll" false) (mem "expectEqual" false) (mem "expectGreaterThan" false) (mem "expectNotEqual" false) (mem "expectTrue" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseAlias ("hash_map") "HM"))
(DUse false (UseAlias ("seq") "Q"))
(DUse false (UseAlias ("set") "S"))
(DData Private "Opaque" () ((variant "Opaque" (ConPos (TyCon "Int")))) ())
(DTypeSig false "emptyOf" (TyFun (TyApp (TyCon "List") (TyVar "k")) (TyApp (TyApp (TyCon "M.Map") (TyVar "k")) (TyCon "Int"))))
(DFunDef false "emptyOf" (PWild) (EVar "M.empty"))
(DTest false "empty has no entries and needs no Ord" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 0)) (EVar "True"))) (ETuple (EApp (EVar "M.size") (EApp (EVar "emptyOf") (EListLit (EApp (EVar "Opaque") (ELit (LInt 1)))))) (EApp (EVar "M.isEmpty") (EApp (EVar "emptyOf") (EListLit (EApp (EVar "Opaque") (ELit (LInt 1)))))))))
(DTest false "empty is the prelude's empty at an ordered key" (EApp (EApp (EVar "expectEqual") (EAnnot (EVar "M.empty") (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "String")))) (EAnnot (EMethodRef "empty") (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "String")))))
(DTest false "empty is the identity of union on either side" (EBlock (DoLet false false (PVar "m") (EAnnot (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LString "a"))) (ETuple (ELit (LInt 2)) (ELit (LString "b"))))) (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "String")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "m") (EVar "m"))) (ETuple (EApp (EApp (EVar "M.union") (EVar "M.empty")) (EVar "m")) (EApp (EApp (EVar "M.union") (EVar "m")) (EVar "M.empty")))))))
(DTest false "inserting into empty gives a well-formed singleton" (EBlock (DoLet false false (PVar "m") (EApp (EApp (EApp (EVar "M.insert") (ELit (LInt 3))) (ELit (LString "c"))) (EVar "M.empty"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "True") (EListLit (ETuple (ELit (LInt 3)) (ELit (LString "c")))))) (ETuple (EApp (EVar "M.wellFormed") (EVar "m")) (EApp (EVar "entries") (EVar "m")))))))
(DTest false "countOn of an empty list is empty" (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EVar "entries") (EApp (EApp (EVar "countOn") (ELam ((PVar "x")) (EVar "x"))) (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))))))
(DTest false "countOn counts each key" (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 0)) (ELit (LInt 2))) (ETuple (ELit (LInt 1)) (ELit (LInt 3))))) (EApp (EVar "entries") (EApp (EApp (EVar "countOn") (ELam ((PVar "x")) (EBinOp "%" (EVar "x") (ELit (LInt 2))))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)))))))
(DTest false "groupOn of an empty list is empty" (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EVar "entries") (EApp (EApp (EVar "groupOn") (ELam ((PVar "x")) (EVar "x"))) (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))))))
(DTest false "groupOn keeps input order inside a group" (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 0)) (EListLit (ELit (LInt 4)) (ELit (LInt 2)) (ELit (LInt 6)))) (ETuple (ELit (LInt 1)) (EListLit (ELit (LInt 5)) (ELit (LInt 1)) (ELit (LInt 3)))))) (EApp (EVar "entries") (EApp (EApp (EVar "groupOn") (ELam ((PVar "x")) (EBinOp "%" (EVar "x") (ELit (LInt 2))))) (EListLit (ELit (LInt 5)) (ELit (LInt 4)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 6)))))))
(DTest false "groupOn on a long list stays linear and ordered" (EBlock (DoLet false false (PVar "xs") (ERangeList (ELit (LInt 1)) (ELit (LInt 20000)) true)) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 0)) (ELit (LInt 10000))) (ETuple (ELit (LInt 1)) (ELit (LInt 10000))))) (EApp (EVar "entries") (EApp (EApp (EMethodRef "map") (EMethodRef "length")) (EApp (EApp (EVar "groupOn") (ELam ((PVar "x")) (EBinOp "%" (EVar "x") (ELit (LInt 2))))) (EVar "xs"))))))))
(DData Private "Ranked" () ((variant "Ranked" (ConNamed (field "rank" (TyCon "Int")) (field "tag" (TyCon "Int"))))) ())
(DImpl true "Debug" ((TyCon "Ranked")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "Ranked" ((rf "rank" (PVar "$der$a0")) (rf "tag" (PVar "$der$a1"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Ranked {")) (ELit (LString " rank = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", tag = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString " }"))))))))
(DImpl false "Eq" ((TyCon "Ranked")) () ((im "eq" ((PVar "a") (PVar "b")) (EBinOp "==" (EFieldAccess (EVar "a") "rank") (EFieldAccess (EVar "b") "rank")))))
(DImpl false "Ord" ((TyCon "Ranked")) () ((im "compare" ((PVar "a") (PVar "b")) (EApp (EApp (EMethodRef "compare") (EFieldAccess (EVar "a") "rank")) (EFieldAccess (EVar "b") "rank")))))
(DTest false "countOn and groupOn keep the first of equal keys" (EBlock (DoLet false false (PVar "input") (EListLit (ETuple (ELit (LInt 2)) (ELit (LInt 0))) (ETuple (ELit (LInt 1)) (ELit (LInt 1))) (ETuple (ELit (LInt 2)) (ELit (LInt 2))) (ETuple (ELit (LInt 1)) (ELit (LInt 3))))) (DoLet false true (PVar "ranked") (ELam ((PTuple (PVar "r") (PVar "t"))) (ERecordCreate "Ranked" ((fa "rank" (EVar "r")) (fa "tag" (EVar "t")))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 0)))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "tag"))) (EApp (EVar "M.keys") (EApp (EApp (EVar "countOn") (EVar "ranked")) (EVar "input"))))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 0)))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "tag"))) (EApp (EVar "M.keys") (EApp (EApp (EVar "groupOn") (EVar "ranked")) (EVar "input"))))))))))
(DTest false "a map countOn returned is not changed by a later count or insert" (EBlock (DoLet false false (PVar "first") (EApp (EApp (EVar "countOn") (ELam ((PVar "x")) (EVar "x"))) (EListLit (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 2))))) (DoLet false false (PVar "changed") (EApp (EApp (EApp (EApp (EVar "M.insertWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))) (ELit (LInt 1))) (ELit (LInt 5))) (EVar "first"))) (DoLet false false (PVar "again") (EApp (EApp (EVar "countOn") (ELam ((PVar "x")) (EVar "x"))) (EListLit (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 2))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 2))) (ETuple (ELit (LInt 2)) (ELit (LInt 1)))) (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 7))) (ETuple (ELit (LInt 2)) (ELit (LInt 1)))) (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 3))) (ETuple (ELit (LInt 2)) (ELit (LInt 1)))))) (ETuple (EApp (EVar "entries") (EVar "first")) (EApp (EVar "entries") (EVar "changed")) (EApp (EVar "entries") (EVar "again")))))))
(DProp false "countOn and groupOn are folds of insertWith" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false true (PVar "key") (ELam ((PVar "x")) (EBinOp "%" (EVar "x") (ELit (LInt 7))))) (DoLet false false (PVar "counted") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PVar "x")) (EApp (EApp (EApp (EApp (EVar "M.insertWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))) (EApp (EVar "key") (EVar "x"))) (ELit (LInt 1))) (EVar "m")))) (EVar "M.empty")) (EVar "xs"))) (DoLet false false (PVar "grouped") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PVar "x")) (EApp (EApp (EApp (EApp (EVar "M.insertWith") (ELam ((PVar "new") (PVar "old")) (EBinOp "++" (EVar "old") (EVar "new")))) (EApp (EVar "key") (EVar "x"))) (EListLit (EVar "x"))) (EVar "m")))) (EVar "M.empty")) (EVar "xs"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "countOn") (EVar "key")) (EVar "xs")) (EVar "counted")) (EBinOp "==" (EApp (EApp (EVar "groupOn") (EVar "key")) (EVar "xs")) (EVar "grouped"))) (EApp (EVar "M.wellFormed") (EApp (EApp (EVar "countOn") (EVar "key")) (EVar "xs")))))))
(DTest false "Hashable Map: equal maps built in different orders hash equal" (EApp (EApp (EVar "expectEqual") (EApp (EMethodRef "hash") (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10))) (ETuple (ELit (LInt 2)) (ELit (LInt 20))) (ETuple (ELit (LInt 3)) (ELit (LInt 30))))))) (EApp (EMethodRef "hash") (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 3)) (ELit (LInt 30))) (ETuple (ELit (LInt 1)) (ELit (LInt 10))) (ETuple (ELit (LInt 2)) (ELit (LInt 20))))))))
(DTest false "Hashable Map: different values hash differently" (EApp (EApp (EVar "expectNotEqual") (EApp (EMethodRef "hash") (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10))))))) (EApp (EMethodRef "hash") (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 11))))))))
(DTest false "Hashable Map: a Map is a usable HashMap key" (EBlock (DoLet false false (PVar "k") (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LString "a"))) (ETuple (ELit (LInt 2)) (ELit (LString "b")))))) (DoLet false false (PVar "t") (EApp (EVar "HM.fromList") (EListLit (ETuple (EVar "k") (ELit (LInt 7)))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 7)))) (EApp (EApp (EVar "HM.get") (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 2)) (ELit (LString "b"))) (ETuple (ELit (LInt 1)) (ELit (LString "a")))))) (EVar "t"))))))
(DProp false "foldUntil on a Map calls f on what foldUntil on its toList calls f on" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "limit" (TyCon "Int"))) (EBlock (DoLet false false (PVar "m") (EApp (EVar "M.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (ETuple (EVar "x") (EBinOp "*" (EVar "x") (ELit (LInt 2)))))) (EVar "xs")))) (DoLet false false (PVar "seenReal") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "seenModel") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "stepWith") (ELam ((PVar "seen") (PVar "acc") (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "seen"))))) (DoExpr (EIf (EBinOp ">" (EBinOp "+" (EVar "acc") (EVar "x")) (EVar "limit")) (EApp (EVar "Break") (EBinOp "+" (EBinOp "*" (EVar "acc") (ELit (LInt 1000))) (EVar "x"))) (EApp (EVar "Continue") (EBinOp "+" (EVar "acc") (EVar "x")))))))) (DoLet false false (PVar "real") (EApp (EApp (EApp (EMethodRef "foldUntil") (EApp (EVar "stepWith") (EVar "seenReal"))) (ELit (LInt 0))) (EVar "m"))) (DoLet false false (PVar "model") (EApp (EApp (EApp (EMethodRef "foldUntil") (EApp (EVar "stepWith") (EVar "seenModel"))) (ELit (LInt 0))) (EApp (EMethodRef "toList") (EVar "m")))) (DoExpr (EBinOp "&&" (EBinOp "==" (EVar "real") (EVar "model")) (EBinOp "==" (EUnOp "!" (EVar "seenReal")) (EUnOp "!" (EVar "seenModel")))))))
(DTest false "foldUntil on a Map that breaks at the first element visits exactly one" (EBlock (DoLet false false (PVar "m") (EAnnot (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 3)) (ELit (LInt 30))) (ETuple (ELit (LInt 1)) (ELit (LInt 10))) (ETuple (ELit (LInt 2)) (ELit (LInt 20))))) (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int")))) (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "breakFirst") (ELam (PWild (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "seen"))))) (DoExpr (EApp (EVar "Break") (EVar "x")))))) (DoLet false false (PVar "result") (EApp (EApp (EApp (EMethodRef "foldUntil") (EVar "breakFirst")) (ELit (LInt 0))) (EVar "m"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 10)) (EListLit (ELit (LInt 10))))) (ETuple (EVar "result") (EUnOp "!" (EVar "seen")))))))
(DTest false "foldUntil on an empty Map is the seed" (EApp (EApp (EVar "expectEqual") (ELit (LInt 7))) (EApp (EApp (EApp (EMethodRef "foldUntil") (ELam (PWild (PVar "x")) (EApp (EVar "Break") (EVar "x")))) (ELit (LInt 7))) (EApp (EVar "M.fromList") (EAnnot (EListLit) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))))))
(DTypeSig false "ascending" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int"))))
(DFunDef false "ascending" ((PVar "n")) (EApp (EVar "M.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "k")) (ETuple (EVar "k") (EVar "k")))) (ERangeList (ELit (LInt 1)) (EVar "n") true))))
(DTypeSig false "insertedOneByOne" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int"))))
(DFunDef false "insertedOneByOne" ((PVar "n")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PVar "k")) (EApp (EApp (EApp (EVar "M.insert") (EVar "k")) (EVar "k")) (EVar "m")))) (EApp (EVar "M.fromList") (EAnnot (EListLit) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))))) (ERangeList (ELit (LInt 1)) (EVar "n") true)))
(DTypeAlias false "Walker" () (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int")) (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int")))))
(DTypeSig false "visiting" (TyFun (TyCon "Walker") (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int")) (TyTuple (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "visiting" ((PVar "walker") (PVar "m")) (EBlock (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "out") (EApp (EApp (EVar "walker") (EVar "seen")) (EVar "m"))) (DoExpr (ETuple (EVar "out") (EApp (EVar "reverse") (EUnOp "!" (EVar "seen")))))))
(DTypeSig false "record" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyCon "Int") (TyFun (TyVar "a") (TyVar "a")))))
(DFunDef false "record" ((PVar "seen") (PVar "k") (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "k") (EUnOp "!" (EVar "seen"))))) (DoExpr (EVar "x"))))
(DTypeSig false "onceEach" (TyFun (TyCon "Walker") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyCon "Expectation"))))
(DFunDef false "onceEach" ((PVar "walker") (PVar "expected")) (EBlock (DoLet false false (PTuple (PVar "out") (PVar "visited")) (EApp (EApp (EVar "visiting") (EVar "walker")) (EApp (EVar "ascending") (ELit (LInt 5))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "expected")) (EApp (EVar "M.entries") (EVar "out"))) (EApp (EApp (EVar "expectEqual") (ERangeList (ELit (LInt 1)) (ELit (LInt 5)) true)) (EVar "visited")))))))
(DTypeSig false "twoShapes" (TyFun (TyCon "Walker") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyCon "Expectation"))))
(DFunDef false "twoShapes" ((PVar "walker") (PVar "expected")) (EBlock (DoLet false false (PTuple (PVar "outA") (PVar "visitedA")) (EApp (EApp (EVar "visiting") (EVar "walker")) (EApp (EVar "ascending") (ELit (LInt 13))))) (DoLet false false (PTuple (PVar "outB") (PVar "visitedB")) (EApp (EApp (EVar "visiting") (EVar "walker")) (EApp (EVar "insertedOneByOne") (ELit (LInt 13))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "expected")) (EApp (EVar "M.entries") (EVar "outA"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "M.entries") (EVar "outA"))) (EApp (EVar "M.entries") (EVar "outB"))) (EApp (EApp (EVar "expectEqual") (ETuple (ERangeList (ELit (LInt 1)) (ELit (LInt 13)) true) (ERangeList (ELit (LInt 1)) (ELit (LInt 13)) true))) (ETuple (EVar "visitedA") (EVar "visitedB"))))))))
(DTypeSig false "mapWithKeyWalker" (TyCon "Walker"))
(DFunDef false "mapWithKeyWalker" ((PVar "seen") (PVar "m")) (EApp (EApp (EVar "M.mapWithKey") (ELam ((PVar "k") (PVar "v")) (EApp (EApp (EApp (EVar "record") (EVar "seen")) (EVar "k")) (EBinOp "+" (EBinOp "*" (EVar "k") (ELit (LInt 10))) (EVar "v"))))) (EVar "m")))
(DTypeSig false "filterWithKeyWalker" (TyCon "Walker"))
(DFunDef false "filterWithKeyWalker" ((PVar "seen") (PVar "m")) (EApp (EApp (EVar "M.filterWithKey") (ELam ((PVar "k") PWild) (EApp (EApp (EApp (EVar "record") (EVar "seen")) (EVar "k")) (EBinOp "==" (EBinOp "%" (EVar "k") (ELit (LInt 2))) (ELit (LInt 1)))))) (EVar "m")))
(DTypeSig false "mapWalker" (TyCon "Walker"))
(DFunDef false "mapWalker" ((PVar "seen") (PVar "m")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "v")) (EApp (EApp (EApp (EVar "record") (EVar "seen")) (EVar "v")) (EBinOp "*" (EVar "v") (ELit (LInt 10)))))) (EVar "m")))
(DTypeSig false "filterMapWalker" (TyCon "Walker"))
(DFunDef false "filterMapWalker" ((PVar "seen") (PVar "m")) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "v")) (EApp (EApp (EApp (EVar "record") (EVar "seen")) (EVar "v")) (EIf (EApp (EVar "isEven") (EVar "v")) (EApp (EVar "Some") (EBinOp "*" (EVar "v") (ELit (LInt 10)))) (EVar "None"))))) (EVar "m")))
(DTypeSig false "filterWalker" (TyCon "Walker"))
(DFunDef false "filterWalker" ((PVar "seen") (PVar "m")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "v")) (EApp (EApp (EApp (EVar "record") (EVar "seen")) (EVar "v")) (EBinOp ">" (EVar "v") (ELit (LInt 2)))))) (EVar "m")))
(DTest false "the two builders hold the same entries" (EApp (EApp (EVar "expectEqual") (EApp (EVar "M.entries") (EApp (EVar "ascending") (ELit (LInt 13))))) (EApp (EVar "M.entries") (EApp (EVar "insertedOneByOne") (ELit (LInt 13))))))
(DTypeSig false "scrambled" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "scrambled" ((PVar "m") (PVar "n")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (ETuple (EBinOp "%" (EBinOp "*" (EVar "i") (ELit (LInt 7))) (EVar "m")) (EVar "i")))) (ERangeList (ELit (LInt 1)) (EVar "n") true)))
(DTypeSig false "insertedInOrder" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int"))))
(DFunDef false "insertedInOrder" ((PVar "xs")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PTuple (PVar "k") (PVar "v"))) (EApp (EApp (EApp (EVar "M.insert") (EVar "k")) (EVar "v")) (EVar "m")))) (EApp (EVar "M.fromList") (EAnnot (EListLit) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))))) (EVar "xs")))
(DTypeSig false "builtLikeInserts" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Expectation"))))
(DFunDef false "builtLikeInserts" ((PVar "m") (PVar "n")) (EBlock (DoLet false false (PVar "built") (EApp (EVar "M.fromList") (EApp (EApp (EVar "scrambled") (EVar "m")) (EVar "n")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "M.entries") (EApp (EVar "insertedInOrder") (EApp (EApp (EVar "scrambled") (EVar "m")) (EVar "n"))))) (EApp (EVar "M.entries") (EVar "built"))) (EApp (EVar "expectTrue") (EApp (EVar "M.wellFormed") (EVar "built"))))))))
(DTest false "fromList of an unsorted list holds what inserting each pair in order holds, for 2 to 70 pairs" (EApp (EVar "expectAll") (EApp (EApp (EMethodRef "map") (EApp (EVar "builtLikeInserts") (ELit (LInt 1000)))) (ERangeList (ELit (LInt 2)) (ELit (LInt 70)) true))))
(DTest false "fromList keeps the last value of a repeated key, for 2 to 70 pairs on 5 keys" (EApp (EVar "expectAll") (EApp (EApp (EMethodRef "map") (EApp (EVar "builtLikeInserts") (ELit (LInt 5)))) (ERangeList (ELit (LInt 2)) (ELit (LInt 70)) true))))
(DTest false "fromList of 100000 unsorted pairs on 30000 keys" (EApp (EApp (EVar "builtLikeInserts") (ELit (LInt 30000))) (ELit (LInt 100000))))
(DProp false "fromList holds what inserting each pair in order holds" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "narrow") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "k") (PVar "v"))) (ETuple (EBinOp "%" (EVar "k") (ELit (LInt 16))) (EVar "v")))) (EVar "xs"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "M.entries") (EApp (EVar "M.fromList") (EVar "narrow"))) (EApp (EVar "M.entries") (EApp (EVar "insertedInOrder") (EVar "narrow")))) (EBinOp "==" (EApp (EVar "M.entries") (EApp (EVar "M.fromList") (EVar "xs"))) (EApp (EVar "M.entries") (EApp (EVar "insertedInOrder") (EVar "xs"))))) (EApp (EVar "M.wellFormed") (EApp (EVar "M.fromList") (EVar "narrow")))))))
(DTest false "mapWithKey calls the function once per entry in ascending key order" (EApp (EApp (EVar "onceEach") (EVar "mapWithKeyWalker")) (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 11))) (ETuple (ELit (LInt 2)) (ELit (LInt 22))) (ETuple (ELit (LInt 3)) (ELit (LInt 33))) (ETuple (ELit (LInt 4)) (ELit (LInt 44))) (ETuple (ELit (LInt 5)) (ELit (LInt 55))))))
(DTest false "mapWithKey walks two shapes of one map in ascending key order" (EApp (EApp (EVar "twoShapes") (EVar "mapWithKeyWalker")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "k")) (ETuple (EVar "k") (EBinOp "*" (EVar "k") (ELit (LInt 11)))))) (ERangeList (ELit (LInt 1)) (ELit (LInt 13)) true))))
(DTest false "filterWithKey calls the predicate once per entry in ascending key order" (EApp (EApp (EVar "onceEach") (EVar "filterWithKeyWalker")) (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 1))) (ETuple (ELit (LInt 3)) (ELit (LInt 3))) (ETuple (ELit (LInt 5)) (ELit (LInt 5))))))
(DTest false "filterWithKey walks two shapes of one map in ascending key order" (EApp (EApp (EVar "twoShapes") (EVar "filterWithKeyWalker")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "k")) (ETuple (EVar "k") (EVar "k")))) (EListLit (ELit (LInt 1)) (ELit (LInt 3)) (ELit (LInt 5)) (ELit (LInt 7)) (ELit (LInt 9)) (ELit (LInt 11)) (ELit (LInt 13))))))
(DTest false "map calls the function once per value in ascending key order" (EApp (EApp (EVar "onceEach") (EVar "mapWalker")) (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10))) (ETuple (ELit (LInt 2)) (ELit (LInt 20))) (ETuple (ELit (LInt 3)) (ELit (LInt 30))) (ETuple (ELit (LInt 4)) (ELit (LInt 40))) (ETuple (ELit (LInt 5)) (ELit (LInt 50))))))
(DTest false "map walks two shapes of one map in ascending key order" (EApp (EApp (EVar "twoShapes") (EVar "mapWalker")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "k")) (ETuple (EVar "k") (EBinOp "*" (EVar "k") (ELit (LInt 10)))))) (ERangeList (ELit (LInt 1)) (ELit (LInt 13)) true))))
(DTest false "filterMap calls the function once per value in ascending key order" (EApp (EApp (EVar "onceEach") (EVar "filterMapWalker")) (EListLit (ETuple (ELit (LInt 2)) (ELit (LInt 20))) (ETuple (ELit (LInt 4)) (ELit (LInt 40))))))
(DTest false "filterMap walks two shapes of one map in ascending key order" (EApp (EApp (EVar "twoShapes") (EVar "filterMapWalker")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "k")) (ETuple (EVar "k") (EBinOp "*" (EVar "k") (ELit (LInt 10)))))) (EListLit (ELit (LInt 2)) (ELit (LInt 4)) (ELit (LInt 6)) (ELit (LInt 8)) (ELit (LInt 10)) (ELit (LInt 12))))))
(DTest false "filter calls the predicate once per value in ascending key order" (EApp (EApp (EVar "onceEach") (EVar "filterWalker")) (EListLit (ETuple (ELit (LInt 3)) (ELit (LInt 3))) (ETuple (ELit (LInt 4)) (ELit (LInt 4))) (ETuple (ELit (LInt 5)) (ELit (LInt 5))))))
(DTest false "filter walks two shapes of one map in ascending key order" (EApp (EApp (EVar "twoShapes") (EVar "filterWalker")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "k")) (ETuple (EVar "k") (EVar "k")))) (ERangeList (ELit (LInt 3)) (ELit (LInt 13)) true))))
(DTest false "unions of no maps is empty" (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EVar "M.entries") (EApp (EVar "M.unions") (EAnnot (EListLit) (TyApp (TyCon "List") (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int"))))))))
(DTest false "unions of one map is that map" (EBlock (DoLet false false (PVar "a") (EAnnot (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 3)) (ELit (LInt 30))) (ETuple (ELit (LInt 1)) (ELit (LInt 10))) (ETuple (ELit (LInt 2)) (ELit (LInt 20))))) (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int")))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "M.entries") (EVar "a"))) (EApp (EVar "M.entries") (EApp (EVar "M.unions") (EListLit (EVar "a"))))))))
(DProp false "unions of two maps is union" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))) (pp "ys" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "a") (EApp (EVar "M.fromList") (EVar "xs"))) (DoLet false false (PVar "b") (EApp (EVar "M.fromList") (EVar "ys"))) (DoExpr (EBinOp "==" (EApp (EVar "M.entries") (EApp (EVar "M.unions") (EListLit (EVar "a") (EVar "b")))) (EApp (EVar "M.entries") (EApp (EApp (EVar "M.union") (EVar "a")) (EVar "b")))))))
(DProp false "unions of three maps is union nested to the right" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))) (pp "ys" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))) (pp "zs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "a") (EApp (EVar "M.fromList") (EVar "xs"))) (DoLet false false (PVar "b") (EApp (EVar "M.fromList") (EVar "ys"))) (DoLet false false (PVar "c") (EApp (EVar "M.fromList") (EVar "zs"))) (DoExpr (EBinOp "==" (EApp (EVar "M.entries") (EApp (EVar "M.unions") (EListLit (EVar "a") (EVar "b") (EVar "c")))) (EApp (EVar "M.entries") (EApp (EApp (EVar "M.union") (EVar "a")) (EApp (EApp (EVar "M.union") (EVar "b")) (EVar "c"))))))))
(DProp false "unions of three maps is well formed" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))) (pp "ys" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))) (pp "zs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EApp (EVar "M.wellFormed") (EApp (EVar "M.unions") (EListLit (EApp (EVar "M.fromList") (EVar "xs")) (EApp (EVar "M.fromList") (EVar "ys")) (EApp (EVar "M.fromList") (EVar "zs"))))))
(DTypeSig false "chunk" (TyCon "Int"))
(DFunDef false "chunk" () (ELit (LInt 250)))
(DTypeSig false "tabulate" (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "Int") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "tabulate" ((PVar "n") (PVar "f")) (ELetGroup ((lgb "chunksFrom" (clause ((PVar "lo") (PVar "acc")) (EIf (EBinOp "<" (EVar "lo") (ELit (LInt 0))) (EVar "acc") (EIf (EVar "otherwise") (EApp (EApp (EVar "chunksFrom") (EBinOp "-" (EVar "lo") (EVar "chunk"))) (EApp (EApp (EApp (EVar "fillDown") (EVar "lo")) (EApp (EApp (EMethodRef "min") (EVar "n")) (EBinOp "+" (EVar "lo") (EVar "chunk")))) (EVar "acc"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))) (lgb "fillDown" (clause ((PVar "lo") (PVar "hi") (PVar "acc")) (EIf (EBinOp "<=" (EVar "hi") (EVar "lo")) (EVar "acc") (EApp (EApp (EApp (EVar "fillDown") (EVar "lo")) (EBinOp "-" (EVar "hi") (ELit (LInt 1)))) (EBinOp "::" (EApp (EVar "f") (EBinOp "-" (EVar "hi") (ELit (LInt 1)))) (EVar "acc"))))))) (EApp (EApp (EVar "chunksFrom") (EBinOp "*" (EBinOp "/" (EBinOp "-" (EVar "n") (ELit (LInt 1))) (EVar "chunk")) (EVar "chunk"))) (EListLit))))
(DTypeSig false "overlapAt" (TyFun (TyCon "Int") (TyCon "Expectation")))
(DFunDef false "overlapAt" ((PVar "n")) (EBlock (DoLet false false (PVar "ms") (EApp (EApp (EVar "tabulate") (EVar "n")) (ELam ((PVar "i")) (EApp (EApp (EVar "M.singleton") (EBinOp "%" (EVar "i") (ELit (LInt 700)))) (EVar "i"))))) (DoLet false false (PVar "u") (EApp (EVar "M.unions") (EVar "ms"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "M.entries") (EApp (EApp (EApp (EMethodRef "fold") (EVar "M.union")) (EApp (EVar "M.fromList") (EListLit))) (EVar "ms")))) (EApp (EVar "M.entries") (EVar "u"))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EMethodRef "min") (EVar "n")) (ELit (LInt 700)))) (EApp (EVar "M.size") (EVar "u"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 0)))) (EApp (EApp (EVar "M.get") (ELit (LInt 0))) (EVar "u"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EBinOp "-" (EApp (EApp (EMethodRef "min") (EVar "n")) (ELit (LInt 700))) (ELit (LInt 1))))) (EApp (EApp (EVar "M.get") (EBinOp "-" (EApp (EApp (EMethodRef "min") (EVar "n")) (ELit (LInt 700))) (ELit (LInt 1)))) (EVar "u"))) (EApp (EVar "expectTrue") (EApp (EVar "M.wellFormed") (EVar "u"))))))))
(DTest false "unions keeps the earliest value across 1023 maps" (EApp (EVar "overlapAt") (ELit (LInt 1023))))
(DTest false "unions keeps the earliest value across 1024 maps" (EApp (EVar "overlapAt") (ELit (LInt 1024))))
(DTest false "unions keeps the earliest value across 1025 maps" (EApp (EVar "overlapAt") (ELit (LInt 1025))))
(DTest false "unions keeps the earliest value across 2048 maps" (EApp (EVar "overlapAt") (ELit (LInt 2048))))
(DTypeSig false "big" (TyCon "Int"))
(DFunDef false "big" () (ELit (LInt 100000)))
(DTest false "unions of 100000 singletons" (EBlock (DoLet false false (PVar "u") (EApp (EVar "M.unions") (EApp (EApp (EVar "tabulate") (EVar "big")) (ELam ((PVar "i")) (EApp (EApp (EVar "M.singleton") (EVar "i")) (EVar "i")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "big") (EApp (EVar "Some") (ELit (LInt 0))) (EApp (EVar "Some") (EBinOp "-" (EVar "big") (ELit (LInt 1)))))) (ETuple (EApp (EVar "M.size") (EVar "u")) (EApp (EApp (EVar "M.get") (ELit (LInt 0))) (EVar "u")) (EApp (EApp (EVar "M.get") (EBinOp "-" (EVar "big") (ELit (LInt 1)))) (EVar "u")))))))
(DTest false "unions of 100000 maps on 1000 keys keeps the earliest" (EBlock (DoLet false false (PVar "w") (EApp (EVar "M.unions") (EApp (EApp (EVar "tabulate") (EVar "big")) (ELam ((PVar "i")) (EApp (EApp (EVar "M.singleton") (EBinOp "%" (EVar "i") (ELit (LInt 1000)))) (EVar "i")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 1000)) (EApp (EVar "Some") (ELit (LInt 7))) (EApp (EVar "Some") (ELit (LInt 999))))) (ETuple (EApp (EVar "M.size") (EVar "w")) (EApp (EApp (EVar "M.get") (ELit (LInt 7))) (EVar "w")) (EApp (EApp (EVar "M.get") (ELit (LInt 999))) (EVar "w")))))))
(DTypeSig false "evenEntries" (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "evenEntries" ((PVar "n")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (ETuple (EBinOp "*" (ELit (LInt 2)) (EVar "i")) (EBinOp "*" (ELit (LInt 10)) (EVar "i"))))) (ERangeList (ELit (LInt 0)) (EBinOp "-" (EVar "n") (ELit (LInt 1))) true)))
(DTypeSig false "evenMap" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int"))))
(DFunDef false "evenMap" ((PVar "n")) (EApp (EVar "M.fromList") (EApp (EVar "evenEntries") (EVar "n"))))
(DTypeSig false "evenEntriesAtLeast" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "evenEntriesAtLeast" ((PVar "n") (PVar "k")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "entry")) (EBinOp ">=" (EApp (EVar "fst") (EVar "entry")) (EVar "k")))) (EApp (EVar "evenEntries") (EVar "n"))))
(DData Private "CountedKey" () ((variant "CountedKey" (ConPos (TyApp (TyCon "Ref") (TyCon "Int")) (TyCon "Int")))) ())
(DImpl false "Eq" ((TyCon "CountedKey")) () ((im "eq" ((PCon "CountedKey" PWild (PVar "a")) (PCon "CountedKey" PWild (PVar "b"))) (EBinOp "==" (EVar "a") (EVar "b")))))
(DImpl false "Ord" ((TyCon "CountedKey")) () ((im "compare" ((PCon "CountedKey" (PVar "calls") (PVar "a")) (PCon "CountedKey" PWild (PVar "b"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EMethodRef "compare") (EVar "a")) (EVar "b")))))))
(DTypeSig false "keyNumber" (TyFun (TyCon "CountedKey") (TyCon "Int")))
(DFunDef false "keyNumber" ((PCon "CountedKey" PWild (PVar "n"))) (EVar "n"))
(DTest false "map toSeq and toSeqFrom compare no keys until the first entry is requested" (EBlock (DoLet false false (PVar "calls") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "m") (EApp (EVar "M.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (ETuple (EApp (EApp (EVar "CountedKey") (EVar "calls")) (EVar "i")) (EVar "i")))) (ERangeList (ELit (LInt 0)) (ELit (LInt 1000)) true)))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "calls")) (ELit (LInt 0)))) (DoLet false false (PVar "whole") (EApp (EVar "M.toSeq") (EVar "m"))) (DoLet false false (PVar "fromMiddle") (EApp (EApp (EVar "M.toSeqFrom") (EApp (EApp (EVar "CountedKey") (EVar "calls")) (ELit (LInt 500)))) (EVar "m"))) (DoLet false false (PVar "builtCalls") (EUnOp "!" (EVar "calls"))) (DoLet false false (PVar "firstFrom") (EApp (EApp (EMethodRef "map") (ELam ((PVar "entry")) (EApp (EVar "keyNumber") (EApp (EVar "fst") (EApp (EVar "fst") (EVar "entry")))))) (EApp (EVar "Q.next") (EVar "fromMiddle")))) (DoLet false false (PVar "fromCalls") (EUnOp "!" (EVar "calls"))) (DoLet false false (PVar "keys") (EApp (EApp (EMethodRef "map") (ELam ((PVar "entry")) (EApp (EVar "keyNumber") (EApp (EVar "fst") (EVar "entry"))))) (EApp (EMethodRef "toList") (EVar "whole")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EVar "builtCalls")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 500)))) (EVar "firstFrom")) (EApp (EApp (EVar "expectGreaterThan") (ELit (LInt 0))) (EVar "fromCalls")) (EApp (EApp (EVar "expectEqual") (ERangeList (ELit (LInt 0)) (ELit (LInt 1000)) true)) (EVar "keys")) (EApp (EApp (EVar "expectEqual") (EVar "fromCalls")) (EUnOp "!" (EVar "calls"))))))))
(DTest false "map toSeq walks the entries in ascending key order" (EBlock (DoLet false false (PVar "m") (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 3)) (ELit (LString "c"))) (ETuple (ELit (LInt 1)) (ELit (LString "a"))) (ETuple (ELit (LInt 2)) (ELit (LString "b"))) (ETuple (ELit (LInt 5)) (ELit (LString "e")))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 1)) (ELit (LString "a"))) (ETuple (ELit (LInt 2)) (ELit (LString "b"))) (ETuple (ELit (LInt 3)) (ELit (LString "c"))) (ETuple (ELit (LInt 5)) (ELit (LString "e"))))) (EApp (EMethodRef "toList") (EApp (EVar "M.toSeq") (EVar "m")))) (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EMethodRef "toList") (EApp (EVar "M.toSeq") (EApp (EVar "M.fromList") (EAnnot (EListLit) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String")))))))))))))
(DTest false "map toSeqFrom: present, absent, below every key and above every key" (EBlock (DoLet false false (PVar "m") (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 3)) (ELit (LString "c"))) (ETuple (ELit (LInt 1)) (ELit (LString "a"))) (ETuple (ELit (LInt 2)) (ELit (LString "b"))) (ETuple (ELit (LInt 5)) (ELit (LString "e")))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 2)) (ELit (LString "b"))) (ETuple (ELit (LInt 3)) (ELit (LString "c"))) (ETuple (ELit (LInt 5)) (ELit (LString "e"))))) (EApp (EMethodRef "toList") (EApp (EApp (EVar "M.toSeqFrom") (ELit (LInt 2))) (EVar "m")))) (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 5)) (ELit (LString "e"))))) (EApp (EMethodRef "toList") (EApp (EApp (EVar "M.toSeqFrom") (ELit (LInt 4))) (EVar "m")))) (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EMethodRef "toList") (EApp (EApp (EVar "M.toSeqFrom") (ELit (LInt 9))) (EVar "m")))) (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 1)) (ELit (LString "a"))) (ETuple (ELit (LInt 2)) (ELit (LString "b"))) (ETuple (ELit (LInt 3)) (ELit (LString "c"))) (ETuple (ELit (LInt 5)) (ELit (LString "e"))))) (EApp (EMethodRef "toList") (EApp (EApp (EVar "M.toSeqFrom") (ELit (LInt 0))) (EVar "m")))))))))
(DTest false "map toSeqFrom agrees with the even entries at or above the key on trees of 0 to 17 entries" (EApp (EVar "expectAll") (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EApp (EVar "expectAll") (EApp (EApp (EMethodRef "map") (ELam ((PVar "k")) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "evenEntriesAtLeast") (EVar "n")) (EVar "k"))) (EApp (EMethodRef "toList") (EApp (EApp (EVar "M.toSeqFrom") (EVar "k")) (EApp (EVar "evenMap") (EVar "n"))))))) (EListLit (EUnOp "-" (ELit (LInt 1))) (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)) (EBinOp "-" (EBinOp "*" (ELit (LInt 2)) (EVar "n")) (ELit (LInt 1))) (EBinOp "*" (ELit (LInt 2)) (EVar "n"))))))) (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 15)) (ELit (LInt 16)) (ELit (LInt 17))))))
(DTest false "map toSeq over a map of 100000 entries" (EBlock (DoLet false false (PVar "m") (EApp (EVar "M.unions") (EApp (EApp (EVar "tabulate") (EVar "big")) (ELam ((PVar "i")) (EApp (EApp (EVar "M.singleton") (EVar "i")) (EVar "i")))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "big")) (EApp (EMethodRef "length") (EApp (EVar "M.toSeq") (EVar "m")))) (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 99998)) (ELit (LInt 99998))) (ETuple (ELit (LInt 99999)) (ELit (LInt 99999))))) (EApp (EMethodRef "toList") (EApp (EApp (EVar "M.toSeqFrom") (EBinOp "-" (EVar "big") (ELit (LInt 2)))) (EVar "m")))) (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 0)) (ELit (LInt 0))) (ETuple (ELit (LInt 1)) (ELit (LInt 1))))) (EApp (EMethodRef "toList") (EApp (EApp (EVar "Q.take") (ELit (LInt 2))) (EApp (EVar "M.toSeq") (EVar "m"))))))))))
(DProp false "map toSeq yields the entries that entries does" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBinOp "==" (EApp (EMethodRef "toList") (EApp (EVar "M.toSeq") (EApp (EVar "M.fromList") (EVar "xs")))) (EApp (EVar "M.entries") (EApp (EVar "M.fromList") (EVar "xs")))))
(DProp false "map toSeqFrom yields the entries that entriesFrom does" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))) (pp "k" (TyCon "Int"))) (EBinOp "==" (EApp (EMethodRef "toList") (EApp (EApp (EVar "M.toSeqFrom") (EVar "k")) (EApp (EVar "M.fromList") (EVar "xs")))) (EApp (EApp (EApp (EVar "M.entriesFrom") (EApp (EVar "Some") (EVar "k"))) (EVar "None")) (EApp (EVar "M.fromList") (EVar "xs")))))
(DTypeSig false "sameVerdicts" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int")) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int")) (TyCon "Expectation"))))
(DFunDef false "sameVerdicts" ((PVar "a") (PVar "b")) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EApp (EMethodRef "eq") (EApp (EVar "entries") (EVar "a"))) (EApp (EVar "entries") (EVar "b")))) (EBinOp "==" (EVar "a") (EVar "b"))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EMethodRef "compare") (EApp (EVar "entries") (EVar "a"))) (EApp (EVar "entries") (EVar "b")))) (EApp (EApp (EMethodRef "compare") (EVar "a")) (EVar "b"))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EMethodRef "eq") (EApp (EVar "entries") (EVar "b"))) (EApp (EVar "entries") (EVar "a")))) (EBinOp "==" (EVar "b") (EVar "a"))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EMethodRef "compare") (EApp (EVar "entries") (EVar "b"))) (EApp (EVar "entries") (EVar "a")))) (EApp (EApp (EMethodRef "compare") (EVar "b")) (EVar "a"))))))
(DTypeSig false "lockstepSizes" (TyApp (TyCon "List") (TyCon "Int")))
(DFunDef false "lockstepSizes" () (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 15)) (ELit (LInt 16)) (ELit (LInt 17)) (ELit (LInt 31)) (ELit (LInt 32)) (ELit (LInt 33)) (ELit (LInt 47)) (ELit (LInt 48)) (ELit (LInt 49)) (ELit (LInt 100))))
(DTest false "map Eq and Ord agree with the entry lists when equal, a prefix or a proper extension" (EApp (EVar "expectAll") (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EBlock (DoLet false false (PVar "a") (EApp (EVar "evenMap") (EVar "n"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "sameVerdicts") (EVar "a")) (EApp (EVar "M.fromList") (EApp (EVar "reverse") (EApp (EVar "entries") (EVar "a"))))) (EApp (EApp (EVar "sameVerdicts") (EVar "a")) (EApp (EVar "M.fromList") (EApp (EApp (EVar "take") (EBinOp "/" (EVar "n") (ELit (LInt 2)))) (EApp (EVar "entries") (EVar "a"))))) (EApp (EApp (EVar "sameVerdicts") (EVar "a")) (EApp (EApp (EApp (EVar "M.insert") (EBinOp "*" (ELit (LInt 2)) (EVar "n"))) (ELit (LInt 0))) (EVar "a"))) (EApp (EApp (EVar "sameVerdicts") (EVar "a")) (EApp (EVar "M.fromList") (EApp (EApp (EVar "take") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EApp (EVar "entries") (EVar "a"))))))))))) (EVar "lockstepSizes"))))
(DTest false "map Eq and Ord agree with the entry lists when one value or the first key differs" (EApp (EVar "expectAll") (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EBlock (DoLet false false (PVar "a") (EApp (EVar "evenMap") (EVar "n"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "sameVerdicts") (EVar "a")) (EApp (EApp (EApp (EVar "M.insert") (EBinOp "*" (ELit (LInt 2)) (EBinOp "-" (EVar "n") (ELit (LInt 1))))) (EUnOp "-" (ELit (LInt 1)))) (EVar "a"))) (EApp (EApp (EVar "sameVerdicts") (EVar "a")) (EApp (EApp (EApp (EVar "M.insert") (EBinOp "*" (ELit (LInt 2)) (EBinOp "-" (EVar "n") (ELit (LInt 1))))) (ELit (LInt 1000000))) (EVar "a"))) (EApp (EApp (EVar "sameVerdicts") (EVar "a")) (EApp (EApp (EApp (EVar "M.insert") (ELit (LInt 0))) (EUnOp "-" (ELit (LInt 1)))) (EVar "a"))) (EApp (EApp (EVar "sameVerdicts") (EVar "a")) (EApp (EApp (EApp (EVar "M.insert") (EUnOp "-" (ELit (LInt 2)))) (ELit (LInt 0))) (EApp (EApp (EVar "M.delete") (ELit (LInt 0))) (EVar "a")))) (EApp (EApp (EVar "sameVerdicts") (EVar "a")) (EApp (EApp (EApp (EVar "M.insert") (ELit (LInt 1))) (ELit (LInt 0))) (EApp (EApp (EVar "M.delete") (ELit (LInt 0))) (EVar "a")))))))))) (EVar "lockstepSizes"))))
(DTest false "map Eq and Ord of empty maps" (EBlock (DoLet false false (PVar "e") (EApp (EVar "M.fromList") (EAnnot (EListLit) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "e")) (EVar "e")) (EApp (EApp (EVar "expectEqual") (EVar "Eq")) (EApp (EApp (EMethodRef "compare") (EVar "e")) (EVar "e"))) (EApp (EApp (EVar "expectEqual") (EVar "Lt")) (EApp (EApp (EMethodRef "compare") (EVar "e")) (EApp (EApp (EVar "M.singleton") (ELit (LInt 1))) (ELit (LInt 1))))) (EApp (EApp (EVar "expectEqual") (EVar "Gt")) (EApp (EApp (EMethodRef "compare") (EApp (EApp (EVar "M.singleton") (ELit (LInt 1))) (ELit (LInt 1)))) (EVar "e"))) (EApp (EApp (EVar "expectNotEqual") (EVar "e")) (EApp (EApp (EVar "M.singleton") (ELit (LInt 1))) (ELit (LInt 1)))))))))
(DTest false "map Eq and Ord of two maps of 100000 entries" (EBlock (DoLet false false (PVar "a") (EApp (EApp (EApp (EVar "Q.fold") (ELam ((PVar "acc") (PVar "i")) (EApp (EApp (EApp (EVar "M.insert") (EVar "i")) (EVar "i")) (EVar "acc")))) (EApp (EVar "M.fromList") (EListLit))) (EApp (EApp (EVar "Q.range") (ELit (LInt 0))) (EVar "big")))) (DoLet false false (PVar "b") (EApp (EVar "M.unions") (EApp (EApp (EVar "tabulate") (EVar "big")) (ELam ((PVar "i")) (EApp (EApp (EVar "M.singleton") (EVar "i")) (EVar "i")))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "a")) (EVar "b")) (EApp (EApp (EVar "expectEqual") (EVar "Eq")) (EApp (EApp (EMethodRef "compare") (EVar "a")) (EVar "b"))))))))
(DProp false "map Eq agrees with the entry lists" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))) (pp "ys" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBinOp "==" (EBinOp "==" (EApp (EVar "M.fromList") (EVar "xs")) (EApp (EVar "M.fromList") (EVar "ys"))) (EBinOp "==" (EApp (EVar "entries") (EApp (EVar "M.fromList") (EVar "xs"))) (EApp (EVar "entries") (EApp (EVar "M.fromList") (EVar "ys"))))))
(DProp false "map Ord agrees with the entry lists" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))) (pp "ys" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBinOp "==" (EApp (EApp (EMethodRef "compare") (EApp (EVar "M.fromList") (EVar "xs"))) (EApp (EVar "M.fromList") (EVar "ys"))) (EApp (EApp (EMethodRef "compare") (EApp (EVar "entries") (EApp (EVar "M.fromList") (EVar "xs")))) (EApp (EVar "entries") (EApp (EVar "M.fromList") (EVar "ys"))))))
(DTypeSig false "agreesAfter" (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int")) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int")) (TyCon "Bool"))))
(DFunDef false "agreesAfter" ((PVar "a") (PVar "b")) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EBinOp "==" (EVar "a") (EVar "b")) (EBinOp "==" (EApp (EVar "entries") (EVar "a")) (EApp (EVar "entries") (EVar "b")))) (EBinOp "==" (EApp (EApp (EMethodRef "compare") (EVar "a")) (EVar "b")) (EApp (EApp (EMethodRef "compare") (EApp (EVar "entries") (EVar "a"))) (EApp (EVar "entries") (EVar "b"))))) (EBinOp "==" (EApp (EApp (EMethodRef "compare") (EVar "b")) (EVar "a")) (EApp (EApp (EMethodRef "compare") (EApp (EVar "entries") (EVar "b"))) (EApp (EVar "entries") (EVar "a"))))))
(DProp false "map Eq and Ord agree with the entry lists after one insert" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))) (pp "k" (TyCon "Int")) (pp "v" (TyCon "Int"))) (EBlock (DoLet false false (PVar "a") (EApp (EVar "M.fromList") (EVar "xs"))) (DoExpr (EApp (EApp (EVar "agreesAfter") (EVar "a")) (EApp (EApp (EApp (EVar "M.insert") (EVar "k")) (EVar "v")) (EVar "a"))))))
(DProp false "map Eq and Ord agree with the entry lists on a prefix" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))) (pp "n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "a") (EApp (EVar "M.fromList") (EVar "xs"))) (DoExpr (EApp (EApp (EVar "agreesAfter") (EVar "a")) (EApp (EVar "M.fromList") (EApp (EApp (EVar "take") (EVar "n")) (EApp (EVar "entries") (EVar "a"))))))))
(DTypeSig false "combinedKeys" (TyFun (TyFun (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect ("Clock") None (TyCon "Int")))) (TyEffect ("Clock") None (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int")))) (TyEffect ("Clock") None (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "combinedKeys" ((PVar "walk")) (EBlock (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false true (PVar "noting") (ELam ((PVar "k")) (ELam ((PVar "v")) (EBlock (DoExpr (EApp (EVar "sleepMs") (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "k") (EUnOp "!" (EVar "seen"))))) (DoExpr (EBinOp "+" (EVar "k") (EVar "v"))))))) (DoLet false false PWild (EApp (EVar "walk") (EVar "noting"))) (DoExpr (EApp (EVar "reverse") (EUnOp "!" (EVar "seen"))))))
(DTypeSig false "keyed" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int"))))
(DFunDef false "keyed" ((PVar "ks")) (EApp (EVar "M.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "k")) (ETuple (EVar "k") (EVar "k")))) (EVar "ks"))))
(DTest false "unionWith runs its function once per shared key, in ascending key order" (EBlock (DoLet false false (PVar "evens") (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "*" (ELit (LInt 2)) (EVar "$sec$s")))) (ERangeList (ELit (LInt 1)) (ELit (LInt 200)) true))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "evens")) (EApp (EVar "combinedKeys") (ELam ((PVar "f")) (EApp (EApp (EApp (EVar "M.unionWith") (EVar "f")) (EApp (EVar "keyed") (ERangeList (ELit (LInt 1)) (ELit (LInt 400)) true))) (EApp (EVar "keyed") (EVar "evens")))))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 100)) (ELit (LInt 200)) (ELit (LInt 300)))) (EApp (EVar "combinedKeys") (ELam ((PVar "f")) (EApp (EApp (EApp (EVar "M.unionWith") (EVar "f")) (EApp (EVar "keyed") (ERangeList (ELit (LInt 1)) (ELit (LInt 400)) true))) (EApp (EVar "keyed") (EListLit (ELit (LInt 300)) (ELit (LInt 100)) (ELit (LInt 200)) (ELit (LInt 999)))))))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 100)) (ELit (LInt 200)) (ELit (LInt 300)))) (EApp (EVar "combinedKeys") (ELam ((PVar "f")) (EApp (EApp (EApp (EVar "M.unionWith") (EVar "f")) (EApp (EVar "keyed") (EListLit (ELit (LInt 300)) (ELit (LInt 100)) (ELit (LInt 200)) (ELit (LInt 999))))) (EApp (EVar "keyed") (ERangeList (ELit (LInt 1)) (ELit (LInt 400)) true)))))))))))
(DTest false "intersectionWith runs its function once per shared key, in ascending key order" (EBlock (DoLet false false (PVar "evens") (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "*" (ELit (LInt 2)) (EVar "$sec$s")))) (ERangeList (ELit (LInt 1)) (ELit (LInt 200)) true))) (DoExpr (EApp (EApp (EVar "expectEqual") (EVar "evens")) (EApp (EVar "combinedKeys") (ELam ((PVar "f")) (EApp (EApp (EApp (EVar "M.intersectionWith") (EVar "f")) (EApp (EVar "keyed") (ERangeList (ELit (LInt 1)) (ELit (LInt 400)) true))) (EApp (EVar "keyed") (EVar "evens")))))))))
(DTest false "insertWith and adjust run an effectful function once, on the stored value" (EBlock (DoLet false false (PVar "calls") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false true (PVar "noting") (ELam ((PVar "v")) (EBlock (DoExpr (EApp (EVar "sleepMs") (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "::" (EVar "v") (EUnOp "!" (EVar "calls"))))) (DoExpr (EBinOp "+" (EVar "v") (ELit (LInt 1))))))) (DoLet false false (PVar "m") (EApp (EApp (EApp (EVar "M.adjust") (EVar "noting")) (ELit (LInt 1))) (EApp (EApp (EApp (EApp (EVar "M.insertWith") (ELam ((PVar "new") (PVar "old")) (EBinOp "+" (EApp (EVar "noting") (EVar "old")) (EVar "new")))) (ELit (LInt 1))) (ELit (LInt 5))) (EApp (EVar "keyed") (EListLit (ELit (LInt 1))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 8)))) (EListLit (ELit (LInt 7)) (ELit (LInt 1))))) (ETuple (EApp (EVar "entries") (EVar "m")) (EUnOp "!" (EVar "calls")))))))
(DTest false "countOn and groupOn call the key function once per element, in list order" (EBlock (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false true (PVar "key") (ELam ((PVar "x")) (EBlock (DoExpr (EApp (EVar "sleepMs") (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "seen"))))) (DoExpr (EBinOp "%" (EVar "x") (ELit (LInt 2))))))) (DoLet false false (PVar "counted") (EApp (EApp (EVar "countOn") (EVar "key")) (EListLit (ELit (LInt 5)) (ELit (LInt 4)) (ELit (LInt 1))))) (DoLet false false (PVar "grouped") (EApp (EApp (EVar "groupOn") (EVar "key")) (EListLit (ELit (LInt 2)) (ELit (LInt 3))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ETuple (ELit (LInt 0)) (ELit (LInt 1))) (ETuple (ELit (LInt 1)) (ELit (LInt 2)))) (EListLit (ETuple (ELit (LInt 0)) (EListLit (ELit (LInt 2)))) (ETuple (ELit (LInt 1)) (EListLit (ELit (LInt 3))))) (EListLit (ELit (LInt 5)) (ELit (LInt 4)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (ETuple (EApp (EVar "entries") (EVar "counted")) (EApp (EVar "entries") (EVar "grouped")) (EApp (EVar "reverse") (EUnOp "!" (EVar "seen"))))))))
(DTest false "alter inserts, changes and deletes through one function" (EBlock (DoLet false false (PVar "m") (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10))) (ETuple (ELit (LInt 2)) (ELit (LInt 20)))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10))) (ETuple (ELit (LInt 2)) (ELit (LInt 20))) (ETuple (ELit (LInt 3)) (ELit (LInt 0)))) (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 11))) (ETuple (ELit (LInt 2)) (ELit (LInt 20)))) (EListLit (ETuple (ELit (LInt 2)) (ELit (LInt 20)))))) (ETuple (EApp (EVar "entries") (EApp (EApp (EApp (EVar "M.alter") (ELam (PWild) (EApp (EVar "Some") (ELit (LInt 0))))) (ELit (LInt 3))) (EVar "m"))) (EApp (EVar "entries") (EApp (EApp (EApp (EVar "M.alter") (ELam ((PVar "o")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (ELit (LInt 1))))) (EVar "o")))) (ELit (LInt 1))) (EVar "m"))) (EApp (EVar "entries") (EApp (EApp (EApp (EVar "M.alter") (ELam (PWild) (EVar "None"))) (ELit (LInt 1))) (EVar "m"))))))))
(DTest false "alter on an empty map and on an absent key with None leaves the map alone" (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ETuple (ELit (LInt 5)) (ELit (LInt 1)))) (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10)))))) (ETuple (EApp (EVar "entries") (EApp (EApp (EApp (EVar "M.alter") (ELam (PWild) (EApp (EVar "Some") (ELit (LInt 1))))) (ELit (LInt 5))) (EApp (EVar "M.fromList") (EListLit)))) (EApp (EVar "entries") (EApp (EApp (EApp (EVar "M.alter") (ELam (PWild) (EVar "None"))) (ELit (LInt 9))) (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10))))))))))
(DTest false "alter calls the function once, with the old value or None" (EBlock (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Int")))))) (DoLet false true (PVar "step") (ELam ((PVar "o")) (EBlock (DoExpr (EApp (EVar "sleepMs") (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "o") (EUnOp "!" (EVar "seen"))))) (DoExpr (EVar "o"))))) (DoLet false false (PVar "m") (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10)))))) (DoLet false false (PVar "a") (EApp (EApp (EApp (EVar "M.alter") (EVar "step")) (ELit (LInt 1))) (EVar "m"))) (DoLet false false (PVar "b") (EApp (EApp (EApp (EVar "M.alter") (EVar "step")) (ELit (LInt 2))) (EVar "m"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10)))) (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10)))) (EListLit (EVar "None") (EApp (EVar "Some") (ELit (LInt 10)))))) (ETuple (EApp (EVar "entries") (EVar "a")) (EApp (EVar "entries") (EVar "b")) (EUnOp "!" (EVar "seen")))))))
(DProp false "alter keeps the map well formed and agrees with insert and delete" ((pp "k" (TyCon "Int")) (pp "v" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "m") (EApp (EVar "M.fromList") (EVar "xs"))) (DoLet false false (PVar "ins") (EApp (EApp (EApp (EVar "M.alter") (ELam (PWild) (EApp (EVar "Some") (EVar "v")))) (EVar "k")) (EVar "m"))) (DoLet false false (PVar "del") (EApp (EApp (EApp (EVar "M.alter") (ELam (PWild) (EVar "None"))) (EVar "k")) (EVar "m"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "M.wellFormed") (EVar "ins")) (EApp (EVar "M.wellFormed") (EVar "del"))) (EBinOp "==" (EApp (EVar "entries") (EVar "ins")) (EApp (EVar "entries") (EApp (EApp (EApp (EVar "M.insert") (EVar "k")) (EVar "v")) (EVar "m"))))) (EBinOp "==" (EApp (EVar "entries") (EVar "del")) (EApp (EVar "entries") (EApp (EApp (EVar "M.delete") (EVar "k")) (EVar "m"))))))))
(DTest false "mapKeys of an empty map is empty" (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EVar "entries") (EApp (EApp (EVar "M.mapKeys") (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (ELit (LInt 1))))) (EAnnot (EApp (EVar "M.fromList") (EListLit)) (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int")))))))
(DTest false "mapKeys renames every key" (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 11)) (ELit (LString "a"))) (ETuple (ELit (LInt 12)) (ELit (LString "b"))))) (EApp (EVar "entries") (EApp (EApp (EVar "M.mapKeys") (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (ELit (LInt 10))))) (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LString "a"))) (ETuple (ELit (LInt 2)) (ELit (LString "b")))))))))
(DTest false "mapKeys keeps the value of the greater original key when two keys collide" (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 0)) (ELit (LString "b"))) (ETuple (ELit (LInt 1)) (ELit (LString "d"))))) (EApp (EVar "entries") (EApp (EApp (EVar "M.mapKeys") (ELam ((PVar "$sec$s")) (EBinOp "/" (EVar "$sec$s") (ELit (LInt 2))))) (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 0)) (ELit (LString "a"))) (ETuple (ELit (LInt 1)) (ELit (LString "b"))) (ETuple (ELit (LInt 2)) (ELit (LString "c"))) (ETuple (ELit (LInt 3)) (ELit (LString "d")))))))))
(DTest false "mapKeys with a decreasing function still yields an ordered map" (EBlock (DoLet false false (PVar "got") (EApp (EApp (EVar "M.mapKeys") (ELam ((PVar "$sec$s")) (EBinOp "-" (ELit (LInt 0)) (EVar "$sec$s")))) (EApp (EVar "M.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (ETuple (EVar "i") (EVar "i")))) (ERangeList (ELit (LInt 1)) (ELit (LInt 40)) true))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "True") (EListLit (EUnOp "-" (ELit (LInt 40))) (EUnOp "-" (ELit (LInt 39))) (EUnOp "-" (ELit (LInt 38)))))) (ETuple (EApp (EVar "M.wellFormed") (EVar "got")) (EApp (EApp (EVar "take") (ELit (LInt 3))) (EApp (EVar "M.keys") (EVar "got"))))))))
(DTest false "mapKeys runs its function once per entry, in ascending key order" (EBlock (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false true (PVar "rename") (ELam ((PVar "k")) (EBlock (DoExpr (EApp (EVar "sleepMs") (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "k") (EUnOp "!" (EVar "seen"))))) (DoExpr (EBinOp "%" (EVar "k") (ELit (LInt 2))))))) (DoLet false false (PVar "got") (EApp (EApp (EVar "M.mapKeys") (EVar "rename")) (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 3)) (ELit (LString "c"))) (ETuple (ELit (LInt 1)) (ELit (LString "a"))) (ETuple (ELit (LInt 2)) (ELit (LString "b"))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ETuple (ELit (LInt 0)) (ELit (LString "b"))) (ETuple (ELit (LInt 1)) (ELit (LString "c")))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (ETuple (EApp (EVar "entries") (EVar "got")) (EApp (EVar "reverse") (EUnOp "!" (EVar "seen"))))))))
(DProp false "mapKeys keeps the map well formed and sorted" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "got") (EApp (EApp (EVar "M.mapKeys") (ELam ((PVar "k")) (EBinOp "%" (EVar "k") (ELit (LInt 5))))) (EApp (EVar "M.fromList") (EVar "xs")))) (DoExpr (EBinOp "&&" (EApp (EVar "M.wellFormed") (EVar "got")) (EBinOp "<=" (EApp (EVar "M.size") (EVar "got")) (ELit (LInt 9)))))))
(DTest false "partition of an empty map is two empty maps" (EBlock (DoLet false false (PTuple (PVar "a") (PVar "b")) (EApp (EApp (EVar "M.partition") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 0))))) (EAnnot (EApp (EVar "M.fromList") (EListLit)) (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit) (EListLit))) (ETuple (EApp (EVar "entries") (EVar "a")) (EApp (EVar "entries") (EVar "b")))))))
(DTest false "partition of a single entry puts it on the side the predicate names" (EBlock (DoLet false false (PVar "one") (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 5)))))) (DoLet false false (PTuple (PVar "yes") (PVar "no")) (EApp (EApp (EVar "M.partition") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 0))))) (EVar "one"))) (DoLet false false (PTuple (PVar "yes2") (PVar "no2")) (EApp (EApp (EVar "M.partition") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 9))))) (EVar "one"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 5)))) (EListLit) (EListLit) (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 5)))))) (ETuple (EApp (EVar "entries") (EVar "yes")) (EApp (EVar "entries") (EVar "no")) (EApp (EVar "entries") (EVar "yes2")) (EApp (EVar "entries") (EVar "no2")))))))
(DTest false "partition splits the entries by value" (EBlock (DoLet false false (PTuple (PVar "yes") (PVar "no")) (EApp (EApp (EVar "M.partition") (EVar "isEven")) (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10))) (ETuple (ELit (LInt 2)) (ELit (LInt 11))) (ETuple (ELit (LInt 3)) (ELit (LInt 12))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10))) (ETuple (ELit (LInt 3)) (ELit (LInt 12)))) (EListLit (ETuple (ELit (LInt 2)) (ELit (LInt 11)))))) (ETuple (EApp (EVar "entries") (EVar "yes")) (EApp (EVar "entries") (EVar "no")))))))
(DTest false "partitionWithKey splits the entries by key and value" (EBlock (DoLet false false (PTuple (PVar "yes") (PVar "no")) (EApp (EApp (EVar "M.partitionWithKey") (ELam ((PVar "k") (PVar "v")) (EBinOp ">" (EBinOp "+" (EVar "k") (EVar "v")) (ELit (LInt 12))))) (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10))) (ETuple (ELit (LInt 2)) (ELit (LInt 11))) (ETuple (ELit (LInt 3)) (ELit (LInt 12))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ETuple (ELit (LInt 2)) (ELit (LInt 11))) (ETuple (ELit (LInt 3)) (ELit (LInt 12)))) (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10)))))) (ETuple (EApp (EVar "entries") (EVar "yes")) (EApp (EVar "entries") (EVar "no")))))))
(DTest false "partitionWithKey runs its predicate once per entry, in ascending key order" (EBlock (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false true (PVar "p") (ELam ((PVar "k")) (ELam (PWild) (EBlock (DoExpr (EApp (EVar "sleepMs") (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "k") (EUnOp "!" (EVar "seen"))))) (DoExpr (EBinOp ">" (EVar "k") (ELit (LInt 2)))))))) (DoLet false false (PTuple (PVar "yes") (PVar "no")) (EApp (EApp (EVar "M.partitionWithKey") (EVar "p")) (EApp (EVar "M.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (ETuple (EVar "i") (EVar "i")))) (EListLit (ELit (LInt 4)) (ELit (LInt 1)) (ELit (LInt 3)) (ELit (LInt 2))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ELit (LInt 3)) (ELit (LInt 4))) (EListLit (ELit (LInt 1)) (ELit (LInt 2))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4))))) (ETuple (EApp (EVar "M.keys") (EVar "yes")) (EApp (EVar "M.keys") (EVar "no")) (EApp (EVar "reverse") (EUnOp "!" (EVar "seen"))))))))
(DProp false "partition halves are well formed and agree with filter" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "m") (EApp (EVar "M.fromList") (EVar "xs"))) (DoLet false false (PTuple (PVar "yes") (PVar "no")) (EApp (EApp (EVar "M.partition") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 0))))) (EVar "m"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "M.wellFormed") (EVar "yes")) (EApp (EVar "M.wellFormed") (EVar "no"))) (EBinOp "==" (EApp (EVar "entries") (EVar "yes")) (EApp (EVar "entries") (EApp (EApp (EVar "M.filterWithKey") (ELam (PWild (PVar "v")) (EBinOp ">" (EVar "v") (ELit (LInt 0))))) (EVar "m"))))) (EBinOp "==" (EApp (EVar "entries") (EVar "no")) (EApp (EVar "entries") (EApp (EApp (EVar "M.filterWithKey") (ELam (PWild (PVar "v")) (EApp (EVar "not") (EBinOp ">" (EVar "v") (ELit (LInt 0)))))) (EVar "m"))))) (EBinOp "==" (EBinOp "+" (EApp (EVar "M.size") (EVar "yes")) (EApp (EVar "M.size") (EVar "no"))) (EApp (EVar "M.size") (EVar "m")))))))
(DTest false "fromListWith of an empty list is empty" (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EVar "entries") (EApp (EApp (EVar "M.fromListWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))) (EAnnot (EListLit) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))))))
(DTest false "fromListWith of a single pair is that pair" (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 7))))) (EApp (EVar "entries") (EApp (EApp (EVar "M.fromListWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))) (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 7))))))))
(DTest false "fromListWith gives the function the later value first, as insertWith does" (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LString "a")) (ELit (LString "zyx"))) (ETuple (ELit (LString "b")) (ELit (LString "w"))))) (EApp (EVar "entries") (EApp (EApp (EVar "M.fromListWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "++" (EVar "$sec$a") (EVar "$sec$b")))) (EListLit (ETuple (ELit (LString "a")) (ELit (LString "x"))) (ETuple (ELit (LString "b")) (ELit (LString "w"))) (ETuple (ELit (LString "a")) (ELit (LString "y"))) (ETuple (ELit (LString "a")) (ELit (LString "z"))))))))
(DProp false "fromListWith agrees with a fold of insertWith and stays well formed" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "got") (EApp (EApp (EVar "M.fromListWith") (ELam ((PVar "n") (PVar "o")) (EBinOp "-" (EBinOp "*" (EVar "n") (ELit (LInt 3))) (EVar "o")))) (EVar "xs"))) (DoLet false false (PVar "model") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PTuple (PVar "k") (PVar "v"))) (EApp (EApp (EApp (EApp (EVar "M.insertWith") (ELam ((PVar "n") (PVar "o")) (EBinOp "-" (EBinOp "*" (EVar "n") (ELit (LInt 3))) (EVar "o")))) (EVar "k")) (EVar "v")) (EVar "m")))) (EVar "M.empty")) (EVar "xs"))) (DoExpr (EBinOp "&&" (EApp (EVar "M.wellFormed") (EVar "got")) (EBinOp "==" (EApp (EVar "entries") (EVar "got")) (EApp (EVar "entries") (EVar "model")))))))
(DTest false "split of an empty map is two empty maps and None" (EBlock (DoLet false false (PTuple (PVar "below") (PVar "found") (PVar "above")) (EApp (EApp (EVar "M.split") (ELit (LInt 1))) (EAnnot (EApp (EVar "M.fromList") (EListLit)) (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit) (EVar "None") (EListLit))) (ETuple (EApp (EVar "entries") (EVar "below")) (EVar "found") (EApp (EVar "entries") (EVar "above")))))))
(DTest false "split around a present key returns its value" (EBlock (DoLet false false (PTuple (PVar "below") (PVar "found") (PVar "above")) (EApp (EApp (EVar "M.split") (ELit (LInt 2))) (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LString "a"))) (ETuple (ELit (LInt 2)) (ELit (LString "b"))) (ETuple (ELit (LInt 3)) (ELit (LString "c"))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ETuple (ELit (LInt 1)) (ELit (LString "a")))) (EApp (EVar "Some") (ELit (LString "b"))) (EListLit (ETuple (ELit (LInt 3)) (ELit (LString "c")))))) (ETuple (EApp (EVar "entries") (EVar "below")) (EVar "found") (EApp (EVar "entries") (EVar "above")))))))
(DTest false "split around an absent key keeps every entry" (EBlock (DoLet false false (PTuple (PVar "below") (PVar "found") (PVar "above")) (EApp (EApp (EVar "M.split") (ELit (LInt 2))) (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LString "a"))) (ETuple (ELit (LInt 3)) (ELit (LString "c"))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ETuple (ELit (LInt 1)) (ELit (LString "a")))) (EVar "None") (EListLit (ETuple (ELit (LInt 3)) (ELit (LString "c")))))) (ETuple (EApp (EVar "entries") (EVar "below")) (EVar "found") (EApp (EVar "entries") (EVar "above")))))))
(DProp false "split halves are well formed and partition around the key" ((pp "k" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "m") (EApp (EVar "M.fromList") (EVar "xs"))) (DoLet false false (PTuple (PVar "below") (PVar "found") (PVar "above")) (EApp (EApp (EVar "M.split") (EVar "k")) (EVar "m"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "M.wellFormed") (EVar "below")) (EApp (EVar "M.wellFormed") (EVar "above"))) (EApp (EApp (EMethodRef "eq") (EVar "found")) (EApp (EApp (EVar "M.get") (EVar "k")) (EVar "m")))) (EApp (EApp (EDictApp "all") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (EVar "k")))) (EApp (EVar "M.keys") (EVar "below")))) (EApp (EApp (EDictApp "all") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (EVar "k")))) (EApp (EVar "M.keys") (EVar "above")))) (EBinOp "==" (EBinOp "+" (EBinOp "+" (EApp (EVar "M.size") (EVar "below")) (EApp (EVar "M.size") (EVar "above"))) (EIf (EApp (EVar "isSome") (EVar "found")) (ELit (LInt 1)) (ELit (LInt 0)))) (EApp (EVar "M.size") (EVar "m")))))))
(DTest false "neighbour lookups on an empty map are None" (EBlock (DoLet false false (PVar "m") (EAnnot (EApp (EVar "M.fromList") (EListLit)) (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EVar "None") (EVar "None") (EVar "None"))) (ETuple (EApp (EApp (EVar "M.getBelow") (ELit (LInt 1))) (EVar "m")) (EApp (EApp (EVar "M.getAtMost") (ELit (LInt 1))) (EVar "m")) (EApp (EApp (EVar "M.getAtLeast") (ELit (LInt 1))) (EVar "m")) (EApp (EApp (EVar "M.getAbove") (ELit (LInt 1))) (EVar "m")))))))
(DTest false "neighbour lookups on a single entry" (EBlock (DoLet false false (PVar "m") (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 5)) (ELit (LString "e")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (EVar "None") (EVar "None") (EApp (EVar "Some") (ETuple (ELit (LInt 5)) (ELit (LString "e")))) (EApp (EVar "Some") (ETuple (ELit (LInt 5)) (ELit (LString "e"))))) (EListLit (EApp (EVar "Some") (ETuple (ELit (LInt 5)) (ELit (LString "e")))) (EApp (EVar "Some") (ETuple (ELit (LInt 5)) (ELit (LString "e")))) (EApp (EVar "Some") (ETuple (ELit (LInt 5)) (ELit (LString "e")))) (EVar "None")))) (ETuple (EListLit (EApp (EApp (EVar "M.getBelow") (ELit (LInt 5))) (EVar "m")) (EApp (EApp (EVar "M.getBelow") (ELit (LInt 1))) (EVar "m")) (EApp (EApp (EVar "M.getAtMost") (ELit (LInt 5))) (EVar "m")) (EApp (EApp (EVar "M.getAtMost") (ELit (LInt 9))) (EVar "m"))) (EListLit (EApp (EApp (EVar "M.getAtLeast") (ELit (LInt 5))) (EVar "m")) (EApp (EApp (EVar "M.getAtLeast") (ELit (LInt 1))) (EVar "m")) (EApp (EApp (EVar "M.getAbove") (ELit (LInt 1))) (EVar "m")) (EApp (EApp (EVar "M.getAbove") (ELit (LInt 5))) (EVar "m"))))))))
(DTest false "neighbour lookups distinguish a present key from an absent one" (EBlock (DoLet false false (PVar "m") (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LString "a"))) (ETuple (ELit (LInt 3)) (ELit (LString "c"))) (ETuple (ELit (LInt 5)) (ELit (LString "e")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Some") (ETuple (ELit (LInt 1)) (ELit (LString "a")))) (EApp (EVar "Some") (ETuple (ELit (LInt 3)) (ELit (LString "c")))) (EApp (EVar "Some") (ETuple (ELit (LInt 3)) (ELit (LString "c")))) (EApp (EVar "Some") (ETuple (ELit (LInt 3)) (ELit (LString "c")))) (EApp (EVar "Some") (ETuple (ELit (LInt 3)) (ELit (LString "c")))) (EApp (EVar "Some") (ETuple (ELit (LInt 5)) (ELit (LString "e")))) (EApp (EVar "Some") (ETuple (ELit (LInt 5)) (ELit (LString "e")))) (EApp (EVar "Some") (ETuple (ELit (LInt 5)) (ELit (LString "e")))))) (EListLit (EApp (EApp (EVar "M.getBelow") (ELit (LInt 3))) (EVar "m")) (EApp (EApp (EVar "M.getBelow") (ELit (LInt 4))) (EVar "m")) (EApp (EApp (EVar "M.getAtMost") (ELit (LInt 3))) (EVar "m")) (EApp (EApp (EVar "M.getAtMost") (ELit (LInt 4))) (EVar "m")) (EApp (EApp (EVar "M.getAtLeast") (ELit (LInt 3))) (EVar "m")) (EApp (EApp (EVar "M.getAtLeast") (ELit (LInt 4))) (EVar "m")) (EApp (EApp (EVar "M.getAbove") (ELit (LInt 3))) (EVar "m")) (EApp (EApp (EVar "M.getAbove") (ELit (LInt 4))) (EVar "m")))))))
(DTest false "neighbour lookups past either end are None or the extreme entry" (EBlock (DoLet false false (PVar "m") (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LString "a"))) (ETuple (ELit (LInt 3)) (ELit (LString "c")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EApp (EVar "Some") (ETuple (ELit (LInt 3)) (ELit (LString "c")))) (EApp (EVar "Some") (ETuple (ELit (LInt 1)) (ELit (LString "a")))) (EVar "None"))) (ETuple (EApp (EApp (EVar "M.getBelow") (ELit (LInt 1))) (EVar "m")) (EApp (EApp (EVar "M.getBelow") (ELit (LInt 9))) (EVar "m")) (EApp (EApp (EVar "M.getAbove") (ELit (LInt 0))) (EVar "m")) (EApp (EApp (EVar "M.getAbove") (ELit (LInt 3))) (EVar "m")))))))
(DProp false "neighbour lookups agree with the entry list" ((pp "k" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "m") (EApp (EVar "M.fromList") (EVar "xs"))) (DoLet false false (PVar "es") (EApp (EVar "entries") (EVar "m"))) (DoLet false false (PVar "lastOf") (ELam ((PVar "ys")) (EMatch (EApp (EVar "reverse") (EVar "ys")) (arm (PList) () (EVar "None")) (arm (PCons (PVar "y") PWild) () (EApp (EVar "Some") (EVar "y")))))) (DoLet false false (PVar "firstOf") (ELam ((PVar "ys")) (EMatch (EVar "ys") (arm (PList) () (EVar "None")) (arm (PCons (PVar "y") PWild) () (EApp (EVar "Some") (EVar "y")))))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EMethodRef "eq") (EApp (EApp (EVar "M.getBelow") (EVar "k")) (EVar "m"))) (EApp (EVar "lastOf") (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "a") PWild)) (EBinOp "<" (EVar "a") (EVar "k")))) (EVar "es")))) (EApp (EApp (EMethodRef "eq") (EApp (EApp (EVar "M.getAtMost") (EVar "k")) (EVar "m"))) (EApp (EVar "lastOf") (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "a") PWild)) (EBinOp "<=" (EVar "a") (EVar "k")))) (EVar "es"))))) (EApp (EApp (EMethodRef "eq") (EApp (EApp (EVar "M.getAtLeast") (EVar "k")) (EVar "m"))) (EApp (EVar "firstOf") (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "a") PWild)) (EBinOp ">=" (EVar "a") (EVar "k")))) (EVar "es"))))) (EApp (EApp (EMethodRef "eq") (EApp (EApp (EVar "M.getAbove") (EVar "k")) (EVar "m"))) (EApp (EVar "firstOf") (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "a") PWild)) (EBinOp ">" (EVar "a") (EVar "k")))) (EVar "es"))))))))
(DTest false "restrictKeys and withoutKeys on an empty map are empty" (EBlock (DoLet false false (PVar "m") (EAnnot (EApp (EVar "M.fromList") (EListLit)) (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit) (EListLit))) (ETuple (EApp (EVar "entries") (EApp (EApp (EVar "M.restrictKeys") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2))))) (EVar "m"))) (EApp (EVar "entries") (EApp (EApp (EVar "M.withoutKeys") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2))))) (EVar "m"))))))))
(DTest false "restrictKeys with an empty set is empty and withoutKeys with an empty set is the map" (EBlock (DoLet false false (PVar "m") (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LString "a"))) (ETuple (ELit (LInt 2)) (ELit (LString "b")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit) (EListLit (ETuple (ELit (LInt 1)) (ELit (LString "a"))) (ETuple (ELit (LInt 2)) (ELit (LString "b")))))) (ETuple (EApp (EVar "entries") (EApp (EApp (EVar "M.restrictKeys") (EAnnot (EApp (EVar "S.fromList") (EListLit)) (TyApp (TyCon "S.Set") (TyCon "Int")))) (EVar "m"))) (EApp (EVar "entries") (EApp (EApp (EVar "M.withoutKeys") (EAnnot (EApp (EVar "S.fromList") (EListLit)) (TyApp (TyCon "S.Set") (TyCon "Int")))) (EVar "m"))))))))
(DTest false "restrictKeys keeps only the keys in the set, ignoring set elements the map lacks" (EBlock (DoLet false false (PVar "m") (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LString "a"))) (ETuple (ELit (LInt 2)) (ELit (LString "b"))) (ETuple (ELit (LInt 3)) (ELit (LString "c")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 1)) (ELit (LString "a"))) (ETuple (ELit (LInt 3)) (ELit (LString "c"))))) (EApp (EVar "entries") (EApp (EApp (EVar "M.restrictKeys") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 3)) (ELit (LInt 9)) (ELit (LInt 1))))) (EVar "m")))))))
(DTest false "withoutKeys drops the keys in the set, ignoring set elements the map lacks" (EBlock (DoLet false false (PVar "m") (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LString "a"))) (ETuple (ELit (LInt 2)) (ELit (LString "b"))) (ETuple (ELit (LInt 3)) (ELit (LString "c")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 2)) (ELit (LString "b"))))) (EApp (EVar "entries") (EApp (EApp (EVar "M.withoutKeys") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 3)) (ELit (LInt 9)) (ELit (LInt 1))))) (EVar "m")))))))
(DTest false "restrictKeys and withoutKeys take a list, repeated keys included" (EBlock (DoLet false false (PVar "m") (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LString "a"))) (ETuple (ELit (LInt 2)) (ELit (LString "b"))) (ETuple (ELit (LInt 3)) (ELit (LString "c")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ETuple (ELit (LInt 1)) (ELit (LString "a"))) (ETuple (ELit (LInt 3)) (ELit (LString "c")))) (EListLit (ETuple (ELit (LInt 2)) (ELit (LString "b")))))) (ETuple (EApp (EVar "entries") (EApp (EApp (EVar "M.restrictKeys") (EListLit (ELit (LInt 3)) (ELit (LInt 1)) (ELit (LInt 3)))) (EVar "m"))) (EApp (EVar "entries") (EApp (EApp (EVar "M.withoutKeys") (EListLit (ELit (LInt 3)) (ELit (LInt 1)) (ELit (LInt 3)))) (EVar "m"))))))))
(DProp false "restrictKeys and withoutKeys split a map and stay well formed" ((pp "xs" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))) (pp "ks" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "m") (EApp (EVar "M.fromList") (EVar "xs"))) (DoLet false false (PVar "s") (EApp (EVar "S.fromList") (EVar "ks"))) (DoLet false false (PVar "kept") (EApp (EApp (EVar "M.restrictKeys") (EVar "s")) (EVar "m"))) (DoLet false false (PVar "dropped") (EApp (EApp (EVar "M.withoutKeys") (EVar "s")) (EVar "m"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "M.wellFormed") (EVar "kept")) (EApp (EVar "M.wellFormed") (EVar "dropped"))) (EBinOp "==" (EApp (EVar "entries") (EVar "kept")) (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "k") PWild)) (EApp (EApp (EVar "S.has") (EVar "k")) (EVar "s")))) (EApp (EVar "entries") (EVar "m"))))) (EBinOp "==" (EApp (EVar "entries") (EVar "dropped")) (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "k") PWild)) (EApp (EVar "not") (EApp (EApp (EVar "S.has") (EVar "k")) (EVar "s"))))) (EApp (EVar "entries") (EVar "m"))))))))
