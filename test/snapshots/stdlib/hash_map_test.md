# META
source_lines=80
stages=DESUGAR,MARK
# SOURCE
-- Tests for the `Foldable` `foldUntil` in `stdlib/hash_map.mdk`.
--
-- The order a table visits its values in is unspecified, so each row compares
-- against `toList` of the same table rather than against a fixed list.

import hash_map as HM
import test.{
  expectAtMost, expectEach, expectEqual, expectFalse, expectTrue, fail
}

-- The most the allocation of a hit may grow by when the container grows from 10 to
-- 10,000 elements: allocator page noise, not a per-element cost.
allocSlackBytes : Float
allocSlackBytes = 131072.0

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

test "any on a HashMap that hits at position 1 allocates the same at 10 and 10,000 elements" =
  let cost =
    first m =>
      let before = allocBytes ()
      let hit = any (== first) m
      (hit, allocBytes () - before)
  let small = HM.fromList (map (x => (x, x)) [0..=10])
  let large = HM.fromList (map (x => (x, x)) [0..=10000])
  match (toList small, toList large)
    (smallFirst :: _, largeFirst :: _) =>
      let (smallHit, smallCost) = cost smallFirst small
      let (largeHit, largeCost) = cost largeFirst large
      expectEach [
        ("small hit", expectTrue smallHit),
        ("large hit", expectTrue largeHit),
        (
          "at most 128 KiB more than the small table",
          expectAtMost (smallCost + allocSlackBytes) largeCost,
        ),
      ]
    _ => fail "a table built from [0..=n] has no first value"

test "any on a HashMap of 10,000 elements that misses returns False" =
  let m = HM.fromList (map (x => (x, x)) [1..10000])
  expectFalse (any (== -1) m)

test "foldUntil on an empty HashMap is the seed" =
  expectEqual
    7
    (foldUntil (_ x => Break x) 7 (HM.fromList ([] : List (Int, Int))))
# DESUGAR
(DUse false (UseAlias ("hash_map") "HM"))
(DUse false (UseGroup ("test") ((mem "expectAtMost" false) (mem "expectEach" false) (mem "expectEqual" false) (mem "expectFalse" false) (mem "expectTrue" false) (mem "fail" false))))
(DTypeSig false "allocSlackBytes" (TyCon "Float"))
(DFunDef false "allocSlackBytes" () (ELit (LFloat 131072.0)))
(DProp false "foldUntil on a HashMap calls f on what foldUntil on its toList calls f on" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "limit" (TyCon "Int"))) (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "x")) (ETuple (EVar "x") (EBinOp "*" (EVar "x") (ELit (LInt 2)))))) (EVar "xs")))) (DoLet false false (PVar "seenReal") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "seenModel") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "stepWith") (ELam ((PVar "seen") (PVar "acc") (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "seen")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "seen"))))) (DoExpr (EIf (EBinOp ">" (EBinOp "+" (EVar "acc") (EVar "x")) (EVar "limit")) (EApp (EVar "Break") (EBinOp "+" (EBinOp "*" (EVar "acc") (ELit (LInt 1000))) (EVar "x"))) (EApp (EVar "Continue") (EBinOp "+" (EVar "acc") (EVar "x")))))))) (DoLet false false (PVar "real") (EApp (EApp (EApp (EVar "foldUntil") (EApp (EVar "stepWith") (EVar "seenReal"))) (ELit (LInt 0))) (EVar "m"))) (DoLet false false (PVar "model") (EApp (EApp (EApp (EVar "foldUntil") (EApp (EVar "stepWith") (EVar "seenModel"))) (ELit (LInt 0))) (EApp (EVar "toList") (EVar "m")))) (DoExpr (EBinOp "&&" (EBinOp "==" (EVar "real") (EVar "model")) (EBinOp "==" (EUnOp "!" (EVar "seenReal")) (EUnOp "!" (EVar "seenModel")))))))
(DTest false "foldUntil on a HashMap that never breaks visits every value in toList order" (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "x")) (ETuple (EVar "x") (EBinOp "+" (EVar "x") (ELit (LInt 1000)))))) (ERangeList (ELit (LInt 0)) (ELit (LInt 300)) true)))) (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "visit") (ELam ((PVar "n") (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "seen")) (EBinOp "++" (EUnOp "!" (EVar "seen")) (EListLit (EVar "x"))))) (DoExpr (EApp (EVar "Continue") (EBinOp "+" (EVar "n") (ELit (LInt 1)))))))) (DoLet false false (PVar "count") (EApp (EApp (EApp (EVar "foldUntil") (EVar "visit")) (ELit (LInt 0))) (EVar "m"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 301)) (EApp (EVar "toList") (EVar "m")))) (ETuple (EVar "count") (EUnOp "!" (EVar "seen")))))))
(DTest false "foldUntil on a HashMap that breaks at the first element visits exactly one" (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "x")) (ETuple (EVar "x") (EBinOp "+" (EVar "x") (ELit (LInt 1000)))))) (ERangeList (ELit (LInt 0)) (ELit (LInt 300)) true)))) (DoExpr (EMatch (EApp (EVar "toList") (EVar "m")) (arm (PList) () (EApp (EVar "fail") (ELit (LString "the table built from [0..=300] has no first value")))) (arm (PCons (PVar "first") PWild) () (EBlock (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "breakFirst") (ELam (PWild (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "seen")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "seen"))))) (DoExpr (EApp (EVar "Break") (EVar "x")))))) (DoLet false false (PVar "result") (EApp (EApp (EApp (EVar "foldUntil") (EVar "breakFirst")) (ELit (LInt 0))) (EVar "m"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "first") (EListLit (EVar "first")))) (ETuple (EVar "result") (EUnOp "!" (EVar "seen")))))))))))
(DTest false "any on a HashMap that hits at position 1 allocates the same at 10 and 10,000 elements" (EBlock (DoLet false false (PVar "cost") (ELam ((PVar "first") (PVar "m")) (EBlock (DoLet false false (PVar "before") (EApp (EVar "allocBytes") (ELit LUnit))) (DoLet false false (PVar "hit") (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "first")))) (EVar "m"))) (DoExpr (ETuple (EVar "hit") (EBinOp "-" (EApp (EVar "allocBytes") (ELit LUnit)) (EVar "before"))))))) (DoLet false false (PVar "small") (EApp (EVar "HM.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "x")) (ETuple (EVar "x") (EVar "x")))) (ERangeList (ELit (LInt 0)) (ELit (LInt 10)) true)))) (DoLet false false (PVar "large") (EApp (EVar "HM.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "x")) (ETuple (EVar "x") (EVar "x")))) (ERangeList (ELit (LInt 0)) (ELit (LInt 10000)) true)))) (DoExpr (EMatch (ETuple (EApp (EVar "toList") (EVar "small")) (EApp (EVar "toList") (EVar "large"))) (arm (PTuple (PCons (PVar "smallFirst") PWild) (PCons (PVar "largeFirst") PWild)) () (EBlock (DoLet false false (PTuple (PVar "smallHit") (PVar "smallCost")) (EApp (EApp (EVar "cost") (EVar "smallFirst")) (EVar "small"))) (DoLet false false (PTuple (PVar "largeHit") (PVar "largeCost")) (EApp (EApp (EVar "cost") (EVar "largeFirst")) (EVar "large"))) (DoExpr (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "small hit")) (EApp (EVar "expectTrue") (EVar "smallHit"))) (ETuple (ELit (LString "large hit")) (EApp (EVar "expectTrue") (EVar "largeHit"))) (ETuple (ELit (LString "at most 128 KiB more than the small table")) (EApp (EApp (EVar "expectAtMost") (EBinOp "+" (EVar "smallCost") (EVar "allocSlackBytes"))) (EVar "largeCost")))))))) (arm PWild () (EApp (EVar "fail") (ELit (LString "a table built from [0..=n] has no first value"))))))))
(DTest false "any on a HashMap of 10,000 elements that misses returns False" (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "x")) (ETuple (EVar "x") (EVar "x")))) (ERangeList (ELit (LInt 1)) (ELit (LInt 10000)) false)))) (DoExpr (EApp (EVar "expectFalse") (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EUnOp "-" (ELit (LInt 1)))))) (EVar "m"))))))
(DTest false "foldUntil on an empty HashMap is the seed" (EApp (EApp (EVar "expectEqual") (ELit (LInt 7))) (EApp (EApp (EApp (EVar "foldUntil") (ELam (PWild (PVar "x")) (EApp (EVar "Break") (EVar "x")))) (ELit (LInt 7))) (EApp (EVar "HM.fromList") (EAnnot (EListLit) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))))))
# MARK
(DUse false (UseAlias ("hash_map") "HM"))
(DUse false (UseGroup ("test") ((mem "expectAtMost" false) (mem "expectEach" false) (mem "expectEqual" false) (mem "expectFalse" false) (mem "expectTrue" false) (mem "fail" false))))
(DTypeSig false "allocSlackBytes" (TyCon "Float"))
(DFunDef false "allocSlackBytes" () (ELit (LFloat 131072.0)))
(DProp false "foldUntil on a HashMap calls f on what foldUntil on its toList calls f on" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "limit" (TyCon "Int"))) (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (ETuple (EVar "x") (EBinOp "*" (EVar "x") (ELit (LInt 2)))))) (EVar "xs")))) (DoLet false false (PVar "seenReal") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "seenModel") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "stepWith") (ELam ((PVar "seen") (PVar "acc") (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "seen")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "seen"))))) (DoExpr (EIf (EBinOp ">" (EBinOp "+" (EVar "acc") (EVar "x")) (EVar "limit")) (EApp (EVar "Break") (EBinOp "+" (EBinOp "*" (EVar "acc") (ELit (LInt 1000))) (EVar "x"))) (EApp (EVar "Continue") (EBinOp "+" (EVar "acc") (EVar "x")))))))) (DoLet false false (PVar "real") (EApp (EApp (EApp (EMethodRef "foldUntil") (EApp (EVar "stepWith") (EVar "seenReal"))) (ELit (LInt 0))) (EVar "m"))) (DoLet false false (PVar "model") (EApp (EApp (EApp (EMethodRef "foldUntil") (EApp (EVar "stepWith") (EVar "seenModel"))) (ELit (LInt 0))) (EApp (EMethodRef "toList") (EVar "m")))) (DoExpr (EBinOp "&&" (EBinOp "==" (EVar "real") (EVar "model")) (EBinOp "==" (EUnOp "!" (EVar "seenReal")) (EUnOp "!" (EVar "seenModel")))))))
(DTest false "foldUntil on a HashMap that never breaks visits every value in toList order" (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (ETuple (EVar "x") (EBinOp "+" (EVar "x") (ELit (LInt 1000)))))) (ERangeList (ELit (LInt 0)) (ELit (LInt 300)) true)))) (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "visit") (ELam ((PVar "n") (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "seen")) (EBinOp "++" (EUnOp "!" (EVar "seen")) (EListLit (EVar "x"))))) (DoExpr (EApp (EVar "Continue") (EBinOp "+" (EVar "n") (ELit (LInt 1)))))))) (DoLet false false (PVar "count") (EApp (EApp (EApp (EMethodRef "foldUntil") (EVar "visit")) (ELit (LInt 0))) (EVar "m"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 301)) (EApp (EMethodRef "toList") (EVar "m")))) (ETuple (EDictApp "count") (EUnOp "!" (EVar "seen")))))))
(DTest false "foldUntil on a HashMap that breaks at the first element visits exactly one" (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (ETuple (EVar "x") (EBinOp "+" (EVar "x") (ELit (LInt 1000)))))) (ERangeList (ELit (LInt 0)) (ELit (LInt 300)) true)))) (DoExpr (EMatch (EApp (EMethodRef "toList") (EVar "m")) (arm (PList) () (EApp (EVar "fail") (ELit (LString "the table built from [0..=300] has no first value")))) (arm (PCons (PVar "first") PWild) () (EBlock (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "breakFirst") (ELam (PWild (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "seen")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "seen"))))) (DoExpr (EApp (EVar "Break") (EVar "x")))))) (DoLet false false (PVar "result") (EApp (EApp (EApp (EMethodRef "foldUntil") (EVar "breakFirst")) (ELit (LInt 0))) (EVar "m"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "first") (EListLit (EVar "first")))) (ETuple (EVar "result") (EUnOp "!" (EVar "seen")))))))))))
(DTest false "any on a HashMap that hits at position 1 allocates the same at 10 and 10,000 elements" (EBlock (DoLet false false (PVar "cost") (ELam ((PVar "first") (PVar "m")) (EBlock (DoLet false false (PVar "before") (EApp (EVar "allocBytes") (ELit LUnit))) (DoLet false false (PVar "hit") (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "first")))) (EVar "m"))) (DoExpr (ETuple (EVar "hit") (EBinOp "-" (EApp (EVar "allocBytes") (ELit LUnit)) (EVar "before"))))))) (DoLet false false (PVar "small") (EApp (EVar "HM.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (ETuple (EVar "x") (EVar "x")))) (ERangeList (ELit (LInt 0)) (ELit (LInt 10)) true)))) (DoLet false false (PVar "large") (EApp (EVar "HM.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (ETuple (EVar "x") (EVar "x")))) (ERangeList (ELit (LInt 0)) (ELit (LInt 10000)) true)))) (DoExpr (EMatch (ETuple (EApp (EMethodRef "toList") (EVar "small")) (EApp (EMethodRef "toList") (EVar "large"))) (arm (PTuple (PCons (PVar "smallFirst") PWild) (PCons (PVar "largeFirst") PWild)) () (EBlock (DoLet false false (PTuple (PVar "smallHit") (PVar "smallCost")) (EApp (EApp (EVar "cost") (EVar "smallFirst")) (EVar "small"))) (DoLet false false (PTuple (PVar "largeHit") (PVar "largeCost")) (EApp (EApp (EVar "cost") (EVar "largeFirst")) (EVar "large"))) (DoExpr (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "small hit")) (EApp (EVar "expectTrue") (EVar "smallHit"))) (ETuple (ELit (LString "large hit")) (EApp (EVar "expectTrue") (EVar "largeHit"))) (ETuple (ELit (LString "at most 128 KiB more than the small table")) (EApp (EApp (EVar "expectAtMost") (EBinOp "+" (EVar "smallCost") (EVar "allocSlackBytes"))) (EVar "largeCost")))))))) (arm PWild () (EApp (EVar "fail") (ELit (LString "a table built from [0..=n] has no first value"))))))))
(DTest false "any on a HashMap of 10,000 elements that misses returns False" (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (ETuple (EVar "x") (EVar "x")))) (ERangeList (ELit (LInt 1)) (ELit (LInt 10000)) false)))) (DoExpr (EApp (EVar "expectFalse") (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EUnOp "-" (ELit (LInt 1)))))) (EVar "m"))))))
(DTest false "foldUntil on an empty HashMap is the seed" (EApp (EApp (EVar "expectEqual") (ELit (LInt 7))) (EApp (EApp (EApp (EMethodRef "foldUntil") (ELam (PWild (PVar "x")) (EApp (EVar "Break") (EVar "x")))) (ELit (LInt 7))) (EApp (EVar "HM.fromList") (EAnnot (EListLit) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))))))
