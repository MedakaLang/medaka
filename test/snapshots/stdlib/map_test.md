# META
source_lines=172
stages=DESUGAR,MARK
# SOURCE
-- Tests for `countBy`, `groupByKey`, the `Hashable` and `Foldable` instances and
-- the visit order of the walkers in `stdlib/map.mdk`.

import list.{reverse}
import map.{countBy, entries, groupByKey}
import test.{Expectation, expectAll, expectEqual, expectNotEqual}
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
-- any shape of the map. A walker row hands the callback a Ref to record the
-- keys it sees; the result is bound first, so the walk has run by the time the
-- Ref is read.

ascending : Int -> M.Map Int Int
ascending n = M.fromList (map (k => (k, k)) [1..=n])

-- The same keys inserted one at a time. For thirteen keys this tree's
-- pre-order differs from `ascending 13`'s, which `fromList` builds balanced.
insertedOneByOne : Int -> M.Map Int Int
insertedOneByOne n =
  fold (m k => M.set k k m) (M.fromList ([] : List (Int, Int))) [1..=n]

type Walker = Ref (List Int) -> M.Map Int Int -> M.Map Int Int

-- The result of the walk and the keys it visited, in visit order.
visiting : Walker -> M.Map Int Int -> (M.Map Int Int, List Int)
visiting walker m =
  let seen : Ref (List Int) = Ref []
  let out = walker seen m
  (out, reverse !seen)

record : Ref (List Int) -> Int -> a -> a
record seen k x =
  seen := k :: !seen
  x

-- The walker run over `ascending 5`: the entries it returns, and that it
-- visited each key once, ascending.
onceEach : Walker -> List (Int, Int) -> Expectation
onceEach walker expected =
  let (out, visited) = visiting walker (ascending 5)
  expectAll [
    expectEqual expected (M.entries out),
    expectEqual [1..=5] visited,
  ]

-- The walker run over two thirteen-entry maps of different tree shape: each
-- visits the keys ascending, and both return the same entries.
twoShapes : Walker -> List (Int, Int) -> Expectation
twoShapes walker expected =
  let (outA, visitedA) = visiting walker (ascending 13)
  let (outB, visitedB) = visiting walker (insertedOneByOne 13)
  expectAll [
    expectEqual expected (M.entries outA),
    expectEqual (M.entries outA) (M.entries outB),
    expectEqual ([1..=13], [1..=13]) (visitedA, visitedB),
  ]

mapWithKeyWalker : Walker
mapWithKeyWalker seen m = M.mapWithKey (k v => record seen k (k * 10 + v)) m

filterWithKeyWalker : Walker
filterWithKeyWalker seen m =
  M.filterWithKey (k _ => record seen k (k % 2 == 1)) m

mapWalker : Walker
mapWalker seen m = map (v => record seen v (v * 10)) m

filterMapWalker : Walker
filterMapWalker seen m =
  filterMap (v => record seen v (if isEven v then Some (v * 10) else None)) m

filterWalker : Walker
filterWalker seen m = filter (v => record seen v (v > 2)) m

test "the two builders hold the same entries" =
  expectEqual (M.entries (ascending 13)) (M.entries (insertedOneByOne 13))

test "mapWithKey calls the function once per entry in ascending key order" =
  onceEach mapWithKeyWalker [(1, 11), (2, 22), (3, 33), (4, 44), (5, 55)]

test "mapWithKey walks two shapes of one map in ascending key order" =
  twoShapes mapWithKeyWalker (map (k => (k, k * 11)) [1..=13])

test "filterWithKey calls the predicate once per entry in ascending key order" =
  onceEach filterWithKeyWalker [(1, 1), (3, 3), (5, 5)]

test "filterWithKey walks two shapes of one map in ascending key order" =
  twoShapes filterWithKeyWalker (map (k => (k, k)) [1, 3, 5, 7, 9, 11, 13])

test "map calls the function once per value in ascending key order" =
  onceEach mapWalker [(1, 10), (2, 20), (3, 30), (4, 40), (5, 50)]

test "map walks two shapes of one map in ascending key order" =
  twoShapes mapWalker (map (k => (k, k * 10)) [1..=13])

test "filterMap calls the function once per value in ascending key order" =
  onceEach filterMapWalker [(2, 20), (4, 40)]

test "filterMap walks two shapes of one map in ascending key order" =
  twoShapes filterMapWalker (map (k => (k, k * 10)) [2, 4, 6, 8, 10, 12])

test "filter calls the predicate once per value in ascending key order" =
  onceEach filterWalker [(3, 3), (4, 4), (5, 5)]

test "filter walks two shapes of one map in ascending key order" =
  twoShapes filterWalker (map (k => (k, k)) [3..=13])
# DESUGAR
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseGroup ("map") ((mem "countBy" false) (mem "entries" false) (mem "groupByKey" false))))
(DUse false (UseGroup ("test") ((mem "Expectation" false) (mem "expectAll" false) (mem "expectEqual" false) (mem "expectNotEqual" false))))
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
(DTypeSig false "ascending" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int"))))
(DFunDef false "ascending" ((PVar "n")) (EApp (EVar "M.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "k")) (ETuple (EVar "k") (EVar "k")))) (ERangeList (ELit (LInt 1)) (EVar "n") true))))
(DTypeSig false "insertedOneByOne" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int"))))
(DFunDef false "insertedOneByOne" ((PVar "n")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PVar "k")) (EApp (EApp (EApp (EVar "M.set") (EVar "k")) (EVar "k")) (EVar "m")))) (EApp (EVar "M.fromList") (EAnnot (EListLit) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))))) (ERangeList (ELit (LInt 1)) (EVar "n") true)))
(DTypeAlias false "Walker" () (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int")) (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int")))))
(DTypeSig false "visiting" (TyFun (TyCon "Walker") (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int")) (TyTuple (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "visiting" ((PVar "walker") (PVar "m")) (EBlock (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "out") (EApp (EApp (EVar "walker") (EVar "seen")) (EVar "m"))) (DoExpr (ETuple (EVar "out") (EApp (EVar "reverse") (EUnOp "!" (EVar "seen")))))))
(DTypeSig false "record" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyCon "Int") (TyFun (TyVar "a") (TyVar "a")))))
(DFunDef false "record" ((PVar "seen") (PVar "k") (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "seen")) (EBinOp "::" (EVar "k") (EUnOp "!" (EVar "seen"))))) (DoExpr (EVar "x"))))
(DTypeSig false "onceEach" (TyFun (TyCon "Walker") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyCon "Expectation"))))
(DFunDef false "onceEach" ((PVar "walker") (PVar "expected")) (EBlock (DoLet false false (PTuple (PVar "out") (PVar "visited")) (EApp (EApp (EVar "visiting") (EVar "walker")) (EApp (EVar "ascending") (ELit (LInt 5))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "expected")) (EApp (EVar "M.entries") (EVar "out"))) (EApp (EApp (EVar "expectEqual") (ERangeList (ELit (LInt 1)) (ELit (LInt 5)) true)) (EVar "visited")))))))
(DTypeSig false "twoShapes" (TyFun (TyCon "Walker") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyCon "Expectation"))))
(DFunDef false "twoShapes" ((PVar "walker") (PVar "expected")) (EBlock (DoLet false false (PTuple (PVar "outA") (PVar "visitedA")) (EApp (EApp (EVar "visiting") (EVar "walker")) (EApp (EVar "ascending") (ELit (LInt 13))))) (DoLet false false (PTuple (PVar "outB") (PVar "visitedB")) (EApp (EApp (EVar "visiting") (EVar "walker")) (EApp (EVar "insertedOneByOne") (ELit (LInt 13))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "expected")) (EApp (EVar "M.entries") (EVar "outA"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "M.entries") (EVar "outA"))) (EApp (EVar "M.entries") (EVar "outB"))) (EApp (EApp (EVar "expectEqual") (ETuple (ERangeList (ELit (LInt 1)) (ELit (LInt 13)) true) (ERangeList (ELit (LInt 1)) (ELit (LInt 13)) true))) (ETuple (EVar "visitedA") (EVar "visitedB"))))))))
(DTypeSig false "mapWithKeyWalker" (TyCon "Walker"))
(DFunDef false "mapWithKeyWalker" ((PVar "seen") (PVar "m")) (EApp (EApp (EVar "M.mapWithKey") (ELam ((PVar "k") (PVar "v")) (EApp (EApp (EApp (EVar "record") (EVar "seen")) (EVar "k")) (EBinOp "+" (EBinOp "*" (EVar "k") (ELit (LInt 10))) (EVar "v"))))) (EVar "m")))
(DTypeSig false "filterWithKeyWalker" (TyCon "Walker"))
(DFunDef false "filterWithKeyWalker" ((PVar "seen") (PVar "m")) (EApp (EApp (EVar "M.filterWithKey") (ELam ((PVar "k") PWild) (EApp (EApp (EApp (EVar "record") (EVar "seen")) (EVar "k")) (EBinOp "==" (EBinOp "%" (EVar "k") (ELit (LInt 2))) (ELit (LInt 1)))))) (EVar "m")))
(DTypeSig false "mapWalker" (TyCon "Walker"))
(DFunDef false "mapWalker" ((PVar "seen") (PVar "m")) (EApp (EApp (EVar "map") (ELam ((PVar "v")) (EApp (EApp (EApp (EVar "record") (EVar "seen")) (EVar "v")) (EBinOp "*" (EVar "v") (ELit (LInt 10)))))) (EVar "m")))
(DTypeSig false "filterMapWalker" (TyCon "Walker"))
(DFunDef false "filterMapWalker" ((PVar "seen") (PVar "m")) (EApp (EApp (EVar "filterMap") (ELam ((PVar "v")) (EApp (EApp (EApp (EVar "record") (EVar "seen")) (EVar "v")) (EIf (EApp (EVar "isEven") (EVar "v")) (EApp (EVar "Some") (EBinOp "*" (EVar "v") (ELit (LInt 10)))) (EVar "None"))))) (EVar "m")))
(DTypeSig false "filterWalker" (TyCon "Walker"))
(DFunDef false "filterWalker" ((PVar "seen") (PVar "m")) (EApp (EApp (EVar "filter") (ELam ((PVar "v")) (EApp (EApp (EApp (EVar "record") (EVar "seen")) (EVar "v")) (EBinOp ">" (EVar "v") (ELit (LInt 2)))))) (EVar "m")))
(DTest false "the two builders hold the same entries" (EApp (EApp (EVar "expectEqual") (EApp (EVar "M.entries") (EApp (EVar "ascending") (ELit (LInt 13))))) (EApp (EVar "M.entries") (EApp (EVar "insertedOneByOne") (ELit (LInt 13))))))
(DTest false "mapWithKey calls the function once per entry in ascending key order" (EApp (EApp (EVar "onceEach") (EVar "mapWithKeyWalker")) (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 11))) (ETuple (ELit (LInt 2)) (ELit (LInt 22))) (ETuple (ELit (LInt 3)) (ELit (LInt 33))) (ETuple (ELit (LInt 4)) (ELit (LInt 44))) (ETuple (ELit (LInt 5)) (ELit (LInt 55))))))
(DTest false "mapWithKey walks two shapes of one map in ascending key order" (EApp (EApp (EVar "twoShapes") (EVar "mapWithKeyWalker")) (EApp (EApp (EVar "map") (ELam ((PVar "k")) (ETuple (EVar "k") (EBinOp "*" (EVar "k") (ELit (LInt 11)))))) (ERangeList (ELit (LInt 1)) (ELit (LInt 13)) true))))
(DTest false "filterWithKey calls the predicate once per entry in ascending key order" (EApp (EApp (EVar "onceEach") (EVar "filterWithKeyWalker")) (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 1))) (ETuple (ELit (LInt 3)) (ELit (LInt 3))) (ETuple (ELit (LInt 5)) (ELit (LInt 5))))))
(DTest false "filterWithKey walks two shapes of one map in ascending key order" (EApp (EApp (EVar "twoShapes") (EVar "filterWithKeyWalker")) (EApp (EApp (EVar "map") (ELam ((PVar "k")) (ETuple (EVar "k") (EVar "k")))) (EListLit (ELit (LInt 1)) (ELit (LInt 3)) (ELit (LInt 5)) (ELit (LInt 7)) (ELit (LInt 9)) (ELit (LInt 11)) (ELit (LInt 13))))))
(DTest false "map calls the function once per value in ascending key order" (EApp (EApp (EVar "onceEach") (EVar "mapWalker")) (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10))) (ETuple (ELit (LInt 2)) (ELit (LInt 20))) (ETuple (ELit (LInt 3)) (ELit (LInt 30))) (ETuple (ELit (LInt 4)) (ELit (LInt 40))) (ETuple (ELit (LInt 5)) (ELit (LInt 50))))))
(DTest false "map walks two shapes of one map in ascending key order" (EApp (EApp (EVar "twoShapes") (EVar "mapWalker")) (EApp (EApp (EVar "map") (ELam ((PVar "k")) (ETuple (EVar "k") (EBinOp "*" (EVar "k") (ELit (LInt 10)))))) (ERangeList (ELit (LInt 1)) (ELit (LInt 13)) true))))
(DTest false "filterMap calls the function once per value in ascending key order" (EApp (EApp (EVar "onceEach") (EVar "filterMapWalker")) (EListLit (ETuple (ELit (LInt 2)) (ELit (LInt 20))) (ETuple (ELit (LInt 4)) (ELit (LInt 40))))))
(DTest false "filterMap walks two shapes of one map in ascending key order" (EApp (EApp (EVar "twoShapes") (EVar "filterMapWalker")) (EApp (EApp (EVar "map") (ELam ((PVar "k")) (ETuple (EVar "k") (EBinOp "*" (EVar "k") (ELit (LInt 10)))))) (EListLit (ELit (LInt 2)) (ELit (LInt 4)) (ELit (LInt 6)) (ELit (LInt 8)) (ELit (LInt 10)) (ELit (LInt 12))))))
(DTest false "filter calls the predicate once per value in ascending key order" (EApp (EApp (EVar "onceEach") (EVar "filterWalker")) (EListLit (ETuple (ELit (LInt 3)) (ELit (LInt 3))) (ETuple (ELit (LInt 4)) (ELit (LInt 4))) (ETuple (ELit (LInt 5)) (ELit (LInt 5))))))
(DTest false "filter walks two shapes of one map in ascending key order" (EApp (EApp (EVar "twoShapes") (EVar "filterWalker")) (EApp (EApp (EVar "map") (ELam ((PVar "k")) (ETuple (EVar "k") (EVar "k")))) (ERangeList (ELit (LInt 3)) (ELit (LInt 13)) true))))
# MARK
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseGroup ("map") ((mem "countBy" false) (mem "entries" false) (mem "groupByKey" false))))
(DUse false (UseGroup ("test") ((mem "Expectation" false) (mem "expectAll" false) (mem "expectEqual" false) (mem "expectNotEqual" false))))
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
(DTypeSig false "ascending" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int"))))
(DFunDef false "ascending" ((PVar "n")) (EApp (EVar "M.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "k")) (ETuple (EVar "k") (EVar "k")))) (ERangeList (ELit (LInt 1)) (EVar "n") true))))
(DTypeSig false "insertedOneByOne" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int"))))
(DFunDef false "insertedOneByOne" ((PVar "n")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PVar "k")) (EApp (EApp (EApp (EVar "M.set") (EVar "k")) (EVar "k")) (EVar "m")))) (EApp (EVar "M.fromList") (EAnnot (EListLit) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))))) (ERangeList (ELit (LInt 1)) (EVar "n") true)))
(DTypeAlias false "Walker" () (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int")) (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int")))))
(DTypeSig false "visiting" (TyFun (TyCon "Walker") (TyFun (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int")) (TyTuple (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "visiting" ((PVar "walker") (PVar "m")) (EBlock (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "out") (EApp (EApp (EVar "walker") (EVar "seen")) (EVar "m"))) (DoExpr (ETuple (EVar "out") (EApp (EVar "reverse") (EUnOp "!" (EVar "seen")))))))
(DTypeSig false "record" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyCon "Int") (TyFun (TyVar "a") (TyVar "a")))))
(DFunDef false "record" ((PVar "seen") (PVar "k") (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "seen")) (EBinOp "::" (EVar "k") (EUnOp "!" (EVar "seen"))))) (DoExpr (EVar "x"))))
(DTypeSig false "onceEach" (TyFun (TyCon "Walker") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyCon "Expectation"))))
(DFunDef false "onceEach" ((PVar "walker") (PVar "expected")) (EBlock (DoLet false false (PTuple (PVar "out") (PVar "visited")) (EApp (EApp (EVar "visiting") (EVar "walker")) (EApp (EVar "ascending") (ELit (LInt 5))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "expected")) (EApp (EVar "M.entries") (EVar "out"))) (EApp (EApp (EVar "expectEqual") (ERangeList (ELit (LInt 1)) (ELit (LInt 5)) true)) (EVar "visited")))))))
(DTypeSig false "twoShapes" (TyFun (TyCon "Walker") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyCon "Expectation"))))
(DFunDef false "twoShapes" ((PVar "walker") (PVar "expected")) (EBlock (DoLet false false (PTuple (PVar "outA") (PVar "visitedA")) (EApp (EApp (EVar "visiting") (EVar "walker")) (EApp (EVar "ascending") (ELit (LInt 13))))) (DoLet false false (PTuple (PVar "outB") (PVar "visitedB")) (EApp (EApp (EVar "visiting") (EVar "walker")) (EApp (EVar "insertedOneByOne") (ELit (LInt 13))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "expected")) (EApp (EVar "M.entries") (EVar "outA"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "M.entries") (EVar "outA"))) (EApp (EVar "M.entries") (EVar "outB"))) (EApp (EApp (EVar "expectEqual") (ETuple (ERangeList (ELit (LInt 1)) (ELit (LInt 13)) true) (ERangeList (ELit (LInt 1)) (ELit (LInt 13)) true))) (ETuple (EVar "visitedA") (EVar "visitedB"))))))))
(DTypeSig false "mapWithKeyWalker" (TyCon "Walker"))
(DFunDef false "mapWithKeyWalker" ((PVar "seen") (PVar "m")) (EApp (EApp (EVar "M.mapWithKey") (ELam ((PVar "k") (PVar "v")) (EApp (EApp (EApp (EVar "record") (EVar "seen")) (EVar "k")) (EBinOp "+" (EBinOp "*" (EVar "k") (ELit (LInt 10))) (EVar "v"))))) (EVar "m")))
(DTypeSig false "filterWithKeyWalker" (TyCon "Walker"))
(DFunDef false "filterWithKeyWalker" ((PVar "seen") (PVar "m")) (EApp (EApp (EVar "M.filterWithKey") (ELam ((PVar "k") PWild) (EApp (EApp (EApp (EVar "record") (EVar "seen")) (EVar "k")) (EBinOp "==" (EBinOp "%" (EVar "k") (ELit (LInt 2))) (ELit (LInt 1)))))) (EVar "m")))
(DTypeSig false "mapWalker" (TyCon "Walker"))
(DFunDef false "mapWalker" ((PVar "seen") (PVar "m")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "v")) (EApp (EApp (EApp (EVar "record") (EVar "seen")) (EVar "v")) (EBinOp "*" (EVar "v") (ELit (LInt 10)))))) (EVar "m")))
(DTypeSig false "filterMapWalker" (TyCon "Walker"))
(DFunDef false "filterMapWalker" ((PVar "seen") (PVar "m")) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "v")) (EApp (EApp (EApp (EVar "record") (EVar "seen")) (EVar "v")) (EIf (EApp (EVar "isEven") (EVar "v")) (EApp (EVar "Some") (EBinOp "*" (EVar "v") (ELit (LInt 10)))) (EVar "None"))))) (EVar "m")))
(DTypeSig false "filterWalker" (TyCon "Walker"))
(DFunDef false "filterWalker" ((PVar "seen") (PVar "m")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "v")) (EApp (EApp (EApp (EVar "record") (EVar "seen")) (EVar "v")) (EBinOp ">" (EVar "v") (ELit (LInt 2)))))) (EVar "m")))
(DTest false "the two builders hold the same entries" (EApp (EApp (EVar "expectEqual") (EApp (EVar "M.entries") (EApp (EVar "ascending") (ELit (LInt 13))))) (EApp (EVar "M.entries") (EApp (EVar "insertedOneByOne") (ELit (LInt 13))))))
(DTest false "mapWithKey calls the function once per entry in ascending key order" (EApp (EApp (EVar "onceEach") (EVar "mapWithKeyWalker")) (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 11))) (ETuple (ELit (LInt 2)) (ELit (LInt 22))) (ETuple (ELit (LInt 3)) (ELit (LInt 33))) (ETuple (ELit (LInt 4)) (ELit (LInt 44))) (ETuple (ELit (LInt 5)) (ELit (LInt 55))))))
(DTest false "mapWithKey walks two shapes of one map in ascending key order" (EApp (EApp (EVar "twoShapes") (EVar "mapWithKeyWalker")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "k")) (ETuple (EVar "k") (EBinOp "*" (EVar "k") (ELit (LInt 11)))))) (ERangeList (ELit (LInt 1)) (ELit (LInt 13)) true))))
(DTest false "filterWithKey calls the predicate once per entry in ascending key order" (EApp (EApp (EVar "onceEach") (EVar "filterWithKeyWalker")) (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 1))) (ETuple (ELit (LInt 3)) (ELit (LInt 3))) (ETuple (ELit (LInt 5)) (ELit (LInt 5))))))
(DTest false "filterWithKey walks two shapes of one map in ascending key order" (EApp (EApp (EVar "twoShapes") (EVar "filterWithKeyWalker")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "k")) (ETuple (EVar "k") (EVar "k")))) (EListLit (ELit (LInt 1)) (ELit (LInt 3)) (ELit (LInt 5)) (ELit (LInt 7)) (ELit (LInt 9)) (ELit (LInt 11)) (ELit (LInt 13))))))
(DTest false "map calls the function once per value in ascending key order" (EApp (EApp (EVar "onceEach") (EVar "mapWalker")) (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10))) (ETuple (ELit (LInt 2)) (ELit (LInt 20))) (ETuple (ELit (LInt 3)) (ELit (LInt 30))) (ETuple (ELit (LInt 4)) (ELit (LInt 40))) (ETuple (ELit (LInt 5)) (ELit (LInt 50))))))
(DTest false "map walks two shapes of one map in ascending key order" (EApp (EApp (EVar "twoShapes") (EVar "mapWalker")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "k")) (ETuple (EVar "k") (EBinOp "*" (EVar "k") (ELit (LInt 10)))))) (ERangeList (ELit (LInt 1)) (ELit (LInt 13)) true))))
(DTest false "filterMap calls the function once per value in ascending key order" (EApp (EApp (EVar "onceEach") (EVar "filterMapWalker")) (EListLit (ETuple (ELit (LInt 2)) (ELit (LInt 20))) (ETuple (ELit (LInt 4)) (ELit (LInt 40))))))
(DTest false "filterMap walks two shapes of one map in ascending key order" (EApp (EApp (EVar "twoShapes") (EVar "filterMapWalker")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "k")) (ETuple (EVar "k") (EBinOp "*" (EVar "k") (ELit (LInt 10)))))) (EListLit (ELit (LInt 2)) (ELit (LInt 4)) (ELit (LInt 6)) (ELit (LInt 8)) (ELit (LInt 10)) (ELit (LInt 12))))))
(DTest false "filter calls the predicate once per value in ascending key order" (EApp (EApp (EVar "onceEach") (EVar "filterWalker")) (EListLit (ETuple (ELit (LInt 3)) (ELit (LInt 3))) (ETuple (ELit (LInt 4)) (ELit (LInt 4))) (ETuple (ELit (LInt 5)) (ELit (LInt 5))))))
(DTest false "filter walks two shapes of one map in ascending key order" (EApp (EApp (EVar "twoShapes") (EVar "filterWalker")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "k")) (ETuple (EVar "k") (EVar "k")))) (ERangeList (ELit (LInt 3)) (ELit (LInt 13)) true))))
