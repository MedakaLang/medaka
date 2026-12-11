# META
source_lines=272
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
# DESUGAR
(DUse false (UseAlias ("set") "S"))
(DUse false (UseAlias ("hash_map") "HM"))
(DUse false (UseGroup ("list") ((mem "reverse" false) (mem "take" false))))
(DUse false (UseGroup ("test") ((mem "Expectation" false) (mem "expectAll" false) (mem "expectEqual" false) (mem "expectGreaterThan" false) (mem "expectNotEqual" false))))
(DUse false (UseAlias ("seq") "Q"))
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
# MARK
(DUse false (UseAlias ("set") "S"))
(DUse false (UseAlias ("hash_map") "HM"))
(DUse false (UseGroup ("list") ((mem "reverse" false) (mem "take" false))))
(DUse false (UseGroup ("test") ((mem "Expectation" false) (mem "expectAll" false) (mem "expectEqual" false) (mem "expectGreaterThan" false) (mem "expectNotEqual" false))))
(DUse false (UseAlias ("seq") "Q"))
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
