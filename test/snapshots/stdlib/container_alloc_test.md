# META
source_lines=62
stages=DESUGAR,MARK
# SOURCE
-- The allocation-window rows of the container walks, which need `allocBytes` (no Wasm lowering).

import hash_map as HM
import hash_set as HS
import map as M
import set as S
import test.{Expectation, expectAtMost, expectEach, expectTrue, fail}
import vector as V

-- The most the allocation of a hit may grow by when the container grows from 10 to
-- 10,000 elements: allocator page noise, not a per-element cost.
allocSlackBytes : Float
allocSlackBytes = 131072.0

-- Whether `any (== first)` hits, and the bytes it allocated doing so.
hitCost : (Eq a, Foldable t) => a -> t a -> <IO> (Bool, Float)
hitCost first c =
  let before = allocBytes ()
  let hit = any (== first) c
  (hit, allocBytes () - before)

-- `hitCost` at the first element the container iterates to, if it has one.
firstHitCost : (Eq a, Foldable t) => t a -> <IO> Option (Bool, Float)
firstHitCost c = match toList c
  first :: _ => Some (hitCost first c)
  [] => None

-- Both hits found, and the large container's hit allocated no more than the
-- allocation slack above the small one's.
slackRow : (Bool, Float) -> (Bool, Float) -> Expectation
slackRow (smallHit, small) (largeHit, large) = expectEach [
  ("small hit", expectTrue smallHit),
  ("large hit", expectTrue largeHit),
  (
    "at most the allocation slack more than the small container",
    expectAtMost (small + allocSlackBytes) large,
  ),
]

test "any on a Map that hits at position 1 allocates the same at 10 and 10,000 elements" =
  let build = n => M.fromList (map (x => (x, x)) [0..=n]) : M.Map Int Int
  slackRow (hitCost 0 (build 10)) (hitCost 0 (build 10000))

test "any on a Set that hits at position 1 allocates the same at 10 and 10,000 elements" =
  let build = n => S.fromList [0..=n]
  slackRow (hitCost 0 (build 10)) (hitCost 0 (build 10000))

test "any on a Vector that hits at position 1 allocates the same at 10 and 10,000 elements" =
  let build = n => V.fromList [0..=n]
  slackRow (hitCost 0 (build 10)) (hitCost 0 (build 10000))

test "any on a HashMap that hits at position 1 allocates the same at 10 and 10,000 elements" =
  let build = n => HM.fromList (map (x => (x, x)) [0..=n])
  match (firstHitCost (build 10), firstHitCost (build 10000))
    (Some small, Some large) => slackRow small large
    _ => fail "a table built from [0..=n] has no first value"

test "any on a HashSet that hits at position 1 allocates the same at 10 and 10,000 elements" =
  let build = n => HS.fromList [0..=n]
  match (firstHitCost (build 10), firstHitCost (build 10000))
    (Some small, Some large) => slackRow small large
    _ => fail "a set built from [0..=n] has no first element"
# DESUGAR
(DUse false (UseAlias ("hash_map") "HM"))
(DUse false (UseAlias ("hash_set") "HS"))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseAlias ("set") "S"))
(DUse false (UseGroup ("test") ((mem "Expectation" false) (mem "expectAtMost" false) (mem "expectEach" false) (mem "expectTrue" false) (mem "fail" false))))
(DUse false (UseAlias ("vector") "V"))
(DTypeSig false "allocSlackBytes" (TyCon "Float"))
(DFunDef false "allocSlackBytes" () (ELit (LFloat 131072.0)))
(DTypeSig false "hitCost" (TyConstrained ((cstr "Eq" (TyVar "a")) (cstr "Foldable" (TyVar "t"))) (TyFun (TyVar "a") (TyFun (TyApp (TyVar "t") (TyVar "a")) (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyCon "Float")))))))
(DFunDef false "hitCost" ((PVar "first") (PVar "c")) (EBlock (DoLet false false (PVar "before") (EApp (EVar "allocBytes") (ELit LUnit))) (DoLet false false (PVar "hit") (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "first")))) (EVar "c"))) (DoExpr (ETuple (EVar "hit") (EBinOp "-" (EApp (EVar "allocBytes") (ELit LUnit)) (EVar "before"))))))
(DTypeSig false "firstHitCost" (TyConstrained ((cstr "Eq" (TyVar "a")) (cstr "Foldable" (TyVar "t"))) (TyFun (TyApp (TyVar "t") (TyVar "a")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "Bool") (TyCon "Float")))))))
(DFunDef false "firstHitCost" ((PVar "c")) (EMatch (EApp (EVar "toList") (EVar "c")) (arm (PCons (PVar "first") PWild) () (EApp (EVar "Some") (EApp (EApp (EVar "hitCost") (EVar "first")) (EVar "c")))) (arm (PList) () (EVar "None"))))
(DTypeSig false "slackRow" (TyFun (TyTuple (TyCon "Bool") (TyCon "Float")) (TyFun (TyTuple (TyCon "Bool") (TyCon "Float")) (TyCon "Expectation"))))
(DFunDef false "slackRow" ((PTuple (PVar "smallHit") (PVar "small")) (PTuple (PVar "largeHit") (PVar "large"))) (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "small hit")) (EApp (EVar "expectTrue") (EVar "smallHit"))) (ETuple (ELit (LString "large hit")) (EApp (EVar "expectTrue") (EVar "largeHit"))) (ETuple (ELit (LString "at most the allocation slack more than the small container")) (EApp (EApp (EVar "expectAtMost") (EBinOp "+" (EVar "small") (EVar "allocSlackBytes"))) (EVar "large"))))))
(DTest false "any on a Map that hits at position 1 allocates the same at 10 and 10,000 elements" (EBlock (DoLet false false (PVar "build") (ELam ((PVar "n")) (EAnnot (EApp (EVar "M.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "x")) (ETuple (EVar "x") (EVar "x")))) (ERangeList (ELit (LInt 0)) (EVar "n") true))) (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int"))))) (DoExpr (EApp (EApp (EVar "slackRow") (EApp (EApp (EVar "hitCost") (ELit (LInt 0))) (EApp (EVar "build") (ELit (LInt 10))))) (EApp (EApp (EVar "hitCost") (ELit (LInt 0))) (EApp (EVar "build") (ELit (LInt 10000))))))))
(DTest false "any on a Set that hits at position 1 allocates the same at 10 and 10,000 elements" (EBlock (DoLet false false (PVar "build") (ELam ((PVar "n")) (EApp (EVar "S.fromList") (ERangeList (ELit (LInt 0)) (EVar "n") true)))) (DoExpr (EApp (EApp (EVar "slackRow") (EApp (EApp (EVar "hitCost") (ELit (LInt 0))) (EApp (EVar "build") (ELit (LInt 10))))) (EApp (EApp (EVar "hitCost") (ELit (LInt 0))) (EApp (EVar "build") (ELit (LInt 10000))))))))
(DTest false "any on a Vector that hits at position 1 allocates the same at 10 and 10,000 elements" (EBlock (DoLet false false (PVar "build") (ELam ((PVar "n")) (EApp (EVar "V.fromList") (ERangeList (ELit (LInt 0)) (EVar "n") true)))) (DoExpr (EApp (EApp (EVar "slackRow") (EApp (EApp (EVar "hitCost") (ELit (LInt 0))) (EApp (EVar "build") (ELit (LInt 10))))) (EApp (EApp (EVar "hitCost") (ELit (LInt 0))) (EApp (EVar "build") (ELit (LInt 10000))))))))
(DTest false "any on a HashMap that hits at position 1 allocates the same at 10 and 10,000 elements" (EBlock (DoLet false false (PVar "build") (ELam ((PVar "n")) (EApp (EVar "HM.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "x")) (ETuple (EVar "x") (EVar "x")))) (ERangeList (ELit (LInt 0)) (EVar "n") true))))) (DoExpr (EMatch (ETuple (EApp (EVar "firstHitCost") (EApp (EVar "build") (ELit (LInt 10)))) (EApp (EVar "firstHitCost") (EApp (EVar "build") (ELit (LInt 10000))))) (arm (PTuple (PCon "Some" (PVar "small")) (PCon "Some" (PVar "large"))) () (EApp (EApp (EVar "slackRow") (EVar "small")) (EVar "large"))) (arm PWild () (EApp (EVar "fail") (ELit (LString "a table built from [0..=n] has no first value"))))))))
(DTest false "any on a HashSet that hits at position 1 allocates the same at 10 and 10,000 elements" (EBlock (DoLet false false (PVar "build") (ELam ((PVar "n")) (EApp (EVar "HS.fromList") (ERangeList (ELit (LInt 0)) (EVar "n") true)))) (DoExpr (EMatch (ETuple (EApp (EVar "firstHitCost") (EApp (EVar "build") (ELit (LInt 10)))) (EApp (EVar "firstHitCost") (EApp (EVar "build") (ELit (LInt 10000))))) (arm (PTuple (PCon "Some" (PVar "small")) (PCon "Some" (PVar "large"))) () (EApp (EApp (EVar "slackRow") (EVar "small")) (EVar "large"))) (arm PWild () (EApp (EVar "fail") (ELit (LString "a set built from [0..=n] has no first element"))))))))
# MARK
(DUse false (UseAlias ("hash_map") "HM"))
(DUse false (UseAlias ("hash_set") "HS"))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseAlias ("set") "S"))
(DUse false (UseGroup ("test") ((mem "Expectation" false) (mem "expectAtMost" false) (mem "expectEach" false) (mem "expectTrue" false) (mem "fail" false))))
(DUse false (UseAlias ("vector") "V"))
(DTypeSig false "allocSlackBytes" (TyCon "Float"))
(DFunDef false "allocSlackBytes" () (ELit (LFloat 131072.0)))
(DTypeSig false "hitCost" (TyConstrained ((cstr "Eq" (TyVar "a")) (cstr "Foldable" (TyVar "t"))) (TyFun (TyVar "a") (TyFun (TyApp (TyVar "t") (TyVar "a")) (TyEffect ("IO") None (TyTuple (TyCon "Bool") (TyCon "Float")))))))
(DFunDef false "hitCost" ((PVar "first") (PVar "c")) (EBlock (DoLet false false (PVar "before") (EApp (EVar "allocBytes") (ELit LUnit))) (DoLet false false (PVar "hit") (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "first")))) (EVar "c"))) (DoExpr (ETuple (EVar "hit") (EBinOp "-" (EApp (EVar "allocBytes") (ELit LUnit)) (EVar "before"))))))
(DTypeSig false "firstHitCost" (TyConstrained ((cstr "Eq" (TyVar "a")) (cstr "Foldable" (TyVar "t"))) (TyFun (TyApp (TyVar "t") (TyVar "a")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "Bool") (TyCon "Float")))))))
(DFunDef false "firstHitCost" ((PVar "c")) (EMatch (EApp (EMethodRef "toList") (EVar "c")) (arm (PCons (PVar "first") PWild) () (EApp (EVar "Some") (EApp (EApp (EDictApp "hitCost") (EVar "first")) (EVar "c")))) (arm (PList) () (EVar "None"))))
(DTypeSig false "slackRow" (TyFun (TyTuple (TyCon "Bool") (TyCon "Float")) (TyFun (TyTuple (TyCon "Bool") (TyCon "Float")) (TyCon "Expectation"))))
(DFunDef false "slackRow" ((PTuple (PVar "smallHit") (PVar "small")) (PTuple (PVar "largeHit") (PVar "large"))) (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "small hit")) (EApp (EVar "expectTrue") (EVar "smallHit"))) (ETuple (ELit (LString "large hit")) (EApp (EVar "expectTrue") (EVar "largeHit"))) (ETuple (ELit (LString "at most the allocation slack more than the small container")) (EApp (EApp (EVar "expectAtMost") (EBinOp "+" (EVar "small") (EVar "allocSlackBytes"))) (EVar "large"))))))
(DTest false "any on a Map that hits at position 1 allocates the same at 10 and 10,000 elements" (EBlock (DoLet false false (PVar "build") (ELam ((PVar "n")) (EAnnot (EApp (EVar "M.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (ETuple (EVar "x") (EVar "x")))) (ERangeList (ELit (LInt 0)) (EVar "n") true))) (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int"))))) (DoExpr (EApp (EApp (EVar "slackRow") (EApp (EApp (EDictApp "hitCost") (ELit (LInt 0))) (EApp (EVar "build") (ELit (LInt 10))))) (EApp (EApp (EDictApp "hitCost") (ELit (LInt 0))) (EApp (EVar "build") (ELit (LInt 10000))))))))
(DTest false "any on a Set that hits at position 1 allocates the same at 10 and 10,000 elements" (EBlock (DoLet false false (PVar "build") (ELam ((PVar "n")) (EApp (EVar "S.fromList") (ERangeList (ELit (LInt 0)) (EVar "n") true)))) (DoExpr (EApp (EApp (EVar "slackRow") (EApp (EApp (EDictApp "hitCost") (ELit (LInt 0))) (EApp (EVar "build") (ELit (LInt 10))))) (EApp (EApp (EDictApp "hitCost") (ELit (LInt 0))) (EApp (EVar "build") (ELit (LInt 10000))))))))
(DTest false "any on a Vector that hits at position 1 allocates the same at 10 and 10,000 elements" (EBlock (DoLet false false (PVar "build") (ELam ((PVar "n")) (EApp (EVar "V.fromList") (ERangeList (ELit (LInt 0)) (EVar "n") true)))) (DoExpr (EApp (EApp (EVar "slackRow") (EApp (EApp (EDictApp "hitCost") (ELit (LInt 0))) (EApp (EVar "build") (ELit (LInt 10))))) (EApp (EApp (EDictApp "hitCost") (ELit (LInt 0))) (EApp (EVar "build") (ELit (LInt 10000))))))))
(DTest false "any on a HashMap that hits at position 1 allocates the same at 10 and 10,000 elements" (EBlock (DoLet false false (PVar "build") (ELam ((PVar "n")) (EApp (EVar "HM.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (ETuple (EVar "x") (EVar "x")))) (ERangeList (ELit (LInt 0)) (EVar "n") true))))) (DoExpr (EMatch (ETuple (EApp (EDictApp "firstHitCost") (EApp (EVar "build") (ELit (LInt 10)))) (EApp (EDictApp "firstHitCost") (EApp (EVar "build") (ELit (LInt 10000))))) (arm (PTuple (PCon "Some" (PVar "small")) (PCon "Some" (PVar "large"))) () (EApp (EApp (EVar "slackRow") (EVar "small")) (EVar "large"))) (arm PWild () (EApp (EVar "fail") (ELit (LString "a table built from [0..=n] has no first value"))))))))
(DTest false "any on a HashSet that hits at position 1 allocates the same at 10 and 10,000 elements" (EBlock (DoLet false false (PVar "build") (ELam ((PVar "n")) (EApp (EVar "HS.fromList") (ERangeList (ELit (LInt 0)) (EVar "n") true)))) (DoExpr (EMatch (ETuple (EApp (EDictApp "firstHitCost") (EApp (EVar "build") (ELit (LInt 10)))) (EApp (EDictApp "firstHitCost") (EApp (EVar "build") (ELit (LInt 10000))))) (arm (PTuple (PCon "Some" (PVar "small")) (PCon "Some" (PVar "large"))) () (EApp (EApp (EVar "slackRow") (EVar "small")) (EVar "large"))) (arm PWild () (EApp (EVar "fail") (ELit (LString "a set built from [0..=n] has no first element"))))))))
