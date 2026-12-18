# META
source_lines=226
stages=DESUGAR,MARK
# SOURCE
-- Tests for `insertAtInPlace`, `removeAtInPlace`, the `Foldable` `foldUntil`
-- and the `Ord` and `Hashable` instances in `stdlib/vector.mdk`.
--
-- The reference answers are written on lists, apart from the vector, so the
-- shifts are checked element for element rather than only by round trip.

import test.{expectEach, expectEqual, expectFalse, expectTrue}
import vector as V
import map as M
import hash_map as HM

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
  let v = V.fromList [1, 2, 3]
  V.insertAtInPlace (0 - 4) 9 v
  expectEqual [9, 1, 2, 3] (toList v)

test "insertAtInPlace past the end appends" =
  let v = V.fromList [1, 2, 3]
  V.insertAtInPlace 10 9 v
  expectEqual [1, 2, 3, 9] (toList v)

test "insertAtInPlace into an empty vector" =
  let v = V.fromList []
  V.insertAtInPlace 0 9 v
  expectEqual [9] (toList v)

test "insertAtInPlace keeps working once the backing array must grow" =
  let v = V.fromList [1, 2]
  V.insertAtInPlace 1 0 v
  V.pushInPlace 7 v
  V.pushInPlace 8 v
  V.pushInPlace 9 v
  V.insertAtInPlace 0 5 v
  expectEqual [5, 1, 0, 2, 7, 8, 9] (toList v)

test "removeAtInPlace past the end is a no-op" =
  let v = V.fromList [1, 2, 3]
  V.removeAtInPlace 3 v
  expectEqual [1, 2, 3] (toList v)

test "removeAtInPlace of the last element" =
  let v = V.fromList [1, 2, 3]
  V.removeAtInPlace 2 v
  expectEqual [1, 2] (toList v)

-- # Properties

prop "insertAtInPlace and removeAtInPlace shift elements exactly as their list specs" (xs : List Int) (n : Int) (x : Int) =
  let ma = V.fromList xs
  V.insertAtInPlace n x ma
  let inserted = toList ma == insertSpec n x xs
  V.removeAtInPlace n ma
  let removed = toList ma == removeSpec n (insertSpec n x xs)
  let mb = V.fromList xs
  V.removeAtInPlace n mb
  inserted && removed && toList mb == removeSpec n xs

-- # foldUntil

prop "foldUntil on a Vector calls f on what foldUntil on its toList calls f on" (xs : List Int) (limit : Int) =
  let v = V.fromList xs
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
  let v = V.fromList [3, 1, 2]
  let seen : Ref (List Int) = Ref []
  let breakFirst =
    _ x =>
      seen := x :: !seen
      Break x
  let result = foldUntil breakFirst 0 v
  expectEqual (3, [3]) (result, !seen)

test "foldUntil on an empty Vector is the seed" =
  expectEqual 7 (foldUntil (_ x => Break x) 7 (V.fromList ([] : List Int)))

-- # Ord
--
-- The 100,000-element rows build with `fromArray` because `fromList` and `==`
-- on vectors that large overflow `medaka run`; equality at that size is
-- asserted through `compare`.

big : Int
big = 100000

ones : Int -> V.Vector Int
ones n = V.fromArray (arrayMake n 1)

lastIs2 : V.Vector Int
lastIs2 = V.fromArray (arrayMakeWith big (i => if i == big - 1 then 2 else 1))

test "compare of equal vectors of 100000 is Eq" =
  expectEqual Eq (compare (ones big) (ones big))

test "compare of 100000 that differ at the last element" =
  expectEqual (Lt, Gt) (compare (ones big) lastIs2, compare lastIs2 (ones big))

test "a prefix of 99999 sorts first" =
  expectEqual
    (Lt, Gt)
    (compare (ones (big - 1)) (ones big), compare (ones big) (ones (big - 1)))

test "lt, gt, lte and gte at 100000" = expectEach [
  ("lt of the smaller", expectTrue (lt (ones big) lastIs2)),
  ("gt of the smaller", expectFalse (gt (ones big) lastIs2)),
  ("lte of the smaller", expectTrue (lte (ones big) lastIs2)),
  ("gte of the smaller", expectFalse (gte (ones big) lastIs2)),
  ("lt of the larger", expectFalse (lt lastIs2 (ones big))),
  ("gt of the larger", expectTrue (gt lastIs2 (ones big))),
  ("lte of the larger", expectFalse (lte lastIs2 (ones big))),
  ("gte of the larger", expectTrue (gte lastIs2 (ones big))),
]

test "min and max at 100000" =
  let lo = ones big
  let hi = lastIs2
  expectEqual
    (Eq, Eq, Eq, Eq)
    (
      compare (min lo hi) lo,
      compare (max lo hi) hi,
      compare (min hi lo) lo,
      compare (max hi lo) hi,
    )

test "compare orders vectors lexicographically with a prefix first" =
  expectEqual
    [Lt, Lt, Gt, Eq]
    [
      compare (V.fromList [1, 2]) (V.fromList [1, 2, 0]),
      compare (V.fromList [1, 2, 9]) (V.fromList [1, 3]),
      compare (V.fromList [2]) (V.fromList [1, 9, 9]),
      compare (V.fromList ([] : List Int)) (V.fromList []),
    ]

-- The elements `[1, 2, 3]` twice: `a` has capacity 3, `b` grew from two
-- elements by a pushInPlace and has capacity 4.
sameElementsOtherCapacity : Unit -> (V.Vector Int, V.Vector Int)
sameElementsOtherCapacity () =
  let a = V.fromList [1, 2, 3]
  let b = V.fromList [1, 2]
  V.pushInPlace 3 b
  (a, b)

test "equal vectors of different capacity compare Eq" =
  let (a, b) = sameElementsOtherCapacity ()
  expectEqual (3, 4, Eq) (V.capacity a, V.capacity b, compare a b)

test "a Map keyed by vectors lists its keys in lexicographic order" =
  let m = M.fromList [
    (V.fromList [2], "c"),
    (V.fromList [1, 5], "b"),
    (V.fromList [1], "a"),
  ]
  expectEqual [[1], [1, 5], [2]] (map toList (M.keys m))

prop "compare on vectors is compare on their element lists" (xs : List Int) (ys : List Int) =
  compare (V.fromList xs) (V.fromList ys) == compare xs ys

prop "compare on vectors is Eq exactly when they are equal" (xs : List Int) (ys : List Int) =
  compare (V.fromList xs) (V.fromList ys)
    == Eq
    == (V.fromList xs == V.fromList ys)

-- # Hashable

-- The number is what `hash (arrayMake 100000 1)` gives on the vm and native
-- engines (`Hashable (Array a)`). It is not computed here because
-- `hash (arrayMake big 1)` overflows `medaka run`.
test "a vector of 100000 ones hashes to -617461124665846624" =
  expectEqual (-617461124665846624) (hash (ones big))

test "a vector hashes to the fold acc * 33 + hash x from 0" =
  expectEqual
    (180884623740, 180884623740)
    (hash (V.fromList [1, 2, 3]), hash [1, 2, 3])

test "equal vectors of different capacity hash equally" =
  let (a, b) = sameElementsOtherCapacity ()
  expectEqual (3, 4, True) (V.capacity a, V.capacity b, hash a == hash b)

test "a HashMap keyed by vectors finds an equal vector built another way" =
  let m = HM.new ()
  HM.insertInPlace (V.fromList [1, 2, 3]) "x" m
  HM.insertInPlace (V.fromList [3, 2, 1]) "y" m
  let probe = V.fromList [1]
  V.pushInPlace 2 probe
  V.pushInPlace 3 probe
  expectEqual (Some "x", None) (HM.get probe m, HM.get (V.fromList [1, 2]) m)

prop "a vector hashes as the list and the array of its elements do" (xs : List Int) =
  hash (V.fromList xs) == hash xs
    && hash (V.fromList xs) == hash (arrayFromList xs)

test "mapInPlace runs an effectful function once per element, in index order" =
  let seen : Ref (List Int) = Ref []
  let v = V.fromList [3, 1, 2]
  -- Sleeping for no time gives the function an effect its type shows.
  let noting x =
    sleepMs 0
    seen := x :: !seen
    x * 10
  V.mapInPlace noting v
  expectEqual ([30, 10, 20], [2, 1, 3]) (toList v, !seen)
# DESUGAR
(DUse false (UseGroup ("test") ((mem "expectEach" false) (mem "expectEqual" false) (mem "expectFalse" false) (mem "expectTrue" false))))
(DUse false (UseAlias ("vector") "V"))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseAlias ("hash_map") "HM"))
(DTypeSig false "insertSpec" (TyFun (TyCon "Int") (TyFun (TyVar "a") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "insertSpec" (PWild (PVar "x") (PList)) (EListLit (EVar "x")))
(DFunDef false "insertSpec" ((PVar "i") (PVar "x") (PCons (PVar "y") (PVar "ys"))) (EIf (EBinOp "<=" (EVar "i") (ELit (LInt 0))) (EBinOp "::" (EVar "x") (EBinOp "::" (EVar "y") (EVar "ys"))) (EBinOp "::" (EVar "y") (EApp (EApp (EApp (EVar "insertSpec") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "x")) (EVar "ys")))))
(DTypeSig false "removeSpec" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "removeSpec" (PWild (PList)) (EListLit))
(DFunDef false "removeSpec" ((PVar "i") (PCons (PVar "y") (PVar "ys"))) (EIf (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EBinOp "::" (EVar "y") (EVar "ys")) (EIf (EBinOp "==" (EVar "i") (ELit (LInt 0))) (EVar "ys") (EBinOp "::" (EVar "y") (EApp (EApp (EVar "removeSpec") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "ys"))))))
(DTest false "insertAtInPlace before the start clamps to the front" (EBlock (DoLet false false (PVar "v") (EApp (EVar "V.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (DoExpr (EApp (EApp (EApp (EVar "V.insertAtInPlace") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 4)))) (ELit (LInt 9))) (EVar "v"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 9)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EVar "toList") (EVar "v"))))))
(DTest false "insertAtInPlace past the end appends" (EBlock (DoLet false false (PVar "v") (EApp (EVar "V.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (DoExpr (EApp (EApp (EApp (EVar "V.insertAtInPlace") (ELit (LInt 10))) (ELit (LInt 9))) (EVar "v"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 9)))) (EApp (EVar "toList") (EVar "v"))))))
(DTest false "insertAtInPlace into an empty vector" (EBlock (DoLet false false (PVar "v") (EApp (EVar "V.fromList") (EListLit))) (DoExpr (EApp (EApp (EApp (EVar "V.insertAtInPlace") (ELit (LInt 0))) (ELit (LInt 9))) (EVar "v"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 9)))) (EApp (EVar "toList") (EVar "v"))))))
(DTest false "insertAtInPlace keeps working once the backing array must grow" (EBlock (DoLet false false (PVar "v") (EApp (EVar "V.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2))))) (DoExpr (EApp (EApp (EApp (EVar "V.insertAtInPlace") (ELit (LInt 1))) (ELit (LInt 0))) (EVar "v"))) (DoExpr (EApp (EApp (EVar "V.pushInPlace") (ELit (LInt 7))) (EVar "v"))) (DoExpr (EApp (EApp (EVar "V.pushInPlace") (ELit (LInt 8))) (EVar "v"))) (DoExpr (EApp (EApp (EVar "V.pushInPlace") (ELit (LInt 9))) (EVar "v"))) (DoExpr (EApp (EApp (EApp (EVar "V.insertAtInPlace") (ELit (LInt 0))) (ELit (LInt 5))) (EVar "v"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 5)) (ELit (LInt 1)) (ELit (LInt 0)) (ELit (LInt 2)) (ELit (LInt 7)) (ELit (LInt 8)) (ELit (LInt 9)))) (EApp (EVar "toList") (EVar "v"))))))
(DTest false "removeAtInPlace past the end is a no-op" (EBlock (DoLet false false (PVar "v") (EApp (EVar "V.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (DoExpr (EApp (EApp (EVar "V.removeAtInPlace") (ELit (LInt 3))) (EVar "v"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EVar "toList") (EVar "v"))))))
(DTest false "removeAtInPlace of the last element" (EBlock (DoLet false false (PVar "v") (EApp (EVar "V.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (DoExpr (EApp (EApp (EVar "V.removeAtInPlace") (ELit (LInt 2))) (EVar "v"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (EApp (EVar "toList") (EVar "v"))))))
(DProp false "insertAtInPlace and removeAtInPlace shift elements exactly as their list specs" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "n" (TyCon "Int")) (pp "x" (TyCon "Int"))) (EBlock (DoLet false false (PVar "ma") (EApp (EVar "V.fromList") (EVar "xs"))) (DoExpr (EApp (EApp (EApp (EVar "V.insertAtInPlace") (EVar "n")) (EVar "x")) (EVar "ma"))) (DoLet false false (PVar "inserted") (EBinOp "==" (EApp (EVar "toList") (EVar "ma")) (EApp (EApp (EApp (EVar "insertSpec") (EVar "n")) (EVar "x")) (EVar "xs")))) (DoExpr (EApp (EApp (EVar "V.removeAtInPlace") (EVar "n")) (EVar "ma"))) (DoLet false false (PVar "removed") (EBinOp "==" (EApp (EVar "toList") (EVar "ma")) (EApp (EApp (EVar "removeSpec") (EVar "n")) (EApp (EApp (EApp (EVar "insertSpec") (EVar "n")) (EVar "x")) (EVar "xs"))))) (DoLet false false (PVar "mb") (EApp (EVar "V.fromList") (EVar "xs"))) (DoExpr (EApp (EApp (EVar "V.removeAtInPlace") (EVar "n")) (EVar "mb"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EVar "inserted") (EVar "removed")) (EBinOp "==" (EApp (EVar "toList") (EVar "mb")) (EApp (EApp (EVar "removeSpec") (EVar "n")) (EVar "xs")))))))
(DProp false "foldUntil on a Vector calls f on what foldUntil on its toList calls f on" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "limit" (TyCon "Int"))) (EBlock (DoLet false false (PVar "v") (EApp (EVar "V.fromList") (EVar "xs"))) (DoLet false false (PVar "seenReal") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "seenModel") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "stepWith") (ELam ((PVar "seen") (PVar "acc") (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "seen"))))) (DoExpr (EIf (EBinOp ">" (EBinOp "+" (EVar "acc") (EVar "x")) (EVar "limit")) (EApp (EVar "Break") (EBinOp "+" (EBinOp "*" (EVar "acc") (ELit (LInt 1000))) (EVar "x"))) (EApp (EVar "Continue") (EBinOp "+" (EVar "acc") (EVar "x")))))))) (DoLet false false (PVar "real") (EApp (EApp (EApp (EVar "foldUntil") (EApp (EVar "stepWith") (EVar "seenReal"))) (ELit (LInt 0))) (EVar "v"))) (DoLet false false (PVar "model") (EApp (EApp (EApp (EVar "foldUntil") (EApp (EVar "stepWith") (EVar "seenModel"))) (ELit (LInt 0))) (EApp (EVar "toList") (EVar "v")))) (DoExpr (EBinOp "&&" (EBinOp "==" (EVar "real") (EVar "model")) (EBinOp "==" (EUnOp "!" (EVar "seenReal")) (EUnOp "!" (EVar "seenModel")))))))
(DTest false "foldUntil on a Vector that breaks at the first element visits exactly one" (EBlock (DoLet false false (PVar "v") (EApp (EVar "V.fromList") (EListLit (ELit (LInt 3)) (ELit (LInt 1)) (ELit (LInt 2))))) (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "breakFirst") (ELam (PWild (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "seen"))))) (DoExpr (EApp (EVar "Break") (EVar "x")))))) (DoLet false false (PVar "result") (EApp (EApp (EApp (EVar "foldUntil") (EVar "breakFirst")) (ELit (LInt 0))) (EVar "v"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 3)) (EListLit (ELit (LInt 3))))) (ETuple (EVar "result") (EUnOp "!" (EVar "seen")))))))
(DTest false "foldUntil on an empty Vector is the seed" (EApp (EApp (EVar "expectEqual") (ELit (LInt 7))) (EApp (EApp (EApp (EVar "foldUntil") (ELam (PWild (PVar "x")) (EApp (EVar "Break") (EVar "x")))) (ELit (LInt 7))) (EApp (EVar "V.fromList") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))))))
(DTypeSig false "big" (TyCon "Int"))
(DFunDef false "big" () (ELit (LInt 100000)))
(DTypeSig false "ones" (TyFun (TyCon "Int") (TyApp (TyCon "V.Vector") (TyCon "Int"))))
(DFunDef false "ones" ((PVar "n")) (EApp (EVar "V.fromArray") (EApp (EApp (EVar "arrayMake") (EVar "n")) (ELit (LInt 1)))))
(DTypeSig false "lastIs2" (TyApp (TyCon "V.Vector") (TyCon "Int")))
(DFunDef false "lastIs2" () (EApp (EVar "V.fromArray") (EApp (EApp (EVar "arrayMakeWith") (EVar "big")) (ELam ((PVar "i")) (EIf (EBinOp "==" (EVar "i") (EBinOp "-" (EVar "big") (ELit (LInt 1)))) (ELit (LInt 2)) (ELit (LInt 1)))))))
(DTest false "compare of equal vectors of 100000 is Eq" (EApp (EApp (EVar "expectEqual") (EVar "Eq")) (EApp (EApp (EVar "compare") (EApp (EVar "ones") (EVar "big"))) (EApp (EVar "ones") (EVar "big")))))
(DTest false "compare of 100000 that differ at the last element" (EApp (EApp (EVar "expectEqual") (ETuple (EVar "Lt") (EVar "Gt"))) (ETuple (EApp (EApp (EVar "compare") (EApp (EVar "ones") (EVar "big"))) (EVar "lastIs2")) (EApp (EApp (EVar "compare") (EVar "lastIs2")) (EApp (EVar "ones") (EVar "big"))))))
(DTest false "a prefix of 99999 sorts first" (EApp (EApp (EVar "expectEqual") (ETuple (EVar "Lt") (EVar "Gt"))) (ETuple (EApp (EApp (EVar "compare") (EApp (EVar "ones") (EBinOp "-" (EVar "big") (ELit (LInt 1))))) (EApp (EVar "ones") (EVar "big"))) (EApp (EApp (EVar "compare") (EApp (EVar "ones") (EVar "big"))) (EApp (EVar "ones") (EBinOp "-" (EVar "big") (ELit (LInt 1))))))))
(DTest false "lt, gt, lte and gte at 100000" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "lt of the smaller")) (EApp (EVar "expectTrue") (EApp (EApp (EVar "lt") (EApp (EVar "ones") (EVar "big"))) (EVar "lastIs2")))) (ETuple (ELit (LString "gt of the smaller")) (EApp (EVar "expectFalse") (EApp (EApp (EVar "gt") (EApp (EVar "ones") (EVar "big"))) (EVar "lastIs2")))) (ETuple (ELit (LString "lte of the smaller")) (EApp (EVar "expectTrue") (EApp (EApp (EVar "lte") (EApp (EVar "ones") (EVar "big"))) (EVar "lastIs2")))) (ETuple (ELit (LString "gte of the smaller")) (EApp (EVar "expectFalse") (EApp (EApp (EVar "gte") (EApp (EVar "ones") (EVar "big"))) (EVar "lastIs2")))) (ETuple (ELit (LString "lt of the larger")) (EApp (EVar "expectFalse") (EApp (EApp (EVar "lt") (EVar "lastIs2")) (EApp (EVar "ones") (EVar "big"))))) (ETuple (ELit (LString "gt of the larger")) (EApp (EVar "expectTrue") (EApp (EApp (EVar "gt") (EVar "lastIs2")) (EApp (EVar "ones") (EVar "big"))))) (ETuple (ELit (LString "lte of the larger")) (EApp (EVar "expectFalse") (EApp (EApp (EVar "lte") (EVar "lastIs2")) (EApp (EVar "ones") (EVar "big"))))) (ETuple (ELit (LString "gte of the larger")) (EApp (EVar "expectTrue") (EApp (EApp (EVar "gte") (EVar "lastIs2")) (EApp (EVar "ones") (EVar "big"))))))))
(DTest false "min and max at 100000" (EBlock (DoLet false false (PVar "lo") (EApp (EVar "ones") (EVar "big"))) (DoLet false false (PVar "hi") (EVar "lastIs2")) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "Eq") (EVar "Eq") (EVar "Eq") (EVar "Eq"))) (ETuple (EApp (EApp (EVar "compare") (EApp (EApp (EVar "min") (EVar "lo")) (EVar "hi"))) (EVar "lo")) (EApp (EApp (EVar "compare") (EApp (EApp (EVar "max") (EVar "lo")) (EVar "hi"))) (EVar "hi")) (EApp (EApp (EVar "compare") (EApp (EApp (EVar "min") (EVar "hi")) (EVar "lo"))) (EVar "lo")) (EApp (EApp (EVar "compare") (EApp (EApp (EVar "max") (EVar "hi")) (EVar "lo"))) (EVar "hi")))))))
(DTest false "compare orders vectors lexicographically with a prefix first" (EApp (EApp (EVar "expectEqual") (EListLit (EVar "Lt") (EVar "Lt") (EVar "Gt") (EVar "Eq"))) (EListLit (EApp (EApp (EVar "compare") (EApp (EVar "V.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2))))) (EApp (EVar "V.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 0))))) (EApp (EApp (EVar "compare") (EApp (EVar "V.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 9))))) (EApp (EVar "V.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 3))))) (EApp (EApp (EVar "compare") (EApp (EVar "V.fromList") (EListLit (ELit (LInt 2))))) (EApp (EVar "V.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 9)) (ELit (LInt 9))))) (EApp (EApp (EVar "compare") (EApp (EVar "V.fromList") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int"))))) (EApp (EVar "V.fromList") (EListLit))))))
(DTypeSig false "sameElementsOtherCapacity" (TyFun (TyCon "Unit") (TyTuple (TyApp (TyCon "V.Vector") (TyCon "Int")) (TyApp (TyCon "V.Vector") (TyCon "Int")))))
(DFunDef false "sameElementsOtherCapacity" ((PLit LUnit)) (EBlock (DoLet false false (PVar "a") (EApp (EVar "V.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (DoLet false false (PVar "b") (EApp (EVar "V.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2))))) (DoExpr (EApp (EApp (EVar "V.pushInPlace") (ELit (LInt 3))) (EVar "b"))) (DoExpr (ETuple (EVar "a") (EVar "b")))))
(DTest false "equal vectors of different capacity compare Eq" (EBlock (DoLet false false (PTuple (PVar "a") (PVar "b")) (EApp (EVar "sameElementsOtherCapacity") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 3)) (ELit (LInt 4)) (EVar "Eq"))) (ETuple (EApp (EVar "V.capacity") (EVar "a")) (EApp (EVar "V.capacity") (EVar "b")) (EApp (EApp (EVar "compare") (EVar "a")) (EVar "b")))))))
(DTest false "a Map keyed by vectors lists its keys in lexicographic order" (EBlock (DoLet false false (PVar "m") (EApp (EVar "M.fromList") (EListLit (ETuple (EApp (EVar "V.fromList") (EListLit (ELit (LInt 2)))) (ELit (LString "c"))) (ETuple (EApp (EVar "V.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 5)))) (ELit (LString "b"))) (ETuple (EApp (EVar "V.fromList") (EListLit (ELit (LInt 1)))) (ELit (LString "a")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (EListLit (ELit (LInt 1))) (EListLit (ELit (LInt 1)) (ELit (LInt 5))) (EListLit (ELit (LInt 2))))) (EApp (EApp (EVar "map") (EVar "toList")) (EApp (EVar "M.keys") (EVar "m")))))))
(DProp false "compare on vectors is compare on their element lists" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EApp (EVar "compare") (EApp (EVar "V.fromList") (EVar "xs"))) (EApp (EVar "V.fromList") (EVar "ys"))) (EApp (EApp (EVar "compare") (EVar "xs")) (EVar "ys"))))
(DProp false "compare on vectors is Eq exactly when they are equal" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EBinOp "==" (EApp (EApp (EVar "compare") (EApp (EVar "V.fromList") (EVar "xs"))) (EApp (EVar "V.fromList") (EVar "ys"))) (EVar "Eq")) (EBinOp "==" (EApp (EVar "V.fromList") (EVar "xs")) (EApp (EVar "V.fromList") (EVar "ys")))))
(DTest false "a vector of 100000 ones hashes to -617461124665846624" (EApp (EApp (EVar "expectEqual") (EUnOp "-" (ELit (LInt 617461124665846624)))) (EApp (EVar "hash") (EApp (EVar "ones") (EVar "big")))))
(DTest false "a vector hashes to the fold acc * 33 + hash x from 0" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 180884623740)) (ELit (LInt 180884623740)))) (ETuple (EApp (EVar "hash") (EApp (EVar "V.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (EApp (EVar "hash") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))))))
(DTest false "equal vectors of different capacity hash equally" (EBlock (DoLet false false (PTuple (PVar "a") (PVar "b")) (EApp (EVar "sameElementsOtherCapacity") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 3)) (ELit (LInt 4)) (EVar "True"))) (ETuple (EApp (EVar "V.capacity") (EVar "a")) (EApp (EVar "V.capacity") (EVar "b")) (EBinOp "==" (EApp (EVar "hash") (EVar "a")) (EApp (EVar "hash") (EVar "b"))))))))
(DTest false "a HashMap keyed by vectors finds an equal vector built another way" (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.new") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "HM.insertInPlace") (EApp (EVar "V.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (ELit (LString "x"))) (EVar "m"))) (DoExpr (EApp (EApp (EApp (EVar "HM.insertInPlace") (EApp (EVar "V.fromList") (EListLit (ELit (LInt 3)) (ELit (LInt 2)) (ELit (LInt 1))))) (ELit (LString "y"))) (EVar "m"))) (DoLet false false (PVar "probe") (EApp (EVar "V.fromList") (EListLit (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "V.pushInPlace") (ELit (LInt 2))) (EVar "probe"))) (DoExpr (EApp (EApp (EVar "V.pushInPlace") (ELit (LInt 3))) (EVar "probe"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LString "x"))) (EVar "None"))) (ETuple (EApp (EApp (EVar "HM.get") (EVar "probe")) (EVar "m")) (EApp (EApp (EVar "HM.get") (EApp (EVar "V.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2))))) (EVar "m")))))))
(DProp false "a vector hashes as the list and the array of its elements do" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "&&" (EBinOp "==" (EApp (EVar "hash") (EApp (EVar "V.fromList") (EVar "xs"))) (EApp (EVar "hash") (EVar "xs"))) (EBinOp "==" (EApp (EVar "hash") (EApp (EVar "V.fromList") (EVar "xs"))) (EApp (EVar "hash") (EApp (EVar "arrayFromList") (EVar "xs"))))))
(DTest false "mapInPlace runs an effectful function once per element, in index order" (EBlock (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "v") (EApp (EVar "V.fromList") (EListLit (ELit (LInt 3)) (ELit (LInt 1)) (ELit (LInt 2))))) (DoLet false true (PVar "noting") (ELam ((PVar "x")) (EBlock (DoExpr (EApp (EVar "sleepMs") (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "seen"))))) (DoExpr (EBinOp "*" (EVar "x") (ELit (LInt 10))))))) (DoExpr (EApp (EApp (EVar "V.mapInPlace") (EVar "noting")) (EVar "v"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ELit (LInt 30)) (ELit (LInt 10)) (ELit (LInt 20))) (EListLit (ELit (LInt 2)) (ELit (LInt 1)) (ELit (LInt 3))))) (ETuple (EApp (EVar "toList") (EVar "v")) (EUnOp "!" (EVar "seen")))))))
# MARK
(DUse false (UseGroup ("test") ((mem "expectEach" false) (mem "expectEqual" false) (mem "expectFalse" false) (mem "expectTrue" false))))
(DUse false (UseAlias ("vector") "V"))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseAlias ("hash_map") "HM"))
(DTypeSig false "insertSpec" (TyFun (TyCon "Int") (TyFun (TyVar "a") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "insertSpec" (PWild (PVar "x") (PList)) (EListLit (EVar "x")))
(DFunDef false "insertSpec" ((PVar "i") (PVar "x") (PCons (PVar "y") (PVar "ys"))) (EIf (EBinOp "<=" (EVar "i") (ELit (LInt 0))) (EBinOp "::" (EVar "x") (EBinOp "::" (EVar "y") (EVar "ys"))) (EBinOp "::" (EVar "y") (EApp (EApp (EApp (EVar "insertSpec") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "x")) (EVar "ys")))))
(DTypeSig false "removeSpec" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "removeSpec" (PWild (PList)) (EListLit))
(DFunDef false "removeSpec" ((PVar "i") (PCons (PVar "y") (PVar "ys"))) (EIf (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EBinOp "::" (EVar "y") (EVar "ys")) (EIf (EBinOp "==" (EVar "i") (ELit (LInt 0))) (EVar "ys") (EBinOp "::" (EVar "y") (EApp (EApp (EVar "removeSpec") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "ys"))))))
(DTest false "insertAtInPlace before the start clamps to the front" (EBlock (DoLet false false (PVar "v") (EApp (EVar "V.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (DoExpr (EApp (EApp (EApp (EVar "V.insertAtInPlace") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 4)))) (ELit (LInt 9))) (EVar "v"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 9)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EMethodRef "toList") (EVar "v"))))))
(DTest false "insertAtInPlace past the end appends" (EBlock (DoLet false false (PVar "v") (EApp (EVar "V.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (DoExpr (EApp (EApp (EApp (EVar "V.insertAtInPlace") (ELit (LInt 10))) (ELit (LInt 9))) (EVar "v"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 9)))) (EApp (EMethodRef "toList") (EVar "v"))))))
(DTest false "insertAtInPlace into an empty vector" (EBlock (DoLet false false (PVar "v") (EApp (EVar "V.fromList") (EListLit))) (DoExpr (EApp (EApp (EApp (EVar "V.insertAtInPlace") (ELit (LInt 0))) (ELit (LInt 9))) (EVar "v"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 9)))) (EApp (EMethodRef "toList") (EVar "v"))))))
(DTest false "insertAtInPlace keeps working once the backing array must grow" (EBlock (DoLet false false (PVar "v") (EApp (EVar "V.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2))))) (DoExpr (EApp (EApp (EApp (EVar "V.insertAtInPlace") (ELit (LInt 1))) (ELit (LInt 0))) (EVar "v"))) (DoExpr (EApp (EApp (EVar "V.pushInPlace") (ELit (LInt 7))) (EVar "v"))) (DoExpr (EApp (EApp (EVar "V.pushInPlace") (ELit (LInt 8))) (EVar "v"))) (DoExpr (EApp (EApp (EVar "V.pushInPlace") (ELit (LInt 9))) (EVar "v"))) (DoExpr (EApp (EApp (EApp (EVar "V.insertAtInPlace") (ELit (LInt 0))) (ELit (LInt 5))) (EVar "v"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 5)) (ELit (LInt 1)) (ELit (LInt 0)) (ELit (LInt 2)) (ELit (LInt 7)) (ELit (LInt 8)) (ELit (LInt 9)))) (EApp (EMethodRef "toList") (EVar "v"))))))
(DTest false "removeAtInPlace past the end is a no-op" (EBlock (DoLet false false (PVar "v") (EApp (EVar "V.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (DoExpr (EApp (EApp (EVar "V.removeAtInPlace") (ELit (LInt 3))) (EVar "v"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EMethodRef "toList") (EVar "v"))))))
(DTest false "removeAtInPlace of the last element" (EBlock (DoLet false false (PVar "v") (EApp (EVar "V.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (DoExpr (EApp (EApp (EVar "V.removeAtInPlace") (ELit (LInt 2))) (EVar "v"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (EApp (EMethodRef "toList") (EVar "v"))))))
(DProp false "insertAtInPlace and removeAtInPlace shift elements exactly as their list specs" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "n" (TyCon "Int")) (pp "x" (TyCon "Int"))) (EBlock (DoLet false false (PVar "ma") (EApp (EVar "V.fromList") (EVar "xs"))) (DoExpr (EApp (EApp (EApp (EVar "V.insertAtInPlace") (EVar "n")) (EVar "x")) (EVar "ma"))) (DoLet false false (PVar "inserted") (EBinOp "==" (EApp (EMethodRef "toList") (EVar "ma")) (EApp (EApp (EApp (EVar "insertSpec") (EVar "n")) (EVar "x")) (EVar "xs")))) (DoExpr (EApp (EApp (EVar "V.removeAtInPlace") (EVar "n")) (EVar "ma"))) (DoLet false false (PVar "removed") (EBinOp "==" (EApp (EMethodRef "toList") (EVar "ma")) (EApp (EApp (EVar "removeSpec") (EVar "n")) (EApp (EApp (EApp (EVar "insertSpec") (EVar "n")) (EVar "x")) (EVar "xs"))))) (DoLet false false (PVar "mb") (EApp (EVar "V.fromList") (EVar "xs"))) (DoExpr (EApp (EApp (EVar "V.removeAtInPlace") (EVar "n")) (EVar "mb"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EVar "inserted") (EVar "removed")) (EBinOp "==" (EApp (EMethodRef "toList") (EVar "mb")) (EApp (EApp (EVar "removeSpec") (EVar "n")) (EVar "xs")))))))
(DProp false "foldUntil on a Vector calls f on what foldUntil on its toList calls f on" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "limit" (TyCon "Int"))) (EBlock (DoLet false false (PVar "v") (EApp (EVar "V.fromList") (EVar "xs"))) (DoLet false false (PVar "seenReal") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "seenModel") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "stepWith") (ELam ((PVar "seen") (PVar "acc") (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "seen"))))) (DoExpr (EIf (EBinOp ">" (EBinOp "+" (EVar "acc") (EVar "x")) (EVar "limit")) (EApp (EVar "Break") (EBinOp "+" (EBinOp "*" (EVar "acc") (ELit (LInt 1000))) (EVar "x"))) (EApp (EVar "Continue") (EBinOp "+" (EVar "acc") (EVar "x")))))))) (DoLet false false (PVar "real") (EApp (EApp (EApp (EMethodRef "foldUntil") (EApp (EVar "stepWith") (EVar "seenReal"))) (ELit (LInt 0))) (EVar "v"))) (DoLet false false (PVar "model") (EApp (EApp (EApp (EMethodRef "foldUntil") (EApp (EVar "stepWith") (EVar "seenModel"))) (ELit (LInt 0))) (EApp (EMethodRef "toList") (EVar "v")))) (DoExpr (EBinOp "&&" (EBinOp "==" (EVar "real") (EVar "model")) (EBinOp "==" (EUnOp "!" (EVar "seenReal")) (EUnOp "!" (EVar "seenModel")))))))
(DTest false "foldUntil on a Vector that breaks at the first element visits exactly one" (EBlock (DoLet false false (PVar "v") (EApp (EVar "V.fromList") (EListLit (ELit (LInt 3)) (ELit (LInt 1)) (ELit (LInt 2))))) (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "breakFirst") (ELam (PWild (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "seen"))))) (DoExpr (EApp (EVar "Break") (EVar "x")))))) (DoLet false false (PVar "result") (EApp (EApp (EApp (EMethodRef "foldUntil") (EVar "breakFirst")) (ELit (LInt 0))) (EVar "v"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 3)) (EListLit (ELit (LInt 3))))) (ETuple (EVar "result") (EUnOp "!" (EVar "seen")))))))
(DTest false "foldUntil on an empty Vector is the seed" (EApp (EApp (EVar "expectEqual") (ELit (LInt 7))) (EApp (EApp (EApp (EMethodRef "foldUntil") (ELam (PWild (PVar "x")) (EApp (EVar "Break") (EVar "x")))) (ELit (LInt 7))) (EApp (EVar "V.fromList") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))))))
(DTypeSig false "big" (TyCon "Int"))
(DFunDef false "big" () (ELit (LInt 100000)))
(DTypeSig false "ones" (TyFun (TyCon "Int") (TyApp (TyCon "V.Vector") (TyCon "Int"))))
(DFunDef false "ones" ((PVar "n")) (EApp (EVar "V.fromArray") (EApp (EApp (EVar "arrayMake") (EVar "n")) (ELit (LInt 1)))))
(DTypeSig false "lastIs2" (TyApp (TyCon "V.Vector") (TyCon "Int")))
(DFunDef false "lastIs2" () (EApp (EVar "V.fromArray") (EApp (EApp (EVar "arrayMakeWith") (EVar "big")) (ELam ((PVar "i")) (EIf (EBinOp "==" (EVar "i") (EBinOp "-" (EVar "big") (ELit (LInt 1)))) (ELit (LInt 2)) (ELit (LInt 1)))))))
(DTest false "compare of equal vectors of 100000 is Eq" (EApp (EApp (EVar "expectEqual") (EVar "Eq")) (EApp (EApp (EMethodRef "compare") (EApp (EVar "ones") (EVar "big"))) (EApp (EVar "ones") (EVar "big")))))
(DTest false "compare of 100000 that differ at the last element" (EApp (EApp (EVar "expectEqual") (ETuple (EVar "Lt") (EVar "Gt"))) (ETuple (EApp (EApp (EMethodRef "compare") (EApp (EVar "ones") (EVar "big"))) (EVar "lastIs2")) (EApp (EApp (EMethodRef "compare") (EVar "lastIs2")) (EApp (EVar "ones") (EVar "big"))))))
(DTest false "a prefix of 99999 sorts first" (EApp (EApp (EVar "expectEqual") (ETuple (EVar "Lt") (EVar "Gt"))) (ETuple (EApp (EApp (EMethodRef "compare") (EApp (EVar "ones") (EBinOp "-" (EVar "big") (ELit (LInt 1))))) (EApp (EVar "ones") (EVar "big"))) (EApp (EApp (EMethodRef "compare") (EApp (EVar "ones") (EVar "big"))) (EApp (EVar "ones") (EBinOp "-" (EVar "big") (ELit (LInt 1))))))))
(DTest false "lt, gt, lte and gte at 100000" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "lt of the smaller")) (EApp (EVar "expectTrue") (EApp (EApp (EMethodRef "lt") (EApp (EVar "ones") (EVar "big"))) (EVar "lastIs2")))) (ETuple (ELit (LString "gt of the smaller")) (EApp (EVar "expectFalse") (EApp (EApp (EMethodRef "gt") (EApp (EVar "ones") (EVar "big"))) (EVar "lastIs2")))) (ETuple (ELit (LString "lte of the smaller")) (EApp (EVar "expectTrue") (EApp (EApp (EMethodRef "lte") (EApp (EVar "ones") (EVar "big"))) (EVar "lastIs2")))) (ETuple (ELit (LString "gte of the smaller")) (EApp (EVar "expectFalse") (EApp (EApp (EMethodRef "gte") (EApp (EVar "ones") (EVar "big"))) (EVar "lastIs2")))) (ETuple (ELit (LString "lt of the larger")) (EApp (EVar "expectFalse") (EApp (EApp (EMethodRef "lt") (EVar "lastIs2")) (EApp (EVar "ones") (EVar "big"))))) (ETuple (ELit (LString "gt of the larger")) (EApp (EVar "expectTrue") (EApp (EApp (EMethodRef "gt") (EVar "lastIs2")) (EApp (EVar "ones") (EVar "big"))))) (ETuple (ELit (LString "lte of the larger")) (EApp (EVar "expectFalse") (EApp (EApp (EMethodRef "lte") (EVar "lastIs2")) (EApp (EVar "ones") (EVar "big"))))) (ETuple (ELit (LString "gte of the larger")) (EApp (EVar "expectTrue") (EApp (EApp (EMethodRef "gte") (EVar "lastIs2")) (EApp (EVar "ones") (EVar "big"))))))))
(DTest false "min and max at 100000" (EBlock (DoLet false false (PVar "lo") (EApp (EVar "ones") (EVar "big"))) (DoLet false false (PVar "hi") (EVar "lastIs2")) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "Eq") (EVar "Eq") (EVar "Eq") (EVar "Eq"))) (ETuple (EApp (EApp (EMethodRef "compare") (EApp (EApp (EMethodRef "min") (EVar "lo")) (EVar "hi"))) (EVar "lo")) (EApp (EApp (EMethodRef "compare") (EApp (EApp (EMethodRef "max") (EVar "lo")) (EVar "hi"))) (EVar "hi")) (EApp (EApp (EMethodRef "compare") (EApp (EApp (EMethodRef "min") (EVar "hi")) (EVar "lo"))) (EVar "lo")) (EApp (EApp (EMethodRef "compare") (EApp (EApp (EMethodRef "max") (EVar "hi")) (EVar "lo"))) (EVar "hi")))))))
(DTest false "compare orders vectors lexicographically with a prefix first" (EApp (EApp (EVar "expectEqual") (EListLit (EVar "Lt") (EVar "Lt") (EVar "Gt") (EVar "Eq"))) (EListLit (EApp (EApp (EMethodRef "compare") (EApp (EVar "V.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2))))) (EApp (EVar "V.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 0))))) (EApp (EApp (EMethodRef "compare") (EApp (EVar "V.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 9))))) (EApp (EVar "V.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 3))))) (EApp (EApp (EMethodRef "compare") (EApp (EVar "V.fromList") (EListLit (ELit (LInt 2))))) (EApp (EVar "V.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 9)) (ELit (LInt 9))))) (EApp (EApp (EMethodRef "compare") (EApp (EVar "V.fromList") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int"))))) (EApp (EVar "V.fromList") (EListLit))))))
(DTypeSig false "sameElementsOtherCapacity" (TyFun (TyCon "Unit") (TyTuple (TyApp (TyCon "V.Vector") (TyCon "Int")) (TyApp (TyCon "V.Vector") (TyCon "Int")))))
(DFunDef false "sameElementsOtherCapacity" ((PLit LUnit)) (EBlock (DoLet false false (PVar "a") (EApp (EVar "V.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (DoLet false false (PVar "b") (EApp (EVar "V.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2))))) (DoExpr (EApp (EApp (EVar "V.pushInPlace") (ELit (LInt 3))) (EVar "b"))) (DoExpr (ETuple (EVar "a") (EVar "b")))))
(DTest false "equal vectors of different capacity compare Eq" (EBlock (DoLet false false (PTuple (PVar "a") (PVar "b")) (EApp (EVar "sameElementsOtherCapacity") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 3)) (ELit (LInt 4)) (EVar "Eq"))) (ETuple (EApp (EVar "V.capacity") (EVar "a")) (EApp (EVar "V.capacity") (EVar "b")) (EApp (EApp (EMethodRef "compare") (EVar "a")) (EVar "b")))))))
(DTest false "a Map keyed by vectors lists its keys in lexicographic order" (EBlock (DoLet false false (PVar "m") (EApp (EVar "M.fromList") (EListLit (ETuple (EApp (EVar "V.fromList") (EListLit (ELit (LInt 2)))) (ELit (LString "c"))) (ETuple (EApp (EVar "V.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 5)))) (ELit (LString "b"))) (ETuple (EApp (EVar "V.fromList") (EListLit (ELit (LInt 1)))) (ELit (LString "a")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (EListLit (ELit (LInt 1))) (EListLit (ELit (LInt 1)) (ELit (LInt 5))) (EListLit (ELit (LInt 2))))) (EApp (EApp (EMethodRef "map") (EMethodRef "toList")) (EApp (EVar "M.keys") (EVar "m")))))))
(DProp false "compare on vectors is compare on their element lists" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EApp (EMethodRef "compare") (EApp (EVar "V.fromList") (EVar "xs"))) (EApp (EVar "V.fromList") (EVar "ys"))) (EApp (EApp (EMethodRef "compare") (EVar "xs")) (EVar "ys"))))
(DProp false "compare on vectors is Eq exactly when they are equal" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EBinOp "==" (EApp (EApp (EMethodRef "compare") (EApp (EVar "V.fromList") (EVar "xs"))) (EApp (EVar "V.fromList") (EVar "ys"))) (EVar "Eq")) (EBinOp "==" (EApp (EVar "V.fromList") (EVar "xs")) (EApp (EVar "V.fromList") (EVar "ys")))))
(DTest false "a vector of 100000 ones hashes to -617461124665846624" (EApp (EApp (EVar "expectEqual") (EUnOp "-" (ELit (LInt 617461124665846624)))) (EApp (EMethodRef "hash") (EApp (EVar "ones") (EVar "big")))))
(DTest false "a vector hashes to the fold acc * 33 + hash x from 0" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 180884623740)) (ELit (LInt 180884623740)))) (ETuple (EApp (EMethodRef "hash") (EApp (EVar "V.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (EApp (EMethodRef "hash") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))))))
(DTest false "equal vectors of different capacity hash equally" (EBlock (DoLet false false (PTuple (PVar "a") (PVar "b")) (EApp (EVar "sameElementsOtherCapacity") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 3)) (ELit (LInt 4)) (EVar "True"))) (ETuple (EApp (EVar "V.capacity") (EVar "a")) (EApp (EVar "V.capacity") (EVar "b")) (EBinOp "==" (EApp (EMethodRef "hash") (EVar "a")) (EApp (EMethodRef "hash") (EVar "b"))))))))
(DTest false "a HashMap keyed by vectors finds an equal vector built another way" (EBlock (DoLet false false (PVar "m") (EApp (EVar "HM.new") (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "HM.insertInPlace") (EApp (EVar "V.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (ELit (LString "x"))) (EVar "m"))) (DoExpr (EApp (EApp (EApp (EVar "HM.insertInPlace") (EApp (EVar "V.fromList") (EListLit (ELit (LInt 3)) (ELit (LInt 2)) (ELit (LInt 1))))) (ELit (LString "y"))) (EVar "m"))) (DoLet false false (PVar "probe") (EApp (EVar "V.fromList") (EListLit (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "V.pushInPlace") (ELit (LInt 2))) (EVar "probe"))) (DoExpr (EApp (EApp (EVar "V.pushInPlace") (ELit (LInt 3))) (EVar "probe"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LString "x"))) (EVar "None"))) (ETuple (EApp (EApp (EVar "HM.get") (EVar "probe")) (EVar "m")) (EApp (EApp (EVar "HM.get") (EApp (EVar "V.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2))))) (EVar "m")))))))
(DProp false "a vector hashes as the list and the array of its elements do" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "&&" (EBinOp "==" (EApp (EMethodRef "hash") (EApp (EVar "V.fromList") (EVar "xs"))) (EApp (EMethodRef "hash") (EVar "xs"))) (EBinOp "==" (EApp (EMethodRef "hash") (EApp (EVar "V.fromList") (EVar "xs"))) (EApp (EMethodRef "hash") (EApp (EVar "arrayFromList") (EVar "xs"))))))
(DTest false "mapInPlace runs an effectful function once per element, in index order" (EBlock (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "v") (EApp (EVar "V.fromList") (EListLit (ELit (LInt 3)) (ELit (LInt 1)) (ELit (LInt 2))))) (DoLet false true (PVar "noting") (ELam ((PVar "x")) (EBlock (DoExpr (EApp (EVar "sleepMs") (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "seen"))))) (DoExpr (EBinOp "*" (EVar "x") (ELit (LInt 10))))))) (DoExpr (EApp (EApp (EVar "V.mapInPlace") (EVar "noting")) (EVar "v"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ELit (LInt 30)) (ELit (LInt 10)) (ELit (LInt 20))) (EListLit (ELit (LInt 2)) (ELit (LInt 1)) (ELit (LInt 3))))) (ETuple (EApp (EMethodRef "toList") (EVar "v")) (EUnOp "!" (EVar "seen")))))))
