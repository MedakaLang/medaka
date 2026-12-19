# META
source_lines=508
stages=DESUGAR,MARK
# SOURCE
-- Tests for the `Hashable (Set a)`, `Eq (Set a)` and `Ord (Set a)` impls and the `Foldable` `foldUntil` in `stdlib/set.mdk`.

import set as S
import hash_map as HM
import list.{reverse, take}
import test.{
  Expectation, expectAll, expectEqual, expectGreaterThan, expectNotEqual
}
import seq as Q

-- A set of a type that has no `Ord`: only `S.empty` can make one.
data Opaque = Opaque Int

emptyOf : List a -> S.Set a
emptyOf _ = S.empty

test "empty has no elements and needs no Ord" =
  expectEqual
    (0, True)
    (S.size (emptyOf [Opaque 1]), isEmpty (emptyOf [Opaque 1]))

test "empty is the prelude's empty at an ordered element" =
  expectEqual (S.empty : S.Set Int) (empty : S.Set Int)

test "empty is the identity of union on either side" =
  let s : S.Set Int = S.fromList [1, 2]
  expectEqual (s, s) (S.union S.empty s, S.union s S.empty)

test "inserting into empty gives a well-formed singleton" =
  let s = S.insert 3 S.empty
  expectEqual (True, [3]) (S.wellFormed s, toList s)

test "Hashable Set: equal sets built in different orders hash equal" =
  expectEqual (hash (S.fromList [1, 2, 3])) (hash (S.fromList [3, 1, 2, 2]))

test "Hashable Set: different elements hash differently" =
  expectNotEqual (hash (S.fromList [1, 2])) (hash (S.fromList [1, 3]))

test "Hashable Set: a Set is a usable HashMap key" =
  let t = HM.fromList [(S.fromList [1, 2], "x")]
  expectEqual (Some "x") (HM.get (S.fromList [2, 1]) t)

-- # foldUntil

prop "foldUntil on a Set calls f on what foldUntil on its toList calls f on" (xs : List Int) (limit : Int) =
  let s = S.fromList xs
  let seenReal : Ref (List Int) = Ref []
  let seenModel : Ref (List Int) = Ref []
  let stepWith =
    seen acc x =>
      seen := x :: !seen
      if acc + x > limit then Break (acc * 1000 + x) else Continue (acc + x)
  let real = foldUntil (stepWith seenReal) 0 s
  let model = foldUntil (stepWith seenModel) 0 (toList s)
  real == model && !seenReal == !seenModel

test "foldUntil on a Set that breaks at the first element visits exactly one" =
  let s = S.fromList [3, 1, 2]
  let seen : Ref (List Int) = Ref []
  let breakFirst =
    _ x =>
      seen := x :: !seen
      Break x
  let result = foldUntil breakFirst 0 s
  expectEqual (1, [1]) (result, !seen)

test "foldUntil on an empty Set is the seed" =
  expectEqual 7 (foldUntil (_ x => Break x) 7 (S.fromList ([] : List Int)))

-- # Filtering

-- The predicate sees each element once, in ascending order, for any shape of
-- set. The result is bound before the Ref is read, so the walk has run by then.

test "set filter calls the predicate once per element, in ascending order" =
  let seen : Ref (List Int) = Ref []
  let visit n =
    seen := n :: !seen
    n % 3 == 0
  let kept = S.filter visit (S.fromList [5, 3, 9, 1, 7, 2, 8, 4, 6])
  expectEqual
    ([1, 2, 3, 4, 5, 6, 7, 8, 9], [3, 6, 9])
    (reverse !seen, toList kept)

test "set filter calls the predicate exactly size times" =
  let calls : Ref Int = Ref 0
  let count n =
    calls := !calls + 1
    n > 10
  let s = S.fromList [1..=20]
  let kept = S.filter count s
  expectEqual (S.size s, 10) (!calls, S.size kept)

prop "set filter agrees with the list filter on toList" (xs : List Int) =
  let s = S.fromList xs
  let p n = n % 3 == 0
  toList (S.filter p s) == filter p (toList s)

prop "set filter keeps a well-formed set" (xs : List Int) =
  S.wellFormed (S.filter (n => n % 3 == 0) (S.fromList xs))

prop "set filter with an always-true predicate keeps every element" (xs : List Int) =
  let s = S.fromList xs
  toList (S.filter (_ => True) s) == toList s

prop "set filter with an always-false predicate is empty" (xs : List Int) =
  isEmpty (S.filter (_ => False) (S.fromList xs))

-- The set of [lo, hi), built by halves so no call goes deeper than the tree.
buildRange : Int -> Int -> S.Set Int
buildRange lo hi
  | hi - lo <= 0 = S.fromList []
  | hi - lo == 1 = S.singleton lo
  | otherwise =
    let mid = lo + (hi - lo) / 2
    S.union (buildRange lo mid) (buildRange mid hi)

ascendingStep : (Int, Bool, Int) -> Int -> (Int, Bool, Int)
ascendingStep (prev, ok, n) x = (x, ok && prev < x, n + 1)

big : Int
big = 100000

test "set filter over a set of 100000 keeps the evens" =
  let kept = S.filter isEven (buildRange 0 big)
  let (_, ordered, count) = fold ascendingStep (-1, True, 0) kept
  expectEqual
    (50000, 50000, True, True, False)
    (S.size kept, count, ordered, S.has (big - 2) kept, S.has (big - 1) kept)

-- # toSeq and toSeqFrom

-- The set of the first n even numbers: 0, 2, ..., 2n - 2.
evenSet : Int -> S.Set Int
evenSet n = S.fromList (map (2 * _) [0..=n - 1])

-- The evens below 2n that are at least k, in ascending order.
evensAtLeast : Int -> Int -> List Int
evensAtLeast n k = filter (>= k) (map (2 * _) [0..=n - 1])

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

test "set toSeq and toSeqFrom compare no elements until the first element is requested" =
  let calls = Ref 0
  let st = S.fromList (map (i => CountedKey calls i) [0..=1000])
  calls := 0
  let whole = S.toSeq st
  let fromMiddle = S.toSeqFrom (CountedKey calls 500) st
  let builtCalls = !calls
  let firstFrom = map (fst >> keyNumber) (Q.next fromMiddle)
  let fromCalls = !calls
  let keys = map keyNumber (toList whole)
  expectAll [
    expectEqual 0 builtCalls,
    expectEqual (Some 500) firstFrom,
    expectGreaterThan 0 fromCalls,
    expectEqual [0..=1000] keys,
    expectEqual fromCalls !calls,
  ]

test "set toSeq walks the elements in ascending order" = expectAll [
  expectEqual [1, 2, 3, 5] (toList (S.toSeq (S.fromList [3, 1, 2, 5]))),
  expectEqual [] (toList (S.toSeq (S.fromList ([] : List Int)))),
]

test "set toSeqFrom: present, absent, below every key and above every key" =
  let st = S.fromList [3, 1, 2, 5]
  expectAll [
    expectEqual [2, 3, 5] (toList (S.toSeqFrom 2 st)),
    expectEqual [5] (toList (S.toSeqFrom 4 st)),
    expectEqual [] (toList (S.toSeqFrom 9 st)),
    expectEqual [1, 2, 3, 5] (toList (S.toSeqFrom 0 st)),
  ]

test "set toSeqFrom agrees with the evens at or above the key on trees of 0 to 17 elements" =
  expectAll
    (map
      (n =>
        expectAll
          (map
            (k =>
              expectEqual
                (evensAtLeast n k)
                (toList (S.toSeqFrom k (evenSet n))))
            [-1, 0, 1, 2, 2 * n - 1, 2 * n]))
      [0, 1, 2, 3, 15, 16, 17])

test "set toSeq over a set of 100000 elements" =
  let s = buildRange 0 big
  expectAll [
    expectEqual big (length (S.toSeq s)),
    expectEqual [big - 2, big - 1] (toList (S.toSeqFrom (big - 2) s)),
    expectEqual [0, 1] (toList (Q.take 2 (S.toSeq s))),
  ]

prop "set toSeq yields the elements that toList does" (xs : List Int) =
  toList (S.toSeq (S.fromList xs)) == toList (S.fromList xs)

prop "set toSeqFrom yields the elements at or above the key" (xs : List Int) (k : Int) =
  toList (S.toSeqFrom k (S.fromList xs))
    == filter (>= k) (toList (S.fromList xs))

-- # Eq and Ord walk both sets in lockstep

-- The verdicts the element lists give, which is what the instances must agree with.
-- A copy of `sameVerdicts` in map_test.mdk: a test sibling cannot import another test file.
sameVerdicts : S.Set Int -> S.Set Int -> Expectation
sameVerdicts a b = expectAll [
  expectEqual (eq (toList a) (toList b)) (a == b),
  expectEqual (compare (toList a) (toList b)) (compare a b),
  expectEqual (eq (toList b) (toList a)) (b == a),
  expectEqual (compare (toList b) (toList a)) (compare b a),
]

-- Sizes on both sides of each chunk boundary of the walk (16, then 32, 64, ...).
-- A copy of `lockstepSizes` in map_test.mdk: a test sibling cannot import another test file.
lockstepSizes : List Int
lockstepSizes = [0, 1, 2, 15, 16, 17, 31, 32, 33, 47, 48, 49, 100]

test "set Eq and Ord agree with the element lists when equal, a prefix or a proper extension" =
  expectAll
    (map
      (n =>
        let a = evenSet n
        expectAll [
          sameVerdicts a (S.fromList (reverse (toList a))),
          sameVerdicts a (S.fromList (take (n / 2) (toList a))),
          sameVerdicts a (S.insert (2 * n) a),
          sameVerdicts a (S.fromList (take (n - 1) (toList a))),
        ])
      lockstepSizes)

test "set Eq and Ord agree with the element lists when the last or the first element differs" =
  expectAll
    (map
      (n =>
        let a = evenSet n
        expectAll [
          sameVerdicts a (S.insert (2 * n - 1) (S.delete (2 * (n - 1)) a)),
          sameVerdicts a (S.insert 1 (S.delete 0 a)),
          sameVerdicts a (S.insert (-2) (S.delete 0 a)),
        ])
      lockstepSizes)

test "set Eq and Ord of empty sets" =
  let e = S.fromList ([] : List Int)
  expectAll [
    expectEqual e e,
    expectEqual Eq (compare e e),
    expectEqual Lt (compare e (S.singleton 1)),
    expectEqual Gt (compare (S.singleton 1) e),
    expectNotEqual e (S.singleton 1),
  ]

test "set Eq and Ord of two sets of 100000 elements" =
  let a = Q.fold (acc i => S.insert i acc) (S.fromList []) (Q.range 0 big)
  let b = buildRange 0 big
  expectAll [expectEqual a b, expectEqual Eq (compare a b)]

prop "set Eq agrees with the element lists" (xs : List Int) (ys : List Int) =
  S.fromList xs
    == S.fromList ys
    == (toList (S.fromList xs) == toList (S.fromList ys))

prop "set Ord agrees with the element lists" (xs : List Int) (ys : List Int) =
  compare (S.fromList xs) (S.fromList ys)
    == compare (toList (S.fromList xs)) (toList (S.fromList ys))

-- Whether `==` and `compare` on two sets give the verdicts of the element lists.
agreesAfter : S.Set Int -> S.Set Int -> Bool
agreesAfter a b =
  a == b == (toList a == toList b)
    && compare a b == compare (toList a) (toList b)
    && compare b a == compare (toList b) (toList a)

prop "set Eq and Ord agree with the element lists after one insert" (xs : List Int) (k : Int) =
  let a = S.fromList xs
  agreesAfter a (S.insert k a)

prop "set Eq and Ord agree with the element lists on a prefix" (xs : List Int) (n : Int) =
  let a = S.fromList xs
  agreesAfter a (S.fromList (take n (toList a)))

-- # map

test "map of an empty set is empty" =
  expectEqual [] (toList (S.map (+ 1) (S.fromList [] : S.Set Int)))

test "map collapses elements that share an image" =
  expectEqual
    [0, 1, 2]
    (toList (S.map (n => n % 3) (S.fromList [1, 2, 3, 4, 5])))

test "map with a decreasing function gives an ordered set" =
  let got = S.map (0 - _) (S.fromList [1..=40])
  expectEqual
    (True, reverse (map (0 - _) [1..=40]))
    (S.wellFormed got, toList got)

test "map calls its function once per element, in ascending order" =
  let seen = Ref []
  let step =
    n =>
      seen := n :: !seen
      n * 2
  let got = S.map step (S.fromList [3, 1, 2])
  expectEqual ([2, 4, 6], [3, 2, 1]) (toList got, !seen)

prop "map agrees with mapping the element list and stays well formed" (xs : List Int) =
  let got = S.map (n => n % 7) (S.fromList xs)
  S.wellFormed got && toList got == toList (S.fromList (map (n => n % 7) xs))

-- # partition

test "partition of an empty set is two empty sets" =
  let (yes, no) = S.partition (> 0) (S.fromList [] : S.Set Int)
  expectEqual ([], []) (toList yes, toList no)

test "partition of a single element puts it on the side the predicate names" =
  let (yes, no) = S.partition (> 0) (S.fromList [1])
  let (yes2, no2) = S.partition (> 9) (S.fromList [1])
  expectEqual
    ([1], [], [], [1])
    (toList yes, toList no, toList yes2, toList no2)

test "partition calls its predicate once per element, in ascending order" =
  let seen : Ref (List Int) = Ref []
  let p n =
    sleepMs 0
    seen := n :: !seen
    isEven n
  let (yes, no) = S.partition p (S.fromList [4, 1, 3, 2])
  expectEqual
    ([2, 4], [1, 3], [1, 2, 3, 4])
    (toList yes, toList no, reverse !seen)

prop "partition halves are well formed, disjoint and cover the set" (xs : List Int) =
  let s = S.fromList xs
  let (yes, no) = S.partition (> 0) s
  S.wellFormed yes
    && S.wellFormed no
    && toList yes == toList (S.filter (> 0) s)
    && S.size yes + S.size no == S.size s

-- # isDisjoint

test "isDisjoint holds with an empty set on either side" =
  let e : S.Set Int = S.fromList []
  expectEqual
    (True, True, True)
    (
      S.isDisjoint e (S.fromList [1]),
      S.isDisjoint (S.fromList [1]) e,
      S.isDisjoint e e,
    )

test "isDisjoint is false on a shared element and true otherwise" =
  expectEqual
    (False, True, False)
    (
      S.isDisjoint (S.fromList [1, 2]) (S.fromList [2, 3]),
      S.isDisjoint (S.fromList [1, 2]) (S.fromList [3, 4]),
      S.isDisjoint (S.fromList [5]) (S.fromList [5]),
    )

prop "isDisjoint agrees with an empty intersection" (xs : List Int) (ys : List Int) =
  let a = S.fromList xs
  let b = S.fromList ys
  S.isDisjoint a b == (S.size (S.intersection a b) == 0)

-- # unions

test "unions of no sets is empty and of one set is that set" =
  expectEqual
    ([], [1, 2])
    (
      toList (S.unions ([] : List (S.Set Int))),
      toList (S.unions [S.fromList [2, 1]]),
    )

test "unions collects the elements of every set" =
  expectEqual
    [1, 2, 3, 5]
    (toList (S.unions [S.fromList [1, 2], S.fromList [2, 3], S.fromList [5]]))

test "unions of 3,000 sets crosses the chunk boundary" =
  let got = S.unions (map (i => S.fromList [i, i + 1]) [1..=3000])
  expectEqual (3001, True) (S.size got, S.wellFormed got)

prop "unions agrees with folding union" (xs : List Int) (ys : List Int) (zs : List Int) =
  let sets = [S.fromList xs, S.fromList ys, S.fromList zs]
  let got = S.unions sets
  S.wellFormed got && toList got == toList (fold S.union (S.fromList []) sets)

-- # symmetricDifference

test "symmetricDifference with an empty set is the other set" =
  let e : S.Set Int = S.fromList []
  expectEqual
    ([1, 2], [1, 2], [])
    (
      toList (S.symmetricDifference e (S.fromList [1, 2])),
      toList (S.symmetricDifference (S.fromList [1, 2]) e),
      toList (S.symmetricDifference e e),
    )

test "symmetricDifference keeps the elements in exactly one set" =
  expectEqual
    [1, 4]
    (toList
      (S.symmetricDifference (S.fromList [1, 2, 3]) (S.fromList [2, 3, 4])))

test "symmetricDifference of a set with itself is empty" =
  expectEqual
    []
    (toList
      (S.symmetricDifference (S.fromList [1, 2, 3]) (S.fromList [3, 2, 1])))

prop "symmetricDifference is the union of the two differences and stays well formed" (xs : List Int) (ys : List Int) =
  let a = S.fromList xs
  let b = S.fromList ys
  let got = S.symmetricDifference a b
  S.wellFormed got
    && toList got == toList (S.union (S.difference a b) (S.difference b a))

-- # Neighbours

test "neighbour lookups on an empty set are None" =
  let s : S.Set Int = S.fromList []
  expectEqual
    (None, None, None, None)
    (S.getBelow 1 s, S.getAtMost 1 s, S.getAtLeast 1 s, S.getAbove 1 s)

test "neighbour lookups on a single element" =
  let s = S.fromList [5]
  expectEqual
    ([None, None, Some 5, Some 5], [Some 5, Some 5, Some 5, None])
    (
      [S.getBelow 5 s, S.getBelow 1 s, S.getAtMost 5 s, S.getAtMost 9 s],
      [S.getAtLeast 5 s, S.getAtLeast 1 s, S.getAbove 1 s, S.getAbove 5 s],
    )

test "neighbour lookups distinguish a present element from an absent one" =
  let s = S.fromList [1, 3, 5]
  expectEqual
    [Some 1, Some 3, Some 3, Some 3, Some 3, Some 5, Some 5, Some 5]
    [
      S.getBelow 3 s,
      S.getBelow 4 s,
      S.getAtMost 3 s,
      S.getAtMost 4 s,
      S.getAtLeast 3 s,
      S.getAtLeast 4 s,
      S.getAbove 3 s,
      S.getAbove 4 s,
    ]

prop "neighbour lookups agree with the element list" (x : Int) (xs : List Int) =
  let s = S.fromList xs
  let es = toList s
  let lastOf =
    ys => match reverse ys
      [] => None
      y :: _ => Some y
  let firstOf =
    ys => match ys
      [] => None
      y :: _ => Some y
  eq (S.getBelow x s) (lastOf (filter (< x) es))
    && eq (S.getAtMost x s) (lastOf (filter (<= x) es))
    && eq (S.getAtLeast x s) (firstOf (filter (>= x) es))
    && eq (S.getAbove x s) (firstOf (filter (> x) es))

-- # split

test "split of an empty set is two empty sets and False" =
  let (below, found, above) = S.split 1 (S.fromList [] : S.Set Int)
  expectEqual ([], False, []) (toList below, found, toList above)

test "split around a member reports it and drops it from both halves" =
  let (below, found, above) = S.split 2 (S.fromList [1, 2, 3])
  expectEqual ([1], True, [3]) (toList below, found, toList above)

test "split around a non-member keeps every element" =
  let (below, found, above) = S.split 2 (S.fromList [1, 3])
  expectEqual ([1], False, [3]) (toList below, found, toList above)

prop "split halves are well formed and partition around the element" (x : Int) (xs : List Int) =
  let s = S.fromList xs
  let (below, found, above) = S.split x s
  S.wellFormed below
    && S.wellFormed above
    && found == S.has x s
    && all (< x) (toList below)
    && all (> x) (toList above)
    && S.size below + S.size above + (if found then 1 else 0) == S.size s
# DESUGAR
(DUse false (UseAlias ("set") "S"))
(DUse false (UseAlias ("hash_map") "HM"))
(DUse false (UseGroup ("list") ((mem "reverse" false) (mem "take" false))))
(DUse false (UseGroup ("test") ((mem "Expectation" false) (mem "expectAll" false) (mem "expectEqual" false) (mem "expectGreaterThan" false) (mem "expectNotEqual" false))))
(DUse false (UseAlias ("seq") "Q"))
(DData Private "Opaque" () ((variant "Opaque" (ConPos (TyCon "Int")))) ())
(DTypeSig false "emptyOf" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "S.Set") (TyVar "a"))))
(DFunDef false "emptyOf" (PWild) (EVar "S.empty"))
(DTest false "empty has no elements and needs no Ord" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 0)) (EVar "True"))) (ETuple (EApp (EVar "S.size") (EApp (EVar "emptyOf") (EListLit (EApp (EVar "Opaque") (ELit (LInt 1)))))) (EApp (EVar "isEmpty") (EApp (EVar "emptyOf") (EListLit (EApp (EVar "Opaque") (ELit (LInt 1)))))))))
(DTest false "empty is the prelude's empty at an ordered element" (EApp (EApp (EVar "expectEqual") (EAnnot (EVar "S.empty") (TyApp (TyCon "S.Set") (TyCon "Int")))) (EAnnot (EVar "empty") (TyApp (TyCon "S.Set") (TyCon "Int")))))
(DTest false "empty is the identity of union on either side" (EBlock (DoLet false false (PVar "s") (EAnnot (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (TyApp (TyCon "S.Set") (TyCon "Int")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "s") (EVar "s"))) (ETuple (EApp (EApp (EVar "S.union") (EVar "S.empty")) (EVar "s")) (EApp (EApp (EVar "S.union") (EVar "s")) (EVar "S.empty")))))))
(DTest false "inserting into empty gives a well-formed singleton" (EBlock (DoLet false false (PVar "s") (EApp (EApp (EVar "S.insert") (ELit (LInt 3))) (EVar "S.empty"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "True") (EListLit (ELit (LInt 3))))) (ETuple (EApp (EVar "S.wellFormed") (EVar "s")) (EApp (EVar "toList") (EVar "s")))))))
(DTest false "Hashable Set: equal sets built in different orders hash equal" (EApp (EApp (EVar "expectEqual") (EApp (EVar "hash") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))))) (EApp (EVar "hash") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 3)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 2)))))))
(DTest false "Hashable Set: different elements hash differently" (EApp (EApp (EVar "expectNotEqual") (EApp (EVar "hash") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))))) (EApp (EVar "hash") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 3)))))))
(DTest false "Hashable Set: a Set is a usable HashMap key" (EBlock (DoLet false false (PVar "t") (EApp (EVar "HM.fromList") (EListLit (ETuple (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (ELit (LString "x")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "x")))) (EApp (EApp (EVar "HM.get") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 2)) (ELit (LInt 1))))) (EVar "t"))))))
(DProp false "foldUntil on a Set calls f on what foldUntil on its toList calls f on" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "limit" (TyCon "Int"))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "S.fromList") (EVar "xs"))) (DoLet false false (PVar "seenReal") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "seenModel") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "stepWith") (ELam ((PVar "seen") (PVar "acc") (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "seen"))))) (DoExpr (EIf (EBinOp ">" (EBinOp "+" (EVar "acc") (EVar "x")) (EVar "limit")) (EApp (EVar "Break") (EBinOp "+" (EBinOp "*" (EVar "acc") (ELit (LInt 1000))) (EVar "x"))) (EApp (EVar "Continue") (EBinOp "+" (EVar "acc") (EVar "x")))))))) (DoLet false false (PVar "real") (EApp (EApp (EApp (EVar "foldUntil") (EApp (EVar "stepWith") (EVar "seenReal"))) (ELit (LInt 0))) (EVar "s"))) (DoLet false false (PVar "model") (EApp (EApp (EApp (EVar "foldUntil") (EApp (EVar "stepWith") (EVar "seenModel"))) (ELit (LInt 0))) (EApp (EVar "toList") (EVar "s")))) (DoExpr (EBinOp "&&" (EBinOp "==" (EVar "real") (EVar "model")) (EBinOp "==" (EUnOp "!" (EVar "seenReal")) (EUnOp "!" (EVar "seenModel")))))))
(DTest false "foldUntil on a Set that breaks at the first element visits exactly one" (EBlock (DoLet false false (PVar "s") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 3)) (ELit (LInt 1)) (ELit (LInt 2))))) (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "breakFirst") (ELam (PWild (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "seen"))))) (DoExpr (EApp (EVar "Break") (EVar "x")))))) (DoLet false false (PVar "result") (EApp (EApp (EApp (EVar "foldUntil") (EVar "breakFirst")) (ELit (LInt 0))) (EVar "s"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 1)) (EListLit (ELit (LInt 1))))) (ETuple (EVar "result") (EUnOp "!" (EVar "seen")))))))
(DTest false "foldUntil on an empty Set is the seed" (EApp (EApp (EVar "expectEqual") (ELit (LInt 7))) (EApp (EApp (EApp (EVar "foldUntil") (ELam (PWild (PVar "x")) (EApp (EVar "Break") (EVar "x")))) (ELit (LInt 7))) (EApp (EVar "S.fromList") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))))))
(DTest false "set filter calls the predicate once per element, in ascending order" (EBlock (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false true (PVar "visit") (ELam ((PVar "n")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "n") (EUnOp "!" (EVar "seen"))))) (DoExpr (EBinOp "==" (EBinOp "%" (EVar "n") (ELit (LInt 3))) (ELit (LInt 0))))))) (DoLet false false (PVar "kept") (EApp (EApp (EVar "S.filter") (EVar "visit")) (EApp (EVar "S.fromList") (EListLit (ELit (LInt 5)) (ELit (LInt 3)) (ELit (LInt 9)) (ELit (LInt 1)) (ELit (LInt 7)) (ELit (LInt 2)) (ELit (LInt 8)) (ELit (LInt 4)) (ELit (LInt 6)))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)) (ELit (LInt 6)) (ELit (LInt 7)) (ELit (LInt 8)) (ELit (LInt 9))) (EListLit (ELit (LInt 3)) (ELit (LInt 6)) (ELit (LInt 9))))) (ETuple (EApp (EVar "reverse") (EUnOp "!" (EVar "seen"))) (EApp (EVar "toList") (EVar "kept")))))))
(DTest false "set filter calls the predicate exactly size times" (EBlock (DoLet false false (PVar "calls") (EAnnot (EApp (EVar "Ref") (ELit (LInt 0))) (TyApp (TyCon "Ref") (TyCon "Int")))) (DoLet false true (PVar "count") (ELam ((PVar "n")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1))))) (DoExpr (EBinOp ">" (EVar "n") (ELit (LInt 10))))))) (DoLet false false (PVar "s") (EApp (EVar "S.fromList") (ERangeList (ELit (LInt 1)) (ELit (LInt 20)) true))) (DoLet false false (PVar "kept") (EApp (EApp (EVar "S.filter") (EVar "count")) (EVar "s"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "S.size") (EVar "s")) (ELit (LInt 10)))) (ETuple (EUnOp "!" (EVar "calls")) (EApp (EVar "S.size") (EVar "kept")))))))
(DProp false "set filter agrees with the list filter on toList" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "S.fromList") (EVar "xs"))) (DoLet false true (PVar "p") (ELam ((PVar "n")) (EBinOp "==" (EBinOp "%" (EVar "n") (ELit (LInt 3))) (ELit (LInt 0))))) (DoExpr (EBinOp "==" (EApp (EVar "toList") (EApp (EApp (EVar "S.filter") (EVar "p")) (EVar "s"))) (EApp (EApp (EVar "filter") (EVar "p")) (EApp (EVar "toList") (EVar "s")))))))
(DProp false "set filter keeps a well-formed set" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EVar "S.wellFormed") (EApp (EApp (EVar "S.filter") (ELam ((PVar "n")) (EBinOp "==" (EBinOp "%" (EVar "n") (ELit (LInt 3))) (ELit (LInt 0))))) (EApp (EVar "S.fromList") (EVar "xs")))))
(DProp false "set filter with an always-true predicate keeps every element" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "S.fromList") (EVar "xs"))) (DoExpr (EBinOp "==" (EApp (EVar "toList") (EApp (EApp (EVar "S.filter") (ELam (PWild) (EVar "True"))) (EVar "s"))) (EApp (EVar "toList") (EVar "s"))))))
(DProp false "set filter with an always-false predicate is empty" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EVar "isEmpty") (EApp (EApp (EVar "S.filter") (ELam (PWild) (EVar "False"))) (EApp (EVar "S.fromList") (EVar "xs")))))
(DTypeSig false "buildRange" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "S.Set") (TyCon "Int")))))
(DFunDef false "buildRange" ((PVar "lo") (PVar "hi")) (EIf (EBinOp "<=" (EBinOp "-" (EVar "hi") (EVar "lo")) (ELit (LInt 0))) (EApp (EVar "S.fromList") (EListLit)) (EIf (EBinOp "==" (EBinOp "-" (EVar "hi") (EVar "lo")) (ELit (LInt 1))) (EApp (EVar "S.singleton") (EVar "lo")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "mid") (EBinOp "+" (EVar "lo") (EBinOp "/" (EBinOp "-" (EVar "hi") (EVar "lo")) (ELit (LInt 2))))) (DoExpr (EApp (EApp (EVar "S.union") (EApp (EApp (EVar "buildRange") (EVar "lo")) (EVar "mid"))) (EApp (EApp (EVar "buildRange") (EVar "mid")) (EVar "hi"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "ascendingStep" (TyFun (TyTuple (TyCon "Int") (TyCon "Bool") (TyCon "Int")) (TyFun (TyCon "Int") (TyTuple (TyCon "Int") (TyCon "Bool") (TyCon "Int")))))
(DFunDef false "ascendingStep" ((PTuple (PVar "prev") (PVar "ok") (PVar "n")) (PVar "x")) (ETuple (EVar "x") (EBinOp "&&" (EVar "ok") (EBinOp "<" (EVar "prev") (EVar "x"))) (EBinOp "+" (EVar "n") (ELit (LInt 1)))))
(DTypeSig false "big" (TyCon "Int"))
(DFunDef false "big" () (ELit (LInt 100000)))
(DTest false "set filter over a set of 100000 keeps the evens" (EBlock (DoLet false false (PVar "kept") (EApp (EApp (EVar "S.filter") (EVar "isEven")) (EApp (EApp (EVar "buildRange") (ELit (LInt 0))) (EVar "big")))) (DoLet false false (PTuple PWild (PVar "ordered") (PVar "count")) (EApp (EApp (EApp (EVar "fold") (EVar "ascendingStep")) (ETuple (EUnOp "-" (ELit (LInt 1))) (EVar "True") (ELit (LInt 0)))) (EVar "kept"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 50000)) (ELit (LInt 50000)) (EVar "True") (EVar "True") (EVar "False"))) (ETuple (EApp (EVar "S.size") (EVar "kept")) (EVar "count") (EVar "ordered") (EApp (EApp (EVar "S.has") (EBinOp "-" (EVar "big") (ELit (LInt 2)))) (EVar "kept")) (EApp (EApp (EVar "S.has") (EBinOp "-" (EVar "big") (ELit (LInt 1)))) (EVar "kept")))))))
(DTypeSig false "evenSet" (TyFun (TyCon "Int") (TyApp (TyCon "S.Set") (TyCon "Int"))))
(DFunDef false "evenSet" ((PVar "n")) (EApp (EVar "S.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "*" (ELit (LInt 2)) (EVar "$sec$s")))) (ERangeList (ELit (LInt 0)) (EBinOp "-" (EVar "n") (ELit (LInt 1))) true))))
(DTypeSig false "evensAtLeast" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "evensAtLeast" ((PVar "n") (PVar "k")) (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp ">=" (EVar "$sec$s") (EVar "k")))) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "*" (ELit (LInt 2)) (EVar "$sec$s")))) (ERangeList (ELit (LInt 0)) (EBinOp "-" (EVar "n") (ELit (LInt 1))) true))))
(DData Private "CountedKey" () ((variant "CountedKey" (ConPos (TyApp (TyCon "Ref") (TyCon "Int")) (TyCon "Int")))) ())
(DImpl false "Eq" ((TyCon "CountedKey")) () ((im "eq" ((PCon "CountedKey" PWild (PVar "a")) (PCon "CountedKey" PWild (PVar "b"))) (EBinOp "==" (EVar "a") (EVar "b")))))
(DImpl false "Ord" ((TyCon "CountedKey")) () ((im "compare" ((PCon "CountedKey" (PVar "calls") (PVar "a")) (PCon "CountedKey" PWild (PVar "b"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "compare") (EVar "a")) (EVar "b")))))))
(DTypeSig false "keyNumber" (TyFun (TyCon "CountedKey") (TyCon "Int")))
(DFunDef false "keyNumber" ((PCon "CountedKey" PWild (PVar "n"))) (EVar "n"))
(DTest false "set toSeq and toSeqFrom compare no elements until the first element is requested" (EBlock (DoLet false false (PVar "calls") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "st") (EApp (EVar "S.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "i")) (EApp (EApp (EVar "CountedKey") (EVar "calls")) (EVar "i")))) (ERangeList (ELit (LInt 0)) (ELit (LInt 1000)) true)))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "calls")) (ELit (LInt 0)))) (DoLet false false (PVar "whole") (EApp (EVar "S.toSeq") (EVar "st"))) (DoLet false false (PVar "fromMiddle") (EApp (EApp (EVar "S.toSeqFrom") (EApp (EApp (EVar "CountedKey") (EVar "calls")) (ELit (LInt 500)))) (EVar "st"))) (DoLet false false (PVar "builtCalls") (EUnOp "!" (EVar "calls"))) (DoLet false false (PVar "firstFrom") (EApp (EApp (EVar "map") (EBinOp ">>" (EVar "fst") (EVar "keyNumber"))) (EApp (EVar "Q.next") (EVar "fromMiddle")))) (DoLet false false (PVar "fromCalls") (EUnOp "!" (EVar "calls"))) (DoLet false false (PVar "keys") (EApp (EApp (EVar "map") (EVar "keyNumber")) (EApp (EVar "toList") (EVar "whole")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EVar "builtCalls")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 500)))) (EVar "firstFrom")) (EApp (EApp (EVar "expectGreaterThan") (ELit (LInt 0))) (EVar "fromCalls")) (EApp (EApp (EVar "expectEqual") (ERangeList (ELit (LInt 0)) (ELit (LInt 1000)) true)) (EVar "keys")) (EApp (EApp (EVar "expectEqual") (EVar "fromCalls")) (EUnOp "!" (EVar "calls"))))))))
(DTest false "set toSeq walks the elements in ascending order" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 5)))) (EApp (EVar "toList") (EApp (EVar "S.toSeq") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 3)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 5))))))) (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EVar "toList") (EApp (EVar "S.toSeq") (EApp (EVar "S.fromList") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int"))))))))))
(DTest false "set toSeqFrom: present, absent, below every key and above every key" (EBlock (DoLet false false (PVar "st") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 3)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 5))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 5)))) (EApp (EVar "toList") (EApp (EApp (EVar "S.toSeqFrom") (ELit (LInt 2))) (EVar "st")))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 5)))) (EApp (EVar "toList") (EApp (EApp (EVar "S.toSeqFrom") (ELit (LInt 4))) (EVar "st")))) (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EVar "toList") (EApp (EApp (EVar "S.toSeqFrom") (ELit (LInt 9))) (EVar "st")))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 5)))) (EApp (EVar "toList") (EApp (EApp (EVar "S.toSeqFrom") (ELit (LInt 0))) (EVar "st")))))))))
(DTest false "set toSeqFrom agrees with the evens at or above the key on trees of 0 to 17 elements" (EApp (EVar "expectAll") (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EApp (EVar "expectAll") (EApp (EApp (EVar "map") (ELam ((PVar "k")) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "evensAtLeast") (EVar "n")) (EVar "k"))) (EApp (EVar "toList") (EApp (EApp (EVar "S.toSeqFrom") (EVar "k")) (EApp (EVar "evenSet") (EVar "n"))))))) (EListLit (EUnOp "-" (ELit (LInt 1))) (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)) (EBinOp "-" (EBinOp "*" (ELit (LInt 2)) (EVar "n")) (ELit (LInt 1))) (EBinOp "*" (ELit (LInt 2)) (EVar "n"))))))) (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 15)) (ELit (LInt 16)) (ELit (LInt 17))))))
(DTest false "set toSeq over a set of 100000 elements" (EBlock (DoLet false false (PVar "s") (EApp (EApp (EVar "buildRange") (ELit (LInt 0))) (EVar "big"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "big")) (EApp (EVar "length") (EApp (EVar "S.toSeq") (EVar "s")))) (EApp (EApp (EVar "expectEqual") (EListLit (EBinOp "-" (EVar "big") (ELit (LInt 2))) (EBinOp "-" (EVar "big") (ELit (LInt 1))))) (EApp (EVar "toList") (EApp (EApp (EVar "S.toSeqFrom") (EBinOp "-" (EVar "big") (ELit (LInt 2)))) (EVar "s")))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 0)) (ELit (LInt 1)))) (EApp (EVar "toList") (EApp (EApp (EVar "Q.take") (ELit (LInt 2))) (EApp (EVar "S.toSeq") (EVar "s"))))))))))
(DProp false "set toSeq yields the elements that toList does" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "toList") (EApp (EVar "S.toSeq") (EApp (EVar "S.fromList") (EVar "xs")))) (EApp (EVar "toList") (EApp (EVar "S.fromList") (EVar "xs")))))
(DProp false "set toSeqFrom yields the elements at or above the key" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "k" (TyCon "Int"))) (EBinOp "==" (EApp (EVar "toList") (EApp (EApp (EVar "S.toSeqFrom") (EVar "k")) (EApp (EVar "S.fromList") (EVar "xs")))) (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp ">=" (EVar "$sec$s") (EVar "k")))) (EApp (EVar "toList") (EApp (EVar "S.fromList") (EVar "xs"))))))
(DTypeSig false "sameVerdicts" (TyFun (TyApp (TyCon "S.Set") (TyCon "Int")) (TyFun (TyApp (TyCon "S.Set") (TyCon "Int")) (TyCon "Expectation"))))
(DFunDef false "sameVerdicts" ((PVar "a") (PVar "b")) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "eq") (EApp (EVar "toList") (EVar "a"))) (EApp (EVar "toList") (EVar "b")))) (EBinOp "==" (EVar "a") (EVar "b"))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "compare") (EApp (EVar "toList") (EVar "a"))) (EApp (EVar "toList") (EVar "b")))) (EApp (EApp (EVar "compare") (EVar "a")) (EVar "b"))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "eq") (EApp (EVar "toList") (EVar "b"))) (EApp (EVar "toList") (EVar "a")))) (EBinOp "==" (EVar "b") (EVar "a"))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "compare") (EApp (EVar "toList") (EVar "b"))) (EApp (EVar "toList") (EVar "a")))) (EApp (EApp (EVar "compare") (EVar "b")) (EVar "a"))))))
(DTypeSig false "lockstepSizes" (TyApp (TyCon "List") (TyCon "Int")))
(DFunDef false "lockstepSizes" () (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 15)) (ELit (LInt 16)) (ELit (LInt 17)) (ELit (LInt 31)) (ELit (LInt 32)) (ELit (LInt 33)) (ELit (LInt 47)) (ELit (LInt 48)) (ELit (LInt 49)) (ELit (LInt 100))))
(DTest false "set Eq and Ord agree with the element lists when equal, a prefix or a proper extension" (EApp (EVar "expectAll") (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EBlock (DoLet false false (PVar "a") (EApp (EVar "evenSet") (EVar "n"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "sameVerdicts") (EVar "a")) (EApp (EVar "S.fromList") (EApp (EVar "reverse") (EApp (EVar "toList") (EVar "a"))))) (EApp (EApp (EVar "sameVerdicts") (EVar "a")) (EApp (EVar "S.fromList") (EApp (EApp (EVar "take") (EBinOp "/" (EVar "n") (ELit (LInt 2)))) (EApp (EVar "toList") (EVar "a"))))) (EApp (EApp (EVar "sameVerdicts") (EVar "a")) (EApp (EApp (EVar "S.insert") (EBinOp "*" (ELit (LInt 2)) (EVar "n"))) (EVar "a"))) (EApp (EApp (EVar "sameVerdicts") (EVar "a")) (EApp (EVar "S.fromList") (EApp (EApp (EVar "take") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EApp (EVar "toList") (EVar "a"))))))))))) (EVar "lockstepSizes"))))
(DTest false "set Eq and Ord agree with the element lists when the last or the first element differs" (EApp (EVar "expectAll") (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EBlock (DoLet false false (PVar "a") (EApp (EVar "evenSet") (EVar "n"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "sameVerdicts") (EVar "a")) (EApp (EApp (EVar "S.insert") (EBinOp "-" (EBinOp "*" (ELit (LInt 2)) (EVar "n")) (ELit (LInt 1)))) (EApp (EApp (EVar "S.delete") (EBinOp "*" (ELit (LInt 2)) (EBinOp "-" (EVar "n") (ELit (LInt 1))))) (EVar "a")))) (EApp (EApp (EVar "sameVerdicts") (EVar "a")) (EApp (EApp (EVar "S.insert") (ELit (LInt 1))) (EApp (EApp (EVar "S.delete") (ELit (LInt 0))) (EVar "a")))) (EApp (EApp (EVar "sameVerdicts") (EVar "a")) (EApp (EApp (EVar "S.insert") (EUnOp "-" (ELit (LInt 2)))) (EApp (EApp (EVar "S.delete") (ELit (LInt 0))) (EVar "a")))))))))) (EVar "lockstepSizes"))))
(DTest false "set Eq and Ord of empty sets" (EBlock (DoLet false false (PVar "e") (EApp (EVar "S.fromList") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int"))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "e")) (EVar "e")) (EApp (EApp (EVar "expectEqual") (EVar "Eq")) (EApp (EApp (EVar "compare") (EVar "e")) (EVar "e"))) (EApp (EApp (EVar "expectEqual") (EVar "Lt")) (EApp (EApp (EVar "compare") (EVar "e")) (EApp (EVar "S.singleton") (ELit (LInt 1))))) (EApp (EApp (EVar "expectEqual") (EVar "Gt")) (EApp (EApp (EVar "compare") (EApp (EVar "S.singleton") (ELit (LInt 1)))) (EVar "e"))) (EApp (EApp (EVar "expectNotEqual") (EVar "e")) (EApp (EVar "S.singleton") (ELit (LInt 1)))))))))
(DTest false "set Eq and Ord of two sets of 100000 elements" (EBlock (DoLet false false (PVar "a") (EApp (EApp (EApp (EVar "Q.fold") (ELam ((PVar "acc") (PVar "i")) (EApp (EApp (EVar "S.insert") (EVar "i")) (EVar "acc")))) (EApp (EVar "S.fromList") (EListLit))) (EApp (EApp (EVar "Q.range") (ELit (LInt 0))) (EVar "big")))) (DoLet false false (PVar "b") (EApp (EApp (EVar "buildRange") (ELit (LInt 0))) (EVar "big"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "a")) (EVar "b")) (EApp (EApp (EVar "expectEqual") (EVar "Eq")) (EApp (EApp (EVar "compare") (EVar "a")) (EVar "b"))))))))
(DProp false "set Eq agrees with the element lists" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EBinOp "==" (EApp (EVar "S.fromList") (EVar "xs")) (EApp (EVar "S.fromList") (EVar "ys"))) (EBinOp "==" (EApp (EVar "toList") (EApp (EVar "S.fromList") (EVar "xs"))) (EApp (EVar "toList") (EApp (EVar "S.fromList") (EVar "ys"))))))
(DProp false "set Ord agrees with the element lists" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EApp (EVar "compare") (EApp (EVar "S.fromList") (EVar "xs"))) (EApp (EVar "S.fromList") (EVar "ys"))) (EApp (EApp (EVar "compare") (EApp (EVar "toList") (EApp (EVar "S.fromList") (EVar "xs")))) (EApp (EVar "toList") (EApp (EVar "S.fromList") (EVar "ys"))))))
(DTypeSig false "agreesAfter" (TyFun (TyApp (TyCon "S.Set") (TyCon "Int")) (TyFun (TyApp (TyCon "S.Set") (TyCon "Int")) (TyCon "Bool"))))
(DFunDef false "agreesAfter" ((PVar "a") (PVar "b")) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EBinOp "==" (EVar "a") (EVar "b")) (EBinOp "==" (EApp (EVar "toList") (EVar "a")) (EApp (EVar "toList") (EVar "b")))) (EBinOp "==" (EApp (EApp (EVar "compare") (EVar "a")) (EVar "b")) (EApp (EApp (EVar "compare") (EApp (EVar "toList") (EVar "a"))) (EApp (EVar "toList") (EVar "b"))))) (EBinOp "==" (EApp (EApp (EVar "compare") (EVar "b")) (EVar "a")) (EApp (EApp (EVar "compare") (EApp (EVar "toList") (EVar "b"))) (EApp (EVar "toList") (EVar "a"))))))
(DProp false "set Eq and Ord agree with the element lists after one insert" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "k" (TyCon "Int"))) (EBlock (DoLet false false (PVar "a") (EApp (EVar "S.fromList") (EVar "xs"))) (DoExpr (EApp (EApp (EVar "agreesAfter") (EVar "a")) (EApp (EApp (EVar "S.insert") (EVar "k")) (EVar "a"))))))
(DProp false "set Eq and Ord agree with the element lists on a prefix" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "a") (EApp (EVar "S.fromList") (EVar "xs"))) (DoExpr (EApp (EApp (EVar "agreesAfter") (EVar "a")) (EApp (EVar "S.fromList") (EApp (EApp (EVar "take") (EVar "n")) (EApp (EVar "toList") (EVar "a"))))))))
(DTest false "map of an empty set is empty" (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EVar "toList") (EApp (EApp (EVar "S.map") (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (ELit (LInt 1))))) (EAnnot (EApp (EVar "S.fromList") (EListLit)) (TyApp (TyCon "S.Set") (TyCon "Int")))))))
(DTest false "map collapses elements that share an image" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)))) (EApp (EVar "toList") (EApp (EApp (EVar "S.map") (ELam ((PVar "n")) (EBinOp "%" (EVar "n") (ELit (LInt 3))))) (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5))))))))
(DTest false "map with a decreasing function gives an ordered set" (EBlock (DoLet false false (PVar "got") (EApp (EApp (EVar "S.map") (ELam ((PVar "$sec$s")) (EBinOp "-" (ELit (LInt 0)) (EVar "$sec$s")))) (EApp (EVar "S.fromList") (ERangeList (ELit (LInt 1)) (ELit (LInt 40)) true)))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "True") (EApp (EVar "reverse") (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "-" (ELit (LInt 0)) (EVar "$sec$s")))) (ERangeList (ELit (LInt 1)) (ELit (LInt 40)) true))))) (ETuple (EApp (EVar "S.wellFormed") (EVar "got")) (EApp (EVar "toList") (EVar "got")))))))
(DTest false "map calls its function once per element, in ascending order" (EBlock (DoLet false false (PVar "seen") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "step") (ELam ((PVar "n")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "n") (EUnOp "!" (EVar "seen"))))) (DoExpr (EBinOp "*" (EVar "n") (ELit (LInt 2))))))) (DoLet false false (PVar "got") (EApp (EApp (EVar "S.map") (EVar "step")) (EApp (EVar "S.fromList") (EListLit (ELit (LInt 3)) (ELit (LInt 1)) (ELit (LInt 2)))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ELit (LInt 2)) (ELit (LInt 4)) (ELit (LInt 6))) (EListLit (ELit (LInt 3)) (ELit (LInt 2)) (ELit (LInt 1))))) (ETuple (EApp (EVar "toList") (EVar "got")) (EUnOp "!" (EVar "seen")))))))
(DProp false "map agrees with mapping the element list and stays well formed" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "got") (EApp (EApp (EVar "S.map") (ELam ((PVar "n")) (EBinOp "%" (EVar "n") (ELit (LInt 7))))) (EApp (EVar "S.fromList") (EVar "xs")))) (DoExpr (EBinOp "&&" (EApp (EVar "S.wellFormed") (EVar "got")) (EBinOp "==" (EApp (EVar "toList") (EVar "got")) (EApp (EVar "toList") (EApp (EVar "S.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EBinOp "%" (EVar "n") (ELit (LInt 7))))) (EVar "xs")))))))))
(DTest false "partition of an empty set is two empty sets" (EBlock (DoLet false false (PTuple (PVar "yes") (PVar "no")) (EApp (EApp (EVar "S.partition") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 0))))) (EAnnot (EApp (EVar "S.fromList") (EListLit)) (TyApp (TyCon "S.Set") (TyCon "Int"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit) (EListLit))) (ETuple (EApp (EVar "toList") (EVar "yes")) (EApp (EVar "toList") (EVar "no")))))))
(DTest false "partition of a single element puts it on the side the predicate names" (EBlock (DoLet false false (PTuple (PVar "yes") (PVar "no")) (EApp (EApp (EVar "S.partition") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 0))))) (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)))))) (DoLet false false (PTuple (PVar "yes2") (PVar "no2")) (EApp (EApp (EVar "S.partition") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 9))))) (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ELit (LInt 1))) (EListLit) (EListLit) (EListLit (ELit (LInt 1))))) (ETuple (EApp (EVar "toList") (EVar "yes")) (EApp (EVar "toList") (EVar "no")) (EApp (EVar "toList") (EVar "yes2")) (EApp (EVar "toList") (EVar "no2")))))))
(DTest false "partition calls its predicate once per element, in ascending order" (EBlock (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false true (PVar "p") (ELam ((PVar "n")) (EBlock (DoExpr (EApp (EVar "sleepMs") (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "n") (EUnOp "!" (EVar "seen"))))) (DoExpr (EApp (EVar "isEven") (EVar "n")))))) (DoLet false false (PTuple (PVar "yes") (PVar "no")) (EApp (EApp (EVar "S.partition") (EVar "p")) (EApp (EVar "S.fromList") (EListLit (ELit (LInt 4)) (ELit (LInt 1)) (ELit (LInt 3)) (ELit (LInt 2)))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ELit (LInt 2)) (ELit (LInt 4))) (EListLit (ELit (LInt 1)) (ELit (LInt 3))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4))))) (ETuple (EApp (EVar "toList") (EVar "yes")) (EApp (EVar "toList") (EVar "no")) (EApp (EVar "reverse") (EUnOp "!" (EVar "seen"))))))))
(DProp false "partition halves are well formed, disjoint and cover the set" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "S.fromList") (EVar "xs"))) (DoLet false false (PTuple (PVar "yes") (PVar "no")) (EApp (EApp (EVar "S.partition") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 0))))) (EVar "s"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "S.wellFormed") (EVar "yes")) (EApp (EVar "S.wellFormed") (EVar "no"))) (EBinOp "==" (EApp (EVar "toList") (EVar "yes")) (EApp (EVar "toList") (EApp (EApp (EVar "S.filter") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 0))))) (EVar "s"))))) (EBinOp "==" (EBinOp "+" (EApp (EVar "S.size") (EVar "yes")) (EApp (EVar "S.size") (EVar "no"))) (EApp (EVar "S.size") (EVar "s")))))))
(DTest false "isDisjoint holds with an empty set on either side" (EBlock (DoLet false false (PVar "e") (EAnnot (EApp (EVar "S.fromList") (EListLit)) (TyApp (TyCon "S.Set") (TyCon "Int")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "True") (EVar "True") (EVar "True"))) (ETuple (EApp (EApp (EVar "S.isDisjoint") (EVar "e")) (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1))))) (EApp (EApp (EVar "S.isDisjoint") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1))))) (EVar "e")) (EApp (EApp (EVar "S.isDisjoint") (EVar "e")) (EVar "e")))))))
(DTest false "isDisjoint is false on a shared element and true otherwise" (EApp (EApp (EVar "expectEqual") (ETuple (EVar "False") (EVar "True") (EVar "False"))) (ETuple (EApp (EApp (EVar "S.isDisjoint") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2))))) (EApp (EVar "S.fromList") (EListLit (ELit (LInt 2)) (ELit (LInt 3))))) (EApp (EApp (EVar "S.isDisjoint") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2))))) (EApp (EVar "S.fromList") (EListLit (ELit (LInt 3)) (ELit (LInt 4))))) (EApp (EApp (EVar "S.isDisjoint") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 5))))) (EApp (EVar "S.fromList") (EListLit (ELit (LInt 5))))))))
(DProp false "isDisjoint agrees with an empty intersection" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "a") (EApp (EVar "S.fromList") (EVar "xs"))) (DoLet false false (PVar "b") (EApp (EVar "S.fromList") (EVar "ys"))) (DoExpr (EBinOp "==" (EApp (EApp (EVar "S.isDisjoint") (EVar "a")) (EVar "b")) (EBinOp "==" (EApp (EVar "S.size") (EApp (EApp (EVar "S.intersection") (EVar "a")) (EVar "b"))) (ELit (LInt 0)))))))
(DTest false "unions of no sets is empty and of one set is that set" (EApp (EApp (EVar "expectEqual") (ETuple (EListLit) (EListLit (ELit (LInt 1)) (ELit (LInt 2))))) (ETuple (EApp (EVar "toList") (EApp (EVar "S.unions") (EAnnot (EListLit) (TyApp (TyCon "List") (TyApp (TyCon "S.Set") (TyCon "Int")))))) (EApp (EVar "toList") (EApp (EVar "S.unions") (EListLit (EApp (EVar "S.fromList") (EListLit (ELit (LInt 2)) (ELit (LInt 1))))))))))
(DTest false "unions collects the elements of every set" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 5)))) (EApp (EVar "toList") (EApp (EVar "S.unions") (EListLit (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (EApp (EVar "S.fromList") (EListLit (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EVar "S.fromList") (EListLit (ELit (LInt 5)))))))))
(DTest false "unions of 3,000 sets crosses the chunk boundary" (EBlock (DoLet false false (PVar "got") (EApp (EVar "S.unions") (EApp (EApp (EVar "map") (ELam ((PVar "i")) (EApp (EVar "S.fromList") (EListLit (EVar "i") (EBinOp "+" (EVar "i") (ELit (LInt 1))))))) (ERangeList (ELit (LInt 1)) (ELit (LInt 3000)) true)))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 3001)) (EVar "True"))) (ETuple (EApp (EVar "S.size") (EVar "got")) (EApp (EVar "S.wellFormed") (EVar "got")))))))
(DProp false "unions agrees with folding union" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int"))) (pp "zs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "sets") (EListLit (EApp (EVar "S.fromList") (EVar "xs")) (EApp (EVar "S.fromList") (EVar "ys")) (EApp (EVar "S.fromList") (EVar "zs")))) (DoLet false false (PVar "got") (EApp (EVar "S.unions") (EVar "sets"))) (DoExpr (EBinOp "&&" (EApp (EVar "S.wellFormed") (EVar "got")) (EBinOp "==" (EApp (EVar "toList") (EVar "got")) (EApp (EVar "toList") (EApp (EApp (EApp (EVar "fold") (EVar "S.union")) (EApp (EVar "S.fromList") (EListLit))) (EVar "sets"))))))))
(DTest false "symmetricDifference with an empty set is the other set" (EBlock (DoLet false false (PVar "e") (EAnnot (EApp (EVar "S.fromList") (EListLit)) (TyApp (TyCon "S.Set") (TyCon "Int")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ELit (LInt 1)) (ELit (LInt 2))) (EListLit (ELit (LInt 1)) (ELit (LInt 2))) (EListLit))) (ETuple (EApp (EVar "toList") (EApp (EApp (EVar "S.symmetricDifference") (EVar "e")) (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))))) (EApp (EVar "toList") (EApp (EApp (EVar "S.symmetricDifference") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2))))) (EVar "e"))) (EApp (EVar "toList") (EApp (EApp (EVar "S.symmetricDifference") (EVar "e")) (EVar "e"))))))))
(DTest false "symmetricDifference keeps the elements in exactly one set" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 4)))) (EApp (EVar "toList") (EApp (EApp (EVar "S.symmetricDifference") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (EApp (EVar "S.fromList") (EListLit (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4))))))))
(DTest false "symmetricDifference of a set with itself is empty" (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EVar "toList") (EApp (EApp (EVar "S.symmetricDifference") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (EApp (EVar "S.fromList") (EListLit (ELit (LInt 3)) (ELit (LInt 2)) (ELit (LInt 1))))))))
(DProp false "symmetricDifference is the union of the two differences and stays well formed" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "a") (EApp (EVar "S.fromList") (EVar "xs"))) (DoLet false false (PVar "b") (EApp (EVar "S.fromList") (EVar "ys"))) (DoLet false false (PVar "got") (EApp (EApp (EVar "S.symmetricDifference") (EVar "a")) (EVar "b"))) (DoExpr (EBinOp "&&" (EApp (EVar "S.wellFormed") (EVar "got")) (EBinOp "==" (EApp (EVar "toList") (EVar "got")) (EApp (EVar "toList") (EApp (EApp (EVar "S.union") (EApp (EApp (EVar "S.difference") (EVar "a")) (EVar "b"))) (EApp (EApp (EVar "S.difference") (EVar "b")) (EVar "a")))))))))
(DTest false "neighbour lookups on an empty set are None" (EBlock (DoLet false false (PVar "s") (EAnnot (EApp (EVar "S.fromList") (EListLit)) (TyApp (TyCon "S.Set") (TyCon "Int")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EVar "None") (EVar "None") (EVar "None"))) (ETuple (EApp (EApp (EVar "S.getBelow") (ELit (LInt 1))) (EVar "s")) (EApp (EApp (EVar "S.getAtMost") (ELit (LInt 1))) (EVar "s")) (EApp (EApp (EVar "S.getAtLeast") (ELit (LInt 1))) (EVar "s")) (EApp (EApp (EVar "S.getAbove") (ELit (LInt 1))) (EVar "s")))))))
(DTest false "neighbour lookups on a single element" (EBlock (DoLet false false (PVar "s") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 5))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (EVar "None") (EVar "None") (EApp (EVar "Some") (ELit (LInt 5))) (EApp (EVar "Some") (ELit (LInt 5)))) (EListLit (EApp (EVar "Some") (ELit (LInt 5))) (EApp (EVar "Some") (ELit (LInt 5))) (EApp (EVar "Some") (ELit (LInt 5))) (EVar "None")))) (ETuple (EListLit (EApp (EApp (EVar "S.getBelow") (ELit (LInt 5))) (EVar "s")) (EApp (EApp (EVar "S.getBelow") (ELit (LInt 1))) (EVar "s")) (EApp (EApp (EVar "S.getAtMost") (ELit (LInt 5))) (EVar "s")) (EApp (EApp (EVar "S.getAtMost") (ELit (LInt 9))) (EVar "s"))) (EListLit (EApp (EApp (EVar "S.getAtLeast") (ELit (LInt 5))) (EVar "s")) (EApp (EApp (EVar "S.getAtLeast") (ELit (LInt 1))) (EVar "s")) (EApp (EApp (EVar "S.getAbove") (ELit (LInt 1))) (EVar "s")) (EApp (EApp (EVar "S.getAbove") (ELit (LInt 5))) (EVar "s"))))))))
(DTest false "neighbour lookups distinguish a present element from an absent one" (EBlock (DoLet false false (PVar "s") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 3)) (ELit (LInt 5))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Some") (ELit (LInt 1))) (EApp (EVar "Some") (ELit (LInt 3))) (EApp (EVar "Some") (ELit (LInt 3))) (EApp (EVar "Some") (ELit (LInt 3))) (EApp (EVar "Some") (ELit (LInt 3))) (EApp (EVar "Some") (ELit (LInt 5))) (EApp (EVar "Some") (ELit (LInt 5))) (EApp (EVar "Some") (ELit (LInt 5))))) (EListLit (EApp (EApp (EVar "S.getBelow") (ELit (LInt 3))) (EVar "s")) (EApp (EApp (EVar "S.getBelow") (ELit (LInt 4))) (EVar "s")) (EApp (EApp (EVar "S.getAtMost") (ELit (LInt 3))) (EVar "s")) (EApp (EApp (EVar "S.getAtMost") (ELit (LInt 4))) (EVar "s")) (EApp (EApp (EVar "S.getAtLeast") (ELit (LInt 3))) (EVar "s")) (EApp (EApp (EVar "S.getAtLeast") (ELit (LInt 4))) (EVar "s")) (EApp (EApp (EVar "S.getAbove") (ELit (LInt 3))) (EVar "s")) (EApp (EApp (EVar "S.getAbove") (ELit (LInt 4))) (EVar "s")))))))
(DProp false "neighbour lookups agree with the element list" ((pp "x" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "S.fromList") (EVar "xs"))) (DoLet false false (PVar "es") (EApp (EVar "toList") (EVar "s"))) (DoLet false false (PVar "lastOf") (ELam ((PVar "ys")) (EMatch (EApp (EVar "reverse") (EVar "ys")) (arm (PList) () (EVar "None")) (arm (PCons (PVar "y") PWild) () (EApp (EVar "Some") (EVar "y")))))) (DoLet false false (PVar "firstOf") (ELam ((PVar "ys")) (EMatch (EVar "ys") (arm (PList) () (EVar "None")) (arm (PCons (PVar "y") PWild) () (EApp (EVar "Some") (EVar "y")))))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "eq") (EApp (EApp (EVar "S.getBelow") (EVar "x")) (EVar "s"))) (EApp (EVar "lastOf") (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (EVar "x")))) (EVar "es")))) (EApp (EApp (EVar "eq") (EApp (EApp (EVar "S.getAtMost") (EVar "x")) (EVar "s"))) (EApp (EVar "lastOf") (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp "<=" (EVar "$sec$s") (EVar "x")))) (EVar "es"))))) (EApp (EApp (EVar "eq") (EApp (EApp (EVar "S.getAtLeast") (EVar "x")) (EVar "s"))) (EApp (EVar "firstOf") (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp ">=" (EVar "$sec$s") (EVar "x")))) (EVar "es"))))) (EApp (EApp (EVar "eq") (EApp (EApp (EVar "S.getAbove") (EVar "x")) (EVar "s"))) (EApp (EVar "firstOf") (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (EVar "x")))) (EVar "es"))))))))
(DTest false "split of an empty set is two empty sets and False" (EBlock (DoLet false false (PTuple (PVar "below") (PVar "found") (PVar "above")) (EApp (EApp (EVar "S.split") (ELit (LInt 1))) (EAnnot (EApp (EVar "S.fromList") (EListLit)) (TyApp (TyCon "S.Set") (TyCon "Int"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit) (EVar "False") (EListLit))) (ETuple (EApp (EVar "toList") (EVar "below")) (EVar "found") (EApp (EVar "toList") (EVar "above")))))))
(DTest false "split around a member reports it and drops it from both halves" (EBlock (DoLet false false (PTuple (PVar "below") (PVar "found") (PVar "above")) (EApp (EApp (EVar "S.split") (ELit (LInt 2))) (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ELit (LInt 1))) (EVar "True") (EListLit (ELit (LInt 3))))) (ETuple (EApp (EVar "toList") (EVar "below")) (EVar "found") (EApp (EVar "toList") (EVar "above")))))))
(DTest false "split around a non-member keeps every element" (EBlock (DoLet false false (PTuple (PVar "below") (PVar "found") (PVar "above")) (EApp (EApp (EVar "S.split") (ELit (LInt 2))) (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 3)))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ELit (LInt 1))) (EVar "False") (EListLit (ELit (LInt 3))))) (ETuple (EApp (EVar "toList") (EVar "below")) (EVar "found") (EApp (EVar "toList") (EVar "above")))))))
(DProp false "split halves are well formed and partition around the element" ((pp "x" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "S.fromList") (EVar "xs"))) (DoLet false false (PTuple (PVar "below") (PVar "found") (PVar "above")) (EApp (EApp (EVar "S.split") (EVar "x")) (EVar "s"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "S.wellFormed") (EVar "below")) (EApp (EVar "S.wellFormed") (EVar "above"))) (EBinOp "==" (EVar "found") (EApp (EApp (EVar "S.has") (EVar "x")) (EVar "s")))) (EApp (EApp (EVar "all") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (EVar "x")))) (EApp (EVar "toList") (EVar "below")))) (EApp (EApp (EVar "all") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (EVar "x")))) (EApp (EVar "toList") (EVar "above")))) (EBinOp "==" (EBinOp "+" (EBinOp "+" (EApp (EVar "S.size") (EVar "below")) (EApp (EVar "S.size") (EVar "above"))) (EIf (EVar "found") (ELit (LInt 1)) (ELit (LInt 0)))) (EApp (EVar "S.size") (EVar "s")))))))
# MARK
(DUse false (UseAlias ("set") "S"))
(DUse false (UseAlias ("hash_map") "HM"))
(DUse false (UseGroup ("list") ((mem "reverse" false) (mem "take" false))))
(DUse false (UseGroup ("test") ((mem "Expectation" false) (mem "expectAll" false) (mem "expectEqual" false) (mem "expectGreaterThan" false) (mem "expectNotEqual" false))))
(DUse false (UseAlias ("seq") "Q"))
(DData Private "Opaque" () ((variant "Opaque" (ConPos (TyCon "Int")))) ())
(DTypeSig false "emptyOf" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "S.Set") (TyVar "a"))))
(DFunDef false "emptyOf" (PWild) (EVar "S.empty"))
(DTest false "empty has no elements and needs no Ord" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 0)) (EVar "True"))) (ETuple (EApp (EVar "S.size") (EApp (EVar "emptyOf") (EListLit (EApp (EVar "Opaque") (ELit (LInt 1)))))) (EApp (EMethodRef "isEmpty") (EApp (EVar "emptyOf") (EListLit (EApp (EVar "Opaque") (ELit (LInt 1)))))))))
(DTest false "empty is the prelude's empty at an ordered element" (EApp (EApp (EVar "expectEqual") (EAnnot (EVar "S.empty") (TyApp (TyCon "S.Set") (TyCon "Int")))) (EAnnot (EMethodRef "empty") (TyApp (TyCon "S.Set") (TyCon "Int")))))
(DTest false "empty is the identity of union on either side" (EBlock (DoLet false false (PVar "s") (EAnnot (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (TyApp (TyCon "S.Set") (TyCon "Int")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "s") (EVar "s"))) (ETuple (EApp (EApp (EVar "S.union") (EVar "S.empty")) (EVar "s")) (EApp (EApp (EVar "S.union") (EVar "s")) (EVar "S.empty")))))))
(DTest false "inserting into empty gives a well-formed singleton" (EBlock (DoLet false false (PVar "s") (EApp (EApp (EVar "S.insert") (ELit (LInt 3))) (EVar "S.empty"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "True") (EListLit (ELit (LInt 3))))) (ETuple (EApp (EVar "S.wellFormed") (EVar "s")) (EApp (EMethodRef "toList") (EVar "s")))))))
(DTest false "Hashable Set: equal sets built in different orders hash equal" (EApp (EApp (EVar "expectEqual") (EApp (EMethodRef "hash") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))))) (EApp (EMethodRef "hash") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 3)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 2)))))))
(DTest false "Hashable Set: different elements hash differently" (EApp (EApp (EVar "expectNotEqual") (EApp (EMethodRef "hash") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))))) (EApp (EMethodRef "hash") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 3)))))))
(DTest false "Hashable Set: a Set is a usable HashMap key" (EBlock (DoLet false false (PVar "t") (EApp (EVar "HM.fromList") (EListLit (ETuple (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (ELit (LString "x")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "x")))) (EApp (EApp (EVar "HM.get") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 2)) (ELit (LInt 1))))) (EVar "t"))))))
(DProp false "foldUntil on a Set calls f on what foldUntil on its toList calls f on" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "limit" (TyCon "Int"))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "S.fromList") (EVar "xs"))) (DoLet false false (PVar "seenReal") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "seenModel") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "stepWith") (ELam ((PVar "seen") (PVar "acc") (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "seen"))))) (DoExpr (EIf (EBinOp ">" (EBinOp "+" (EVar "acc") (EVar "x")) (EVar "limit")) (EApp (EVar "Break") (EBinOp "+" (EBinOp "*" (EVar "acc") (ELit (LInt 1000))) (EVar "x"))) (EApp (EVar "Continue") (EBinOp "+" (EVar "acc") (EVar "x")))))))) (DoLet false false (PVar "real") (EApp (EApp (EApp (EMethodRef "foldUntil") (EApp (EVar "stepWith") (EVar "seenReal"))) (ELit (LInt 0))) (EVar "s"))) (DoLet false false (PVar "model") (EApp (EApp (EApp (EMethodRef "foldUntil") (EApp (EVar "stepWith") (EVar "seenModel"))) (ELit (LInt 0))) (EApp (EMethodRef "toList") (EVar "s")))) (DoExpr (EBinOp "&&" (EBinOp "==" (EVar "real") (EVar "model")) (EBinOp "==" (EUnOp "!" (EVar "seenReal")) (EUnOp "!" (EVar "seenModel")))))))
(DTest false "foldUntil on a Set that breaks at the first element visits exactly one" (EBlock (DoLet false false (PVar "s") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 3)) (ELit (LInt 1)) (ELit (LInt 2))))) (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "breakFirst") (ELam (PWild (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "seen"))))) (DoExpr (EApp (EVar "Break") (EVar "x")))))) (DoLet false false (PVar "result") (EApp (EApp (EApp (EMethodRef "foldUntil") (EVar "breakFirst")) (ELit (LInt 0))) (EVar "s"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 1)) (EListLit (ELit (LInt 1))))) (ETuple (EVar "result") (EUnOp "!" (EVar "seen")))))))
(DTest false "foldUntil on an empty Set is the seed" (EApp (EApp (EVar "expectEqual") (ELit (LInt 7))) (EApp (EApp (EApp (EMethodRef "foldUntil") (ELam (PWild (PVar "x")) (EApp (EVar "Break") (EVar "x")))) (ELit (LInt 7))) (EApp (EVar "S.fromList") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))))))
(DTest false "set filter calls the predicate once per element, in ascending order" (EBlock (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false true (PVar "visit") (ELam ((PVar "n")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "n") (EUnOp "!" (EVar "seen"))))) (DoExpr (EBinOp "==" (EBinOp "%" (EVar "n") (ELit (LInt 3))) (ELit (LInt 0))))))) (DoLet false false (PVar "kept") (EApp (EApp (EVar "S.filter") (EVar "visit")) (EApp (EVar "S.fromList") (EListLit (ELit (LInt 5)) (ELit (LInt 3)) (ELit (LInt 9)) (ELit (LInt 1)) (ELit (LInt 7)) (ELit (LInt 2)) (ELit (LInt 8)) (ELit (LInt 4)) (ELit (LInt 6)))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)) (ELit (LInt 6)) (ELit (LInt 7)) (ELit (LInt 8)) (ELit (LInt 9))) (EListLit (ELit (LInt 3)) (ELit (LInt 6)) (ELit (LInt 9))))) (ETuple (EApp (EVar "reverse") (EUnOp "!" (EVar "seen"))) (EApp (EMethodRef "toList") (EVar "kept")))))))
(DTest false "set filter calls the predicate exactly size times" (EBlock (DoLet false false (PVar "calls") (EAnnot (EApp (EVar "Ref") (ELit (LInt 0))) (TyApp (TyCon "Ref") (TyCon "Int")))) (DoLet false true (PVar "count") (ELam ((PVar "n")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1))))) (DoExpr (EBinOp ">" (EVar "n") (ELit (LInt 10))))))) (DoLet false false (PVar "s") (EApp (EVar "S.fromList") (ERangeList (ELit (LInt 1)) (ELit (LInt 20)) true))) (DoLet false false (PVar "kept") (EApp (EApp (EVar "S.filter") (EDictApp "count")) (EVar "s"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "S.size") (EVar "s")) (ELit (LInt 10)))) (ETuple (EUnOp "!" (EVar "calls")) (EApp (EVar "S.size") (EVar "kept")))))))
(DProp false "set filter agrees with the list filter on toList" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "S.fromList") (EVar "xs"))) (DoLet false true (PVar "p") (ELam ((PVar "n")) (EBinOp "==" (EBinOp "%" (EVar "n") (ELit (LInt 3))) (ELit (LInt 0))))) (DoExpr (EBinOp "==" (EApp (EMethodRef "toList") (EApp (EApp (EVar "S.filter") (EVar "p")) (EVar "s"))) (EApp (EApp (EMethodRef "filter") (EVar "p")) (EApp (EMethodRef "toList") (EVar "s")))))))
(DProp false "set filter keeps a well-formed set" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EVar "S.wellFormed") (EApp (EApp (EVar "S.filter") (ELam ((PVar "n")) (EBinOp "==" (EBinOp "%" (EVar "n") (ELit (LInt 3))) (ELit (LInt 0))))) (EApp (EVar "S.fromList") (EVar "xs")))))
(DProp false "set filter with an always-true predicate keeps every element" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "S.fromList") (EVar "xs"))) (DoExpr (EBinOp "==" (EApp (EMethodRef "toList") (EApp (EApp (EVar "S.filter") (ELam (PWild) (EVar "True"))) (EVar "s"))) (EApp (EMethodRef "toList") (EVar "s"))))))
(DProp false "set filter with an always-false predicate is empty" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EMethodRef "isEmpty") (EApp (EApp (EVar "S.filter") (ELam (PWild) (EVar "False"))) (EApp (EVar "S.fromList") (EVar "xs")))))
(DTypeSig false "buildRange" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "S.Set") (TyCon "Int")))))
(DFunDef false "buildRange" ((PVar "lo") (PVar "hi")) (EIf (EBinOp "<=" (EBinOp "-" (EVar "hi") (EVar "lo")) (ELit (LInt 0))) (EApp (EVar "S.fromList") (EListLit)) (EIf (EBinOp "==" (EBinOp "-" (EVar "hi") (EVar "lo")) (ELit (LInt 1))) (EApp (EVar "S.singleton") (EVar "lo")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "mid") (EBinOp "+" (EVar "lo") (EBinOp "/" (EBinOp "-" (EVar "hi") (EVar "lo")) (ELit (LInt 2))))) (DoExpr (EApp (EApp (EVar "S.union") (EApp (EApp (EVar "buildRange") (EVar "lo")) (EVar "mid"))) (EApp (EApp (EVar "buildRange") (EVar "mid")) (EVar "hi"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "ascendingStep" (TyFun (TyTuple (TyCon "Int") (TyCon "Bool") (TyCon "Int")) (TyFun (TyCon "Int") (TyTuple (TyCon "Int") (TyCon "Bool") (TyCon "Int")))))
(DFunDef false "ascendingStep" ((PTuple (PVar "prev") (PVar "ok") (PVar "n")) (PVar "x")) (ETuple (EVar "x") (EBinOp "&&" (EVar "ok") (EBinOp "<" (EVar "prev") (EVar "x"))) (EBinOp "+" (EVar "n") (ELit (LInt 1)))))
(DTypeSig false "big" (TyCon "Int"))
(DFunDef false "big" () (ELit (LInt 100000)))
(DTest false "set filter over a set of 100000 keeps the evens" (EBlock (DoLet false false (PVar "kept") (EApp (EApp (EVar "S.filter") (EVar "isEven")) (EApp (EApp (EVar "buildRange") (ELit (LInt 0))) (EVar "big")))) (DoLet false false (PTuple PWild (PVar "ordered") (PVar "count")) (EApp (EApp (EApp (EMethodRef "fold") (EVar "ascendingStep")) (ETuple (EUnOp "-" (ELit (LInt 1))) (EVar "True") (ELit (LInt 0)))) (EVar "kept"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 50000)) (ELit (LInt 50000)) (EVar "True") (EVar "True") (EVar "False"))) (ETuple (EApp (EVar "S.size") (EVar "kept")) (EDictApp "count") (EVar "ordered") (EApp (EApp (EVar "S.has") (EBinOp "-" (EVar "big") (ELit (LInt 2)))) (EVar "kept")) (EApp (EApp (EVar "S.has") (EBinOp "-" (EVar "big") (ELit (LInt 1)))) (EVar "kept")))))))
(DTypeSig false "evenSet" (TyFun (TyCon "Int") (TyApp (TyCon "S.Set") (TyCon "Int"))))
(DFunDef false "evenSet" ((PVar "n")) (EApp (EVar "S.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "*" (ELit (LInt 2)) (EVar "$sec$s")))) (ERangeList (ELit (LInt 0)) (EBinOp "-" (EVar "n") (ELit (LInt 1))) true))))
(DTypeSig false "evensAtLeast" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "evensAtLeast" ((PVar "n") (PVar "k")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp ">=" (EVar "$sec$s") (EVar "k")))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "*" (ELit (LInt 2)) (EVar "$sec$s")))) (ERangeList (ELit (LInt 0)) (EBinOp "-" (EVar "n") (ELit (LInt 1))) true))))
(DData Private "CountedKey" () ((variant "CountedKey" (ConPos (TyApp (TyCon "Ref") (TyCon "Int")) (TyCon "Int")))) ())
(DImpl false "Eq" ((TyCon "CountedKey")) () ((im "eq" ((PCon "CountedKey" PWild (PVar "a")) (PCon "CountedKey" PWild (PVar "b"))) (EBinOp "==" (EVar "a") (EVar "b")))))
(DImpl false "Ord" ((TyCon "CountedKey")) () ((im "compare" ((PCon "CountedKey" (PVar "calls") (PVar "a")) (PCon "CountedKey" PWild (PVar "b"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EMethodRef "compare") (EVar "a")) (EVar "b")))))))
(DTypeSig false "keyNumber" (TyFun (TyCon "CountedKey") (TyCon "Int")))
(DFunDef false "keyNumber" ((PCon "CountedKey" PWild (PVar "n"))) (EVar "n"))
(DTest false "set toSeq and toSeqFrom compare no elements until the first element is requested" (EBlock (DoLet false false (PVar "calls") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "st") (EApp (EVar "S.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (EApp (EApp (EVar "CountedKey") (EVar "calls")) (EVar "i")))) (ERangeList (ELit (LInt 0)) (ELit (LInt 1000)) true)))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "calls")) (ELit (LInt 0)))) (DoLet false false (PVar "whole") (EApp (EVar "S.toSeq") (EVar "st"))) (DoLet false false (PVar "fromMiddle") (EApp (EApp (EVar "S.toSeqFrom") (EApp (EApp (EVar "CountedKey") (EVar "calls")) (ELit (LInt 500)))) (EVar "st"))) (DoLet false false (PVar "builtCalls") (EUnOp "!" (EVar "calls"))) (DoLet false false (PVar "firstFrom") (EApp (EApp (EMethodRef "map") (EBinOp ">>" (EVar "fst") (EVar "keyNumber"))) (EApp (EVar "Q.next") (EVar "fromMiddle")))) (DoLet false false (PVar "fromCalls") (EUnOp "!" (EVar "calls"))) (DoLet false false (PVar "keys") (EApp (EApp (EMethodRef "map") (EVar "keyNumber")) (EApp (EMethodRef "toList") (EVar "whole")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EVar "builtCalls")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 500)))) (EVar "firstFrom")) (EApp (EApp (EVar "expectGreaterThan") (ELit (LInt 0))) (EVar "fromCalls")) (EApp (EApp (EVar "expectEqual") (ERangeList (ELit (LInt 0)) (ELit (LInt 1000)) true)) (EVar "keys")) (EApp (EApp (EVar "expectEqual") (EVar "fromCalls")) (EUnOp "!" (EVar "calls"))))))))
(DTest false "set toSeq walks the elements in ascending order" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 5)))) (EApp (EMethodRef "toList") (EApp (EVar "S.toSeq") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 3)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 5))))))) (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EMethodRef "toList") (EApp (EVar "S.toSeq") (EApp (EVar "S.fromList") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int"))))))))))
(DTest false "set toSeqFrom: present, absent, below every key and above every key" (EBlock (DoLet false false (PVar "st") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 3)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 5))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 5)))) (EApp (EMethodRef "toList") (EApp (EApp (EVar "S.toSeqFrom") (ELit (LInt 2))) (EVar "st")))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 5)))) (EApp (EMethodRef "toList") (EApp (EApp (EVar "S.toSeqFrom") (ELit (LInt 4))) (EVar "st")))) (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EMethodRef "toList") (EApp (EApp (EVar "S.toSeqFrom") (ELit (LInt 9))) (EVar "st")))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 5)))) (EApp (EMethodRef "toList") (EApp (EApp (EVar "S.toSeqFrom") (ELit (LInt 0))) (EVar "st")))))))))
(DTest false "set toSeqFrom agrees with the evens at or above the key on trees of 0 to 17 elements" (EApp (EVar "expectAll") (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EApp (EVar "expectAll") (EApp (EApp (EMethodRef "map") (ELam ((PVar "k")) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "evensAtLeast") (EVar "n")) (EVar "k"))) (EApp (EMethodRef "toList") (EApp (EApp (EVar "S.toSeqFrom") (EVar "k")) (EApp (EVar "evenSet") (EVar "n"))))))) (EListLit (EUnOp "-" (ELit (LInt 1))) (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)) (EBinOp "-" (EBinOp "*" (ELit (LInt 2)) (EVar "n")) (ELit (LInt 1))) (EBinOp "*" (ELit (LInt 2)) (EVar "n"))))))) (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 15)) (ELit (LInt 16)) (ELit (LInt 17))))))
(DTest false "set toSeq over a set of 100000 elements" (EBlock (DoLet false false (PVar "s") (EApp (EApp (EVar "buildRange") (ELit (LInt 0))) (EVar "big"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "big")) (EApp (EMethodRef "length") (EApp (EVar "S.toSeq") (EVar "s")))) (EApp (EApp (EVar "expectEqual") (EListLit (EBinOp "-" (EVar "big") (ELit (LInt 2))) (EBinOp "-" (EVar "big") (ELit (LInt 1))))) (EApp (EMethodRef "toList") (EApp (EApp (EVar "S.toSeqFrom") (EBinOp "-" (EVar "big") (ELit (LInt 2)))) (EVar "s")))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 0)) (ELit (LInt 1)))) (EApp (EMethodRef "toList") (EApp (EApp (EVar "Q.take") (ELit (LInt 2))) (EApp (EVar "S.toSeq") (EVar "s"))))))))))
(DProp false "set toSeq yields the elements that toList does" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EMethodRef "toList") (EApp (EVar "S.toSeq") (EApp (EVar "S.fromList") (EVar "xs")))) (EApp (EMethodRef "toList") (EApp (EVar "S.fromList") (EVar "xs")))))
(DProp false "set toSeqFrom yields the elements at or above the key" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "k" (TyCon "Int"))) (EBinOp "==" (EApp (EMethodRef "toList") (EApp (EApp (EVar "S.toSeqFrom") (EVar "k")) (EApp (EVar "S.fromList") (EVar "xs")))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp ">=" (EVar "$sec$s") (EVar "k")))) (EApp (EMethodRef "toList") (EApp (EVar "S.fromList") (EVar "xs"))))))
(DTypeSig false "sameVerdicts" (TyFun (TyApp (TyCon "S.Set") (TyCon "Int")) (TyFun (TyApp (TyCon "S.Set") (TyCon "Int")) (TyCon "Expectation"))))
(DFunDef false "sameVerdicts" ((PVar "a") (PVar "b")) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EApp (EMethodRef "eq") (EApp (EMethodRef "toList") (EVar "a"))) (EApp (EMethodRef "toList") (EVar "b")))) (EBinOp "==" (EVar "a") (EVar "b"))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EMethodRef "compare") (EApp (EMethodRef "toList") (EVar "a"))) (EApp (EMethodRef "toList") (EVar "b")))) (EApp (EApp (EMethodRef "compare") (EVar "a")) (EVar "b"))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EMethodRef "eq") (EApp (EMethodRef "toList") (EVar "b"))) (EApp (EMethodRef "toList") (EVar "a")))) (EBinOp "==" (EVar "b") (EVar "a"))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EMethodRef "compare") (EApp (EMethodRef "toList") (EVar "b"))) (EApp (EMethodRef "toList") (EVar "a")))) (EApp (EApp (EMethodRef "compare") (EVar "b")) (EVar "a"))))))
(DTypeSig false "lockstepSizes" (TyApp (TyCon "List") (TyCon "Int")))
(DFunDef false "lockstepSizes" () (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 15)) (ELit (LInt 16)) (ELit (LInt 17)) (ELit (LInt 31)) (ELit (LInt 32)) (ELit (LInt 33)) (ELit (LInt 47)) (ELit (LInt 48)) (ELit (LInt 49)) (ELit (LInt 100))))
(DTest false "set Eq and Ord agree with the element lists when equal, a prefix or a proper extension" (EApp (EVar "expectAll") (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EBlock (DoLet false false (PVar "a") (EApp (EVar "evenSet") (EVar "n"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "sameVerdicts") (EVar "a")) (EApp (EVar "S.fromList") (EApp (EVar "reverse") (EApp (EMethodRef "toList") (EVar "a"))))) (EApp (EApp (EVar "sameVerdicts") (EVar "a")) (EApp (EVar "S.fromList") (EApp (EApp (EVar "take") (EBinOp "/" (EVar "n") (ELit (LInt 2)))) (EApp (EMethodRef "toList") (EVar "a"))))) (EApp (EApp (EVar "sameVerdicts") (EVar "a")) (EApp (EApp (EVar "S.insert") (EBinOp "*" (ELit (LInt 2)) (EVar "n"))) (EVar "a"))) (EApp (EApp (EVar "sameVerdicts") (EVar "a")) (EApp (EVar "S.fromList") (EApp (EApp (EVar "take") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EApp (EMethodRef "toList") (EVar "a"))))))))))) (EVar "lockstepSizes"))))
(DTest false "set Eq and Ord agree with the element lists when the last or the first element differs" (EApp (EVar "expectAll") (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EBlock (DoLet false false (PVar "a") (EApp (EVar "evenSet") (EVar "n"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "sameVerdicts") (EVar "a")) (EApp (EApp (EVar "S.insert") (EBinOp "-" (EBinOp "*" (ELit (LInt 2)) (EVar "n")) (ELit (LInt 1)))) (EApp (EApp (EVar "S.delete") (EBinOp "*" (ELit (LInt 2)) (EBinOp "-" (EVar "n") (ELit (LInt 1))))) (EVar "a")))) (EApp (EApp (EVar "sameVerdicts") (EVar "a")) (EApp (EApp (EVar "S.insert") (ELit (LInt 1))) (EApp (EApp (EVar "S.delete") (ELit (LInt 0))) (EVar "a")))) (EApp (EApp (EVar "sameVerdicts") (EVar "a")) (EApp (EApp (EVar "S.insert") (EUnOp "-" (ELit (LInt 2)))) (EApp (EApp (EVar "S.delete") (ELit (LInt 0))) (EVar "a")))))))))) (EVar "lockstepSizes"))))
(DTest false "set Eq and Ord of empty sets" (EBlock (DoLet false false (PVar "e") (EApp (EVar "S.fromList") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int"))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "e")) (EVar "e")) (EApp (EApp (EVar "expectEqual") (EVar "Eq")) (EApp (EApp (EMethodRef "compare") (EVar "e")) (EVar "e"))) (EApp (EApp (EVar "expectEqual") (EVar "Lt")) (EApp (EApp (EMethodRef "compare") (EVar "e")) (EApp (EVar "S.singleton") (ELit (LInt 1))))) (EApp (EApp (EVar "expectEqual") (EVar "Gt")) (EApp (EApp (EMethodRef "compare") (EApp (EVar "S.singleton") (ELit (LInt 1)))) (EVar "e"))) (EApp (EApp (EVar "expectNotEqual") (EVar "e")) (EApp (EVar "S.singleton") (ELit (LInt 1)))))))))
(DTest false "set Eq and Ord of two sets of 100000 elements" (EBlock (DoLet false false (PVar "a") (EApp (EApp (EApp (EVar "Q.fold") (ELam ((PVar "acc") (PVar "i")) (EApp (EApp (EVar "S.insert") (EVar "i")) (EVar "acc")))) (EApp (EVar "S.fromList") (EListLit))) (EApp (EApp (EVar "Q.range") (ELit (LInt 0))) (EVar "big")))) (DoLet false false (PVar "b") (EApp (EApp (EVar "buildRange") (ELit (LInt 0))) (EVar "big"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "a")) (EVar "b")) (EApp (EApp (EVar "expectEqual") (EVar "Eq")) (EApp (EApp (EMethodRef "compare") (EVar "a")) (EVar "b"))))))))
(DProp false "set Eq agrees with the element lists" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EBinOp "==" (EApp (EVar "S.fromList") (EVar "xs")) (EApp (EVar "S.fromList") (EVar "ys"))) (EBinOp "==" (EApp (EMethodRef "toList") (EApp (EVar "S.fromList") (EVar "xs"))) (EApp (EMethodRef "toList") (EApp (EVar "S.fromList") (EVar "ys"))))))
(DProp false "set Ord agrees with the element lists" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EApp (EMethodRef "compare") (EApp (EVar "S.fromList") (EVar "xs"))) (EApp (EVar "S.fromList") (EVar "ys"))) (EApp (EApp (EMethodRef "compare") (EApp (EMethodRef "toList") (EApp (EVar "S.fromList") (EVar "xs")))) (EApp (EMethodRef "toList") (EApp (EVar "S.fromList") (EVar "ys"))))))
(DTypeSig false "agreesAfter" (TyFun (TyApp (TyCon "S.Set") (TyCon "Int")) (TyFun (TyApp (TyCon "S.Set") (TyCon "Int")) (TyCon "Bool"))))
(DFunDef false "agreesAfter" ((PVar "a") (PVar "b")) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EBinOp "==" (EVar "a") (EVar "b")) (EBinOp "==" (EApp (EMethodRef "toList") (EVar "a")) (EApp (EMethodRef "toList") (EVar "b")))) (EBinOp "==" (EApp (EApp (EMethodRef "compare") (EVar "a")) (EVar "b")) (EApp (EApp (EMethodRef "compare") (EApp (EMethodRef "toList") (EVar "a"))) (EApp (EMethodRef "toList") (EVar "b"))))) (EBinOp "==" (EApp (EApp (EMethodRef "compare") (EVar "b")) (EVar "a")) (EApp (EApp (EMethodRef "compare") (EApp (EMethodRef "toList") (EVar "b"))) (EApp (EMethodRef "toList") (EVar "a"))))))
(DProp false "set Eq and Ord agree with the element lists after one insert" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "k" (TyCon "Int"))) (EBlock (DoLet false false (PVar "a") (EApp (EVar "S.fromList") (EVar "xs"))) (DoExpr (EApp (EApp (EVar "agreesAfter") (EVar "a")) (EApp (EApp (EVar "S.insert") (EVar "k")) (EVar "a"))))))
(DProp false "set Eq and Ord agree with the element lists on a prefix" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "a") (EApp (EVar "S.fromList") (EVar "xs"))) (DoExpr (EApp (EApp (EVar "agreesAfter") (EVar "a")) (EApp (EVar "S.fromList") (EApp (EApp (EVar "take") (EVar "n")) (EApp (EMethodRef "toList") (EVar "a"))))))))
(DTest false "map of an empty set is empty" (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EMethodRef "toList") (EApp (EApp (EVar "S.map") (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (ELit (LInt 1))))) (EAnnot (EApp (EVar "S.fromList") (EListLit)) (TyApp (TyCon "S.Set") (TyCon "Int")))))))
(DTest false "map collapses elements that share an image" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)))) (EApp (EMethodRef "toList") (EApp (EApp (EVar "S.map") (ELam ((PVar "n")) (EBinOp "%" (EVar "n") (ELit (LInt 3))))) (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5))))))))
(DTest false "map with a decreasing function gives an ordered set" (EBlock (DoLet false false (PVar "got") (EApp (EApp (EVar "S.map") (ELam ((PVar "$sec$s")) (EBinOp "-" (ELit (LInt 0)) (EVar "$sec$s")))) (EApp (EVar "S.fromList") (ERangeList (ELit (LInt 1)) (ELit (LInt 40)) true)))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "True") (EApp (EVar "reverse") (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "-" (ELit (LInt 0)) (EVar "$sec$s")))) (ERangeList (ELit (LInt 1)) (ELit (LInt 40)) true))))) (ETuple (EApp (EVar "S.wellFormed") (EVar "got")) (EApp (EMethodRef "toList") (EVar "got")))))))
(DTest false "map calls its function once per element, in ascending order" (EBlock (DoLet false false (PVar "seen") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "step") (ELam ((PVar "n")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "n") (EUnOp "!" (EVar "seen"))))) (DoExpr (EBinOp "*" (EVar "n") (ELit (LInt 2))))))) (DoLet false false (PVar "got") (EApp (EApp (EVar "S.map") (EVar "step")) (EApp (EVar "S.fromList") (EListLit (ELit (LInt 3)) (ELit (LInt 1)) (ELit (LInt 2)))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ELit (LInt 2)) (ELit (LInt 4)) (ELit (LInt 6))) (EListLit (ELit (LInt 3)) (ELit (LInt 2)) (ELit (LInt 1))))) (ETuple (EApp (EMethodRef "toList") (EVar "got")) (EUnOp "!" (EVar "seen")))))))
(DProp false "map agrees with mapping the element list and stays well formed" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "got") (EApp (EApp (EVar "S.map") (ELam ((PVar "n")) (EBinOp "%" (EVar "n") (ELit (LInt 7))))) (EApp (EVar "S.fromList") (EVar "xs")))) (DoExpr (EBinOp "&&" (EApp (EVar "S.wellFormed") (EVar "got")) (EBinOp "==" (EApp (EMethodRef "toList") (EVar "got")) (EApp (EMethodRef "toList") (EApp (EVar "S.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EBinOp "%" (EVar "n") (ELit (LInt 7))))) (EVar "xs")))))))))
(DTest false "partition of an empty set is two empty sets" (EBlock (DoLet false false (PTuple (PVar "yes") (PVar "no")) (EApp (EApp (EVar "S.partition") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 0))))) (EAnnot (EApp (EVar "S.fromList") (EListLit)) (TyApp (TyCon "S.Set") (TyCon "Int"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit) (EListLit))) (ETuple (EApp (EMethodRef "toList") (EVar "yes")) (EApp (EMethodRef "toList") (EVar "no")))))))
(DTest false "partition of a single element puts it on the side the predicate names" (EBlock (DoLet false false (PTuple (PVar "yes") (PVar "no")) (EApp (EApp (EVar "S.partition") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 0))))) (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)))))) (DoLet false false (PTuple (PVar "yes2") (PVar "no2")) (EApp (EApp (EVar "S.partition") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 9))))) (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ELit (LInt 1))) (EListLit) (EListLit) (EListLit (ELit (LInt 1))))) (ETuple (EApp (EMethodRef "toList") (EVar "yes")) (EApp (EMethodRef "toList") (EVar "no")) (EApp (EMethodRef "toList") (EVar "yes2")) (EApp (EMethodRef "toList") (EVar "no2")))))))
(DTest false "partition calls its predicate once per element, in ascending order" (EBlock (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false true (PVar "p") (ELam ((PVar "n")) (EBlock (DoExpr (EApp (EVar "sleepMs") (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "n") (EUnOp "!" (EVar "seen"))))) (DoExpr (EApp (EVar "isEven") (EVar "n")))))) (DoLet false false (PTuple (PVar "yes") (PVar "no")) (EApp (EApp (EVar "S.partition") (EVar "p")) (EApp (EVar "S.fromList") (EListLit (ELit (LInt 4)) (ELit (LInt 1)) (ELit (LInt 3)) (ELit (LInt 2)))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ELit (LInt 2)) (ELit (LInt 4))) (EListLit (ELit (LInt 1)) (ELit (LInt 3))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4))))) (ETuple (EApp (EMethodRef "toList") (EVar "yes")) (EApp (EMethodRef "toList") (EVar "no")) (EApp (EVar "reverse") (EUnOp "!" (EVar "seen"))))))))
(DProp false "partition halves are well formed, disjoint and cover the set" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "S.fromList") (EVar "xs"))) (DoLet false false (PTuple (PVar "yes") (PVar "no")) (EApp (EApp (EVar "S.partition") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 0))))) (EVar "s"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "S.wellFormed") (EVar "yes")) (EApp (EVar "S.wellFormed") (EVar "no"))) (EBinOp "==" (EApp (EMethodRef "toList") (EVar "yes")) (EApp (EMethodRef "toList") (EApp (EApp (EVar "S.filter") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 0))))) (EVar "s"))))) (EBinOp "==" (EBinOp "+" (EApp (EVar "S.size") (EVar "yes")) (EApp (EVar "S.size") (EVar "no"))) (EApp (EVar "S.size") (EVar "s")))))))
(DTest false "isDisjoint holds with an empty set on either side" (EBlock (DoLet false false (PVar "e") (EAnnot (EApp (EVar "S.fromList") (EListLit)) (TyApp (TyCon "S.Set") (TyCon "Int")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "True") (EVar "True") (EVar "True"))) (ETuple (EApp (EApp (EVar "S.isDisjoint") (EVar "e")) (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1))))) (EApp (EApp (EVar "S.isDisjoint") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1))))) (EVar "e")) (EApp (EApp (EVar "S.isDisjoint") (EVar "e")) (EVar "e")))))))
(DTest false "isDisjoint is false on a shared element and true otherwise" (EApp (EApp (EVar "expectEqual") (ETuple (EVar "False") (EVar "True") (EVar "False"))) (ETuple (EApp (EApp (EVar "S.isDisjoint") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2))))) (EApp (EVar "S.fromList") (EListLit (ELit (LInt 2)) (ELit (LInt 3))))) (EApp (EApp (EVar "S.isDisjoint") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2))))) (EApp (EVar "S.fromList") (EListLit (ELit (LInt 3)) (ELit (LInt 4))))) (EApp (EApp (EVar "S.isDisjoint") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 5))))) (EApp (EVar "S.fromList") (EListLit (ELit (LInt 5))))))))
(DProp false "isDisjoint agrees with an empty intersection" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "a") (EApp (EVar "S.fromList") (EVar "xs"))) (DoLet false false (PVar "b") (EApp (EVar "S.fromList") (EVar "ys"))) (DoExpr (EBinOp "==" (EApp (EApp (EVar "S.isDisjoint") (EVar "a")) (EVar "b")) (EBinOp "==" (EApp (EVar "S.size") (EApp (EApp (EVar "S.intersection") (EVar "a")) (EVar "b"))) (ELit (LInt 0)))))))
(DTest false "unions of no sets is empty and of one set is that set" (EApp (EApp (EVar "expectEqual") (ETuple (EListLit) (EListLit (ELit (LInt 1)) (ELit (LInt 2))))) (ETuple (EApp (EMethodRef "toList") (EApp (EVar "S.unions") (EAnnot (EListLit) (TyApp (TyCon "List") (TyApp (TyCon "S.Set") (TyCon "Int")))))) (EApp (EMethodRef "toList") (EApp (EVar "S.unions") (EListLit (EApp (EVar "S.fromList") (EListLit (ELit (LInt 2)) (ELit (LInt 1))))))))))
(DTest false "unions collects the elements of every set" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 5)))) (EApp (EMethodRef "toList") (EApp (EVar "S.unions") (EListLit (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (EApp (EVar "S.fromList") (EListLit (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EVar "S.fromList") (EListLit (ELit (LInt 5)))))))))
(DTest false "unions of 3,000 sets crosses the chunk boundary" (EBlock (DoLet false false (PVar "got") (EApp (EVar "S.unions") (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (EApp (EVar "S.fromList") (EListLit (EVar "i") (EBinOp "+" (EVar "i") (ELit (LInt 1))))))) (ERangeList (ELit (LInt 1)) (ELit (LInt 3000)) true)))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 3001)) (EVar "True"))) (ETuple (EApp (EVar "S.size") (EVar "got")) (EApp (EVar "S.wellFormed") (EVar "got")))))))
(DProp false "unions agrees with folding union" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int"))) (pp "zs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "sets") (EListLit (EApp (EVar "S.fromList") (EVar "xs")) (EApp (EVar "S.fromList") (EVar "ys")) (EApp (EVar "S.fromList") (EVar "zs")))) (DoLet false false (PVar "got") (EApp (EVar "S.unions") (EVar "sets"))) (DoExpr (EBinOp "&&" (EApp (EVar "S.wellFormed") (EVar "got")) (EBinOp "==" (EApp (EMethodRef "toList") (EVar "got")) (EApp (EMethodRef "toList") (EApp (EApp (EApp (EMethodRef "fold") (EVar "S.union")) (EApp (EVar "S.fromList") (EListLit))) (EVar "sets"))))))))
(DTest false "symmetricDifference with an empty set is the other set" (EBlock (DoLet false false (PVar "e") (EAnnot (EApp (EVar "S.fromList") (EListLit)) (TyApp (TyCon "S.Set") (TyCon "Int")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ELit (LInt 1)) (ELit (LInt 2))) (EListLit (ELit (LInt 1)) (ELit (LInt 2))) (EListLit))) (ETuple (EApp (EMethodRef "toList") (EApp (EApp (EVar "S.symmetricDifference") (EVar "e")) (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))))) (EApp (EMethodRef "toList") (EApp (EApp (EVar "S.symmetricDifference") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2))))) (EVar "e"))) (EApp (EMethodRef "toList") (EApp (EApp (EVar "S.symmetricDifference") (EVar "e")) (EVar "e"))))))))
(DTest false "symmetricDifference keeps the elements in exactly one set" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 4)))) (EApp (EMethodRef "toList") (EApp (EApp (EVar "S.symmetricDifference") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (EApp (EVar "S.fromList") (EListLit (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4))))))))
(DTest false "symmetricDifference of a set with itself is empty" (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EMethodRef "toList") (EApp (EApp (EVar "S.symmetricDifference") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (EApp (EVar "S.fromList") (EListLit (ELit (LInt 3)) (ELit (LInt 2)) (ELit (LInt 1))))))))
(DProp false "symmetricDifference is the union of the two differences and stays well formed" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "a") (EApp (EVar "S.fromList") (EVar "xs"))) (DoLet false false (PVar "b") (EApp (EVar "S.fromList") (EVar "ys"))) (DoLet false false (PVar "got") (EApp (EApp (EVar "S.symmetricDifference") (EVar "a")) (EVar "b"))) (DoExpr (EBinOp "&&" (EApp (EVar "S.wellFormed") (EVar "got")) (EBinOp "==" (EApp (EMethodRef "toList") (EVar "got")) (EApp (EMethodRef "toList") (EApp (EApp (EVar "S.union") (EApp (EApp (EVar "S.difference") (EVar "a")) (EVar "b"))) (EApp (EApp (EVar "S.difference") (EVar "b")) (EVar "a")))))))))
(DTest false "neighbour lookups on an empty set are None" (EBlock (DoLet false false (PVar "s") (EAnnot (EApp (EVar "S.fromList") (EListLit)) (TyApp (TyCon "S.Set") (TyCon "Int")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EVar "None") (EVar "None") (EVar "None"))) (ETuple (EApp (EApp (EVar "S.getBelow") (ELit (LInt 1))) (EVar "s")) (EApp (EApp (EVar "S.getAtMost") (ELit (LInt 1))) (EVar "s")) (EApp (EApp (EVar "S.getAtLeast") (ELit (LInt 1))) (EVar "s")) (EApp (EApp (EVar "S.getAbove") (ELit (LInt 1))) (EVar "s")))))))
(DTest false "neighbour lookups on a single element" (EBlock (DoLet false false (PVar "s") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 5))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (EVar "None") (EVar "None") (EApp (EVar "Some") (ELit (LInt 5))) (EApp (EVar "Some") (ELit (LInt 5)))) (EListLit (EApp (EVar "Some") (ELit (LInt 5))) (EApp (EVar "Some") (ELit (LInt 5))) (EApp (EVar "Some") (ELit (LInt 5))) (EVar "None")))) (ETuple (EListLit (EApp (EApp (EVar "S.getBelow") (ELit (LInt 5))) (EVar "s")) (EApp (EApp (EVar "S.getBelow") (ELit (LInt 1))) (EVar "s")) (EApp (EApp (EVar "S.getAtMost") (ELit (LInt 5))) (EVar "s")) (EApp (EApp (EVar "S.getAtMost") (ELit (LInt 9))) (EVar "s"))) (EListLit (EApp (EApp (EVar "S.getAtLeast") (ELit (LInt 5))) (EVar "s")) (EApp (EApp (EVar "S.getAtLeast") (ELit (LInt 1))) (EVar "s")) (EApp (EApp (EVar "S.getAbove") (ELit (LInt 1))) (EVar "s")) (EApp (EApp (EVar "S.getAbove") (ELit (LInt 5))) (EVar "s"))))))))
(DTest false "neighbour lookups distinguish a present element from an absent one" (EBlock (DoLet false false (PVar "s") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 3)) (ELit (LInt 5))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Some") (ELit (LInt 1))) (EApp (EVar "Some") (ELit (LInt 3))) (EApp (EVar "Some") (ELit (LInt 3))) (EApp (EVar "Some") (ELit (LInt 3))) (EApp (EVar "Some") (ELit (LInt 3))) (EApp (EVar "Some") (ELit (LInt 5))) (EApp (EVar "Some") (ELit (LInt 5))) (EApp (EVar "Some") (ELit (LInt 5))))) (EListLit (EApp (EApp (EVar "S.getBelow") (ELit (LInt 3))) (EVar "s")) (EApp (EApp (EVar "S.getBelow") (ELit (LInt 4))) (EVar "s")) (EApp (EApp (EVar "S.getAtMost") (ELit (LInt 3))) (EVar "s")) (EApp (EApp (EVar "S.getAtMost") (ELit (LInt 4))) (EVar "s")) (EApp (EApp (EVar "S.getAtLeast") (ELit (LInt 3))) (EVar "s")) (EApp (EApp (EVar "S.getAtLeast") (ELit (LInt 4))) (EVar "s")) (EApp (EApp (EVar "S.getAbove") (ELit (LInt 3))) (EVar "s")) (EApp (EApp (EVar "S.getAbove") (ELit (LInt 4))) (EVar "s")))))))
(DProp false "neighbour lookups agree with the element list" ((pp "x" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "S.fromList") (EVar "xs"))) (DoLet false false (PVar "es") (EApp (EMethodRef "toList") (EVar "s"))) (DoLet false false (PVar "lastOf") (ELam ((PVar "ys")) (EMatch (EApp (EVar "reverse") (EVar "ys")) (arm (PList) () (EVar "None")) (arm (PCons (PVar "y") PWild) () (EApp (EVar "Some") (EVar "y")))))) (DoLet false false (PVar "firstOf") (ELam ((PVar "ys")) (EMatch (EVar "ys") (arm (PList) () (EVar "None")) (arm (PCons (PVar "y") PWild) () (EApp (EVar "Some") (EVar "y")))))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EMethodRef "eq") (EApp (EApp (EVar "S.getBelow") (EVar "x")) (EVar "s"))) (EApp (EVar "lastOf") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (EVar "x")))) (EVar "es")))) (EApp (EApp (EMethodRef "eq") (EApp (EApp (EVar "S.getAtMost") (EVar "x")) (EVar "s"))) (EApp (EVar "lastOf") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp "<=" (EVar "$sec$s") (EVar "x")))) (EVar "es"))))) (EApp (EApp (EMethodRef "eq") (EApp (EApp (EVar "S.getAtLeast") (EVar "x")) (EVar "s"))) (EApp (EVar "firstOf") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp ">=" (EVar "$sec$s") (EVar "x")))) (EVar "es"))))) (EApp (EApp (EMethodRef "eq") (EApp (EApp (EVar "S.getAbove") (EVar "x")) (EVar "s"))) (EApp (EVar "firstOf") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (EVar "x")))) (EVar "es"))))))))
(DTest false "split of an empty set is two empty sets and False" (EBlock (DoLet false false (PTuple (PVar "below") (PVar "found") (PVar "above")) (EApp (EApp (EVar "S.split") (ELit (LInt 1))) (EAnnot (EApp (EVar "S.fromList") (EListLit)) (TyApp (TyCon "S.Set") (TyCon "Int"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit) (EVar "False") (EListLit))) (ETuple (EApp (EMethodRef "toList") (EVar "below")) (EVar "found") (EApp (EMethodRef "toList") (EVar "above")))))))
(DTest false "split around a member reports it and drops it from both halves" (EBlock (DoLet false false (PTuple (PVar "below") (PVar "found") (PVar "above")) (EApp (EApp (EVar "S.split") (ELit (LInt 2))) (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ELit (LInt 1))) (EVar "True") (EListLit (ELit (LInt 3))))) (ETuple (EApp (EMethodRef "toList") (EVar "below")) (EVar "found") (EApp (EMethodRef "toList") (EVar "above")))))))
(DTest false "split around a non-member keeps every element" (EBlock (DoLet false false (PTuple (PVar "below") (PVar "found") (PVar "above")) (EApp (EApp (EVar "S.split") (ELit (LInt 2))) (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 3)))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ELit (LInt 1))) (EVar "False") (EListLit (ELit (LInt 3))))) (ETuple (EApp (EMethodRef "toList") (EVar "below")) (EVar "found") (EApp (EMethodRef "toList") (EVar "above")))))))
(DProp false "split halves are well formed and partition around the element" ((pp "x" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "S.fromList") (EVar "xs"))) (DoLet false false (PTuple (PVar "below") (PVar "found") (PVar "above")) (EApp (EApp (EVar "S.split") (EVar "x")) (EVar "s"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "S.wellFormed") (EVar "below")) (EApp (EVar "S.wellFormed") (EVar "above"))) (EBinOp "==" (EVar "found") (EApp (EApp (EVar "S.has") (EVar "x")) (EVar "s")))) (EApp (EApp (EDictApp "all") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (EVar "x")))) (EApp (EMethodRef "toList") (EVar "below")))) (EApp (EApp (EDictApp "all") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (EVar "x")))) (EApp (EMethodRef "toList") (EVar "above")))) (EBinOp "==" (EBinOp "+" (EBinOp "+" (EApp (EVar "S.size") (EVar "below")) (EApp (EVar "S.size") (EVar "above"))) (EIf (EVar "found") (ELit (LInt 1)) (ELit (LInt 0)))) (EApp (EVar "S.size") (EVar "s")))))))
