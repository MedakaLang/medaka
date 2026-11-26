# META
source_lines=91
stages=DESUGAR,MARK
# SOURCE
-- Tests for `countBy`, `groupByKey` and the `Foldable` `foldUntil` in `stdlib/map.mdk`.

import map.{countBy, entries, groupByKey}
import test.{expectAtMost, expectEach, expectEqual, expectNotEqual, expectTrue}
import map as M
import hash_map as HM

-- The most the allocation of a hit may grow by when the container grows from 10 to
-- 10,000 elements: allocator page noise, not a per-element cost.
allocSlackBytes : Float
allocSlackBytes = 131072.0

test "countBy of an empty list is empty" =
  expectEqual [] (entries (countBy (x => x) ([] : List Int)))

test "countBy counts each key" =
  expectEqual [(0, 2), (1, 3)] (entries (countBy (x => x % 2) [1, 2, 3, 4, 5]))

test "groupByKey of an empty list is empty" =
  expectEqual [] (entries (groupByKey (x => x) ([] : List Int)))

test "groupByKey keeps input order inside a group" =
  expectEqual
    [(0, [4, 2, 6]), (1, [5, 1, 3])]
    (entries (groupByKey (x => x % 2) [5, 4, 1, 2, 3, 6]))

test "groupByKey on a long list stays linear and ordered" =
  let xs = [1..=20000]
  expectEqual
    [(0, 10000), (1, 10000)]
    (entries (map length (groupByKey (x => x % 2) xs)))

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

test "foldUntil on an empty Map is the seed" =
  expectEqual
    7
    (foldUntil (_ x => Break x) 7 (M.fromList ([] : List (Int, Int))))
# DESUGAR
(DUse false (UseGroup ("map") ((mem "countBy" false) (mem "entries" false) (mem "groupByKey" false))))
(DUse false (UseGroup ("test") ((mem "expectAtMost" false) (mem "expectEach" false) (mem "expectEqual" false) (mem "expectNotEqual" false) (mem "expectTrue" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseAlias ("hash_map") "HM"))
(DTypeSig false "allocSlackBytes" (TyCon "Float"))
(DFunDef false "allocSlackBytes" () (ELit (LFloat 131072.0)))
(DTest false "countBy of an empty list is empty" (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EVar "entries") (EApp (EApp (EVar "countBy") (ELam ((PVar "x")) (EVar "x"))) (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))))))
(DTest false "countBy counts each key" (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 0)) (ELit (LInt 2))) (ETuple (ELit (LInt 1)) (ELit (LInt 3))))) (EApp (EVar "entries") (EApp (EApp (EVar "countBy") (ELam ((PVar "x")) (EBinOp "%" (EVar "x") (ELit (LInt 2))))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)))))))
(DTest false "groupByKey of an empty list is empty" (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EVar "entries") (EApp (EApp (EVar "groupByKey") (ELam ((PVar "x")) (EVar "x"))) (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))))))
(DTest false "groupByKey keeps input order inside a group" (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 0)) (EListLit (ELit (LInt 4)) (ELit (LInt 2)) (ELit (LInt 6)))) (ETuple (ELit (LInt 1)) (EListLit (ELit (LInt 5)) (ELit (LInt 1)) (ELit (LInt 3)))))) (EApp (EVar "entries") (EApp (EApp (EVar "groupByKey") (ELam ((PVar "x")) (EBinOp "%" (EVar "x") (ELit (LInt 2))))) (EListLit (ELit (LInt 5)) (ELit (LInt 4)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 6)))))))
(DTest false "groupByKey on a long list stays linear and ordered" (EBlock (DoLet false false (PVar "xs") (ERangeList (ELit (LInt 1)) (ELit (LInt 20000)) true)) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 0)) (ELit (LInt 10000))) (ETuple (ELit (LInt 1)) (ELit (LInt 10000))))) (EApp (EVar "entries") (EApp (EApp (EVar "map") (EVar "length")) (EApp (EApp (EVar "groupByKey") (ELam ((PVar "x")) (EBinOp "%" (EVar "x") (ELit (LInt 2))))) (EVar "xs"))))))))
(DTest false "Hashable Map: equal maps built in different orders hash equal" (EApp (EApp (EVar "expectEqual") (EApp (EVar "hash") (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10))) (ETuple (ELit (LInt 2)) (ELit (LInt 20))) (ETuple (ELit (LInt 3)) (ELit (LInt 30))))))) (EApp (EVar "hash") (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 3)) (ELit (LInt 30))) (ETuple (ELit (LInt 1)) (ELit (LInt 10))) (ETuple (ELit (LInt 2)) (ELit (LInt 20))))))))
(DTest false "Hashable Map: different values hash differently" (EApp (EApp (EVar "expectNotEqual") (EApp (EVar "hash") (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10))))))) (EApp (EVar "hash") (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 11))))))))
(DTest false "Hashable Map: a Map is a usable HashMap key" (EBlock (DoLet false false (PVar "k") (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LString "a"))) (ETuple (ELit (LInt 2)) (ELit (LString "b")))))) (DoLet false false (PVar "t") (EApp (EVar "HM.fromList") (EListLit (ETuple (EVar "k") (ELit (LInt 7)))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 7)))) (EApp (EApp (EVar "HM.get") (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 2)) (ELit (LString "b"))) (ETuple (ELit (LInt 1)) (ELit (LString "a")))))) (EVar "t"))))))
(DProp false "foldUntil on a Map calls f on what foldUntil on its toList calls f on" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "limit" (TyCon "Int"))) (EBlock (DoLet false false (PVar "m") (EApp (EVar "M.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "x")) (ETuple (EVar "x") (EBinOp "*" (EVar "x") (ELit (LInt 2)))))) (EVar "xs")))) (DoLet false false (PVar "seenReal") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "seenModel") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "stepWith") (ELam ((PVar "seen") (PVar "acc") (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "seen")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "seen"))))) (DoExpr (EIf (EBinOp ">" (EBinOp "+" (EVar "acc") (EVar "x")) (EVar "limit")) (EApp (EVar "Break") (EBinOp "+" (EBinOp "*" (EVar "acc") (ELit (LInt 1000))) (EVar "x"))) (EApp (EVar "Continue") (EBinOp "+" (EVar "acc") (EVar "x")))))))) (DoLet false false (PVar "real") (EApp (EApp (EApp (EVar "foldUntil") (EApp (EVar "stepWith") (EVar "seenReal"))) (ELit (LInt 0))) (EVar "m"))) (DoLet false false (PVar "model") (EApp (EApp (EApp (EVar "foldUntil") (EApp (EVar "stepWith") (EVar "seenModel"))) (ELit (LInt 0))) (EApp (EVar "toList") (EVar "m")))) (DoExpr (EBinOp "&&" (EBinOp "==" (EVar "real") (EVar "model")) (EBinOp "==" (EUnOp "!" (EVar "seenReal")) (EUnOp "!" (EVar "seenModel")))))))
(DTest false "foldUntil on a Map that breaks at the first element visits exactly one" (EBlock (DoLet false false (PVar "m") (EAnnot (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 3)) (ELit (LInt 30))) (ETuple (ELit (LInt 1)) (ELit (LInt 10))) (ETuple (ELit (LInt 2)) (ELit (LInt 20))))) (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int")))) (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "breakFirst") (ELam (PWild (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "seen")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "seen"))))) (DoExpr (EApp (EVar "Break") (EVar "x")))))) (DoLet false false (PVar "result") (EApp (EApp (EApp (EVar "foldUntil") (EVar "breakFirst")) (ELit (LInt 0))) (EVar "m"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 10)) (EListLit (ELit (LInt 10))))) (ETuple (EVar "result") (EUnOp "!" (EVar "seen")))))))
(DTest false "any on a Map that hits at position 1 allocates the same at 10 and 10,000 elements" (EBlock (DoLet false false (PVar "cost") (ELam ((PVar "n")) (EBlock (DoLet false false (PVar "m") (EAnnot (EApp (EVar "M.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "x")) (ETuple (EVar "x") (EVar "x")))) (ERangeList (ELit (LInt 0)) (EVar "n") true))) (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int")))) (DoLet false false (PVar "before") (EApp (EVar "allocBytes") (ELit LUnit))) (DoLet false false (PVar "hit") (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LInt 0))))) (EVar "m"))) (DoExpr (ETuple (EVar "hit") (EBinOp "-" (EApp (EVar "allocBytes") (ELit LUnit)) (EVar "before"))))))) (DoLet false false (PTuple (PVar "smallHit") (PVar "small")) (EApp (EVar "cost") (ELit (LInt 10)))) (DoLet false false (PTuple (PVar "largeHit") (PVar "large")) (EApp (EVar "cost") (ELit (LInt 10000)))) (DoExpr (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "small hit")) (EApp (EVar "expectTrue") (EVar "smallHit"))) (ETuple (ELit (LString "large hit")) (EApp (EVar "expectTrue") (EVar "largeHit"))) (ETuple (ELit (LString "at most 128 KiB more than the small map")) (EApp (EApp (EVar "expectAtMost") (EBinOp "+" (EVar "small") (EVar "allocSlackBytes"))) (EVar "large"))))))))
(DTest false "foldUntil on an empty Map is the seed" (EApp (EApp (EVar "expectEqual") (ELit (LInt 7))) (EApp (EApp (EApp (EVar "foldUntil") (ELam (PWild (PVar "x")) (EApp (EVar "Break") (EVar "x")))) (ELit (LInt 7))) (EApp (EVar "M.fromList") (EAnnot (EListLit) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))))))
# MARK
(DUse false (UseGroup ("map") ((mem "countBy" false) (mem "entries" false) (mem "groupByKey" false))))
(DUse false (UseGroup ("test") ((mem "expectAtMost" false) (mem "expectEach" false) (mem "expectEqual" false) (mem "expectNotEqual" false) (mem "expectTrue" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseAlias ("hash_map") "HM"))
(DTypeSig false "allocSlackBytes" (TyCon "Float"))
(DFunDef false "allocSlackBytes" () (ELit (LFloat 131072.0)))
(DTest false "countBy of an empty list is empty" (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EVar "entries") (EApp (EApp (EVar "countBy") (ELam ((PVar "x")) (EVar "x"))) (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))))))
(DTest false "countBy counts each key" (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 0)) (ELit (LInt 2))) (ETuple (ELit (LInt 1)) (ELit (LInt 3))))) (EApp (EVar "entries") (EApp (EApp (EVar "countBy") (ELam ((PVar "x")) (EBinOp "%" (EVar "x") (ELit (LInt 2))))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)))))))
(DTest false "groupByKey of an empty list is empty" (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EVar "entries") (EApp (EApp (EVar "groupByKey") (ELam ((PVar "x")) (EVar "x"))) (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))))))
(DTest false "groupByKey keeps input order inside a group" (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 0)) (EListLit (ELit (LInt 4)) (ELit (LInt 2)) (ELit (LInt 6)))) (ETuple (ELit (LInt 1)) (EListLit (ELit (LInt 5)) (ELit (LInt 1)) (ELit (LInt 3)))))) (EApp (EVar "entries") (EApp (EApp (EVar "groupByKey") (ELam ((PVar "x")) (EBinOp "%" (EVar "x") (ELit (LInt 2))))) (EListLit (ELit (LInt 5)) (ELit (LInt 4)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 6)))))))
(DTest false "groupByKey on a long list stays linear and ordered" (EBlock (DoLet false false (PVar "xs") (ERangeList (ELit (LInt 1)) (ELit (LInt 20000)) true)) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 0)) (ELit (LInt 10000))) (ETuple (ELit (LInt 1)) (ELit (LInt 10000))))) (EApp (EVar "entries") (EApp (EApp (EMethodRef "map") (EMethodRef "length")) (EApp (EApp (EVar "groupByKey") (ELam ((PVar "x")) (EBinOp "%" (EVar "x") (ELit (LInt 2))))) (EVar "xs"))))))))
(DTest false "Hashable Map: equal maps built in different orders hash equal" (EApp (EApp (EVar "expectEqual") (EApp (EMethodRef "hash") (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10))) (ETuple (ELit (LInt 2)) (ELit (LInt 20))) (ETuple (ELit (LInt 3)) (ELit (LInt 30))))))) (EApp (EMethodRef "hash") (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 3)) (ELit (LInt 30))) (ETuple (ELit (LInt 1)) (ELit (LInt 10))) (ETuple (ELit (LInt 2)) (ELit (LInt 20))))))))
(DTest false "Hashable Map: different values hash differently" (EApp (EApp (EVar "expectNotEqual") (EApp (EMethodRef "hash") (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10))))))) (EApp (EMethodRef "hash") (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 11))))))))
(DTest false "Hashable Map: a Map is a usable HashMap key" (EBlock (DoLet false false (PVar "k") (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LString "a"))) (ETuple (ELit (LInt 2)) (ELit (LString "b")))))) (DoLet false false (PVar "t") (EApp (EVar "HM.fromList") (EListLit (ETuple (EVar "k") (ELit (LInt 7)))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 7)))) (EApp (EApp (EVar "HM.get") (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 2)) (ELit (LString "b"))) (ETuple (ELit (LInt 1)) (ELit (LString "a")))))) (EVar "t"))))))
(DProp false "foldUntil on a Map calls f on what foldUntil on its toList calls f on" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "limit" (TyCon "Int"))) (EBlock (DoLet false false (PVar "m") (EApp (EVar "M.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (ETuple (EVar "x") (EBinOp "*" (EVar "x") (ELit (LInt 2)))))) (EVar "xs")))) (DoLet false false (PVar "seenReal") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "seenModel") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "stepWith") (ELam ((PVar "seen") (PVar "acc") (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "seen")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "seen"))))) (DoExpr (EIf (EBinOp ">" (EBinOp "+" (EVar "acc") (EVar "x")) (EVar "limit")) (EApp (EVar "Break") (EBinOp "+" (EBinOp "*" (EVar "acc") (ELit (LInt 1000))) (EVar "x"))) (EApp (EVar "Continue") (EBinOp "+" (EVar "acc") (EVar "x")))))))) (DoLet false false (PVar "real") (EApp (EApp (EApp (EMethodRef "foldUntil") (EApp (EVar "stepWith") (EVar "seenReal"))) (ELit (LInt 0))) (EVar "m"))) (DoLet false false (PVar "model") (EApp (EApp (EApp (EMethodRef "foldUntil") (EApp (EVar "stepWith") (EVar "seenModel"))) (ELit (LInt 0))) (EApp (EMethodRef "toList") (EVar "m")))) (DoExpr (EBinOp "&&" (EBinOp "==" (EVar "real") (EVar "model")) (EBinOp "==" (EUnOp "!" (EVar "seenReal")) (EUnOp "!" (EVar "seenModel")))))))
(DTest false "foldUntil on a Map that breaks at the first element visits exactly one" (EBlock (DoLet false false (PVar "m") (EAnnot (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 3)) (ELit (LInt 30))) (ETuple (ELit (LInt 1)) (ELit (LInt 10))) (ETuple (ELit (LInt 2)) (ELit (LInt 20))))) (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int")))) (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "breakFirst") (ELam (PWild (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "seen")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "seen"))))) (DoExpr (EApp (EVar "Break") (EVar "x")))))) (DoLet false false (PVar "result") (EApp (EApp (EApp (EMethodRef "foldUntil") (EVar "breakFirst")) (ELit (LInt 0))) (EVar "m"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 10)) (EListLit (ELit (LInt 10))))) (ETuple (EVar "result") (EUnOp "!" (EVar "seen")))))))
(DTest false "any on a Map that hits at position 1 allocates the same at 10 and 10,000 elements" (EBlock (DoLet false false (PVar "cost") (ELam ((PVar "n")) (EBlock (DoLet false false (PVar "m") (EAnnot (EApp (EVar "M.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (ETuple (EVar "x") (EVar "x")))) (ERangeList (ELit (LInt 0)) (EVar "n") true))) (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int")))) (DoLet false false (PVar "before") (EApp (EVar "allocBytes") (ELit LUnit))) (DoLet false false (PVar "hit") (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LInt 0))))) (EVar "m"))) (DoExpr (ETuple (EVar "hit") (EBinOp "-" (EApp (EVar "allocBytes") (ELit LUnit)) (EVar "before"))))))) (DoLet false false (PTuple (PVar "smallHit") (PVar "small")) (EApp (EVar "cost") (ELit (LInt 10)))) (DoLet false false (PTuple (PVar "largeHit") (PVar "large")) (EApp (EVar "cost") (ELit (LInt 10000)))) (DoExpr (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "small hit")) (EApp (EVar "expectTrue") (EVar "smallHit"))) (ETuple (ELit (LString "large hit")) (EApp (EVar "expectTrue") (EVar "largeHit"))) (ETuple (ELit (LString "at most 128 KiB more than the small map")) (EApp (EApp (EVar "expectAtMost") (EBinOp "+" (EVar "small") (EVar "allocSlackBytes"))) (EVar "large"))))))))
(DTest false "foldUntil on an empty Map is the seed" (EApp (EApp (EVar "expectEqual") (ELit (LInt 7))) (EApp (EApp (EApp (EMethodRef "foldUntil") (ELam (PWild (PVar "x")) (EApp (EVar "Break") (EVar "x")))) (ELit (LInt 7))) (EApp (EVar "M.fromList") (EAnnot (EListLit) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))))))
