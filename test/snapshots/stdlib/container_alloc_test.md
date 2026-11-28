# META
source_lines=111
stages=DESUGAR,MARK
# SOURCE
-- The allocation-window rows of the container walks, which need `allocBytes` (no Wasm lowering).

import hash_map as HM
import hash_set as HS
import map as M
import set as S
import test.{expectAtMost, expectEach, expectTrue, fail}
import vector as V

-- The most the allocation of a hit may grow by when the container grows from 10 to
-- 10,000 elements: allocator page noise, not a per-element cost.
allocSlackBytes : Float
allocSlackBytes = 131072.0

test "any on a Map that hits at position 1 allocates the same at 10 and 10,000 elements" =
  let cost =
    n =>
      let m : M.Map Int Int = M.fromList (map (x => (x, x)) [0..=n])
      let before = allocBytes ()
      let hit = any (== 0) m
      (hit, allocBytes () - before)
  let (smallHit, small) = cost 10
  let (largeHit, large) = cost 10000
  expectEach [
    ("small hit", expectTrue smallHit),
    ("large hit", expectTrue largeHit),
    (
      "at most 128 KiB more than the small map",
      expectAtMost (small + allocSlackBytes) large,
    ),
  ]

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

test "any on a Vector that hits at position 1 allocates the same at 10 and 10,000 elements" =
  let cost =
    n =>
      let v = V.fromList [0..=n]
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
# DESUGAR
(DUse false (UseAlias ("hash_map") "HM"))
(DUse false (UseAlias ("hash_set") "HS"))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseAlias ("set") "S"))
(DUse false (UseGroup ("test") ((mem "expectAtMost" false) (mem "expectEach" false) (mem "expectTrue" false) (mem "fail" false))))
(DUse false (UseAlias ("vector") "V"))
(DTypeSig false "allocSlackBytes" (TyCon "Float"))
(DFunDef false "allocSlackBytes" () (ELit (LFloat 131072.0)))
(DTest false "any on a Map that hits at position 1 allocates the same at 10 and 10,000 elements" (EBlock (DoLet false false (PVar "cost") (ELam ((PVar "n")) (EBlock (DoLet false false (PVar "m") (EAnnot (EApp (EVar "M.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "x")) (ETuple (EVar "x") (EVar "x")))) (ERangeList (ELit (LInt 0)) (EVar "n") true))) (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int")))) (DoLet false false (PVar "before") (EApp (EVar "allocBytes") (ELit LUnit))) (DoLet false false (PVar "hit") (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LInt 0))))) (EVar "m"))) (DoExpr (ETuple (EVar "hit") (EBinOp "-" (EApp (EVar "allocBytes") (ELit LUnit)) (EVar "before"))))))) (DoLet false false (PTuple (PVar "smallHit") (PVar "small")) (EApp (EVar "cost") (ELit (LInt 10)))) (DoLet false false (PTuple (PVar "largeHit") (PVar "large")) (EApp (EVar "cost") (ELit (LInt 10000)))) (DoExpr (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "small hit")) (EApp (EVar "expectTrue") (EVar "smallHit"))) (ETuple (ELit (LString "large hit")) (EApp (EVar "expectTrue") (EVar "largeHit"))) (ETuple (ELit (LString "at most 128 KiB more than the small map")) (EApp (EApp (EVar "expectAtMost") (EBinOp "+" (EVar "small") (EVar "allocSlackBytes"))) (EVar "large"))))))))
(DTest false "any on a Set that hits at position 1 allocates the same at 10 and 10,000 elements" (EBlock (DoLet false false (PVar "cost") (ELam ((PVar "n")) (EBlock (DoLet false false (PVar "s") (EApp (EVar "S.fromList") (ERangeList (ELit (LInt 0)) (EVar "n") true))) (DoLet false false (PVar "before") (EApp (EVar "allocBytes") (ELit LUnit))) (DoLet false false (PVar "hit") (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LInt 0))))) (EVar "s"))) (DoExpr (ETuple (EVar "hit") (EBinOp "-" (EApp (EVar "allocBytes") (ELit LUnit)) (EVar "before"))))))) (DoLet false false (PTuple (PVar "smallHit") (PVar "small")) (EApp (EVar "cost") (ELit (LInt 10)))) (DoLet false false (PTuple (PVar "largeHit") (PVar "large")) (EApp (EVar "cost") (ELit (LInt 10000)))) (DoExpr (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "small hit")) (EApp (EVar "expectTrue") (EVar "smallHit"))) (ETuple (ELit (LString "large hit")) (EApp (EVar "expectTrue") (EVar "largeHit"))) (ETuple (ELit (LString "at most 128 KiB more than the small set")) (EApp (EApp (EVar "expectAtMost") (EBinOp "+" (EVar "small") (EVar "allocSlackBytes"))) (EVar "large"))))))))
(DTest false "any on a Vector that hits at position 1 allocates the same at 10 and 10,000 elements" (EBlock (DoLet false false (PVar "cost") (ELam ((PVar "n")) (EBlock (DoLet false false (PVar "v") (EApp (EVar "V.fromList") (ERangeList (ELit (LInt 0)) (EVar "n") true))) (DoLet false false (PVar "before") (EApp (EVar "allocBytes") (ELit LUnit))) (DoLet false false (PVar "hit") (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LInt 0))))) (EVar "v"))) (DoExpr (ETuple (EVar "hit") (EBinOp "-" (EApp (EVar "allocBytes") (ELit LUnit)) (EVar "before"))))))) (DoLet false false (PTuple (PVar "smallHit") (PVar "small")) (EApp (EVar "cost") (ELit (LInt 10)))) (DoLet false false (PTuple (PVar "largeHit") (PVar "large")) (EApp (EVar "cost") (ELit (LInt 10000)))) (DoExpr (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "small hit")) (EApp (EVar "expectTrue") (EVar "smallHit"))) (ETuple (ELit (LString "large hit")) (EApp (EVar "expectTrue") (EVar "largeHit"))) (ETuple (ELit (LString "at most 128 KiB more than the small vector")) (EApp (EApp (EVar "expectAtMost") (EBinOp "+" (EVar "small") (EVar "allocSlackBytes"))) (EVar "large"))))))))
(DTest false "any on a HashMap that hits at position 1 allocates the same at 10 and 10,000 elements" (EBlock (DoLet false false (PVar "cost") (ELam ((PVar "first") (PVar "m")) (EBlock (DoLet false false (PVar "before") (EApp (EVar "allocBytes") (ELit LUnit))) (DoLet false false (PVar "hit") (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "first")))) (EVar "m"))) (DoExpr (ETuple (EVar "hit") (EBinOp "-" (EApp (EVar "allocBytes") (ELit LUnit)) (EVar "before"))))))) (DoLet false false (PVar "small") (EApp (EVar "HM.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "x")) (ETuple (EVar "x") (EVar "x")))) (ERangeList (ELit (LInt 0)) (ELit (LInt 10)) true)))) (DoLet false false (PVar "large") (EApp (EVar "HM.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "x")) (ETuple (EVar "x") (EVar "x")))) (ERangeList (ELit (LInt 0)) (ELit (LInt 10000)) true)))) (DoExpr (EMatch (ETuple (EApp (EVar "toList") (EVar "small")) (EApp (EVar "toList") (EVar "large"))) (arm (PTuple (PCons (PVar "smallFirst") PWild) (PCons (PVar "largeFirst") PWild)) () (EBlock (DoLet false false (PTuple (PVar "smallHit") (PVar "smallCost")) (EApp (EApp (EVar "cost") (EVar "smallFirst")) (EVar "small"))) (DoLet false false (PTuple (PVar "largeHit") (PVar "largeCost")) (EApp (EApp (EVar "cost") (EVar "largeFirst")) (EVar "large"))) (DoExpr (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "small hit")) (EApp (EVar "expectTrue") (EVar "smallHit"))) (ETuple (ELit (LString "large hit")) (EApp (EVar "expectTrue") (EVar "largeHit"))) (ETuple (ELit (LString "at most 128 KiB more than the small table")) (EApp (EApp (EVar "expectAtMost") (EBinOp "+" (EVar "smallCost") (EVar "allocSlackBytes"))) (EVar "largeCost")))))))) (arm PWild () (EApp (EVar "fail") (ELit (LString "a table built from [0..=n] has no first value"))))))))
(DTest false "any on a HashSet that hits at position 1 allocates the same at 10 and 10,000 elements" (EBlock (DoLet false false (PVar "cost") (ELam ((PVar "first") (PVar "m")) (EBlock (DoLet false false (PVar "before") (EApp (EVar "allocBytes") (ELit LUnit))) (DoLet false false (PVar "hit") (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "first")))) (EVar "m"))) (DoExpr (ETuple (EVar "hit") (EBinOp "-" (EApp (EVar "allocBytes") (ELit LUnit)) (EVar "before"))))))) (DoLet false false (PVar "small") (EApp (EVar "HS.fromList") (ERangeList (ELit (LInt 0)) (ELit (LInt 10)) true))) (DoLet false false (PVar "large") (EApp (EVar "HS.fromList") (ERangeList (ELit (LInt 0)) (ELit (LInt 10000)) true))) (DoExpr (EMatch (ETuple (EApp (EVar "toList") (EVar "small")) (EApp (EVar "toList") (EVar "large"))) (arm (PTuple (PCons (PVar "smallFirst") PWild) (PCons (PVar "largeFirst") PWild)) () (EBlock (DoLet false false (PTuple (PVar "smallHit") (PVar "smallCost")) (EApp (EApp (EVar "cost") (EVar "smallFirst")) (EVar "small"))) (DoLet false false (PTuple (PVar "largeHit") (PVar "largeCost")) (EApp (EApp (EVar "cost") (EVar "largeFirst")) (EVar "large"))) (DoExpr (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "small hit")) (EApp (EVar "expectTrue") (EVar "smallHit"))) (ETuple (ELit (LString "large hit")) (EApp (EVar "expectTrue") (EVar "largeHit"))) (ETuple (ELit (LString "at most 128 KiB more than the small set")) (EApp (EApp (EVar "expectAtMost") (EBinOp "+" (EVar "smallCost") (EVar "allocSlackBytes"))) (EVar "largeCost")))))))) (arm PWild () (EApp (EVar "fail") (ELit (LString "a set built from [0..=n] has no first element"))))))))
# MARK
(DUse false (UseAlias ("hash_map") "HM"))
(DUse false (UseAlias ("hash_set") "HS"))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseAlias ("set") "S"))
(DUse false (UseGroup ("test") ((mem "expectAtMost" false) (mem "expectEach" false) (mem "expectTrue" false) (mem "fail" false))))
(DUse false (UseAlias ("vector") "V"))
(DTypeSig false "allocSlackBytes" (TyCon "Float"))
(DFunDef false "allocSlackBytes" () (ELit (LFloat 131072.0)))
(DTest false "any on a Map that hits at position 1 allocates the same at 10 and 10,000 elements" (EBlock (DoLet false false (PVar "cost") (ELam ((PVar "n")) (EBlock (DoLet false false (PVar "m") (EAnnot (EApp (EVar "M.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (ETuple (EVar "x") (EVar "x")))) (ERangeList (ELit (LInt 0)) (EVar "n") true))) (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int")))) (DoLet false false (PVar "before") (EApp (EVar "allocBytes") (ELit LUnit))) (DoLet false false (PVar "hit") (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LInt 0))))) (EVar "m"))) (DoExpr (ETuple (EVar "hit") (EBinOp "-" (EApp (EVar "allocBytes") (ELit LUnit)) (EVar "before"))))))) (DoLet false false (PTuple (PVar "smallHit") (PVar "small")) (EApp (EVar "cost") (ELit (LInt 10)))) (DoLet false false (PTuple (PVar "largeHit") (PVar "large")) (EApp (EVar "cost") (ELit (LInt 10000)))) (DoExpr (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "small hit")) (EApp (EVar "expectTrue") (EVar "smallHit"))) (ETuple (ELit (LString "large hit")) (EApp (EVar "expectTrue") (EVar "largeHit"))) (ETuple (ELit (LString "at most 128 KiB more than the small map")) (EApp (EApp (EVar "expectAtMost") (EBinOp "+" (EVar "small") (EVar "allocSlackBytes"))) (EVar "large"))))))))
(DTest false "any on a Set that hits at position 1 allocates the same at 10 and 10,000 elements" (EBlock (DoLet false false (PVar "cost") (ELam ((PVar "n")) (EBlock (DoLet false false (PVar "s") (EApp (EVar "S.fromList") (ERangeList (ELit (LInt 0)) (EVar "n") true))) (DoLet false false (PVar "before") (EApp (EVar "allocBytes") (ELit LUnit))) (DoLet false false (PVar "hit") (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LInt 0))))) (EVar "s"))) (DoExpr (ETuple (EVar "hit") (EBinOp "-" (EApp (EVar "allocBytes") (ELit LUnit)) (EVar "before"))))))) (DoLet false false (PTuple (PVar "smallHit") (PVar "small")) (EApp (EVar "cost") (ELit (LInt 10)))) (DoLet false false (PTuple (PVar "largeHit") (PVar "large")) (EApp (EVar "cost") (ELit (LInt 10000)))) (DoExpr (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "small hit")) (EApp (EVar "expectTrue") (EVar "smallHit"))) (ETuple (ELit (LString "large hit")) (EApp (EVar "expectTrue") (EVar "largeHit"))) (ETuple (ELit (LString "at most 128 KiB more than the small set")) (EApp (EApp (EVar "expectAtMost") (EBinOp "+" (EVar "small") (EVar "allocSlackBytes"))) (EVar "large"))))))))
(DTest false "any on a Vector that hits at position 1 allocates the same at 10 and 10,000 elements" (EBlock (DoLet false false (PVar "cost") (ELam ((PVar "n")) (EBlock (DoLet false false (PVar "v") (EApp (EVar "V.fromList") (ERangeList (ELit (LInt 0)) (EVar "n") true))) (DoLet false false (PVar "before") (EApp (EVar "allocBytes") (ELit LUnit))) (DoLet false false (PVar "hit") (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LInt 0))))) (EVar "v"))) (DoExpr (ETuple (EVar "hit") (EBinOp "-" (EApp (EVar "allocBytes") (ELit LUnit)) (EVar "before"))))))) (DoLet false false (PTuple (PVar "smallHit") (PVar "small")) (EApp (EVar "cost") (ELit (LInt 10)))) (DoLet false false (PTuple (PVar "largeHit") (PVar "large")) (EApp (EVar "cost") (ELit (LInt 10000)))) (DoExpr (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "small hit")) (EApp (EVar "expectTrue") (EVar "smallHit"))) (ETuple (ELit (LString "large hit")) (EApp (EVar "expectTrue") (EVar "largeHit"))) (ETuple (ELit (LString "at most 128 KiB more than the small vector")) (EApp (EApp (EVar "expectAtMost") (EBinOp "+" (EVar "small") (EVar "allocSlackBytes"))) (EVar "large"))))))))
(DTest false "any on a HashMap that hits at position 1 allocates the same at 10 and 10,000 elements" (EBlock (DoLet false false (PVar "cost") (ELam ((PVar "first") (PVar "m")) (EBlock (DoLet false false (PVar "before") (EApp (EVar "allocBytes") (ELit LUnit))) (DoLet false false (PVar "hit") (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "first")))) (EVar "m"))) (DoExpr (ETuple (EVar "hit") (EBinOp "-" (EApp (EVar "allocBytes") (ELit LUnit)) (EVar "before"))))))) (DoLet false false (PVar "small") (EApp (EVar "HM.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (ETuple (EVar "x") (EVar "x")))) (ERangeList (ELit (LInt 0)) (ELit (LInt 10)) true)))) (DoLet false false (PVar "large") (EApp (EVar "HM.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (ETuple (EVar "x") (EVar "x")))) (ERangeList (ELit (LInt 0)) (ELit (LInt 10000)) true)))) (DoExpr (EMatch (ETuple (EApp (EMethodRef "toList") (EVar "small")) (EApp (EMethodRef "toList") (EVar "large"))) (arm (PTuple (PCons (PVar "smallFirst") PWild) (PCons (PVar "largeFirst") PWild)) () (EBlock (DoLet false false (PTuple (PVar "smallHit") (PVar "smallCost")) (EApp (EApp (EVar "cost") (EVar "smallFirst")) (EVar "small"))) (DoLet false false (PTuple (PVar "largeHit") (PVar "largeCost")) (EApp (EApp (EVar "cost") (EVar "largeFirst")) (EVar "large"))) (DoExpr (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "small hit")) (EApp (EVar "expectTrue") (EVar "smallHit"))) (ETuple (ELit (LString "large hit")) (EApp (EVar "expectTrue") (EVar "largeHit"))) (ETuple (ELit (LString "at most 128 KiB more than the small table")) (EApp (EApp (EVar "expectAtMost") (EBinOp "+" (EVar "smallCost") (EVar "allocSlackBytes"))) (EVar "largeCost")))))))) (arm PWild () (EApp (EVar "fail") (ELit (LString "a table built from [0..=n] has no first value"))))))))
(DTest false "any on a HashSet that hits at position 1 allocates the same at 10 and 10,000 elements" (EBlock (DoLet false false (PVar "cost") (ELam ((PVar "first") (PVar "m")) (EBlock (DoLet false false (PVar "before") (EApp (EVar "allocBytes") (ELit LUnit))) (DoLet false false (PVar "hit") (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "first")))) (EVar "m"))) (DoExpr (ETuple (EVar "hit") (EBinOp "-" (EApp (EVar "allocBytes") (ELit LUnit)) (EVar "before"))))))) (DoLet false false (PVar "small") (EApp (EVar "HS.fromList") (ERangeList (ELit (LInt 0)) (ELit (LInt 10)) true))) (DoLet false false (PVar "large") (EApp (EVar "HS.fromList") (ERangeList (ELit (LInt 0)) (ELit (LInt 10000)) true))) (DoExpr (EMatch (ETuple (EApp (EMethodRef "toList") (EVar "small")) (EApp (EMethodRef "toList") (EVar "large"))) (arm (PTuple (PCons (PVar "smallFirst") PWild) (PCons (PVar "largeFirst") PWild)) () (EBlock (DoLet false false (PTuple (PVar "smallHit") (PVar "smallCost")) (EApp (EApp (EVar "cost") (EVar "smallFirst")) (EVar "small"))) (DoLet false false (PTuple (PVar "largeHit") (PVar "largeCost")) (EApp (EApp (EVar "cost") (EVar "largeFirst")) (EVar "large"))) (DoExpr (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "small hit")) (EApp (EVar "expectTrue") (EVar "smallHit"))) (ETuple (ELit (LString "large hit")) (EApp (EVar "expectTrue") (EVar "largeHit"))) (ETuple (ELit (LString "at most 128 KiB more than the small set")) (EApp (EApp (EVar "expectAtMost") (EBinOp "+" (EVar "smallCost") (EVar "allocSlackBytes"))) (EVar "largeCost")))))))) (arm PWild () (EApp (EVar "fail") (ELit (LString "a set built from [0..=n] has no first element"))))))))
