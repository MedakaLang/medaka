# META
source_lines=225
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
import test.{
  Expectation, expectAll, expectAtMost, expectEach, expectEqual, expectFalse,
  expectTrue, fail
}

-- The most the allocation of a hit may grow by when the container grows from 10 to
-- 10,000 elements: allocator page noise, not a per-element cost.
allocSlackBytes : Float
allocSlackBytes = 131072.0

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

test "any on a HashSet that hits at position 1 allocates the same at 10 and 10,000 elements" =
  let cost =
    first m =>
      let before = allocBytes ()
      let hit = any (== first) m
      (hit, allocBytes () - before)
  let small = HS.fromList [0..=10]
  let large = HS.fromList [0..=10000]
  match (toList small, toList large)
    (smallFirst :: _, largeFirst :: _) =>
      let (smallHit, smallCost) = cost smallFirst small
      let (largeHit, largeCost) = cost largeFirst large
      expectEach [
        ("small hit", expectTrue smallHit),
        ("large hit", expectTrue largeHit),
        (
          "at most 128 KiB more than the small set",
          expectAtMost (smallCost + allocSlackBytes) largeCost,
        ),
      ]
    _ => fail "a set built from [0..=n] has no first element"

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
# DESUGAR
(DUse false (UseAlias ("hash_set") "HS"))
(DUse false (UseGroup ("list") ((mem "sort" false))))
(DUse false (UseAlias ("set") "S"))
(DUse false (UseGroup ("test") ((mem "Expectation" false) (mem "expectAll" false) (mem "expectAtMost" false) (mem "expectEach" false) (mem "expectEqual" false) (mem "expectFalse" false) (mem "expectTrue" false) (mem "fail" false))))
(DTypeSig false "allocSlackBytes" (TyCon "Float"))
(DFunDef false "allocSlackBytes" () (ELit (LFloat 131072.0)))
(DProp false "foldUntil on a HashSet calls f on what foldUntil on its toList calls f on" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "limit" (TyCon "Int"))) (EBlock (DoLet false false (PVar "m") (EApp (EVar "HS.fromList") (EVar "xs"))) (DoLet false false (PVar "seenReal") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "seenModel") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "stepWith") (ELam ((PVar "seen") (PVar "acc") (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "seen")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "seen"))))) (DoExpr (EIf (EBinOp ">" (EBinOp "+" (EVar "acc") (EVar "x")) (EVar "limit")) (EApp (EVar "Break") (EBinOp "+" (EBinOp "*" (EVar "acc") (ELit (LInt 1000))) (EVar "x"))) (EApp (EVar "Continue") (EBinOp "+" (EVar "acc") (EVar "x")))))))) (DoLet false false (PVar "real") (EApp (EApp (EApp (EVar "foldUntil") (EApp (EVar "stepWith") (EVar "seenReal"))) (ELit (LInt 0))) (EVar "m"))) (DoLet false false (PVar "model") (EApp (EApp (EApp (EVar "foldUntil") (EApp (EVar "stepWith") (EVar "seenModel"))) (ELit (LInt 0))) (EApp (EVar "toList") (EVar "m")))) (DoExpr (EBinOp "&&" (EBinOp "==" (EVar "real") (EVar "model")) (EBinOp "==" (EUnOp "!" (EVar "seenReal")) (EUnOp "!" (EVar "seenModel")))))))
(DTest false "foldUntil on a HashSet that never breaks visits every element in toList order" (EBlock (DoLet false false (PVar "m") (EApp (EVar "HS.fromList") (ERangeList (ELit (LInt 0)) (ELit (LInt 300)) true))) (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "visit") (ELam ((PVar "n") (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "seen")) (EBinOp "++" (EUnOp "!" (EVar "seen")) (EListLit (EVar "x"))))) (DoExpr (EApp (EVar "Continue") (EBinOp "+" (EVar "n") (ELit (LInt 1)))))))) (DoLet false false (PVar "count") (EApp (EApp (EApp (EVar "foldUntil") (EVar "visit")) (ELit (LInt 0))) (EVar "m"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 301)) (EApp (EVar "toList") (EVar "m")))) (ETuple (EVar "count") (EUnOp "!" (EVar "seen")))))))
(DTest false "foldUntil on a HashSet that breaks at the first element visits exactly one" (EBlock (DoLet false false (PVar "m") (EApp (EVar "HS.fromList") (ERangeList (ELit (LInt 0)) (ELit (LInt 300)) true))) (DoExpr (EMatch (EApp (EVar "toList") (EVar "m")) (arm (PList) () (EApp (EVar "fail") (ELit (LString "the set built from [0..=300] has no first element")))) (arm (PCons (PVar "first") PWild) () (EBlock (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "breakFirst") (ELam (PWild (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "seen")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "seen"))))) (DoExpr (EApp (EVar "Break") (EVar "x")))))) (DoLet false false (PVar "result") (EApp (EApp (EApp (EVar "foldUntil") (EVar "breakFirst")) (ELit (LInt 0))) (EVar "m"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "first") (EListLit (EVar "first")))) (ETuple (EVar "result") (EUnOp "!" (EVar "seen")))))))))))
(DTest false "any on a HashSet that hits at position 1 allocates the same at 10 and 10,000 elements" (EBlock (DoLet false false (PVar "cost") (ELam ((PVar "first") (PVar "m")) (EBlock (DoLet false false (PVar "before") (EApp (EVar "allocBytes") (ELit LUnit))) (DoLet false false (PVar "hit") (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "first")))) (EVar "m"))) (DoExpr (ETuple (EVar "hit") (EBinOp "-" (EApp (EVar "allocBytes") (ELit LUnit)) (EVar "before"))))))) (DoLet false false (PVar "small") (EApp (EVar "HS.fromList") (ERangeList (ELit (LInt 0)) (ELit (LInt 10)) true))) (DoLet false false (PVar "large") (EApp (EVar "HS.fromList") (ERangeList (ELit (LInt 0)) (ELit (LInt 10000)) true))) (DoExpr (EMatch (ETuple (EApp (EVar "toList") (EVar "small")) (EApp (EVar "toList") (EVar "large"))) (arm (PTuple (PCons (PVar "smallFirst") PWild) (PCons (PVar "largeFirst") PWild)) () (EBlock (DoLet false false (PTuple (PVar "smallHit") (PVar "smallCost")) (EApp (EApp (EVar "cost") (EVar "smallFirst")) (EVar "small"))) (DoLet false false (PTuple (PVar "largeHit") (PVar "largeCost")) (EApp (EApp (EVar "cost") (EVar "largeFirst")) (EVar "large"))) (DoExpr (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "small hit")) (EApp (EVar "expectTrue") (EVar "smallHit"))) (ETuple (ELit (LString "large hit")) (EApp (EVar "expectTrue") (EVar "largeHit"))) (ETuple (ELit (LString "at most 128 KiB more than the small set")) (EApp (EApp (EVar "expectAtMost") (EBinOp "+" (EVar "smallCost") (EVar "allocSlackBytes"))) (EVar "largeCost")))))))) (arm PWild () (EApp (EVar "fail") (ELit (LString "a set built from [0..=n] has no first element"))))))))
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
# MARK
(DUse false (UseAlias ("hash_set") "HS"))
(DUse false (UseGroup ("list") ((mem "sort" false))))
(DUse false (UseAlias ("set") "S"))
(DUse false (UseGroup ("test") ((mem "Expectation" false) (mem "expectAll" false) (mem "expectAtMost" false) (mem "expectEach" false) (mem "expectEqual" false) (mem "expectFalse" false) (mem "expectTrue" false) (mem "fail" false))))
(DTypeSig false "allocSlackBytes" (TyCon "Float"))
(DFunDef false "allocSlackBytes" () (ELit (LFloat 131072.0)))
(DProp false "foldUntil on a HashSet calls f on what foldUntil on its toList calls f on" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "limit" (TyCon "Int"))) (EBlock (DoLet false false (PVar "m") (EApp (EVar "HS.fromList") (EVar "xs"))) (DoLet false false (PVar "seenReal") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "seenModel") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "stepWith") (ELam ((PVar "seen") (PVar "acc") (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "seen")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "seen"))))) (DoExpr (EIf (EBinOp ">" (EBinOp "+" (EVar "acc") (EVar "x")) (EVar "limit")) (EApp (EVar "Break") (EBinOp "+" (EBinOp "*" (EVar "acc") (ELit (LInt 1000))) (EVar "x"))) (EApp (EVar "Continue") (EBinOp "+" (EVar "acc") (EVar "x")))))))) (DoLet false false (PVar "real") (EApp (EApp (EApp (EMethodRef "foldUntil") (EApp (EVar "stepWith") (EVar "seenReal"))) (ELit (LInt 0))) (EVar "m"))) (DoLet false false (PVar "model") (EApp (EApp (EApp (EMethodRef "foldUntil") (EApp (EVar "stepWith") (EVar "seenModel"))) (ELit (LInt 0))) (EApp (EMethodRef "toList") (EVar "m")))) (DoExpr (EBinOp "&&" (EBinOp "==" (EVar "real") (EVar "model")) (EBinOp "==" (EUnOp "!" (EVar "seenReal")) (EUnOp "!" (EVar "seenModel")))))))
(DTest false "foldUntil on a HashSet that never breaks visits every element in toList order" (EBlock (DoLet false false (PVar "m") (EApp (EVar "HS.fromList") (ERangeList (ELit (LInt 0)) (ELit (LInt 300)) true))) (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "visit") (ELam ((PVar "n") (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "seen")) (EBinOp "++" (EUnOp "!" (EVar "seen")) (EListLit (EVar "x"))))) (DoExpr (EApp (EVar "Continue") (EBinOp "+" (EVar "n") (ELit (LInt 1)))))))) (DoLet false false (PVar "count") (EApp (EApp (EApp (EMethodRef "foldUntil") (EVar "visit")) (ELit (LInt 0))) (EVar "m"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 301)) (EApp (EMethodRef "toList") (EVar "m")))) (ETuple (EDictApp "count") (EUnOp "!" (EVar "seen")))))))
(DTest false "foldUntil on a HashSet that breaks at the first element visits exactly one" (EBlock (DoLet false false (PVar "m") (EApp (EVar "HS.fromList") (ERangeList (ELit (LInt 0)) (ELit (LInt 300)) true))) (DoExpr (EMatch (EApp (EMethodRef "toList") (EVar "m")) (arm (PList) () (EApp (EVar "fail") (ELit (LString "the set built from [0..=300] has no first element")))) (arm (PCons (PVar "first") PWild) () (EBlock (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "breakFirst") (ELam (PWild (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "seen")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "seen"))))) (DoExpr (EApp (EVar "Break") (EVar "x")))))) (DoLet false false (PVar "result") (EApp (EApp (EApp (EMethodRef "foldUntil") (EVar "breakFirst")) (ELit (LInt 0))) (EVar "m"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "first") (EListLit (EVar "first")))) (ETuple (EVar "result") (EUnOp "!" (EVar "seen")))))))))))
(DTest false "any on a HashSet that hits at position 1 allocates the same at 10 and 10,000 elements" (EBlock (DoLet false false (PVar "cost") (ELam ((PVar "first") (PVar "m")) (EBlock (DoLet false false (PVar "before") (EApp (EVar "allocBytes") (ELit LUnit))) (DoLet false false (PVar "hit") (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "first")))) (EVar "m"))) (DoExpr (ETuple (EVar "hit") (EBinOp "-" (EApp (EVar "allocBytes") (ELit LUnit)) (EVar "before"))))))) (DoLet false false (PVar "small") (EApp (EVar "HS.fromList") (ERangeList (ELit (LInt 0)) (ELit (LInt 10)) true))) (DoLet false false (PVar "large") (EApp (EVar "HS.fromList") (ERangeList (ELit (LInt 0)) (ELit (LInt 10000)) true))) (DoExpr (EMatch (ETuple (EApp (EMethodRef "toList") (EVar "small")) (EApp (EMethodRef "toList") (EVar "large"))) (arm (PTuple (PCons (PVar "smallFirst") PWild) (PCons (PVar "largeFirst") PWild)) () (EBlock (DoLet false false (PTuple (PVar "smallHit") (PVar "smallCost")) (EApp (EApp (EVar "cost") (EVar "smallFirst")) (EVar "small"))) (DoLet false false (PTuple (PVar "largeHit") (PVar "largeCost")) (EApp (EApp (EVar "cost") (EVar "largeFirst")) (EVar "large"))) (DoExpr (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "small hit")) (EApp (EVar "expectTrue") (EVar "smallHit"))) (ETuple (ELit (LString "large hit")) (EApp (EVar "expectTrue") (EVar "largeHit"))) (ETuple (ELit (LString "at most 128 KiB more than the small set")) (EApp (EApp (EVar "expectAtMost") (EBinOp "+" (EVar "smallCost") (EVar "allocSlackBytes"))) (EVar "largeCost")))))))) (arm PWild () (EApp (EVar "fail") (ELit (LString "a set built from [0..=n] has no first element"))))))))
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
