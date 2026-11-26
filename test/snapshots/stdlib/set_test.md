# META
source_lines=65
stages=DESUGAR,MARK
# SOURCE
-- Tests for the `Hashable (Set a)` impl and the `Foldable` `foldUntil` in `stdlib/set.mdk`.

import set as S
import hash_map as HM
import test.{expectAtMost, expectEach, expectEqual, expectNotEqual, expectTrue}

-- The most the allocation of a hit may grow by when the container grows from 10 to
-- 10,000 elements: allocator page noise, not a per-element cost.
allocSlackBytes : Float
allocSlackBytes = 131072.0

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

test "any on a Set that hits at position 1 allocates the same at 10 and 10,000 elements" =
  let cost =
    n =>
      let s = S.fromList [0..=n]
      let before = allocBytes ()
      let hit = any (== 0) s
      (hit, allocBytes () - before)
  let (smallHit, small) = cost 10
  let (largeHit, large) = cost 10000
  expectEach [
    ("small hit", expectTrue smallHit),
    ("large hit", expectTrue largeHit),
    (
      "at most 128 KiB more than the small set",
      expectAtMost (small + allocSlackBytes) large,
    ),
  ]

test "foldUntil on an empty Set is the seed" =
  expectEqual 7 (foldUntil (_ x => Break x) 7 (S.fromList ([] : List Int)))
# DESUGAR
(DUse false (UseAlias ("set") "S"))
(DUse false (UseAlias ("hash_map") "HM"))
(DUse false (UseGroup ("test") ((mem "expectAtMost" false) (mem "expectEach" false) (mem "expectEqual" false) (mem "expectNotEqual" false) (mem "expectTrue" false))))
(DTypeSig false "allocSlackBytes" (TyCon "Float"))
(DFunDef false "allocSlackBytes" () (ELit (LFloat 131072.0)))
(DTest false "Hashable Set: equal sets built in different orders hash equal" (EApp (EApp (EVar "expectEqual") (EApp (EVar "hash") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))))) (EApp (EVar "hash") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 3)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 2)))))))
(DTest false "Hashable Set: different elements hash differently" (EApp (EApp (EVar "expectNotEqual") (EApp (EVar "hash") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))))) (EApp (EVar "hash") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 3)))))))
(DTest false "Hashable Set: a Set is a usable HashMap key" (EBlock (DoLet false false (PVar "t") (EApp (EVar "HM.fromList") (EListLit (ETuple (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (ELit (LString "x")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "x")))) (EApp (EApp (EVar "HM.get") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 2)) (ELit (LInt 1))))) (EVar "t"))))))
(DProp false "foldUntil on a Set calls f on what foldUntil on its toList calls f on" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "limit" (TyCon "Int"))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "S.fromList") (EVar "xs"))) (DoLet false false (PVar "seenReal") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "seenModel") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "stepWith") (ELam ((PVar "seen") (PVar "acc") (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "seen")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "seen"))))) (DoExpr (EIf (EBinOp ">" (EBinOp "+" (EVar "acc") (EVar "x")) (EVar "limit")) (EApp (EVar "Break") (EBinOp "+" (EBinOp "*" (EVar "acc") (ELit (LInt 1000))) (EVar "x"))) (EApp (EVar "Continue") (EBinOp "+" (EVar "acc") (EVar "x")))))))) (DoLet false false (PVar "real") (EApp (EApp (EApp (EVar "foldUntil") (EApp (EVar "stepWith") (EVar "seenReal"))) (ELit (LInt 0))) (EVar "s"))) (DoLet false false (PVar "model") (EApp (EApp (EApp (EVar "foldUntil") (EApp (EVar "stepWith") (EVar "seenModel"))) (ELit (LInt 0))) (EApp (EVar "toList") (EVar "s")))) (DoExpr (EBinOp "&&" (EBinOp "==" (EVar "real") (EVar "model")) (EBinOp "==" (EUnOp "!" (EVar "seenReal")) (EUnOp "!" (EVar "seenModel")))))))
(DTest false "foldUntil on a Set that breaks at the first element visits exactly one" (EBlock (DoLet false false (PVar "s") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 3)) (ELit (LInt 1)) (ELit (LInt 2))))) (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "breakFirst") (ELam (PWild (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "seen")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "seen"))))) (DoExpr (EApp (EVar "Break") (EVar "x")))))) (DoLet false false (PVar "result") (EApp (EApp (EApp (EVar "foldUntil") (EVar "breakFirst")) (ELit (LInt 0))) (EVar "s"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 1)) (EListLit (ELit (LInt 1))))) (ETuple (EVar "result") (EUnOp "!" (EVar "seen")))))))
(DTest false "any on a Set that hits at position 1 allocates the same at 10 and 10,000 elements" (EBlock (DoLet false false (PVar "cost") (ELam ((PVar "n")) (EBlock (DoLet false false (PVar "s") (EApp (EVar "S.fromList") (ERangeList (ELit (LInt 0)) (EVar "n") true))) (DoLet false false (PVar "before") (EApp (EVar "allocBytes") (ELit LUnit))) (DoLet false false (PVar "hit") (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LInt 0))))) (EVar "s"))) (DoExpr (ETuple (EVar "hit") (EBinOp "-" (EApp (EVar "allocBytes") (ELit LUnit)) (EVar "before"))))))) (DoLet false false (PTuple (PVar "smallHit") (PVar "small")) (EApp (EVar "cost") (ELit (LInt 10)))) (DoLet false false (PTuple (PVar "largeHit") (PVar "large")) (EApp (EVar "cost") (ELit (LInt 10000)))) (DoExpr (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "small hit")) (EApp (EVar "expectTrue") (EVar "smallHit"))) (ETuple (ELit (LString "large hit")) (EApp (EVar "expectTrue") (EVar "largeHit"))) (ETuple (ELit (LString "at most 128 KiB more than the small set")) (EApp (EApp (EVar "expectAtMost") (EBinOp "+" (EVar "small") (EVar "allocSlackBytes"))) (EVar "large"))))))))
(DTest false "foldUntil on an empty Set is the seed" (EApp (EApp (EVar "expectEqual") (ELit (LInt 7))) (EApp (EApp (EApp (EVar "foldUntil") (ELam (PWild (PVar "x")) (EApp (EVar "Break") (EVar "x")))) (ELit (LInt 7))) (EApp (EVar "S.fromList") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))))))
# MARK
(DUse false (UseAlias ("set") "S"))
(DUse false (UseAlias ("hash_map") "HM"))
(DUse false (UseGroup ("test") ((mem "expectAtMost" false) (mem "expectEach" false) (mem "expectEqual" false) (mem "expectNotEqual" false) (mem "expectTrue" false))))
(DTypeSig false "allocSlackBytes" (TyCon "Float"))
(DFunDef false "allocSlackBytes" () (ELit (LFloat 131072.0)))
(DTest false "Hashable Set: equal sets built in different orders hash equal" (EApp (EApp (EVar "expectEqual") (EApp (EMethodRef "hash") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))))) (EApp (EMethodRef "hash") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 3)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 2)))))))
(DTest false "Hashable Set: different elements hash differently" (EApp (EApp (EVar "expectNotEqual") (EApp (EMethodRef "hash") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))))) (EApp (EMethodRef "hash") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 3)))))))
(DTest false "Hashable Set: a Set is a usable HashMap key" (EBlock (DoLet false false (PVar "t") (EApp (EVar "HM.fromList") (EListLit (ETuple (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (ELit (LString "x")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "x")))) (EApp (EApp (EVar "HM.get") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 2)) (ELit (LInt 1))))) (EVar "t"))))))
(DProp false "foldUntil on a Set calls f on what foldUntil on its toList calls f on" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "limit" (TyCon "Int"))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "S.fromList") (EVar "xs"))) (DoLet false false (PVar "seenReal") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "seenModel") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "stepWith") (ELam ((PVar "seen") (PVar "acc") (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "seen")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "seen"))))) (DoExpr (EIf (EBinOp ">" (EBinOp "+" (EVar "acc") (EVar "x")) (EVar "limit")) (EApp (EVar "Break") (EBinOp "+" (EBinOp "*" (EVar "acc") (ELit (LInt 1000))) (EVar "x"))) (EApp (EVar "Continue") (EBinOp "+" (EVar "acc") (EVar "x")))))))) (DoLet false false (PVar "real") (EApp (EApp (EApp (EMethodRef "foldUntil") (EApp (EVar "stepWith") (EVar "seenReal"))) (ELit (LInt 0))) (EVar "s"))) (DoLet false false (PVar "model") (EApp (EApp (EApp (EMethodRef "foldUntil") (EApp (EVar "stepWith") (EVar "seenModel"))) (ELit (LInt 0))) (EApp (EMethodRef "toList") (EVar "s")))) (DoExpr (EBinOp "&&" (EBinOp "==" (EVar "real") (EVar "model")) (EBinOp "==" (EUnOp "!" (EVar "seenReal")) (EUnOp "!" (EVar "seenModel")))))))
(DTest false "foldUntil on a Set that breaks at the first element visits exactly one" (EBlock (DoLet false false (PVar "s") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 3)) (ELit (LInt 1)) (ELit (LInt 2))))) (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "breakFirst") (ELam (PWild (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "seen")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "seen"))))) (DoExpr (EApp (EVar "Break") (EVar "x")))))) (DoLet false false (PVar "result") (EApp (EApp (EApp (EMethodRef "foldUntil") (EVar "breakFirst")) (ELit (LInt 0))) (EVar "s"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 1)) (EListLit (ELit (LInt 1))))) (ETuple (EVar "result") (EUnOp "!" (EVar "seen")))))))
(DTest false "any on a Set that hits at position 1 allocates the same at 10 and 10,000 elements" (EBlock (DoLet false false (PVar "cost") (ELam ((PVar "n")) (EBlock (DoLet false false (PVar "s") (EApp (EVar "S.fromList") (ERangeList (ELit (LInt 0)) (EVar "n") true))) (DoLet false false (PVar "before") (EApp (EVar "allocBytes") (ELit LUnit))) (DoLet false false (PVar "hit") (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LInt 0))))) (EVar "s"))) (DoExpr (ETuple (EVar "hit") (EBinOp "-" (EApp (EVar "allocBytes") (ELit LUnit)) (EVar "before"))))))) (DoLet false false (PTuple (PVar "smallHit") (PVar "small")) (EApp (EVar "cost") (ELit (LInt 10)))) (DoLet false false (PTuple (PVar "largeHit") (PVar "large")) (EApp (EVar "cost") (ELit (LInt 10000)))) (DoExpr (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "small hit")) (EApp (EVar "expectTrue") (EVar "smallHit"))) (ETuple (ELit (LString "large hit")) (EApp (EVar "expectTrue") (EVar "largeHit"))) (ETuple (ELit (LString "at most 128 KiB more than the small set")) (EApp (EApp (EVar "expectAtMost") (EBinOp "+" (EVar "small") (EVar "allocSlackBytes"))) (EVar "large"))))))))
(DTest false "foldUntil on an empty Set is the seed" (EApp (EApp (EVar "expectEqual") (ELit (LInt 7))) (EApp (EApp (EApp (EMethodRef "foldUntil") (ELam (PWild (PVar "x")) (EApp (EVar "Break") (EVar "x")))) (ELit (LInt 7))) (EApp (EVar "S.fromList") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))))))
