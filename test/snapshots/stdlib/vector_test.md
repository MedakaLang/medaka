# META
source_lines=118
stages=DESUGAR,MARK
# SOURCE
-- Tests for `insertAtInPlace`, `removeAtInPlace` and the `Foldable` `foldUntil`
-- in `stdlib/vector.mdk`.
--
-- The reference answers are written on lists, apart from the vector, so the
-- shifts are checked element for element rather than only by round trip.

import test.{expectAtMost, expectEach, expectEqual, expectTrue}
import vector.{fromList, insertAtInPlace, push, removeAtInPlace}

-- The most the allocation of a hit may grow by when the container grows from 10 to
-- 10,000 elements: allocator page noise, not a per-element cost.
allocSlackBytes : Float
allocSlackBytes = 131072.0

-- # The reference reading

insertSpec : Int -> a -> List a -> List a
insertSpec _ x [] = [x]
insertSpec i x (y :: ys) =
  if i <= 0 then x :: y :: ys else y :: insertSpec (i - 1) x ys

removeSpec : Int -> List a -> List a
removeSpec _ [] = []
removeSpec i (y :: ys) =
  if i < 0 then y :: ys else if i == 0 then ys else y :: removeSpec (i - 1) ys

-- # Fixed cases

test "insertAtInPlace before the start clamps to the front" =
  let v = fromList [1, 2, 3]
  insertAtInPlace (0 - 4) 9 v
  expectEqual [9, 1, 2, 3] (toList v)

test "insertAtInPlace past the end appends" =
  let v = fromList [1, 2, 3]
  insertAtInPlace 10 9 v
  expectEqual [1, 2, 3, 9] (toList v)

test "insertAtInPlace into an empty vector" =
  let v = fromList []
  insertAtInPlace 0 9 v
  expectEqual [9] (toList v)

test "insertAtInPlace keeps working once the backing array must grow" =
  let v = fromList [1, 2]
  insertAtInPlace 1 0 v
  push 7 v
  push 8 v
  push 9 v
  insertAtInPlace 0 5 v
  expectEqual [5, 1, 0, 2, 7, 8, 9] (toList v)

test "removeAtInPlace past the end is a no-op" =
  let v = fromList [1, 2, 3]
  removeAtInPlace 3 v
  expectEqual [1, 2, 3] (toList v)

test "removeAtInPlace of the last element" =
  let v = fromList [1, 2, 3]
  removeAtInPlace 2 v
  expectEqual [1, 2] (toList v)

-- # Properties

prop "insertAtInPlace and removeAtInPlace shift elements exactly as their list specs" (xs : List Int) (n : Int) (x : Int) =
  let ma = fromList xs
  insertAtInPlace n x ma
  let inserted = toList ma == insertSpec n x xs
  removeAtInPlace n ma
  let removed = toList ma == removeSpec n (insertSpec n x xs)
  let mb = fromList xs
  removeAtInPlace n mb
  inserted && removed && toList mb == removeSpec n xs

-- # foldUntil

prop "foldUntil on a Vector calls f on what foldUntil on its toList calls f on" (xs : List Int) (limit : Int) =
  let v = fromList xs
  let seenReal : Ref (List Int) = Ref []
  let seenModel : Ref (List Int) = Ref []
  let stepWith =
    seen acc x =>
      seen := x :: !seen
      if acc + x > limit then Break (acc * 1000 + x) else Continue (acc + x)
  let real = foldUntil (stepWith seenReal) 0 v
  let model = foldUntil (stepWith seenModel) 0 (toList v)
  real == model && !seenReal == !seenModel

test "foldUntil on a Vector that breaks at the first element visits exactly one" =
  let v = fromList [3, 1, 2]
  let seen : Ref (List Int) = Ref []
  let breakFirst =
    _ x =>
      seen := x :: !seen
      Break x
  let result = foldUntil breakFirst 0 v
  expectEqual (3, [3]) (result, !seen)

test "any on a Vector that hits at position 1 allocates the same at 10 and 10,000 elements" =
  let cost =
    n =>
      let v = fromList [0..=n]
      let before = allocBytes ()
      let hit = any (== 0) v
      (hit, allocBytes () - before)
  let (smallHit, small) = cost 10
  let (largeHit, large) = cost 10000
  expectEach [
    ("small hit", expectTrue smallHit),
    ("large hit", expectTrue largeHit),
    (
      "at most 128 KiB more than the small vector",
      expectAtMost (small + allocSlackBytes) large,
    ),
  ]

test "foldUntil on an empty Vector is the seed" =
  expectEqual 7 (foldUntil (_ x => Break x) 7 (fromList ([] : List Int)))
# DESUGAR
(DUse false (UseGroup ("test") ((mem "expectAtMost" false) (mem "expectEach" false) (mem "expectEqual" false) (mem "expectTrue" false))))
(DUse false (UseGroup ("vector") ((mem "fromList" false) (mem "insertAtInPlace" false) (mem "push" false) (mem "removeAtInPlace" false))))
(DTypeSig false "allocSlackBytes" (TyCon "Float"))
(DFunDef false "allocSlackBytes" () (ELit (LFloat 131072.0)))
(DTypeSig false "insertSpec" (TyFun (TyCon "Int") (TyFun (TyVar "a") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "insertSpec" (PWild (PVar "x") (PList)) (EListLit (EVar "x")))
(DFunDef false "insertSpec" ((PVar "i") (PVar "x") (PCons (PVar "y") (PVar "ys"))) (EIf (EBinOp "<=" (EVar "i") (ELit (LInt 0))) (EBinOp "::" (EVar "x") (EBinOp "::" (EVar "y") (EVar "ys"))) (EBinOp "::" (EVar "y") (EApp (EApp (EApp (EVar "insertSpec") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "x")) (EVar "ys")))))
(DTypeSig false "removeSpec" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "removeSpec" (PWild (PList)) (EListLit))
(DFunDef false "removeSpec" ((PVar "i") (PCons (PVar "y") (PVar "ys"))) (EIf (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EBinOp "::" (EVar "y") (EVar "ys")) (EIf (EBinOp "==" (EVar "i") (ELit (LInt 0))) (EVar "ys") (EBinOp "::" (EVar "y") (EApp (EApp (EVar "removeSpec") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "ys"))))))
(DTest false "insertAtInPlace before the start clamps to the front" (EBlock (DoLet false false (PVar "v") (EApp (EVar "fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (DoExpr (EApp (EApp (EApp (EVar "insertAtInPlace") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 4)))) (ELit (LInt 9))) (EVar "v"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 9)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EVar "toList") (EVar "v"))))))
(DTest false "insertAtInPlace past the end appends" (EBlock (DoLet false false (PVar "v") (EApp (EVar "fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (DoExpr (EApp (EApp (EApp (EVar "insertAtInPlace") (ELit (LInt 10))) (ELit (LInt 9))) (EVar "v"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 9)))) (EApp (EVar "toList") (EVar "v"))))))
(DTest false "insertAtInPlace into an empty vector" (EBlock (DoLet false false (PVar "v") (EApp (EVar "fromList") (EListLit))) (DoExpr (EApp (EApp (EApp (EVar "insertAtInPlace") (ELit (LInt 0))) (ELit (LInt 9))) (EVar "v"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 9)))) (EApp (EVar "toList") (EVar "v"))))))
(DTest false "insertAtInPlace keeps working once the backing array must grow" (EBlock (DoLet false false (PVar "v") (EApp (EVar "fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2))))) (DoExpr (EApp (EApp (EApp (EVar "insertAtInPlace") (ELit (LInt 1))) (ELit (LInt 0))) (EVar "v"))) (DoExpr (EApp (EApp (EVar "push") (ELit (LInt 7))) (EVar "v"))) (DoExpr (EApp (EApp (EVar "push") (ELit (LInt 8))) (EVar "v"))) (DoExpr (EApp (EApp (EVar "push") (ELit (LInt 9))) (EVar "v"))) (DoExpr (EApp (EApp (EApp (EVar "insertAtInPlace") (ELit (LInt 0))) (ELit (LInt 5))) (EVar "v"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 5)) (ELit (LInt 1)) (ELit (LInt 0)) (ELit (LInt 2)) (ELit (LInt 7)) (ELit (LInt 8)) (ELit (LInt 9)))) (EApp (EVar "toList") (EVar "v"))))))
(DTest false "removeAtInPlace past the end is a no-op" (EBlock (DoLet false false (PVar "v") (EApp (EVar "fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (DoExpr (EApp (EApp (EVar "removeAtInPlace") (ELit (LInt 3))) (EVar "v"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EVar "toList") (EVar "v"))))))
(DTest false "removeAtInPlace of the last element" (EBlock (DoLet false false (PVar "v") (EApp (EVar "fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (DoExpr (EApp (EApp (EVar "removeAtInPlace") (ELit (LInt 2))) (EVar "v"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (EApp (EVar "toList") (EVar "v"))))))
(DProp false "insertAtInPlace and removeAtInPlace shift elements exactly as their list specs" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "n" (TyCon "Int")) (pp "x" (TyCon "Int"))) (EBlock (DoLet false false (PVar "ma") (EApp (EVar "fromList") (EVar "xs"))) (DoExpr (EApp (EApp (EApp (EVar "insertAtInPlace") (EVar "n")) (EVar "x")) (EVar "ma"))) (DoLet false false (PVar "inserted") (EBinOp "==" (EApp (EVar "toList") (EVar "ma")) (EApp (EApp (EApp (EVar "insertSpec") (EVar "n")) (EVar "x")) (EVar "xs")))) (DoExpr (EApp (EApp (EVar "removeAtInPlace") (EVar "n")) (EVar "ma"))) (DoLet false false (PVar "removed") (EBinOp "==" (EApp (EVar "toList") (EVar "ma")) (EApp (EApp (EVar "removeSpec") (EVar "n")) (EApp (EApp (EApp (EVar "insertSpec") (EVar "n")) (EVar "x")) (EVar "xs"))))) (DoLet false false (PVar "mb") (EApp (EVar "fromList") (EVar "xs"))) (DoExpr (EApp (EApp (EVar "removeAtInPlace") (EVar "n")) (EVar "mb"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EVar "inserted") (EVar "removed")) (EBinOp "==" (EApp (EVar "toList") (EVar "mb")) (EApp (EApp (EVar "removeSpec") (EVar "n")) (EVar "xs")))))))
(DProp false "foldUntil on a Vector calls f on what foldUntil on its toList calls f on" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "limit" (TyCon "Int"))) (EBlock (DoLet false false (PVar "v") (EApp (EVar "fromList") (EVar "xs"))) (DoLet false false (PVar "seenReal") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "seenModel") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "stepWith") (ELam ((PVar "seen") (PVar "acc") (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "seen")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "seen"))))) (DoExpr (EIf (EBinOp ">" (EBinOp "+" (EVar "acc") (EVar "x")) (EVar "limit")) (EApp (EVar "Break") (EBinOp "+" (EBinOp "*" (EVar "acc") (ELit (LInt 1000))) (EVar "x"))) (EApp (EVar "Continue") (EBinOp "+" (EVar "acc") (EVar "x")))))))) (DoLet false false (PVar "real") (EApp (EApp (EApp (EVar "foldUntil") (EApp (EVar "stepWith") (EVar "seenReal"))) (ELit (LInt 0))) (EVar "v"))) (DoLet false false (PVar "model") (EApp (EApp (EApp (EVar "foldUntil") (EApp (EVar "stepWith") (EVar "seenModel"))) (ELit (LInt 0))) (EApp (EVar "toList") (EVar "v")))) (DoExpr (EBinOp "&&" (EBinOp "==" (EVar "real") (EVar "model")) (EBinOp "==" (EUnOp "!" (EVar "seenReal")) (EUnOp "!" (EVar "seenModel")))))))
(DTest false "foldUntil on a Vector that breaks at the first element visits exactly one" (EBlock (DoLet false false (PVar "v") (EApp (EVar "fromList") (EListLit (ELit (LInt 3)) (ELit (LInt 1)) (ELit (LInt 2))))) (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "breakFirst") (ELam (PWild (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "seen")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "seen"))))) (DoExpr (EApp (EVar "Break") (EVar "x")))))) (DoLet false false (PVar "result") (EApp (EApp (EApp (EVar "foldUntil") (EVar "breakFirst")) (ELit (LInt 0))) (EVar "v"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 3)) (EListLit (ELit (LInt 3))))) (ETuple (EVar "result") (EUnOp "!" (EVar "seen")))))))
(DTest false "any on a Vector that hits at position 1 allocates the same at 10 and 10,000 elements" (EBlock (DoLet false false (PVar "cost") (ELam ((PVar "n")) (EBlock (DoLet false false (PVar "v") (EApp (EVar "fromList") (ERangeList (ELit (LInt 0)) (EVar "n") true))) (DoLet false false (PVar "before") (EApp (EVar "allocBytes") (ELit LUnit))) (DoLet false false (PVar "hit") (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LInt 0))))) (EVar "v"))) (DoExpr (ETuple (EVar "hit") (EBinOp "-" (EApp (EVar "allocBytes") (ELit LUnit)) (EVar "before"))))))) (DoLet false false (PTuple (PVar "smallHit") (PVar "small")) (EApp (EVar "cost") (ELit (LInt 10)))) (DoLet false false (PTuple (PVar "largeHit") (PVar "large")) (EApp (EVar "cost") (ELit (LInt 10000)))) (DoExpr (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "small hit")) (EApp (EVar "expectTrue") (EVar "smallHit"))) (ETuple (ELit (LString "large hit")) (EApp (EVar "expectTrue") (EVar "largeHit"))) (ETuple (ELit (LString "at most 128 KiB more than the small vector")) (EApp (EApp (EVar "expectAtMost") (EBinOp "+" (EVar "small") (EVar "allocSlackBytes"))) (EVar "large"))))))))
(DTest false "foldUntil on an empty Vector is the seed" (EApp (EApp (EVar "expectEqual") (ELit (LInt 7))) (EApp (EApp (EApp (EVar "foldUntil") (ELam (PWild (PVar "x")) (EApp (EVar "Break") (EVar "x")))) (ELit (LInt 7))) (EApp (EVar "fromList") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))))))
# MARK
(DUse false (UseGroup ("test") ((mem "expectAtMost" false) (mem "expectEach" false) (mem "expectEqual" false) (mem "expectTrue" false))))
(DUse false (UseGroup ("vector") ((mem "fromList" false) (mem "insertAtInPlace" false) (mem "push" false) (mem "removeAtInPlace" false))))
(DTypeSig false "allocSlackBytes" (TyCon "Float"))
(DFunDef false "allocSlackBytes" () (ELit (LFloat 131072.0)))
(DTypeSig false "insertSpec" (TyFun (TyCon "Int") (TyFun (TyVar "a") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "insertSpec" (PWild (PVar "x") (PList)) (EListLit (EVar "x")))
(DFunDef false "insertSpec" ((PVar "i") (PVar "x") (PCons (PVar "y") (PVar "ys"))) (EIf (EBinOp "<=" (EVar "i") (ELit (LInt 0))) (EBinOp "::" (EVar "x") (EBinOp "::" (EVar "y") (EVar "ys"))) (EBinOp "::" (EVar "y") (EApp (EApp (EApp (EVar "insertSpec") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "x")) (EVar "ys")))))
(DTypeSig false "removeSpec" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "removeSpec" (PWild (PList)) (EListLit))
(DFunDef false "removeSpec" ((PVar "i") (PCons (PVar "y") (PVar "ys"))) (EIf (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EBinOp "::" (EVar "y") (EVar "ys")) (EIf (EBinOp "==" (EVar "i") (ELit (LInt 0))) (EVar "ys") (EBinOp "::" (EVar "y") (EApp (EApp (EVar "removeSpec") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "ys"))))))
(DTest false "insertAtInPlace before the start clamps to the front" (EBlock (DoLet false false (PVar "v") (EApp (EVar "fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (DoExpr (EApp (EApp (EApp (EVar "insertAtInPlace") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 4)))) (ELit (LInt 9))) (EVar "v"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 9)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EMethodRef "toList") (EVar "v"))))))
(DTest false "insertAtInPlace past the end appends" (EBlock (DoLet false false (PVar "v") (EApp (EVar "fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (DoExpr (EApp (EApp (EApp (EVar "insertAtInPlace") (ELit (LInt 10))) (ELit (LInt 9))) (EVar "v"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 9)))) (EApp (EMethodRef "toList") (EVar "v"))))))
(DTest false "insertAtInPlace into an empty vector" (EBlock (DoLet false false (PVar "v") (EApp (EVar "fromList") (EListLit))) (DoExpr (EApp (EApp (EApp (EVar "insertAtInPlace") (ELit (LInt 0))) (ELit (LInt 9))) (EVar "v"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 9)))) (EApp (EMethodRef "toList") (EVar "v"))))))
(DTest false "insertAtInPlace keeps working once the backing array must grow" (EBlock (DoLet false false (PVar "v") (EApp (EVar "fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2))))) (DoExpr (EApp (EApp (EApp (EVar "insertAtInPlace") (ELit (LInt 1))) (ELit (LInt 0))) (EVar "v"))) (DoExpr (EApp (EApp (EVar "push") (ELit (LInt 7))) (EVar "v"))) (DoExpr (EApp (EApp (EVar "push") (ELit (LInt 8))) (EVar "v"))) (DoExpr (EApp (EApp (EVar "push") (ELit (LInt 9))) (EVar "v"))) (DoExpr (EApp (EApp (EApp (EVar "insertAtInPlace") (ELit (LInt 0))) (ELit (LInt 5))) (EVar "v"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 5)) (ELit (LInt 1)) (ELit (LInt 0)) (ELit (LInt 2)) (ELit (LInt 7)) (ELit (LInt 8)) (ELit (LInt 9)))) (EApp (EMethodRef "toList") (EVar "v"))))))
(DTest false "removeAtInPlace past the end is a no-op" (EBlock (DoLet false false (PVar "v") (EApp (EVar "fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (DoExpr (EApp (EApp (EVar "removeAtInPlace") (ELit (LInt 3))) (EVar "v"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EMethodRef "toList") (EVar "v"))))))
(DTest false "removeAtInPlace of the last element" (EBlock (DoLet false false (PVar "v") (EApp (EVar "fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (DoExpr (EApp (EApp (EVar "removeAtInPlace") (ELit (LInt 2))) (EVar "v"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (EApp (EMethodRef "toList") (EVar "v"))))))
(DProp false "insertAtInPlace and removeAtInPlace shift elements exactly as their list specs" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "n" (TyCon "Int")) (pp "x" (TyCon "Int"))) (EBlock (DoLet false false (PVar "ma") (EApp (EVar "fromList") (EVar "xs"))) (DoExpr (EApp (EApp (EApp (EVar "insertAtInPlace") (EVar "n")) (EVar "x")) (EVar "ma"))) (DoLet false false (PVar "inserted") (EBinOp "==" (EApp (EMethodRef "toList") (EVar "ma")) (EApp (EApp (EApp (EVar "insertSpec") (EVar "n")) (EVar "x")) (EVar "xs")))) (DoExpr (EApp (EApp (EVar "removeAtInPlace") (EVar "n")) (EVar "ma"))) (DoLet false false (PVar "removed") (EBinOp "==" (EApp (EMethodRef "toList") (EVar "ma")) (EApp (EApp (EVar "removeSpec") (EVar "n")) (EApp (EApp (EApp (EVar "insertSpec") (EVar "n")) (EVar "x")) (EVar "xs"))))) (DoLet false false (PVar "mb") (EApp (EVar "fromList") (EVar "xs"))) (DoExpr (EApp (EApp (EVar "removeAtInPlace") (EVar "n")) (EVar "mb"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EVar "inserted") (EVar "removed")) (EBinOp "==" (EApp (EMethodRef "toList") (EVar "mb")) (EApp (EApp (EVar "removeSpec") (EVar "n")) (EVar "xs")))))))
(DProp false "foldUntil on a Vector calls f on what foldUntil on its toList calls f on" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "limit" (TyCon "Int"))) (EBlock (DoLet false false (PVar "v") (EApp (EVar "fromList") (EVar "xs"))) (DoLet false false (PVar "seenReal") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "seenModel") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "stepWith") (ELam ((PVar "seen") (PVar "acc") (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "seen")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "seen"))))) (DoExpr (EIf (EBinOp ">" (EBinOp "+" (EVar "acc") (EVar "x")) (EVar "limit")) (EApp (EVar "Break") (EBinOp "+" (EBinOp "*" (EVar "acc") (ELit (LInt 1000))) (EVar "x"))) (EApp (EVar "Continue") (EBinOp "+" (EVar "acc") (EVar "x")))))))) (DoLet false false (PVar "real") (EApp (EApp (EApp (EMethodRef "foldUntil") (EApp (EVar "stepWith") (EVar "seenReal"))) (ELit (LInt 0))) (EVar "v"))) (DoLet false false (PVar "model") (EApp (EApp (EApp (EMethodRef "foldUntil") (EApp (EVar "stepWith") (EVar "seenModel"))) (ELit (LInt 0))) (EApp (EMethodRef "toList") (EVar "v")))) (DoExpr (EBinOp "&&" (EBinOp "==" (EVar "real") (EVar "model")) (EBinOp "==" (EUnOp "!" (EVar "seenReal")) (EUnOp "!" (EVar "seenModel")))))))
(DTest false "foldUntil on a Vector that breaks at the first element visits exactly one" (EBlock (DoLet false false (PVar "v") (EApp (EVar "fromList") (EListLit (ELit (LInt 3)) (ELit (LInt 1)) (ELit (LInt 2))))) (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "breakFirst") (ELam (PWild (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "seen")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "seen"))))) (DoExpr (EApp (EVar "Break") (EVar "x")))))) (DoLet false false (PVar "result") (EApp (EApp (EApp (EMethodRef "foldUntil") (EVar "breakFirst")) (ELit (LInt 0))) (EVar "v"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 3)) (EListLit (ELit (LInt 3))))) (ETuple (EVar "result") (EUnOp "!" (EVar "seen")))))))
(DTest false "any on a Vector that hits at position 1 allocates the same at 10 and 10,000 elements" (EBlock (DoLet false false (PVar "cost") (ELam ((PVar "n")) (EBlock (DoLet false false (PVar "v") (EApp (EVar "fromList") (ERangeList (ELit (LInt 0)) (EVar "n") true))) (DoLet false false (PVar "before") (EApp (EVar "allocBytes") (ELit LUnit))) (DoLet false false (PVar "hit") (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LInt 0))))) (EVar "v"))) (DoExpr (ETuple (EVar "hit") (EBinOp "-" (EApp (EVar "allocBytes") (ELit LUnit)) (EVar "before"))))))) (DoLet false false (PTuple (PVar "smallHit") (PVar "small")) (EApp (EVar "cost") (ELit (LInt 10)))) (DoLet false false (PTuple (PVar "largeHit") (PVar "large")) (EApp (EVar "cost") (ELit (LInt 10000)))) (DoExpr (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "small hit")) (EApp (EVar "expectTrue") (EVar "smallHit"))) (ETuple (ELit (LString "large hit")) (EApp (EVar "expectTrue") (EVar "largeHit"))) (ETuple (ELit (LString "at most 128 KiB more than the small vector")) (EApp (EApp (EVar "expectAtMost") (EBinOp "+" (EVar "small") (EVar "allocSlackBytes"))) (EVar "large"))))))))
(DTest false "foldUntil on an empty Vector is the seed" (EApp (EApp (EVar "expectEqual") (ELit (LInt 7))) (EApp (EApp (EApp (EMethodRef "foldUntil") (ELam (PWild (PVar "x")) (EApp (EVar "Break") (EVar "x")))) (ELit (LInt 7))) (EApp (EVar "fromList") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))))))
