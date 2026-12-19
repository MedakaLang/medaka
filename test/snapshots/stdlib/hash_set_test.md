# META
source_lines=300
stages=DESUGAR,MARK
# SOURCE
-- Tests for `stdlib/hash_set.mdk`: the `Foldable` `foldUntil`, and the
-- operations that combine whole sets.
--
-- The order a set visits its elements in is unspecified, so the `foldUntil`
-- rows compare against `toList` of the same set, and the other rows read a
-- set through `sortedElems`, which orders the elements.
-- The last rows run each new operation on 12,000 entries, the size the module
-- promises to handle under `medaka run`.

import hash_set as HS
import list.{sort}
import set as S
import test.{Expectation, expectAll, expectEqual, expectFalse, expectTrue, fail}

prop "foldUntil on a HashSet calls f on what foldUntil on its toList calls f on" (xs : List Int) (limit : Int) =
  let m = HS.fromList xs
  let seenReal : Ref (List Int) = Ref []
  let seenModel : Ref (List Int) = Ref []
  let stepWith =
    seen acc x =>
      seen := x :: !seen
      if acc + x > limit then Break (acc * 1000 + x) else Continue (acc + x)
  let real = foldUntil (stepWith seenReal) 0 m
  let model = foldUntil (stepWith seenModel) 0 (toList m)
  real == model && !seenReal == !seenModel

test "foldUntil on a HashSet that never breaks visits every element in toList order" =
  let m = HS.fromList [0..=300]
  let seen : Ref (List Int) = Ref []
  let visit =
    n x =>
      seen := !seen ++ [x]
      Continue (n + 1)
  let count = foldUntil visit 0 m
  expectEqual (301, toList m) (count, !seen)

test "foldUntil on a HashSet that breaks at the first element visits exactly one" =
  let m = HS.fromList [0..=300]
  match toList m
    [] => fail "the set built from [0..=300] has no first element"
    first :: _ =>
      let seen : Ref (List Int) = Ref []
      let breakFirst =
        _ x =>
          seen := x :: !seen
          Break x
      let result = foldUntil breakFirst 0 m
      expectEqual (first, [first]) (result, !seen)

test "any on a HashSet of 10,000 elements that misses returns False" =
  let m = HS.fromList [1..10000]
  expectFalse (any (== -1) m)

test "foldUntil on an empty HashSet is the seed" =
  expectEqual 7 (foldUntil (_ x => Break x) 7 (HS.fromList ([] : List Int)))

-- # Reading a set

sortedElems : HS.HashSet Int -> List Int
sortedElems s = sort (toList s)

firstSet : Unit -> HS.HashSet Int
firstSet _ = HS.fromList [1, 2, 3]

secondSet : Unit -> HS.HashSet Int
secondSet _ = HS.fromList [2, 3, 4]

-- Changes a set in all three ways: an addition and two deletions.
scribble : HS.HashSet Int -> Unit
scribble s =
  HS.insertInPlace 100 s
  HS.deleteInPlace 2 s
  HS.deleteInPlace 1 s

-- # Singleton

test "singleton holds one element" =
  expectEqual [4] (sortedElems (HS.singleton 4))

test "two singletons of the same element share nothing" =
  let a = HS.singleton 4
  let b = HS.singleton 4
  scribble a
  expectEqual [4] (sortedElems b)

-- # Set algebra

test "union holds the elements of both sets" =
  expectEqual [1, 2, 3, 4] (sortedElems (HS.union (firstSet ()) (secondSet ())))

test "intersection holds the elements in both sets" =
  expectEqual
    [2, 3]
    (sortedElems (HS.intersection (firstSet ()) (secondSet ())))

test "difference holds the elements of the first set absent from the second" =
  expectEqual [1] (sortedElems (HS.difference (firstSet ()) (secondSet ())))

test "isSubsetOf is whether every element of the first set is in the second" = expectAll
  [
    expectTrue (HS.isSubsetOf (HS.fromList [2, 3]) (firstSet ())),
    expectTrue (HS.isSubsetOf (firstSet ()) (firstSet ())),
    expectTrue (HS.isSubsetOf (HS.fromList []) (firstSet ())),
    expectFalse (HS.isSubsetOf (firstSet ()) (secondSet ())),
    expectFalse (HS.isSubsetOf (firstSet ()) (HS.fromList [1, 2])),
  ]

-- Mutating either argument leaves the result alone, and mutating the result
-- leaves both arguments alone.
expectFreshBinary : (HS.HashSet Int -> HS.HashSet Int -> HS.HashSet Int) ->
  Expectation
expectFreshBinary op =
  let a = firstSet ()
  let b = secondSet ()
  let r = op a b
  let before = sortedElems r
  scribble a
  scribble b
  let a2 = firstSet ()
  let b2 = secondSet ()
  let r2 = op a2 b2
  scribble r2
  expectAll [
    expectEqual before (sortedElems r),
    expectEqual (sortedElems (firstSet ())) (sortedElems a2),
    expectEqual (sortedElems (secondSet ())) (sortedElems b2),
  ]

test "union shares no mutable cell with either argument" =
  expectFreshBinary HS.union

test "intersection shares no mutable cell with either argument" =
  expectFreshBinary HS.intersection

test "difference shares no mutable cell with either argument" =
  expectFreshBinary HS.difference

prop "union agrees with set.union" (xs : List Int) (ys : List Int) =
  sortedElems (HS.union (HS.fromList xs) (HS.fromList ys))
    == toList (S.union (S.fromList xs) (S.fromList ys))

prop "intersection agrees with set.intersection" (xs : List Int) (ys : List Int) =
  sortedElems (HS.intersection (HS.fromList xs) (HS.fromList ys))
    == toList (S.intersection (S.fromList xs) (S.fromList ys))

prop "difference agrees with set.difference" (xs : List Int) (ys : List Int) =
  sortedElems (HS.difference (HS.fromList xs) (HS.fromList ys))
    == toList (S.difference (S.fromList xs) (S.fromList ys))

prop "isSubsetOf agrees with set.isSubsetOf" (xs : List Int) (ys : List Int) =
  HS.isSubsetOf (HS.fromList xs) (HS.fromList ys)
    == S.isSubsetOf (S.fromList xs) (S.fromList ys)

prop "a union has each of its arguments as a subset" (xs : List Int) (ys : List Int) =
  let a = HS.fromList xs
  let b = HS.fromList ys
  let u = HS.union a b
  HS.isSubsetOf a u && HS.isSubsetOf b u

-- # At 12,000 entries
--
-- `fromList` of 12,000 elements returns under `medaka run`; each new operation
-- is held to the same size. The sets below pass several bucket-array
-- doublings, so the rows cover the resize path as well as the operation.

big : Int
big = 12000

bigSet : Int -> Int -> HS.HashSet Int
bigSet lo hi = HS.fromList [lo..=hi]

test "singleton at 12,000 elements returns a set of one element each time" =
  let counted = fold (acc i => acc + HS.size (HS.singleton i)) 0 [1..=big]
  expectEqual big counted

test "union of two sets of 8,000 elements overlapping on a third of them" =
  let u = HS.union (bigSet 1 (big / 3 * 2)) (bigSet (big / 3 + 1) big)
  expectEqual (big, True) (HS.size u, HS.has big u)

test "union of a set of 12,000 elements with itself" =
  expectEqual big (HS.size (HS.union (bigSet 1 big) (bigSet 1 big)))

test "intersection of two sets of 12,000 elements overlapping on half of them" =
  let r = HS.intersection (bigSet 1 big) (bigSet (big / 2 + 1) (big + big / 2))
  expectEqual (big / 2, True) (HS.size r, HS.has big r)

test "difference of a set of 12,000 elements by half of them" =
  let r = HS.difference (bigSet 1 big) (bigSet 1 (big / 2))
  expectEqual (big / 2, True) (HS.size r, HS.has (big / 2 + 1) r)

test "isSubsetOf of two sets of 12,000 elements" = expectAll [
  expectTrue (HS.isSubsetOf (bigSet 1 (big / 2)) (bigSet 1 big)),
  expectFalse (HS.isSubsetOf (bigSet 1 big) (bigSet 1 (big / 2))),
  expectTrue (HS.isSubsetOf (bigSet 1 big) (bigSet 1 big)),
]

-- # clearInPlace, isDisjoint and symmetricDifference

test "clearInPlace empties a set" =
  let s = HS.fromList [1, 2, 3]
  HS.clearInPlace s
  expectEqual (0, False, True) (HS.size s, HS.has 1 s, isEmpty s)

test "clearInPlace on an empty set changes nothing" =
  let s : HS.HashSet Int = HS.new ()
  HS.clearInPlace s
  expectEqual 0 (HS.size s)

test "a set grows past its starting capacity after clearInPlace" =
  let s = HS.fromList [1..=100]
  HS.clearInPlace s
  each (i => HS.insertInPlace i s) [1..=200]
  expectEqual (200, True) (HS.size s, HS.has 150 s)

test "clearInPlace leaves a union's result untouched" =
  let a = HS.fromList [1]
  let u = HS.union a (HS.fromList [2])
  HS.clearInPlace a
  expectEqual [1, 2] (sortedElems u)

test "filter of an empty set is empty" =
  expectEqual 0 (HS.size (HS.filter (> 0) (HS.new () : HS.HashSet Int)))

test "filter keeps the accepted elements and leaves its argument unchanged" =
  let s = HS.fromList [1, 2, 3, 4]
  let kept = HS.filter isEven s
  HS.insertInPlace 6 kept
  expectEqual ([2, 4, 6], [1, 2, 3, 4]) (sortedElems kept, sortedElems s)

test "filter calls its predicate once per element and may have effects" =
  let calls = Ref 0
  let p =
    n =>
      calls := !calls + 1
      n > 2
  let kept = HS.filter p (HS.fromList [1, 2, 3, 4])
  expectEqual ([3, 4], 4) (sortedElems kept, !calls)

prop "filter agrees with filtering the element list" (xs : List Int) =
  sortedElems (HS.filter (n => n % 3 == 0) (HS.fromList xs))
    == sort (toList (S.filter (n => n % 3 == 0) (S.fromList xs)))

prop "intersection and difference split a set" (xs : List Int) (ys : List Int) =
  let a = HS.fromList xs
  let b = HS.fromList ys
  sort (sortedElems (HS.intersection a b) ++ sortedElems (HS.difference a b))
    == sortedElems a

test "isDisjoint holds with an empty set on either side" =
  let e : HS.HashSet Int = HS.new ()
  expectEqual
    (True, True, True)
    (
      HS.isDisjoint e (HS.fromList [1]),
      HS.isDisjoint (HS.fromList [1]) e,
      HS.isDisjoint e e,
    )

test "isDisjoint is false on a shared element and true otherwise, whichever set is larger" =
  expectEqual
    (False, False, True, True)
    (
      HS.isDisjoint (HS.fromList [1, 2, 3]) (HS.fromList [3]),
      HS.isDisjoint (HS.fromList [3]) (HS.fromList [1, 2, 3]),
      HS.isDisjoint (HS.fromList [1, 2, 3]) (HS.fromList [4]),
      HS.isDisjoint (HS.fromList [4]) (HS.fromList [1, 2, 3]),
    )

prop "isDisjoint agrees with an empty intersection" (xs : List Int) (ys : List Int) =
  let a = HS.fromList xs
  let b = HS.fromList ys
  HS.isDisjoint a b == (HS.size (HS.intersection a b) == 0)

test "symmetricDifference with an empty set is a copy of the other" =
  let e : HS.HashSet Int = HS.new ()
  expectEqual
    ([1, 2], [1, 2], [])
    (
      sortedElems (HS.symmetricDifference e (HS.fromList [1, 2])),
      sortedElems (HS.symmetricDifference (HS.fromList [1, 2]) e),
      sortedElems (HS.symmetricDifference e e),
    )

test "symmetricDifference keeps the elements in exactly one set" =
  expectEqual
    [1, 4]
    (sortedElems
      (HS.symmetricDifference (HS.fromList [1, 2, 3]) (HS.fromList [2, 3, 4])))

test "symmetricDifference is a new set sharing nothing with either argument" =
  let a = HS.fromList [1, 2]
  let b = HS.fromList [2, 3]
  let d = HS.symmetricDifference a b
  HS.insertInPlace 100 d
  HS.deleteInPlace 1 d
  expectEqual ([1, 2], [2, 3]) (sortedElems a, sortedElems b)

prop "symmetricDifference agrees with set.symmetricDifference" (xs : List Int) (ys : List Int) =
  sortedElems (HS.symmetricDifference (HS.fromList xs) (HS.fromList ys))
    == toList (S.symmetricDifference (S.fromList xs) (S.fromList ys))
# DESUGAR
(DUse false (UseAlias ("hash_set") "HS"))
(DUse false (UseGroup ("list") ((mem "sort" false))))
(DUse false (UseAlias ("set") "S"))
(DUse false (UseGroup ("test") ((mem "Expectation" false) (mem "expectAll" false) (mem "expectEqual" false) (mem "expectFalse" false) (mem "expectTrue" false) (mem "fail" false))))
(DProp false "foldUntil on a HashSet calls f on what foldUntil on its toList calls f on" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "limit" (TyCon "Int"))) (EBlock (DoLet false false (PVar "m") (EApp (EVar "HS.fromList") (EVar "xs"))) (DoLet false false (PVar "seenReal") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "seenModel") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "stepWith") (ELam ((PVar "seen") (PVar "acc") (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "seen"))))) (DoExpr (EIf (EBinOp ">" (EBinOp "+" (EVar "acc") (EVar "x")) (EVar "limit")) (EApp (EVar "Break") (EBinOp "+" (EBinOp "*" (EVar "acc") (ELit (LInt 1000))) (EVar "x"))) (EApp (EVar "Continue") (EBinOp "+" (EVar "acc") (EVar "x")))))))) (DoLet false false (PVar "real") (EApp (EApp (EApp (EVar "foldUntil") (EApp (EVar "stepWith") (EVar "seenReal"))) (ELit (LInt 0))) (EVar "m"))) (DoLet false false (PVar "model") (EApp (EApp (EApp (EVar "foldUntil") (EApp (EVar "stepWith") (EVar "seenModel"))) (ELit (LInt 0))) (EApp (EVar "toList") (EVar "m")))) (DoExpr (EBinOp "&&" (EBinOp "==" (EVar "real") (EVar "model")) (EBinOp "==" (EUnOp "!" (EVar "seenReal")) (EUnOp "!" (EVar "seenModel")))))))
(DTest false "foldUntil on a HashSet that never breaks visits every element in toList order" (EBlock (DoLet false false (PVar "m") (EApp (EVar "HS.fromList") (ERangeList (ELit (LInt 0)) (ELit (LInt 300)) true))) (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "visit") (ELam ((PVar "n") (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "++" (EUnOp "!" (EVar "seen")) (EListLit (EVar "x"))))) (DoExpr (EApp (EVar "Continue") (EBinOp "+" (EVar "n") (ELit (LInt 1)))))))) (DoLet false false (PVar "count") (EApp (EApp (EApp (EVar "foldUntil") (EVar "visit")) (ELit (LInt 0))) (EVar "m"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 301)) (EApp (EVar "toList") (EVar "m")))) (ETuple (EVar "count") (EUnOp "!" (EVar "seen")))))))
(DTest false "foldUntil on a HashSet that breaks at the first element visits exactly one" (EBlock (DoLet false false (PVar "m") (EApp (EVar "HS.fromList") (ERangeList (ELit (LInt 0)) (ELit (LInt 300)) true))) (DoExpr (EMatch (EApp (EVar "toList") (EVar "m")) (arm (PList) () (EApp (EVar "fail") (ELit (LString "the set built from [0..=300] has no first element")))) (arm (PCons (PVar "first") PWild) () (EBlock (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "breakFirst") (ELam (PWild (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "seen"))))) (DoExpr (EApp (EVar "Break") (EVar "x")))))) (DoLet false false (PVar "result") (EApp (EApp (EApp (EVar "foldUntil") (EVar "breakFirst")) (ELit (LInt 0))) (EVar "m"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "first") (EListLit (EVar "first")))) (ETuple (EVar "result") (EUnOp "!" (EVar "seen")))))))))))
(DTest false "any on a HashSet of 10,000 elements that misses returns False" (EBlock (DoLet false false (PVar "m") (EApp (EVar "HS.fromList") (ERangeList (ELit (LInt 1)) (ELit (LInt 10000)) false))) (DoExpr (EApp (EVar "expectFalse") (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EUnOp "-" (ELit (LInt 1)))))) (EVar "m"))))))
(DTest false "foldUntil on an empty HashSet is the seed" (EApp (EApp (EVar "expectEqual") (ELit (LInt 7))) (EApp (EApp (EApp (EVar "foldUntil") (ELam (PWild (PVar "x")) (EApp (EVar "Break") (EVar "x")))) (ELit (LInt 7))) (EApp (EVar "HS.fromList") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))))))
(DTypeSig false "sortedElems" (TyFun (TyApp (TyCon "HS.HashSet") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "sortedElems" ((PVar "s")) (EApp (EVar "sort") (EApp (EVar "toList") (EVar "s"))))
(DTypeSig false "firstSet" (TyFun (TyCon "Unit") (TyApp (TyCon "HS.HashSet") (TyCon "Int"))))
(DFunDef false "firstSet" (PWild) (EApp (EVar "HS.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))))
(DTypeSig false "secondSet" (TyFun (TyCon "Unit") (TyApp (TyCon "HS.HashSet") (TyCon "Int"))))
(DFunDef false "secondSet" (PWild) (EApp (EVar "HS.fromList") (EListLit (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))))
(DTypeSig false "scribble" (TyFun (TyApp (TyCon "HS.HashSet") (TyCon "Int")) (TyCon "Unit")))
(DFunDef false "scribble" ((PVar "s")) (EBlock (DoExpr (EApp (EApp (EVar "HS.insertInPlace") (ELit (LInt 100))) (EVar "s"))) (DoExpr (EApp (EApp (EVar "HS.deleteInPlace") (ELit (LInt 2))) (EVar "s"))) (DoExpr (EApp (EApp (EVar "HS.deleteInPlace") (ELit (LInt 1))) (EVar "s")))))
(DTest false "singleton holds one element" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 4)))) (EApp (EVar "sortedElems") (EApp (EVar "HS.singleton") (ELit (LInt 4))))))
(DTest false "two singletons of the same element share nothing" (EBlock (DoLet false false (PVar "a") (EApp (EVar "HS.singleton") (ELit (LInt 4)))) (DoLet false false (PVar "b") (EApp (EVar "HS.singleton") (ELit (LInt 4)))) (DoExpr (EApp (EVar "scribble") (EVar "a"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 4)))) (EApp (EVar "sortedElems") (EVar "b"))))))
(DTest false "union holds the elements of both sets" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))) (EApp (EVar "sortedElems") (EApp (EApp (EVar "HS.union") (EApp (EVar "firstSet") (ELit LUnit))) (EApp (EVar "secondSet") (ELit LUnit))))))
(DTest false "intersection holds the elements in both sets" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EVar "sortedElems") (EApp (EApp (EVar "HS.intersection") (EApp (EVar "firstSet") (ELit LUnit))) (EApp (EVar "secondSet") (ELit LUnit))))))
(DTest false "difference holds the elements of the first set absent from the second" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)))) (EApp (EVar "sortedElems") (EApp (EApp (EVar "HS.difference") (EApp (EVar "firstSet") (ELit LUnit))) (EApp (EVar "secondSet") (ELit LUnit))))))
(DTest false "isSubsetOf is whether every element of the first set is in the second" (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectTrue") (EApp (EApp (EVar "HS.isSubsetOf") (EApp (EVar "HS.fromList") (EListLit (ELit (LInt 2)) (ELit (LInt 3))))) (EApp (EVar "firstSet") (ELit LUnit)))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "HS.isSubsetOf") (EApp (EVar "firstSet") (ELit LUnit))) (EApp (EVar "firstSet") (ELit LUnit)))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "HS.isSubsetOf") (EApp (EVar "HS.fromList") (EListLit))) (EApp (EVar "firstSet") (ELit LUnit)))) (EApp (EVar "expectFalse") (EApp (EApp (EVar "HS.isSubsetOf") (EApp (EVar "firstSet") (ELit LUnit))) (EApp (EVar "secondSet") (ELit LUnit)))) (EApp (EVar "expectFalse") (EApp (EApp (EVar "HS.isSubsetOf") (EApp (EVar "firstSet") (ELit LUnit))) (EApp (EVar "HS.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))))))))
(DTypeSig false "expectFreshBinary" (TyFun (TyFun (TyApp (TyCon "HS.HashSet") (TyCon "Int")) (TyFun (TyApp (TyCon "HS.HashSet") (TyCon "Int")) (TyApp (TyCon "HS.HashSet") (TyCon "Int")))) (TyCon "Expectation")))
(DFunDef false "expectFreshBinary" ((PVar "op")) (EBlock (DoLet false false (PVar "a") (EApp (EVar "firstSet") (ELit LUnit))) (DoLet false false (PVar "b") (EApp (EVar "secondSet") (ELit LUnit))) (DoLet false false (PVar "r") (EApp (EApp (EVar "op") (EVar "a")) (EVar "b"))) (DoLet false false (PVar "before") (EApp (EVar "sortedElems") (EVar "r"))) (DoExpr (EApp (EVar "scribble") (EVar "a"))) (DoExpr (EApp (EVar "scribble") (EVar "b"))) (DoLet false false (PVar "a2") (EApp (EVar "firstSet") (ELit LUnit))) (DoLet false false (PVar "b2") (EApp (EVar "secondSet") (ELit LUnit))) (DoLet false false (PVar "r2") (EApp (EApp (EVar "op") (EVar "a2")) (EVar "b2"))) (DoExpr (EApp (EVar "scribble") (EVar "r2"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "before")) (EApp (EVar "sortedElems") (EVar "r"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "sortedElems") (EApp (EVar "firstSet") (ELit LUnit)))) (EApp (EVar "sortedElems") (EVar "a2"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "sortedElems") (EApp (EVar "secondSet") (ELit LUnit)))) (EApp (EVar "sortedElems") (EVar "b2"))))))))
(DTest false "union shares no mutable cell with either argument" (EApp (EVar "expectFreshBinary") (EVar "HS.union")))
(DTest false "intersection shares no mutable cell with either argument" (EApp (EVar "expectFreshBinary") (EVar "HS.intersection")))
(DTest false "difference shares no mutable cell with either argument" (EApp (EVar "expectFreshBinary") (EVar "HS.difference")))
(DProp false "union agrees with set.union" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "sortedElems") (EApp (EApp (EVar "HS.union") (EApp (EVar "HS.fromList") (EVar "xs"))) (EApp (EVar "HS.fromList") (EVar "ys")))) (EApp (EVar "toList") (EApp (EApp (EVar "S.union") (EApp (EVar "S.fromList") (EVar "xs"))) (EApp (EVar "S.fromList") (EVar "ys"))))))
(DProp false "intersection agrees with set.intersection" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "sortedElems") (EApp (EApp (EVar "HS.intersection") (EApp (EVar "HS.fromList") (EVar "xs"))) (EApp (EVar "HS.fromList") (EVar "ys")))) (EApp (EVar "toList") (EApp (EApp (EVar "S.intersection") (EApp (EVar "S.fromList") (EVar "xs"))) (EApp (EVar "S.fromList") (EVar "ys"))))))
(DProp false "difference agrees with set.difference" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "sortedElems") (EApp (EApp (EVar "HS.difference") (EApp (EVar "HS.fromList") (EVar "xs"))) (EApp (EVar "HS.fromList") (EVar "ys")))) (EApp (EVar "toList") (EApp (EApp (EVar "S.difference") (EApp (EVar "S.fromList") (EVar "xs"))) (EApp (EVar "S.fromList") (EVar "ys"))))))
(DProp false "isSubsetOf agrees with set.isSubsetOf" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EApp (EVar "HS.isSubsetOf") (EApp (EVar "HS.fromList") (EVar "xs"))) (EApp (EVar "HS.fromList") (EVar "ys"))) (EApp (EApp (EVar "S.isSubsetOf") (EApp (EVar "S.fromList") (EVar "xs"))) (EApp (EVar "S.fromList") (EVar "ys")))))
(DProp false "a union has each of its arguments as a subset" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "a") (EApp (EVar "HS.fromList") (EVar "xs"))) (DoLet false false (PVar "b") (EApp (EVar "HS.fromList") (EVar "ys"))) (DoLet false false (PVar "u") (EApp (EApp (EVar "HS.union") (EVar "a")) (EVar "b"))) (DoExpr (EBinOp "&&" (EApp (EApp (EVar "HS.isSubsetOf") (EVar "a")) (EVar "u")) (EApp (EApp (EVar "HS.isSubsetOf") (EVar "b")) (EVar "u"))))))
(DTypeSig false "big" (TyCon "Int"))
(DFunDef false "big" () (ELit (LInt 12000)))
(DTypeSig false "bigSet" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "HS.HashSet") (TyCon "Int")))))
(DFunDef false "bigSet" ((PVar "lo") (PVar "hi")) (EApp (EVar "HS.fromList") (ERangeList (EVar "lo") (EVar "hi") true)))
(DTest false "singleton at 12,000 elements returns a set of one element each time" (EBlock (DoLet false false (PVar "counted") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "i")) (EBinOp "+" (EVar "acc") (EApp (EVar "HS.size") (EApp (EVar "HS.singleton") (EVar "i")))))) (ELit (LInt 0))) (ERangeList (ELit (LInt 1)) (EVar "big") true))) (DoExpr (EApp (EApp (EVar "expectEqual") (EVar "big")) (EVar "counted")))))
(DTest false "union of two sets of 8,000 elements overlapping on a third of them" (EBlock (DoLet false false (PVar "u") (EApp (EApp (EVar "HS.union") (EApp (EApp (EVar "bigSet") (ELit (LInt 1))) (EBinOp "*" (EBinOp "/" (EVar "big") (ELit (LInt 3))) (ELit (LInt 2))))) (EApp (EApp (EVar "bigSet") (EBinOp "+" (EBinOp "/" (EVar "big") (ELit (LInt 3))) (ELit (LInt 1)))) (EVar "big")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "big") (EVar "True"))) (ETuple (EApp (EVar "HS.size") (EVar "u")) (EApp (EApp (EVar "HS.has") (EVar "big")) (EVar "u")))))))
(DTest false "union of a set of 12,000 elements with itself" (EApp (EApp (EVar "expectEqual") (EVar "big")) (EApp (EVar "HS.size") (EApp (EApp (EVar "HS.union") (EApp (EApp (EVar "bigSet") (ELit (LInt 1))) (EVar "big"))) (EApp (EApp (EVar "bigSet") (ELit (LInt 1))) (EVar "big"))))))
(DTest false "intersection of two sets of 12,000 elements overlapping on half of them" (EBlock (DoLet false false (PVar "r") (EApp (EApp (EVar "HS.intersection") (EApp (EApp (EVar "bigSet") (ELit (LInt 1))) (EVar "big"))) (EApp (EApp (EVar "bigSet") (EBinOp "+" (EBinOp "/" (EVar "big") (ELit (LInt 2))) (ELit (LInt 1)))) (EBinOp "+" (EVar "big") (EBinOp "/" (EVar "big") (ELit (LInt 2))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EBinOp "/" (EVar "big") (ELit (LInt 2))) (EVar "True"))) (ETuple (EApp (EVar "HS.size") (EVar "r")) (EApp (EApp (EVar "HS.has") (EVar "big")) (EVar "r")))))))
(DTest false "difference of a set of 12,000 elements by half of them" (EBlock (DoLet false false (PVar "r") (EApp (EApp (EVar "HS.difference") (EApp (EApp (EVar "bigSet") (ELit (LInt 1))) (EVar "big"))) (EApp (EApp (EVar "bigSet") (ELit (LInt 1))) (EBinOp "/" (EVar "big") (ELit (LInt 2)))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EBinOp "/" (EVar "big") (ELit (LInt 2))) (EVar "True"))) (ETuple (EApp (EVar "HS.size") (EVar "r")) (EApp (EApp (EVar "HS.has") (EBinOp "+" (EBinOp "/" (EVar "big") (ELit (LInt 2))) (ELit (LInt 1)))) (EVar "r")))))))
(DTest false "isSubsetOf of two sets of 12,000 elements" (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectTrue") (EApp (EApp (EVar "HS.isSubsetOf") (EApp (EApp (EVar "bigSet") (ELit (LInt 1))) (EBinOp "/" (EVar "big") (ELit (LInt 2))))) (EApp (EApp (EVar "bigSet") (ELit (LInt 1))) (EVar "big")))) (EApp (EVar "expectFalse") (EApp (EApp (EVar "HS.isSubsetOf") (EApp (EApp (EVar "bigSet") (ELit (LInt 1))) (EVar "big"))) (EApp (EApp (EVar "bigSet") (ELit (LInt 1))) (EBinOp "/" (EVar "big") (ELit (LInt 2)))))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "HS.isSubsetOf") (EApp (EApp (EVar "bigSet") (ELit (LInt 1))) (EVar "big"))) (EApp (EApp (EVar "bigSet") (ELit (LInt 1))) (EVar "big")))))))
(DTest false "clearInPlace empties a set" (EBlock (DoLet false false (PVar "s") (EApp (EVar "HS.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (DoExpr (EApp (EVar "HS.clearInPlace") (EVar "s"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 0)) (EVar "False") (EVar "True"))) (ETuple (EApp (EVar "HS.size") (EVar "s")) (EApp (EApp (EVar "HS.has") (ELit (LInt 1))) (EVar "s")) (EApp (EVar "isEmpty") (EVar "s")))))))
(DTest false "clearInPlace on an empty set changes nothing" (EBlock (DoLet false false (PVar "s") (EAnnot (EApp (EVar "HS.new") (ELit LUnit)) (TyApp (TyCon "HS.HashSet") (TyCon "Int")))) (DoExpr (EApp (EVar "HS.clearInPlace") (EVar "s"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "HS.size") (EVar "s"))))))
(DTest false "a set grows past its starting capacity after clearInPlace" (EBlock (DoLet false false (PVar "s") (EApp (EVar "HS.fromList") (ERangeList (ELit (LInt 1)) (ELit (LInt 100)) true))) (DoExpr (EApp (EVar "HS.clearInPlace") (EVar "s"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "i")) (EApp (EApp (EVar "HS.insertInPlace") (EVar "i")) (EVar "s")))) (ERangeList (ELit (LInt 1)) (ELit (LInt 200)) true))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 200)) (EVar "True"))) (ETuple (EApp (EVar "HS.size") (EVar "s")) (EApp (EApp (EVar "HS.has") (ELit (LInt 150))) (EVar "s")))))))
(DTest false "clearInPlace leaves a union's result untouched" (EBlock (DoLet false false (PVar "a") (EApp (EVar "HS.fromList") (EListLit (ELit (LInt 1))))) (DoLet false false (PVar "u") (EApp (EApp (EVar "HS.union") (EVar "a")) (EApp (EVar "HS.fromList") (EListLit (ELit (LInt 2)))))) (DoExpr (EApp (EVar "HS.clearInPlace") (EVar "a"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (EApp (EVar "sortedElems") (EVar "u"))))))
(DTest false "filter of an empty set is empty" (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "HS.size") (EApp (EApp (EVar "HS.filter") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 0))))) (EAnnot (EApp (EVar "HS.new") (ELit LUnit)) (TyApp (TyCon "HS.HashSet") (TyCon "Int")))))))
(DTest false "filter keeps the accepted elements and leaves its argument unchanged" (EBlock (DoLet false false (PVar "s") (EApp (EVar "HS.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4))))) (DoLet false false (PVar "kept") (EApp (EApp (EVar "HS.filter") (EVar "isEven")) (EVar "s"))) (DoExpr (EApp (EApp (EVar "HS.insertInPlace") (ELit (LInt 6))) (EVar "kept"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ELit (LInt 2)) (ELit (LInt 4)) (ELit (LInt 6))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4))))) (ETuple (EApp (EVar "sortedElems") (EVar "kept")) (EApp (EVar "sortedElems") (EVar "s")))))))
(DTest false "filter calls its predicate once per element and may have effects" (EBlock (DoLet false false (PVar "calls") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "p") (ELam ((PVar "n")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1))))) (DoExpr (EBinOp ">" (EVar "n") (ELit (LInt 2))))))) (DoLet false false (PVar "kept") (EApp (EApp (EVar "HS.filter") (EVar "p")) (EApp (EVar "HS.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ELit (LInt 3)) (ELit (LInt 4))) (ELit (LInt 4)))) (ETuple (EApp (EVar "sortedElems") (EVar "kept")) (EUnOp "!" (EVar "calls")))))))
(DProp false "filter agrees with filtering the element list" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "sortedElems") (EApp (EApp (EVar "HS.filter") (ELam ((PVar "n")) (EBinOp "==" (EBinOp "%" (EVar "n") (ELit (LInt 3))) (ELit (LInt 0))))) (EApp (EVar "HS.fromList") (EVar "xs")))) (EApp (EVar "sort") (EApp (EVar "toList") (EApp (EApp (EVar "S.filter") (ELam ((PVar "n")) (EBinOp "==" (EBinOp "%" (EVar "n") (ELit (LInt 3))) (ELit (LInt 0))))) (EApp (EVar "S.fromList") (EVar "xs")))))))
(DProp false "intersection and difference split a set" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "a") (EApp (EVar "HS.fromList") (EVar "xs"))) (DoLet false false (PVar "b") (EApp (EVar "HS.fromList") (EVar "ys"))) (DoExpr (EBinOp "==" (EApp (EVar "sort") (EBinOp "++" (EApp (EVar "sortedElems") (EApp (EApp (EVar "HS.intersection") (EVar "a")) (EVar "b"))) (EApp (EVar "sortedElems") (EApp (EApp (EVar "HS.difference") (EVar "a")) (EVar "b"))))) (EApp (EVar "sortedElems") (EVar "a"))))))
(DTest false "isDisjoint holds with an empty set on either side" (EBlock (DoLet false false (PVar "e") (EAnnot (EApp (EVar "HS.new") (ELit LUnit)) (TyApp (TyCon "HS.HashSet") (TyCon "Int")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "True") (EVar "True") (EVar "True"))) (ETuple (EApp (EApp (EVar "HS.isDisjoint") (EVar "e")) (EApp (EVar "HS.fromList") (EListLit (ELit (LInt 1))))) (EApp (EApp (EVar "HS.isDisjoint") (EApp (EVar "HS.fromList") (EListLit (ELit (LInt 1))))) (EVar "e")) (EApp (EApp (EVar "HS.isDisjoint") (EVar "e")) (EVar "e")))))))
(DTest false "isDisjoint is false on a shared element and true otherwise, whichever set is larger" (EApp (EApp (EVar "expectEqual") (ETuple (EVar "False") (EVar "False") (EVar "True") (EVar "True"))) (ETuple (EApp (EApp (EVar "HS.isDisjoint") (EApp (EVar "HS.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (EApp (EVar "HS.fromList") (EListLit (ELit (LInt 3))))) (EApp (EApp (EVar "HS.isDisjoint") (EApp (EVar "HS.fromList") (EListLit (ELit (LInt 3))))) (EApp (EVar "HS.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (EApp (EApp (EVar "HS.isDisjoint") (EApp (EVar "HS.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (EApp (EVar "HS.fromList") (EListLit (ELit (LInt 4))))) (EApp (EApp (EVar "HS.isDisjoint") (EApp (EVar "HS.fromList") (EListLit (ELit (LInt 4))))) (EApp (EVar "HS.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))))))
(DProp false "isDisjoint agrees with an empty intersection" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "a") (EApp (EVar "HS.fromList") (EVar "xs"))) (DoLet false false (PVar "b") (EApp (EVar "HS.fromList") (EVar "ys"))) (DoExpr (EBinOp "==" (EApp (EApp (EVar "HS.isDisjoint") (EVar "a")) (EVar "b")) (EBinOp "==" (EApp (EVar "HS.size") (EApp (EApp (EVar "HS.intersection") (EVar "a")) (EVar "b"))) (ELit (LInt 0)))))))
(DTest false "symmetricDifference with an empty set is a copy of the other" (EBlock (DoLet false false (PVar "e") (EAnnot (EApp (EVar "HS.new") (ELit LUnit)) (TyApp (TyCon "HS.HashSet") (TyCon "Int")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ELit (LInt 1)) (ELit (LInt 2))) (EListLit (ELit (LInt 1)) (ELit (LInt 2))) (EListLit))) (ETuple (EApp (EVar "sortedElems") (EApp (EApp (EVar "HS.symmetricDifference") (EVar "e")) (EApp (EVar "HS.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))))) (EApp (EVar "sortedElems") (EApp (EApp (EVar "HS.symmetricDifference") (EApp (EVar "HS.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2))))) (EVar "e"))) (EApp (EVar "sortedElems") (EApp (EApp (EVar "HS.symmetricDifference") (EVar "e")) (EVar "e"))))))))
(DTest false "symmetricDifference keeps the elements in exactly one set" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 4)))) (EApp (EVar "sortedElems") (EApp (EApp (EVar "HS.symmetricDifference") (EApp (EVar "HS.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (EApp (EVar "HS.fromList") (EListLit (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4))))))))
(DTest false "symmetricDifference is a new set sharing nothing with either argument" (EBlock (DoLet false false (PVar "a") (EApp (EVar "HS.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2))))) (DoLet false false (PVar "b") (EApp (EVar "HS.fromList") (EListLit (ELit (LInt 2)) (ELit (LInt 3))))) (DoLet false false (PVar "d") (EApp (EApp (EVar "HS.symmetricDifference") (EVar "a")) (EVar "b"))) (DoExpr (EApp (EApp (EVar "HS.insertInPlace") (ELit (LInt 100))) (EVar "d"))) (DoExpr (EApp (EApp (EVar "HS.deleteInPlace") (ELit (LInt 1))) (EVar "d"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ELit (LInt 1)) (ELit (LInt 2))) (EListLit (ELit (LInt 2)) (ELit (LInt 3))))) (ETuple (EApp (EVar "sortedElems") (EVar "a")) (EApp (EVar "sortedElems") (EVar "b")))))))
(DProp false "symmetricDifference agrees with set.symmetricDifference" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "sortedElems") (EApp (EApp (EVar "HS.symmetricDifference") (EApp (EVar "HS.fromList") (EVar "xs"))) (EApp (EVar "HS.fromList") (EVar "ys")))) (EApp (EVar "toList") (EApp (EApp (EVar "S.symmetricDifference") (EApp (EVar "S.fromList") (EVar "xs"))) (EApp (EVar "S.fromList") (EVar "ys"))))))
# MARK
(DUse false (UseAlias ("hash_set") "HS"))
(DUse false (UseGroup ("list") ((mem "sort" false))))
(DUse false (UseAlias ("set") "S"))
(DUse false (UseGroup ("test") ((mem "Expectation" false) (mem "expectAll" false) (mem "expectEqual" false) (mem "expectFalse" false) (mem "expectTrue" false) (mem "fail" false))))
(DProp false "foldUntil on a HashSet calls f on what foldUntil on its toList calls f on" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "limit" (TyCon "Int"))) (EBlock (DoLet false false (PVar "m") (EApp (EVar "HS.fromList") (EVar "xs"))) (DoLet false false (PVar "seenReal") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "seenModel") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "stepWith") (ELam ((PVar "seen") (PVar "acc") (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "seen"))))) (DoExpr (EIf (EBinOp ">" (EBinOp "+" (EVar "acc") (EVar "x")) (EVar "limit")) (EApp (EVar "Break") (EBinOp "+" (EBinOp "*" (EVar "acc") (ELit (LInt 1000))) (EVar "x"))) (EApp (EVar "Continue") (EBinOp "+" (EVar "acc") (EVar "x")))))))) (DoLet false false (PVar "real") (EApp (EApp (EApp (EMethodRef "foldUntil") (EApp (EVar "stepWith") (EVar "seenReal"))) (ELit (LInt 0))) (EVar "m"))) (DoLet false false (PVar "model") (EApp (EApp (EApp (EMethodRef "foldUntil") (EApp (EVar "stepWith") (EVar "seenModel"))) (ELit (LInt 0))) (EApp (EMethodRef "toList") (EVar "m")))) (DoExpr (EBinOp "&&" (EBinOp "==" (EVar "real") (EVar "model")) (EBinOp "==" (EUnOp "!" (EVar "seenReal")) (EUnOp "!" (EVar "seenModel")))))))
(DTest false "foldUntil on a HashSet that never breaks visits every element in toList order" (EBlock (DoLet false false (PVar "m") (EApp (EVar "HS.fromList") (ERangeList (ELit (LInt 0)) (ELit (LInt 300)) true))) (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "visit") (ELam ((PVar "n") (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "++" (EUnOp "!" (EVar "seen")) (EListLit (EVar "x"))))) (DoExpr (EApp (EVar "Continue") (EBinOp "+" (EVar "n") (ELit (LInt 1)))))))) (DoLet false false (PVar "count") (EApp (EApp (EApp (EMethodRef "foldUntil") (EVar "visit")) (ELit (LInt 0))) (EVar "m"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 301)) (EApp (EMethodRef "toList") (EVar "m")))) (ETuple (EDictApp "count") (EUnOp "!" (EVar "seen")))))))
(DTest false "foldUntil on a HashSet that breaks at the first element visits exactly one" (EBlock (DoLet false false (PVar "m") (EApp (EVar "HS.fromList") (ERangeList (ELit (LInt 0)) (ELit (LInt 300)) true))) (DoExpr (EMatch (EApp (EMethodRef "toList") (EVar "m")) (arm (PList) () (EApp (EVar "fail") (ELit (LString "the set built from [0..=300] has no first element")))) (arm (PCons (PVar "first") PWild) () (EBlock (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "breakFirst") (ELam (PWild (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "seen"))))) (DoExpr (EApp (EVar "Break") (EVar "x")))))) (DoLet false false (PVar "result") (EApp (EApp (EApp (EMethodRef "foldUntil") (EVar "breakFirst")) (ELit (LInt 0))) (EVar "m"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "first") (EListLit (EVar "first")))) (ETuple (EVar "result") (EUnOp "!" (EVar "seen")))))))))))
(DTest false "any on a HashSet of 10,000 elements that misses returns False" (EBlock (DoLet false false (PVar "m") (EApp (EVar "HS.fromList") (ERangeList (ELit (LInt 1)) (ELit (LInt 10000)) false))) (DoExpr (EApp (EVar "expectFalse") (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EUnOp "-" (ELit (LInt 1)))))) (EVar "m"))))))
(DTest false "foldUntil on an empty HashSet is the seed" (EApp (EApp (EVar "expectEqual") (ELit (LInt 7))) (EApp (EApp (EApp (EMethodRef "foldUntil") (ELam (PWild (PVar "x")) (EApp (EVar "Break") (EVar "x")))) (ELit (LInt 7))) (EApp (EVar "HS.fromList") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))))))
(DTypeSig false "sortedElems" (TyFun (TyApp (TyCon "HS.HashSet") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "sortedElems" ((PVar "s")) (EApp (EVar "sort") (EApp (EMethodRef "toList") (EVar "s"))))
(DTypeSig false "firstSet" (TyFun (TyCon "Unit") (TyApp (TyCon "HS.HashSet") (TyCon "Int"))))
(DFunDef false "firstSet" (PWild) (EApp (EVar "HS.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))))
(DTypeSig false "secondSet" (TyFun (TyCon "Unit") (TyApp (TyCon "HS.HashSet") (TyCon "Int"))))
(DFunDef false "secondSet" (PWild) (EApp (EVar "HS.fromList") (EListLit (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))))
(DTypeSig false "scribble" (TyFun (TyApp (TyCon "HS.HashSet") (TyCon "Int")) (TyCon "Unit")))
(DFunDef false "scribble" ((PVar "s")) (EBlock (DoExpr (EApp (EApp (EVar "HS.insertInPlace") (ELit (LInt 100))) (EVar "s"))) (DoExpr (EApp (EApp (EVar "HS.deleteInPlace") (ELit (LInt 2))) (EVar "s"))) (DoExpr (EApp (EApp (EVar "HS.deleteInPlace") (ELit (LInt 1))) (EVar "s")))))
(DTest false "singleton holds one element" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 4)))) (EApp (EVar "sortedElems") (EApp (EVar "HS.singleton") (ELit (LInt 4))))))
(DTest false "two singletons of the same element share nothing" (EBlock (DoLet false false (PVar "a") (EApp (EVar "HS.singleton") (ELit (LInt 4)))) (DoLet false false (PVar "b") (EApp (EVar "HS.singleton") (ELit (LInt 4)))) (DoExpr (EApp (EVar "scribble") (EVar "a"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 4)))) (EApp (EVar "sortedElems") (EVar "b"))))))
(DTest false "union holds the elements of both sets" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))) (EApp (EVar "sortedElems") (EApp (EApp (EVar "HS.union") (EApp (EVar "firstSet") (ELit LUnit))) (EApp (EVar "secondSet") (ELit LUnit))))))
(DTest false "intersection holds the elements in both sets" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EVar "sortedElems") (EApp (EApp (EVar "HS.intersection") (EApp (EVar "firstSet") (ELit LUnit))) (EApp (EVar "secondSet") (ELit LUnit))))))
(DTest false "difference holds the elements of the first set absent from the second" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)))) (EApp (EVar "sortedElems") (EApp (EApp (EVar "HS.difference") (EApp (EVar "firstSet") (ELit LUnit))) (EApp (EVar "secondSet") (ELit LUnit))))))
(DTest false "isSubsetOf is whether every element of the first set is in the second" (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectTrue") (EApp (EApp (EVar "HS.isSubsetOf") (EApp (EVar "HS.fromList") (EListLit (ELit (LInt 2)) (ELit (LInt 3))))) (EApp (EVar "firstSet") (ELit LUnit)))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "HS.isSubsetOf") (EApp (EVar "firstSet") (ELit LUnit))) (EApp (EVar "firstSet") (ELit LUnit)))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "HS.isSubsetOf") (EApp (EVar "HS.fromList") (EListLit))) (EApp (EVar "firstSet") (ELit LUnit)))) (EApp (EVar "expectFalse") (EApp (EApp (EVar "HS.isSubsetOf") (EApp (EVar "firstSet") (ELit LUnit))) (EApp (EVar "secondSet") (ELit LUnit)))) (EApp (EVar "expectFalse") (EApp (EApp (EVar "HS.isSubsetOf") (EApp (EVar "firstSet") (ELit LUnit))) (EApp (EVar "HS.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))))))))
(DTypeSig false "expectFreshBinary" (TyFun (TyFun (TyApp (TyCon "HS.HashSet") (TyCon "Int")) (TyFun (TyApp (TyCon "HS.HashSet") (TyCon "Int")) (TyApp (TyCon "HS.HashSet") (TyCon "Int")))) (TyCon "Expectation")))
(DFunDef false "expectFreshBinary" ((PVar "op")) (EBlock (DoLet false false (PVar "a") (EApp (EVar "firstSet") (ELit LUnit))) (DoLet false false (PVar "b") (EApp (EVar "secondSet") (ELit LUnit))) (DoLet false false (PVar "r") (EApp (EApp (EVar "op") (EVar "a")) (EVar "b"))) (DoLet false false (PVar "before") (EApp (EVar "sortedElems") (EVar "r"))) (DoExpr (EApp (EVar "scribble") (EVar "a"))) (DoExpr (EApp (EVar "scribble") (EVar "b"))) (DoLet false false (PVar "a2") (EApp (EVar "firstSet") (ELit LUnit))) (DoLet false false (PVar "b2") (EApp (EVar "secondSet") (ELit LUnit))) (DoLet false false (PVar "r2") (EApp (EApp (EVar "op") (EVar "a2")) (EVar "b2"))) (DoExpr (EApp (EVar "scribble") (EVar "r2"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "before")) (EApp (EVar "sortedElems") (EVar "r"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "sortedElems") (EApp (EVar "firstSet") (ELit LUnit)))) (EApp (EVar "sortedElems") (EVar "a2"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "sortedElems") (EApp (EVar "secondSet") (ELit LUnit)))) (EApp (EVar "sortedElems") (EVar "b2"))))))))
(DTest false "union shares no mutable cell with either argument" (EApp (EVar "expectFreshBinary") (EVar "HS.union")))
(DTest false "intersection shares no mutable cell with either argument" (EApp (EVar "expectFreshBinary") (EVar "HS.intersection")))
(DTest false "difference shares no mutable cell with either argument" (EApp (EVar "expectFreshBinary") (EVar "HS.difference")))
(DProp false "union agrees with set.union" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "sortedElems") (EApp (EApp (EVar "HS.union") (EApp (EVar "HS.fromList") (EVar "xs"))) (EApp (EVar "HS.fromList") (EVar "ys")))) (EApp (EMethodRef "toList") (EApp (EApp (EVar "S.union") (EApp (EVar "S.fromList") (EVar "xs"))) (EApp (EVar "S.fromList") (EVar "ys"))))))
(DProp false "intersection agrees with set.intersection" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "sortedElems") (EApp (EApp (EVar "HS.intersection") (EApp (EVar "HS.fromList") (EVar "xs"))) (EApp (EVar "HS.fromList") (EVar "ys")))) (EApp (EMethodRef "toList") (EApp (EApp (EVar "S.intersection") (EApp (EVar "S.fromList") (EVar "xs"))) (EApp (EVar "S.fromList") (EVar "ys"))))))
(DProp false "difference agrees with set.difference" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "sortedElems") (EApp (EApp (EVar "HS.difference") (EApp (EVar "HS.fromList") (EVar "xs"))) (EApp (EVar "HS.fromList") (EVar "ys")))) (EApp (EMethodRef "toList") (EApp (EApp (EVar "S.difference") (EApp (EVar "S.fromList") (EVar "xs"))) (EApp (EVar "S.fromList") (EVar "ys"))))))
(DProp false "isSubsetOf agrees with set.isSubsetOf" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EApp (EVar "HS.isSubsetOf") (EApp (EVar "HS.fromList") (EVar "xs"))) (EApp (EVar "HS.fromList") (EVar "ys"))) (EApp (EApp (EVar "S.isSubsetOf") (EApp (EVar "S.fromList") (EVar "xs"))) (EApp (EVar "S.fromList") (EVar "ys")))))
(DProp false "a union has each of its arguments as a subset" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "a") (EApp (EVar "HS.fromList") (EVar "xs"))) (DoLet false false (PVar "b") (EApp (EVar "HS.fromList") (EVar "ys"))) (DoLet false false (PVar "u") (EApp (EApp (EVar "HS.union") (EVar "a")) (EVar "b"))) (DoExpr (EBinOp "&&" (EApp (EApp (EVar "HS.isSubsetOf") (EVar "a")) (EVar "u")) (EApp (EApp (EVar "HS.isSubsetOf") (EVar "b")) (EVar "u"))))))
(DTypeSig false "big" (TyCon "Int"))
(DFunDef false "big" () (ELit (LInt 12000)))
(DTypeSig false "bigSet" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "HS.HashSet") (TyCon "Int")))))
(DFunDef false "bigSet" ((PVar "lo") (PVar "hi")) (EApp (EVar "HS.fromList") (ERangeList (EVar "lo") (EVar "hi") true)))
(DTest false "singleton at 12,000 elements returns a set of one element each time" (EBlock (DoLet false false (PVar "counted") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "i")) (EBinOp "+" (EVar "acc") (EApp (EVar "HS.size") (EApp (EVar "HS.singleton") (EVar "i")))))) (ELit (LInt 0))) (ERangeList (ELit (LInt 1)) (EVar "big") true))) (DoExpr (EApp (EApp (EVar "expectEqual") (EVar "big")) (EVar "counted")))))
(DTest false "union of two sets of 8,000 elements overlapping on a third of them" (EBlock (DoLet false false (PVar "u") (EApp (EApp (EVar "HS.union") (EApp (EApp (EVar "bigSet") (ELit (LInt 1))) (EBinOp "*" (EBinOp "/" (EVar "big") (ELit (LInt 3))) (ELit (LInt 2))))) (EApp (EApp (EVar "bigSet") (EBinOp "+" (EBinOp "/" (EVar "big") (ELit (LInt 3))) (ELit (LInt 1)))) (EVar "big")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "big") (EVar "True"))) (ETuple (EApp (EVar "HS.size") (EVar "u")) (EApp (EApp (EVar "HS.has") (EVar "big")) (EVar "u")))))))
(DTest false "union of a set of 12,000 elements with itself" (EApp (EApp (EVar "expectEqual") (EVar "big")) (EApp (EVar "HS.size") (EApp (EApp (EVar "HS.union") (EApp (EApp (EVar "bigSet") (ELit (LInt 1))) (EVar "big"))) (EApp (EApp (EVar "bigSet") (ELit (LInt 1))) (EVar "big"))))))
(DTest false "intersection of two sets of 12,000 elements overlapping on half of them" (EBlock (DoLet false false (PVar "r") (EApp (EApp (EVar "HS.intersection") (EApp (EApp (EVar "bigSet") (ELit (LInt 1))) (EVar "big"))) (EApp (EApp (EVar "bigSet") (EBinOp "+" (EBinOp "/" (EVar "big") (ELit (LInt 2))) (ELit (LInt 1)))) (EBinOp "+" (EVar "big") (EBinOp "/" (EVar "big") (ELit (LInt 2))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EBinOp "/" (EVar "big") (ELit (LInt 2))) (EVar "True"))) (ETuple (EApp (EVar "HS.size") (EVar "r")) (EApp (EApp (EVar "HS.has") (EVar "big")) (EVar "r")))))))
(DTest false "difference of a set of 12,000 elements by half of them" (EBlock (DoLet false false (PVar "r") (EApp (EApp (EVar "HS.difference") (EApp (EApp (EVar "bigSet") (ELit (LInt 1))) (EVar "big"))) (EApp (EApp (EVar "bigSet") (ELit (LInt 1))) (EBinOp "/" (EVar "big") (ELit (LInt 2)))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EBinOp "/" (EVar "big") (ELit (LInt 2))) (EVar "True"))) (ETuple (EApp (EVar "HS.size") (EVar "r")) (EApp (EApp (EVar "HS.has") (EBinOp "+" (EBinOp "/" (EVar "big") (ELit (LInt 2))) (ELit (LInt 1)))) (EVar "r")))))))
(DTest false "isSubsetOf of two sets of 12,000 elements" (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectTrue") (EApp (EApp (EVar "HS.isSubsetOf") (EApp (EApp (EVar "bigSet") (ELit (LInt 1))) (EBinOp "/" (EVar "big") (ELit (LInt 2))))) (EApp (EApp (EVar "bigSet") (ELit (LInt 1))) (EVar "big")))) (EApp (EVar "expectFalse") (EApp (EApp (EVar "HS.isSubsetOf") (EApp (EApp (EVar "bigSet") (ELit (LInt 1))) (EVar "big"))) (EApp (EApp (EVar "bigSet") (ELit (LInt 1))) (EBinOp "/" (EVar "big") (ELit (LInt 2)))))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "HS.isSubsetOf") (EApp (EApp (EVar "bigSet") (ELit (LInt 1))) (EVar "big"))) (EApp (EApp (EVar "bigSet") (ELit (LInt 1))) (EVar "big")))))))
(DTest false "clearInPlace empties a set" (EBlock (DoLet false false (PVar "s") (EApp (EVar "HS.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (DoExpr (EApp (EVar "HS.clearInPlace") (EVar "s"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 0)) (EVar "False") (EVar "True"))) (ETuple (EApp (EVar "HS.size") (EVar "s")) (EApp (EApp (EVar "HS.has") (ELit (LInt 1))) (EVar "s")) (EApp (EMethodRef "isEmpty") (EVar "s")))))))
(DTest false "clearInPlace on an empty set changes nothing" (EBlock (DoLet false false (PVar "s") (EAnnot (EApp (EVar "HS.new") (ELit LUnit)) (TyApp (TyCon "HS.HashSet") (TyCon "Int")))) (DoExpr (EApp (EVar "HS.clearInPlace") (EVar "s"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "HS.size") (EVar "s"))))))
(DTest false "a set grows past its starting capacity after clearInPlace" (EBlock (DoLet false false (PVar "s") (EApp (EVar "HS.fromList") (ERangeList (ELit (LInt 1)) (ELit (LInt 100)) true))) (DoExpr (EApp (EVar "HS.clearInPlace") (EVar "s"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "i")) (EApp (EApp (EVar "HS.insertInPlace") (EVar "i")) (EVar "s")))) (ERangeList (ELit (LInt 1)) (ELit (LInt 200)) true))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 200)) (EVar "True"))) (ETuple (EApp (EVar "HS.size") (EVar "s")) (EApp (EApp (EVar "HS.has") (ELit (LInt 150))) (EVar "s")))))))
(DTest false "clearInPlace leaves a union's result untouched" (EBlock (DoLet false false (PVar "a") (EApp (EVar "HS.fromList") (EListLit (ELit (LInt 1))))) (DoLet false false (PVar "u") (EApp (EApp (EVar "HS.union") (EVar "a")) (EApp (EVar "HS.fromList") (EListLit (ELit (LInt 2)))))) (DoExpr (EApp (EVar "HS.clearInPlace") (EVar "a"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (EApp (EVar "sortedElems") (EVar "u"))))))
(DTest false "filter of an empty set is empty" (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "HS.size") (EApp (EApp (EVar "HS.filter") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 0))))) (EAnnot (EApp (EVar "HS.new") (ELit LUnit)) (TyApp (TyCon "HS.HashSet") (TyCon "Int")))))))
(DTest false "filter keeps the accepted elements and leaves its argument unchanged" (EBlock (DoLet false false (PVar "s") (EApp (EVar "HS.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4))))) (DoLet false false (PVar "kept") (EApp (EApp (EVar "HS.filter") (EVar "isEven")) (EVar "s"))) (DoExpr (EApp (EApp (EVar "HS.insertInPlace") (ELit (LInt 6))) (EVar "kept"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ELit (LInt 2)) (ELit (LInt 4)) (ELit (LInt 6))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4))))) (ETuple (EApp (EVar "sortedElems") (EVar "kept")) (EApp (EVar "sortedElems") (EVar "s")))))))
(DTest false "filter calls its predicate once per element and may have effects" (EBlock (DoLet false false (PVar "calls") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "p") (ELam ((PVar "n")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1))))) (DoExpr (EBinOp ">" (EVar "n") (ELit (LInt 2))))))) (DoLet false false (PVar "kept") (EApp (EApp (EVar "HS.filter") (EVar "p")) (EApp (EVar "HS.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ELit (LInt 3)) (ELit (LInt 4))) (ELit (LInt 4)))) (ETuple (EApp (EVar "sortedElems") (EVar "kept")) (EUnOp "!" (EVar "calls")))))))
(DProp false "filter agrees with filtering the element list" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "sortedElems") (EApp (EApp (EVar "HS.filter") (ELam ((PVar "n")) (EBinOp "==" (EBinOp "%" (EVar "n") (ELit (LInt 3))) (ELit (LInt 0))))) (EApp (EVar "HS.fromList") (EVar "xs")))) (EApp (EVar "sort") (EApp (EMethodRef "toList") (EApp (EApp (EVar "S.filter") (ELam ((PVar "n")) (EBinOp "==" (EBinOp "%" (EVar "n") (ELit (LInt 3))) (ELit (LInt 0))))) (EApp (EVar "S.fromList") (EVar "xs")))))))
(DProp false "intersection and difference split a set" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "a") (EApp (EVar "HS.fromList") (EVar "xs"))) (DoLet false false (PVar "b") (EApp (EVar "HS.fromList") (EVar "ys"))) (DoExpr (EBinOp "==" (EApp (EVar "sort") (EBinOp "++" (EApp (EVar "sortedElems") (EApp (EApp (EVar "HS.intersection") (EVar "a")) (EVar "b"))) (EApp (EVar "sortedElems") (EApp (EApp (EVar "HS.difference") (EVar "a")) (EVar "b"))))) (EApp (EVar "sortedElems") (EVar "a"))))))
(DTest false "isDisjoint holds with an empty set on either side" (EBlock (DoLet false false (PVar "e") (EAnnot (EApp (EVar "HS.new") (ELit LUnit)) (TyApp (TyCon "HS.HashSet") (TyCon "Int")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "True") (EVar "True") (EVar "True"))) (ETuple (EApp (EApp (EVar "HS.isDisjoint") (EVar "e")) (EApp (EVar "HS.fromList") (EListLit (ELit (LInt 1))))) (EApp (EApp (EVar "HS.isDisjoint") (EApp (EVar "HS.fromList") (EListLit (ELit (LInt 1))))) (EVar "e")) (EApp (EApp (EVar "HS.isDisjoint") (EVar "e")) (EVar "e")))))))
(DTest false "isDisjoint is false on a shared element and true otherwise, whichever set is larger" (EApp (EApp (EVar "expectEqual") (ETuple (EVar "False") (EVar "False") (EVar "True") (EVar "True"))) (ETuple (EApp (EApp (EVar "HS.isDisjoint") (EApp (EVar "HS.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (EApp (EVar "HS.fromList") (EListLit (ELit (LInt 3))))) (EApp (EApp (EVar "HS.isDisjoint") (EApp (EVar "HS.fromList") (EListLit (ELit (LInt 3))))) (EApp (EVar "HS.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (EApp (EApp (EVar "HS.isDisjoint") (EApp (EVar "HS.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (EApp (EVar "HS.fromList") (EListLit (ELit (LInt 4))))) (EApp (EApp (EVar "HS.isDisjoint") (EApp (EVar "HS.fromList") (EListLit (ELit (LInt 4))))) (EApp (EVar "HS.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))))))
(DProp false "isDisjoint agrees with an empty intersection" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "a") (EApp (EVar "HS.fromList") (EVar "xs"))) (DoLet false false (PVar "b") (EApp (EVar "HS.fromList") (EVar "ys"))) (DoExpr (EBinOp "==" (EApp (EApp (EVar "HS.isDisjoint") (EVar "a")) (EVar "b")) (EBinOp "==" (EApp (EVar "HS.size") (EApp (EApp (EVar "HS.intersection") (EVar "a")) (EVar "b"))) (ELit (LInt 0)))))))
(DTest false "symmetricDifference with an empty set is a copy of the other" (EBlock (DoLet false false (PVar "e") (EAnnot (EApp (EVar "HS.new") (ELit LUnit)) (TyApp (TyCon "HS.HashSet") (TyCon "Int")))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ELit (LInt 1)) (ELit (LInt 2))) (EListLit (ELit (LInt 1)) (ELit (LInt 2))) (EListLit))) (ETuple (EApp (EVar "sortedElems") (EApp (EApp (EVar "HS.symmetricDifference") (EVar "e")) (EApp (EVar "HS.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))))) (EApp (EVar "sortedElems") (EApp (EApp (EVar "HS.symmetricDifference") (EApp (EVar "HS.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2))))) (EVar "e"))) (EApp (EVar "sortedElems") (EApp (EApp (EVar "HS.symmetricDifference") (EVar "e")) (EVar "e"))))))))
(DTest false "symmetricDifference keeps the elements in exactly one set" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 4)))) (EApp (EVar "sortedElems") (EApp (EApp (EVar "HS.symmetricDifference") (EApp (EVar "HS.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (EApp (EVar "HS.fromList") (EListLit (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4))))))))
(DTest false "symmetricDifference is a new set sharing nothing with either argument" (EBlock (DoLet false false (PVar "a") (EApp (EVar "HS.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2))))) (DoLet false false (PVar "b") (EApp (EVar "HS.fromList") (EListLit (ELit (LInt 2)) (ELit (LInt 3))))) (DoLet false false (PVar "d") (EApp (EApp (EVar "HS.symmetricDifference") (EVar "a")) (EVar "b"))) (DoExpr (EApp (EApp (EVar "HS.insertInPlace") (ELit (LInt 100))) (EVar "d"))) (DoExpr (EApp (EApp (EVar "HS.deleteInPlace") (ELit (LInt 1))) (EVar "d"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ELit (LInt 1)) (ELit (LInt 2))) (EListLit (ELit (LInt 2)) (ELit (LInt 3))))) (ETuple (EApp (EVar "sortedElems") (EVar "a")) (EApp (EVar "sortedElems") (EVar "b")))))))
(DProp false "symmetricDifference agrees with set.symmetricDifference" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "sortedElems") (EApp (EApp (EVar "HS.symmetricDifference") (EApp (EVar "HS.fromList") (EVar "xs"))) (EApp (EVar "HS.fromList") (EVar "ys")))) (EApp (EMethodRef "toList") (EApp (EApp (EVar "S.symmetricDifference") (EApp (EVar "S.fromList") (EVar "xs"))) (EApp (EVar "S.fromList") (EVar "ys"))))))
