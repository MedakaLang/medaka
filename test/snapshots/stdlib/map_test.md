# META
source_lines=270
stages=DESUGAR,MARK
# SOURCE
-- Tests for `countBy`, `groupByKey` and the `Foldable` `foldUntil` in `stdlib/map.mdk`.

import list.{reverse}
import map.{countBy, entries, groupByKey}
import test.{expectAll, expectEqual, expectNotEqual}
import map as M
import hash_map as HM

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

test "foldUntil on an empty Map is the seed" =
  expectEqual
    7
    (foldUntil (_ x => Break x) 7 (M.fromList ([] : List (Int, Int))))

-- # Walk order

-- Each walker calls its function once per entry, in ascending key order, for
-- any shape of the map. The rows record the visit order in a Ref; the result
-- is read first, so the walk has run by the time the Ref is read.

ascendingFive : M.Map Int Int
ascendingFive = M.fromList [(1, 1), (2, 2), (3, 3), (4, 4), (5, 5)]

ascendingSeven : M.Map Int Int
ascendingSeven =
  M.fromList [(1, 1), (2, 2), (3, 3), (4, 4), (5, 5), (6, 6), (7, 7)]

-- The same entries inserted one at a time, so the tree's shape differs.
shuffledSeven : M.Map Int Int
shuffledSeven =
  fold
    (m k => M.set k k m)
    (M.fromList ([] : List (Int, Int)))
    [4, 2, 6, 1, 3, 5, 7]

test "shuffledSeven holds the same entries as ascendingSeven" =
  expectEqual (M.entries ascendingSeven) (M.entries shuffledSeven)

test "mapWithKey calls the function once per entry in ascending key order" =
  let visits : Ref (List Int) = Ref []
  let out =
    M.mapWithKey
      (k v =>
        visits := k :: !visits
        k * 10 + v)
      ascendingFive
  expectAll [
    expectEqual [(1, 11), (2, 22), (3, 33), (4, 44), (5, 55)] (M.entries out),
    expectEqual [1, 2, 3, 4, 5] (reverse !visits),
  ]

test "mapWithKey walks two shapes of one map in ascending key order" =
  let visitsA : Ref (List Int) = Ref []
  let visitsB : Ref (List Int) = Ref []
  let outA =
    M.mapWithKey
      (k v =>
        visitsA := k :: !visitsA
        v)
      ascendingSeven
  let outB =
    M.mapWithKey
      (k v =>
        visitsB := k :: !visitsB
        v)
      shuffledSeven
  expectAll [
    expectEqual (M.entries ascendingSeven) (M.entries outA),
    expectEqual (M.entries ascendingSeven) (M.entries outB),
    expectEqual [1..=7] (reverse !visitsA),
    expectEqual [1..=7] (reverse !visitsB),
  ]

test "filterWithKey calls the predicate once per entry in ascending key order" =
  let visits : Ref (List Int) = Ref []
  let out =
    M.filterWithKey
      (k _ =>
        visits := k :: !visits
        k % 2 == 1)
      ascendingFive
  expectAll [
    expectEqual [(1, 1), (3, 3), (5, 5)] (M.entries out),
    expectEqual [1, 2, 3, 4, 5] (reverse !visits),
  ]

test "filterWithKey walks two shapes of one map in ascending key order" =
  let visitsA : Ref (List Int) = Ref []
  let visitsB : Ref (List Int) = Ref []
  let outA =
    M.filterWithKey
      (k _ =>
        visitsA := k :: !visitsA
        k % 2 == 1)
      ascendingSeven
  let outB =
    M.filterWithKey
      (k _ =>
        visitsB := k :: !visitsB
        k % 2 == 1)
      shuffledSeven
  expectAll [
    expectEqual [(1, 1), (3, 3), (5, 5), (7, 7)] (M.entries outA),
    expectEqual (M.entries outA) (M.entries outB),
    expectEqual [1..=7] (reverse !visitsA),
    expectEqual [1..=7] (reverse !visitsB),
  ]

test "map calls the function once per value in ascending key order" =
  let visits : Ref (List Int) = Ref []
  let out =
    map
      (v =>
        visits := v :: !visits
        v * 10)
      ascendingFive
  expectAll [
    expectEqual [(1, 10), (2, 20), (3, 30), (4, 40), (5, 50)] (M.entries out),
    expectEqual [1, 2, 3, 4, 5] (reverse !visits),
  ]

test "map walks two shapes of one map in ascending key order" =
  let visitsA : Ref (List Int) = Ref []
  let visitsB : Ref (List Int) = Ref []
  let outA =
    map
      (v =>
        visitsA := v :: !visitsA
        v * 10)
      ascendingSeven
  let outB =
    map
      (v =>
        visitsB := v :: !visitsB
        v * 10)
      shuffledSeven
  expectAll [
    expectEqual
      [(1, 10), (2, 20), (3, 30), (4, 40), (5, 50), (6, 60), (7, 70)]
      (M.entries outA),
    expectEqual (M.entries outA) (M.entries outB),
    expectEqual [1..=7] (reverse !visitsA),
    expectEqual [1..=7] (reverse !visitsB),
  ]

test "filterMap calls the function once per value in ascending key order" =
  let visits : Ref (List Int) = Ref []
  let out =
    filterMap
      (v =>
        visits := v :: !visits
        if isEven v then Some (v * 10) else None)
      ascendingFive
  expectAll [
    expectEqual [(2, 20), (4, 40)] (M.entries out),
    expectEqual [1, 2, 3, 4, 5] (reverse !visits),
  ]

test "filterMap walks two shapes of one map in ascending key order" =
  let visitsA : Ref (List Int) = Ref []
  let visitsB : Ref (List Int) = Ref []
  let outA =
    filterMap
      (v =>
        visitsA := v :: !visitsA
        if isEven v then Some (v * 10) else None)
      ascendingSeven
  let outB =
    filterMap
      (v =>
        visitsB := v :: !visitsB
        if isEven v then Some (v * 10) else None)
      shuffledSeven
  expectAll [
    expectEqual [(2, 20), (4, 40), (6, 60)] (M.entries outA),
    expectEqual (M.entries outA) (M.entries outB),
    expectEqual [1..=7] (reverse !visitsA),
    expectEqual [1..=7] (reverse !visitsB),
  ]

test "filter calls the predicate once per value in ascending key order" =
  let visits : Ref (List Int) = Ref []
  let out =
    filter
      (v =>
        visits := v :: !visits
        v > 2)
      ascendingFive
  expectAll [
    expectEqual [(3, 3), (4, 4), (5, 5)] (M.entries out),
    expectEqual [1, 2, 3, 4, 5] (reverse !visits),
  ]

test "filter walks two shapes of one map in ascending key order" =
  let visitsA : Ref (List Int) = Ref []
  let visitsB : Ref (List Int) = Ref []
  let outA =
    filter
      (v =>
        visitsA := v :: !visitsA
        v > 2)
      ascendingSeven
  let outB =
    filter
      (v =>
        visitsB := v :: !visitsB
        v > 2)
      shuffledSeven
  expectAll [
    expectEqual [(3, 3), (4, 4), (5, 5), (6, 6), (7, 7)] (M.entries outA),
    expectEqual (M.entries outA) (M.entries outB),
    expectEqual [1..=7] (reverse !visitsA),
    expectEqual [1..=7] (reverse !visitsB),
  ]
# DESUGAR
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseGroup ("map") ((mem "countBy" false) (mem "entries" false) (mem "groupByKey" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false) (mem "expectNotEqual" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseAlias ("hash_map") "HM"))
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
(DTest false "foldUntil on an empty Map is the seed" (EApp (EApp (EVar "expectEqual") (ELit (LInt 7))) (EApp (EApp (EApp (EVar "foldUntil") (ELam (PWild (PVar "x")) (EApp (EVar "Break") (EVar "x")))) (ELit (LInt 7))) (EApp (EVar "M.fromList") (EAnnot (EListLit) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))))))
(DTypeSig false "ascendingFive" (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int")))
(DFunDef false "ascendingFive" () (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 1))) (ETuple (ELit (LInt 2)) (ELit (LInt 2))) (ETuple (ELit (LInt 3)) (ELit (LInt 3))) (ETuple (ELit (LInt 4)) (ELit (LInt 4))) (ETuple (ELit (LInt 5)) (ELit (LInt 5))))))
(DTypeSig false "ascendingSeven" (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int")))
(DFunDef false "ascendingSeven" () (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 1))) (ETuple (ELit (LInt 2)) (ELit (LInt 2))) (ETuple (ELit (LInt 3)) (ELit (LInt 3))) (ETuple (ELit (LInt 4)) (ELit (LInt 4))) (ETuple (ELit (LInt 5)) (ELit (LInt 5))) (ETuple (ELit (LInt 6)) (ELit (LInt 6))) (ETuple (ELit (LInt 7)) (ELit (LInt 7))))))
(DTypeSig false "shuffledSeven" (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int")))
(DFunDef false "shuffledSeven" () (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PVar "k")) (EApp (EApp (EApp (EVar "M.set") (EVar "k")) (EVar "k")) (EVar "m")))) (EApp (EVar "M.fromList") (EAnnot (EListLit) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))))) (EListLit (ELit (LInt 4)) (ELit (LInt 2)) (ELit (LInt 6)) (ELit (LInt 1)) (ELit (LInt 3)) (ELit (LInt 5)) (ELit (LInt 7)))))
(DTest false "shuffledSeven holds the same entries as ascendingSeven" (EApp (EApp (EVar "expectEqual") (EApp (EVar "M.entries") (EVar "ascendingSeven"))) (EApp (EVar "M.entries") (EVar "shuffledSeven"))))
(DTest false "mapWithKey calls the function once per entry in ascending key order" (EBlock (DoLet false false (PVar "visits") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "out") (EApp (EApp (EVar "M.mapWithKey") (ELam ((PVar "k") (PVar "v")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "visits")) (EBinOp "::" (EVar "k") (EUnOp "!" (EVar "visits"))))) (DoExpr (EBinOp "+" (EBinOp "*" (EVar "k") (ELit (LInt 10))) (EVar "v")))))) (EVar "ascendingFive"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 11))) (ETuple (ELit (LInt 2)) (ELit (LInt 22))) (ETuple (ELit (LInt 3)) (ELit (LInt 33))) (ETuple (ELit (LInt 4)) (ELit (LInt 44))) (ETuple (ELit (LInt 5)) (ELit (LInt 55))))) (EApp (EVar "M.entries") (EVar "out"))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)))) (EApp (EVar "reverse") (EUnOp "!" (EVar "visits")))))))))
(DTest false "mapWithKey walks two shapes of one map in ascending key order" (EBlock (DoLet false false (PVar "visitsA") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "visitsB") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "outA") (EApp (EApp (EVar "M.mapWithKey") (ELam ((PVar "k") (PVar "v")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "visitsA")) (EBinOp "::" (EVar "k") (EUnOp "!" (EVar "visitsA"))))) (DoExpr (EVar "v"))))) (EVar "ascendingSeven"))) (DoLet false false (PVar "outB") (EApp (EApp (EVar "M.mapWithKey") (ELam ((PVar "k") (PVar "v")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "visitsB")) (EBinOp "::" (EVar "k") (EUnOp "!" (EVar "visitsB"))))) (DoExpr (EVar "v"))))) (EVar "shuffledSeven"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "M.entries") (EVar "ascendingSeven"))) (EApp (EVar "M.entries") (EVar "outA"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "M.entries") (EVar "ascendingSeven"))) (EApp (EVar "M.entries") (EVar "outB"))) (EApp (EApp (EVar "expectEqual") (ERangeList (ELit (LInt 1)) (ELit (LInt 7)) true)) (EApp (EVar "reverse") (EUnOp "!" (EVar "visitsA")))) (EApp (EApp (EVar "expectEqual") (ERangeList (ELit (LInt 1)) (ELit (LInt 7)) true)) (EApp (EVar "reverse") (EUnOp "!" (EVar "visitsB")))))))))
(DTest false "filterWithKey calls the predicate once per entry in ascending key order" (EBlock (DoLet false false (PVar "visits") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "out") (EApp (EApp (EVar "M.filterWithKey") (ELam ((PVar "k") PWild) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "visits")) (EBinOp "::" (EVar "k") (EUnOp "!" (EVar "visits"))))) (DoExpr (EBinOp "==" (EBinOp "%" (EVar "k") (ELit (LInt 2))) (ELit (LInt 1))))))) (EVar "ascendingFive"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 1))) (ETuple (ELit (LInt 3)) (ELit (LInt 3))) (ETuple (ELit (LInt 5)) (ELit (LInt 5))))) (EApp (EVar "M.entries") (EVar "out"))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)))) (EApp (EVar "reverse") (EUnOp "!" (EVar "visits")))))))))
(DTest false "filterWithKey walks two shapes of one map in ascending key order" (EBlock (DoLet false false (PVar "visitsA") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "visitsB") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "outA") (EApp (EApp (EVar "M.filterWithKey") (ELam ((PVar "k") PWild) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "visitsA")) (EBinOp "::" (EVar "k") (EUnOp "!" (EVar "visitsA"))))) (DoExpr (EBinOp "==" (EBinOp "%" (EVar "k") (ELit (LInt 2))) (ELit (LInt 1))))))) (EVar "ascendingSeven"))) (DoLet false false (PVar "outB") (EApp (EApp (EVar "M.filterWithKey") (ELam ((PVar "k") PWild) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "visitsB")) (EBinOp "::" (EVar "k") (EUnOp "!" (EVar "visitsB"))))) (DoExpr (EBinOp "==" (EBinOp "%" (EVar "k") (ELit (LInt 2))) (ELit (LInt 1))))))) (EVar "shuffledSeven"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 1))) (ETuple (ELit (LInt 3)) (ELit (LInt 3))) (ETuple (ELit (LInt 5)) (ELit (LInt 5))) (ETuple (ELit (LInt 7)) (ELit (LInt 7))))) (EApp (EVar "M.entries") (EVar "outA"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "M.entries") (EVar "outA"))) (EApp (EVar "M.entries") (EVar "outB"))) (EApp (EApp (EVar "expectEqual") (ERangeList (ELit (LInt 1)) (ELit (LInt 7)) true)) (EApp (EVar "reverse") (EUnOp "!" (EVar "visitsA")))) (EApp (EApp (EVar "expectEqual") (ERangeList (ELit (LInt 1)) (ELit (LInt 7)) true)) (EApp (EVar "reverse") (EUnOp "!" (EVar "visitsB")))))))))
(DTest false "map calls the function once per value in ascending key order" (EBlock (DoLet false false (PVar "visits") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "out") (EApp (EApp (EVar "map") (ELam ((PVar "v")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "visits")) (EBinOp "::" (EVar "v") (EUnOp "!" (EVar "visits"))))) (DoExpr (EBinOp "*" (EVar "v") (ELit (LInt 10))))))) (EVar "ascendingFive"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10))) (ETuple (ELit (LInt 2)) (ELit (LInt 20))) (ETuple (ELit (LInt 3)) (ELit (LInt 30))) (ETuple (ELit (LInt 4)) (ELit (LInt 40))) (ETuple (ELit (LInt 5)) (ELit (LInt 50))))) (EApp (EVar "M.entries") (EVar "out"))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)))) (EApp (EVar "reverse") (EUnOp "!" (EVar "visits")))))))))
(DTest false "map walks two shapes of one map in ascending key order" (EBlock (DoLet false false (PVar "visitsA") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "visitsB") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "outA") (EApp (EApp (EVar "map") (ELam ((PVar "v")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "visitsA")) (EBinOp "::" (EVar "v") (EUnOp "!" (EVar "visitsA"))))) (DoExpr (EBinOp "*" (EVar "v") (ELit (LInt 10))))))) (EVar "ascendingSeven"))) (DoLet false false (PVar "outB") (EApp (EApp (EVar "map") (ELam ((PVar "v")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "visitsB")) (EBinOp "::" (EVar "v") (EUnOp "!" (EVar "visitsB"))))) (DoExpr (EBinOp "*" (EVar "v") (ELit (LInt 10))))))) (EVar "shuffledSeven"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10))) (ETuple (ELit (LInt 2)) (ELit (LInt 20))) (ETuple (ELit (LInt 3)) (ELit (LInt 30))) (ETuple (ELit (LInt 4)) (ELit (LInt 40))) (ETuple (ELit (LInt 5)) (ELit (LInt 50))) (ETuple (ELit (LInt 6)) (ELit (LInt 60))) (ETuple (ELit (LInt 7)) (ELit (LInt 70))))) (EApp (EVar "M.entries") (EVar "outA"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "M.entries") (EVar "outA"))) (EApp (EVar "M.entries") (EVar "outB"))) (EApp (EApp (EVar "expectEqual") (ERangeList (ELit (LInt 1)) (ELit (LInt 7)) true)) (EApp (EVar "reverse") (EUnOp "!" (EVar "visitsA")))) (EApp (EApp (EVar "expectEqual") (ERangeList (ELit (LInt 1)) (ELit (LInt 7)) true)) (EApp (EVar "reverse") (EUnOp "!" (EVar "visitsB")))))))))
(DTest false "filterMap calls the function once per value in ascending key order" (EBlock (DoLet false false (PVar "visits") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "out") (EApp (EApp (EVar "filterMap") (ELam ((PVar "v")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "visits")) (EBinOp "::" (EVar "v") (EUnOp "!" (EVar "visits"))))) (DoExpr (EIf (EApp (EVar "isEven") (EVar "v")) (EApp (EVar "Some") (EBinOp "*" (EVar "v") (ELit (LInt 10)))) (EVar "None")))))) (EVar "ascendingFive"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 2)) (ELit (LInt 20))) (ETuple (ELit (LInt 4)) (ELit (LInt 40))))) (EApp (EVar "M.entries") (EVar "out"))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)))) (EApp (EVar "reverse") (EUnOp "!" (EVar "visits")))))))))
(DTest false "filterMap walks two shapes of one map in ascending key order" (EBlock (DoLet false false (PVar "visitsA") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "visitsB") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "outA") (EApp (EApp (EVar "filterMap") (ELam ((PVar "v")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "visitsA")) (EBinOp "::" (EVar "v") (EUnOp "!" (EVar "visitsA"))))) (DoExpr (EIf (EApp (EVar "isEven") (EVar "v")) (EApp (EVar "Some") (EBinOp "*" (EVar "v") (ELit (LInt 10)))) (EVar "None")))))) (EVar "ascendingSeven"))) (DoLet false false (PVar "outB") (EApp (EApp (EVar "filterMap") (ELam ((PVar "v")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "visitsB")) (EBinOp "::" (EVar "v") (EUnOp "!" (EVar "visitsB"))))) (DoExpr (EIf (EApp (EVar "isEven") (EVar "v")) (EApp (EVar "Some") (EBinOp "*" (EVar "v") (ELit (LInt 10)))) (EVar "None")))))) (EVar "shuffledSeven"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 2)) (ELit (LInt 20))) (ETuple (ELit (LInt 4)) (ELit (LInt 40))) (ETuple (ELit (LInt 6)) (ELit (LInt 60))))) (EApp (EVar "M.entries") (EVar "outA"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "M.entries") (EVar "outA"))) (EApp (EVar "M.entries") (EVar "outB"))) (EApp (EApp (EVar "expectEqual") (ERangeList (ELit (LInt 1)) (ELit (LInt 7)) true)) (EApp (EVar "reverse") (EUnOp "!" (EVar "visitsA")))) (EApp (EApp (EVar "expectEqual") (ERangeList (ELit (LInt 1)) (ELit (LInt 7)) true)) (EApp (EVar "reverse") (EUnOp "!" (EVar "visitsB")))))))))
(DTest false "filter calls the predicate once per value in ascending key order" (EBlock (DoLet false false (PVar "visits") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "out") (EApp (EApp (EVar "filter") (ELam ((PVar "v")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "visits")) (EBinOp "::" (EVar "v") (EUnOp "!" (EVar "visits"))))) (DoExpr (EBinOp ">" (EVar "v") (ELit (LInt 2))))))) (EVar "ascendingFive"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 3)) (ELit (LInt 3))) (ETuple (ELit (LInt 4)) (ELit (LInt 4))) (ETuple (ELit (LInt 5)) (ELit (LInt 5))))) (EApp (EVar "M.entries") (EVar "out"))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)))) (EApp (EVar "reverse") (EUnOp "!" (EVar "visits")))))))))
(DTest false "filter walks two shapes of one map in ascending key order" (EBlock (DoLet false false (PVar "visitsA") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "visitsB") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "outA") (EApp (EApp (EVar "filter") (ELam ((PVar "v")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "visitsA")) (EBinOp "::" (EVar "v") (EUnOp "!" (EVar "visitsA"))))) (DoExpr (EBinOp ">" (EVar "v") (ELit (LInt 2))))))) (EVar "ascendingSeven"))) (DoLet false false (PVar "outB") (EApp (EApp (EVar "filter") (ELam ((PVar "v")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "visitsB")) (EBinOp "::" (EVar "v") (EUnOp "!" (EVar "visitsB"))))) (DoExpr (EBinOp ">" (EVar "v") (ELit (LInt 2))))))) (EVar "shuffledSeven"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 3)) (ELit (LInt 3))) (ETuple (ELit (LInt 4)) (ELit (LInt 4))) (ETuple (ELit (LInt 5)) (ELit (LInt 5))) (ETuple (ELit (LInt 6)) (ELit (LInt 6))) (ETuple (ELit (LInt 7)) (ELit (LInt 7))))) (EApp (EVar "M.entries") (EVar "outA"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "M.entries") (EVar "outA"))) (EApp (EVar "M.entries") (EVar "outB"))) (EApp (EApp (EVar "expectEqual") (ERangeList (ELit (LInt 1)) (ELit (LInt 7)) true)) (EApp (EVar "reverse") (EUnOp "!" (EVar "visitsA")))) (EApp (EApp (EVar "expectEqual") (ERangeList (ELit (LInt 1)) (ELit (LInt 7)) true)) (EApp (EVar "reverse") (EUnOp "!" (EVar "visitsB")))))))))
# MARK
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseGroup ("map") ((mem "countBy" false) (mem "entries" false) (mem "groupByKey" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false) (mem "expectNotEqual" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseAlias ("hash_map") "HM"))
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
(DTest false "foldUntil on an empty Map is the seed" (EApp (EApp (EVar "expectEqual") (ELit (LInt 7))) (EApp (EApp (EApp (EMethodRef "foldUntil") (ELam (PWild (PVar "x")) (EApp (EVar "Break") (EVar "x")))) (ELit (LInt 7))) (EApp (EVar "M.fromList") (EAnnot (EListLit) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))))))
(DTypeSig false "ascendingFive" (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int")))
(DFunDef false "ascendingFive" () (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 1))) (ETuple (ELit (LInt 2)) (ELit (LInt 2))) (ETuple (ELit (LInt 3)) (ELit (LInt 3))) (ETuple (ELit (LInt 4)) (ELit (LInt 4))) (ETuple (ELit (LInt 5)) (ELit (LInt 5))))))
(DTypeSig false "ascendingSeven" (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int")))
(DFunDef false "ascendingSeven" () (EApp (EVar "M.fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 1))) (ETuple (ELit (LInt 2)) (ELit (LInt 2))) (ETuple (ELit (LInt 3)) (ELit (LInt 3))) (ETuple (ELit (LInt 4)) (ELit (LInt 4))) (ETuple (ELit (LInt 5)) (ELit (LInt 5))) (ETuple (ELit (LInt 6)) (ELit (LInt 6))) (ETuple (ELit (LInt 7)) (ELit (LInt 7))))))
(DTypeSig false "shuffledSeven" (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int")))
(DFunDef false "shuffledSeven" () (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PVar "k")) (EApp (EApp (EApp (EVar "M.set") (EVar "k")) (EVar "k")) (EVar "m")))) (EApp (EVar "M.fromList") (EAnnot (EListLit) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))))) (EListLit (ELit (LInt 4)) (ELit (LInt 2)) (ELit (LInt 6)) (ELit (LInt 1)) (ELit (LInt 3)) (ELit (LInt 5)) (ELit (LInt 7)))))
(DTest false "shuffledSeven holds the same entries as ascendingSeven" (EApp (EApp (EVar "expectEqual") (EApp (EVar "M.entries") (EVar "ascendingSeven"))) (EApp (EVar "M.entries") (EVar "shuffledSeven"))))
(DTest false "mapWithKey calls the function once per entry in ascending key order" (EBlock (DoLet false false (PVar "visits") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "out") (EApp (EApp (EVar "M.mapWithKey") (ELam ((PVar "k") (PVar "v")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "visits")) (EBinOp "::" (EVar "k") (EUnOp "!" (EVar "visits"))))) (DoExpr (EBinOp "+" (EBinOp "*" (EVar "k") (ELit (LInt 10))) (EVar "v")))))) (EVar "ascendingFive"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 11))) (ETuple (ELit (LInt 2)) (ELit (LInt 22))) (ETuple (ELit (LInt 3)) (ELit (LInt 33))) (ETuple (ELit (LInt 4)) (ELit (LInt 44))) (ETuple (ELit (LInt 5)) (ELit (LInt 55))))) (EApp (EVar "M.entries") (EVar "out"))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)))) (EApp (EVar "reverse") (EUnOp "!" (EVar "visits")))))))))
(DTest false "mapWithKey walks two shapes of one map in ascending key order" (EBlock (DoLet false false (PVar "visitsA") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "visitsB") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "outA") (EApp (EApp (EVar "M.mapWithKey") (ELam ((PVar "k") (PVar "v")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "visitsA")) (EBinOp "::" (EVar "k") (EUnOp "!" (EVar "visitsA"))))) (DoExpr (EVar "v"))))) (EVar "ascendingSeven"))) (DoLet false false (PVar "outB") (EApp (EApp (EVar "M.mapWithKey") (ELam ((PVar "k") (PVar "v")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "visitsB")) (EBinOp "::" (EVar "k") (EUnOp "!" (EVar "visitsB"))))) (DoExpr (EVar "v"))))) (EVar "shuffledSeven"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "M.entries") (EVar "ascendingSeven"))) (EApp (EVar "M.entries") (EVar "outA"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "M.entries") (EVar "ascendingSeven"))) (EApp (EVar "M.entries") (EVar "outB"))) (EApp (EApp (EVar "expectEqual") (ERangeList (ELit (LInt 1)) (ELit (LInt 7)) true)) (EApp (EVar "reverse") (EUnOp "!" (EVar "visitsA")))) (EApp (EApp (EVar "expectEqual") (ERangeList (ELit (LInt 1)) (ELit (LInt 7)) true)) (EApp (EVar "reverse") (EUnOp "!" (EVar "visitsB")))))))))
(DTest false "filterWithKey calls the predicate once per entry in ascending key order" (EBlock (DoLet false false (PVar "visits") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "out") (EApp (EApp (EVar "M.filterWithKey") (ELam ((PVar "k") PWild) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "visits")) (EBinOp "::" (EVar "k") (EUnOp "!" (EVar "visits"))))) (DoExpr (EBinOp "==" (EBinOp "%" (EVar "k") (ELit (LInt 2))) (ELit (LInt 1))))))) (EVar "ascendingFive"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 1))) (ETuple (ELit (LInt 3)) (ELit (LInt 3))) (ETuple (ELit (LInt 5)) (ELit (LInt 5))))) (EApp (EVar "M.entries") (EVar "out"))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)))) (EApp (EVar "reverse") (EUnOp "!" (EVar "visits")))))))))
(DTest false "filterWithKey walks two shapes of one map in ascending key order" (EBlock (DoLet false false (PVar "visitsA") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "visitsB") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "outA") (EApp (EApp (EVar "M.filterWithKey") (ELam ((PVar "k") PWild) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "visitsA")) (EBinOp "::" (EVar "k") (EUnOp "!" (EVar "visitsA"))))) (DoExpr (EBinOp "==" (EBinOp "%" (EVar "k") (ELit (LInt 2))) (ELit (LInt 1))))))) (EVar "ascendingSeven"))) (DoLet false false (PVar "outB") (EApp (EApp (EVar "M.filterWithKey") (ELam ((PVar "k") PWild) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "visitsB")) (EBinOp "::" (EVar "k") (EUnOp "!" (EVar "visitsB"))))) (DoExpr (EBinOp "==" (EBinOp "%" (EVar "k") (ELit (LInt 2))) (ELit (LInt 1))))))) (EVar "shuffledSeven"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 1))) (ETuple (ELit (LInt 3)) (ELit (LInt 3))) (ETuple (ELit (LInt 5)) (ELit (LInt 5))) (ETuple (ELit (LInt 7)) (ELit (LInt 7))))) (EApp (EVar "M.entries") (EVar "outA"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "M.entries") (EVar "outA"))) (EApp (EVar "M.entries") (EVar "outB"))) (EApp (EApp (EVar "expectEqual") (ERangeList (ELit (LInt 1)) (ELit (LInt 7)) true)) (EApp (EVar "reverse") (EUnOp "!" (EVar "visitsA")))) (EApp (EApp (EVar "expectEqual") (ERangeList (ELit (LInt 1)) (ELit (LInt 7)) true)) (EApp (EVar "reverse") (EUnOp "!" (EVar "visitsB")))))))))
(DTest false "map calls the function once per value in ascending key order" (EBlock (DoLet false false (PVar "visits") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "out") (EApp (EApp (EMethodRef "map") (ELam ((PVar "v")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "visits")) (EBinOp "::" (EVar "v") (EUnOp "!" (EVar "visits"))))) (DoExpr (EBinOp "*" (EVar "v") (ELit (LInt 10))))))) (EVar "ascendingFive"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10))) (ETuple (ELit (LInt 2)) (ELit (LInt 20))) (ETuple (ELit (LInt 3)) (ELit (LInt 30))) (ETuple (ELit (LInt 4)) (ELit (LInt 40))) (ETuple (ELit (LInt 5)) (ELit (LInt 50))))) (EApp (EVar "M.entries") (EVar "out"))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)))) (EApp (EVar "reverse") (EUnOp "!" (EVar "visits")))))))))
(DTest false "map walks two shapes of one map in ascending key order" (EBlock (DoLet false false (PVar "visitsA") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "visitsB") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "outA") (EApp (EApp (EMethodRef "map") (ELam ((PVar "v")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "visitsA")) (EBinOp "::" (EVar "v") (EUnOp "!" (EVar "visitsA"))))) (DoExpr (EBinOp "*" (EVar "v") (ELit (LInt 10))))))) (EVar "ascendingSeven"))) (DoLet false false (PVar "outB") (EApp (EApp (EMethodRef "map") (ELam ((PVar "v")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "visitsB")) (EBinOp "::" (EVar "v") (EUnOp "!" (EVar "visitsB"))))) (DoExpr (EBinOp "*" (EVar "v") (ELit (LInt 10))))))) (EVar "shuffledSeven"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10))) (ETuple (ELit (LInt 2)) (ELit (LInt 20))) (ETuple (ELit (LInt 3)) (ELit (LInt 30))) (ETuple (ELit (LInt 4)) (ELit (LInt 40))) (ETuple (ELit (LInt 5)) (ELit (LInt 50))) (ETuple (ELit (LInt 6)) (ELit (LInt 60))) (ETuple (ELit (LInt 7)) (ELit (LInt 70))))) (EApp (EVar "M.entries") (EVar "outA"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "M.entries") (EVar "outA"))) (EApp (EVar "M.entries") (EVar "outB"))) (EApp (EApp (EVar "expectEqual") (ERangeList (ELit (LInt 1)) (ELit (LInt 7)) true)) (EApp (EVar "reverse") (EUnOp "!" (EVar "visitsA")))) (EApp (EApp (EVar "expectEqual") (ERangeList (ELit (LInt 1)) (ELit (LInt 7)) true)) (EApp (EVar "reverse") (EUnOp "!" (EVar "visitsB")))))))))
(DTest false "filterMap calls the function once per value in ascending key order" (EBlock (DoLet false false (PVar "visits") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "out") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "v")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "visits")) (EBinOp "::" (EVar "v") (EUnOp "!" (EVar "visits"))))) (DoExpr (EIf (EApp (EVar "isEven") (EVar "v")) (EApp (EVar "Some") (EBinOp "*" (EVar "v") (ELit (LInt 10)))) (EVar "None")))))) (EVar "ascendingFive"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 2)) (ELit (LInt 20))) (ETuple (ELit (LInt 4)) (ELit (LInt 40))))) (EApp (EVar "M.entries") (EVar "out"))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)))) (EApp (EVar "reverse") (EUnOp "!" (EVar "visits")))))))))
(DTest false "filterMap walks two shapes of one map in ascending key order" (EBlock (DoLet false false (PVar "visitsA") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "visitsB") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "outA") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "v")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "visitsA")) (EBinOp "::" (EVar "v") (EUnOp "!" (EVar "visitsA"))))) (DoExpr (EIf (EApp (EVar "isEven") (EVar "v")) (EApp (EVar "Some") (EBinOp "*" (EVar "v") (ELit (LInt 10)))) (EVar "None")))))) (EVar "ascendingSeven"))) (DoLet false false (PVar "outB") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "v")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "visitsB")) (EBinOp "::" (EVar "v") (EUnOp "!" (EVar "visitsB"))))) (DoExpr (EIf (EApp (EVar "isEven") (EVar "v")) (EApp (EVar "Some") (EBinOp "*" (EVar "v") (ELit (LInt 10)))) (EVar "None")))))) (EVar "shuffledSeven"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 2)) (ELit (LInt 20))) (ETuple (ELit (LInt 4)) (ELit (LInt 40))) (ETuple (ELit (LInt 6)) (ELit (LInt 60))))) (EApp (EVar "M.entries") (EVar "outA"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "M.entries") (EVar "outA"))) (EApp (EVar "M.entries") (EVar "outB"))) (EApp (EApp (EVar "expectEqual") (ERangeList (ELit (LInt 1)) (ELit (LInt 7)) true)) (EApp (EVar "reverse") (EUnOp "!" (EVar "visitsA")))) (EApp (EApp (EVar "expectEqual") (ERangeList (ELit (LInt 1)) (ELit (LInt 7)) true)) (EApp (EVar "reverse") (EUnOp "!" (EVar "visitsB")))))))))
(DTest false "filter calls the predicate once per value in ascending key order" (EBlock (DoLet false false (PVar "visits") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "out") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "v")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "visits")) (EBinOp "::" (EVar "v") (EUnOp "!" (EVar "visits"))))) (DoExpr (EBinOp ">" (EVar "v") (ELit (LInt 2))))))) (EVar "ascendingFive"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 3)) (ELit (LInt 3))) (ETuple (ELit (LInt 4)) (ELit (LInt 4))) (ETuple (ELit (LInt 5)) (ELit (LInt 5))))) (EApp (EVar "M.entries") (EVar "out"))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)))) (EApp (EVar "reverse") (EUnOp "!" (EVar "visits")))))))))
(DTest false "filter walks two shapes of one map in ascending key order" (EBlock (DoLet false false (PVar "visitsA") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "visitsB") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "outA") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "v")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "visitsA")) (EBinOp "::" (EVar "v") (EUnOp "!" (EVar "visitsA"))))) (DoExpr (EBinOp ">" (EVar "v") (ELit (LInt 2))))))) (EVar "ascendingSeven"))) (DoLet false false (PVar "outB") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "v")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "visitsB")) (EBinOp "::" (EVar "v") (EUnOp "!" (EVar "visitsB"))))) (DoExpr (EBinOp ">" (EVar "v") (ELit (LInt 2))))))) (EVar "shuffledSeven"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 3)) (ELit (LInt 3))) (ETuple (ELit (LInt 4)) (ELit (LInt 4))) (ETuple (ELit (LInt 5)) (ELit (LInt 5))) (ETuple (ELit (LInt 6)) (ELit (LInt 6))) (ETuple (ELit (LInt 7)) (ELit (LInt 7))))) (EApp (EVar "M.entries") (EVar "outA"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "M.entries") (EVar "outA"))) (EApp (EVar "M.entries") (EVar "outB"))) (EApp (EApp (EVar "expectEqual") (ERangeList (ELit (LInt 1)) (ELit (LInt 7)) true)) (EApp (EVar "reverse") (EUnOp "!" (EVar "visitsA")))) (EApp (EApp (EVar "expectEqual") (ERangeList (ELit (LInt 1)) (ELit (LInt 7)) true)) (EApp (EVar "reverse") (EUnOp "!" (EVar "visitsB")))))))))
