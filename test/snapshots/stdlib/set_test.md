# META
source_lines=101
stages=DESUGAR,MARK
# SOURCE
-- Tests for the `Hashable (Set a)` impl and the `Foldable` `foldUntil` in `stdlib/set.mdk`.

import set as S
import hash_map as HM
import list.{reverse}
import test.{expectEqual, expectNotEqual}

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

test "foldUntil on an empty Set is the seed" =
  expectEqual 7 (foldUntil (_ x => Break x) 7 (S.fromList ([] : List Int)))

-- # Filtering

-- The predicate sees each element once, in ascending order, for any shape of
-- set. The result is bound before the Ref is read, so the walk has run by then.

test "set filter calls the predicate once per element, in ascending order" =
  let seen : Ref (List Int) = Ref []
  let visit n =
    seen := n :: !seen
    n % 3 == 0
  let kept = S.filter visit (S.fromList [5, 3, 9, 1, 7, 2, 8, 4, 6])
  expectEqual
    ([1, 2, 3, 4, 5, 6, 7, 8, 9], [3, 6, 9])
    (reverse !seen, toList kept)

test "set filter calls the predicate exactly size times" =
  let calls : Ref Int = Ref 0
  let count n =
    calls := !calls + 1
    n > 10
  let s = S.fromList [1..=20]
  let kept = S.filter count s
  expectEqual (S.size s, 10) (!calls, S.size kept)

prop "set filter agrees with the list filter on toList" (xs : List Int) =
  let s = S.fromList xs
  let p n = n % 3 == 0
  toList (S.filter p s) == filter p (toList s)

prop "set filter keeps a well-formed set" (xs : List Int) =
  S.wellFormed (S.filter (n => n % 3 == 0) (S.fromList xs))

prop "set filter with an always-true predicate keeps every element" (xs : List Int) =
  let s = S.fromList xs
  toList (S.filter (_ => True) s) == toList s

prop "set filter with an always-false predicate is empty" (xs : List Int) =
  isEmpty (S.filter (_ => False) (S.fromList xs))

-- The set of [lo, hi), built by halves so no call goes deeper than the tree.
buildRange : Int -> Int -> S.Set Int
buildRange lo hi
  | hi - lo <= 0 = S.fromList []
  | hi - lo == 1 = S.singleton lo
  | otherwise =
    let mid = lo + (hi - lo) / 2
    S.union (buildRange lo mid) (buildRange mid hi)

ascendingStep : (Int, Bool, Int) -> Int -> (Int, Bool, Int)
ascendingStep (prev, ok, n) x = (x, ok && prev < x, n + 1)

test "set filter over a set of 100000 keeps the evens" =
  let kept = S.filter isEven (buildRange 0 100000)
  let (_, ordered, count) = fold ascendingStep (-1, True, 0) kept
  expectEqual
    (50000, 50000, True, True, False)
    (S.size kept, count, ordered, S.has 99998 kept, S.has 99999 kept)
# DESUGAR
(DUse false (UseAlias ("set") "S"))
(DUse false (UseAlias ("hash_map") "HM"))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseGroup ("test") ((mem "expectEqual" false) (mem "expectNotEqual" false))))
(DTest false "Hashable Set: equal sets built in different orders hash equal" (EApp (EApp (EVar "expectEqual") (EApp (EVar "hash") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))))) (EApp (EVar "hash") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 3)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 2)))))))
(DTest false "Hashable Set: different elements hash differently" (EApp (EApp (EVar "expectNotEqual") (EApp (EVar "hash") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))))) (EApp (EVar "hash") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 3)))))))
(DTest false "Hashable Set: a Set is a usable HashMap key" (EBlock (DoLet false false (PVar "t") (EApp (EVar "HM.fromList") (EListLit (ETuple (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (ELit (LString "x")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "x")))) (EApp (EApp (EVar "HM.get") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 2)) (ELit (LInt 1))))) (EVar "t"))))))
(DProp false "foldUntil on a Set calls f on what foldUntil on its toList calls f on" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "limit" (TyCon "Int"))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "S.fromList") (EVar "xs"))) (DoLet false false (PVar "seenReal") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "seenModel") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "stepWith") (ELam ((PVar "seen") (PVar "acc") (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "seen")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "seen"))))) (DoExpr (EIf (EBinOp ">" (EBinOp "+" (EVar "acc") (EVar "x")) (EVar "limit")) (EApp (EVar "Break") (EBinOp "+" (EBinOp "*" (EVar "acc") (ELit (LInt 1000))) (EVar "x"))) (EApp (EVar "Continue") (EBinOp "+" (EVar "acc") (EVar "x")))))))) (DoLet false false (PVar "real") (EApp (EApp (EApp (EVar "foldUntil") (EApp (EVar "stepWith") (EVar "seenReal"))) (ELit (LInt 0))) (EVar "s"))) (DoLet false false (PVar "model") (EApp (EApp (EApp (EVar "foldUntil") (EApp (EVar "stepWith") (EVar "seenModel"))) (ELit (LInt 0))) (EApp (EVar "toList") (EVar "s")))) (DoExpr (EBinOp "&&" (EBinOp "==" (EVar "real") (EVar "model")) (EBinOp "==" (EUnOp "!" (EVar "seenReal")) (EUnOp "!" (EVar "seenModel")))))))
(DTest false "foldUntil on a Set that breaks at the first element visits exactly one" (EBlock (DoLet false false (PVar "s") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 3)) (ELit (LInt 1)) (ELit (LInt 2))))) (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "breakFirst") (ELam (PWild (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "seen")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "seen"))))) (DoExpr (EApp (EVar "Break") (EVar "x")))))) (DoLet false false (PVar "result") (EApp (EApp (EApp (EVar "foldUntil") (EVar "breakFirst")) (ELit (LInt 0))) (EVar "s"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 1)) (EListLit (ELit (LInt 1))))) (ETuple (EVar "result") (EUnOp "!" (EVar "seen")))))))
(DTest false "foldUntil on an empty Set is the seed" (EApp (EApp (EVar "expectEqual") (ELit (LInt 7))) (EApp (EApp (EApp (EVar "foldUntil") (ELam (PWild (PVar "x")) (EApp (EVar "Break") (EVar "x")))) (ELit (LInt 7))) (EApp (EVar "S.fromList") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))))))
(DTest false "set filter calls the predicate once per element, in ascending order" (EBlock (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false true (PVar "visit") (ELam ((PVar "n")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "seen")) (EBinOp "::" (EVar "n") (EUnOp "!" (EVar "seen"))))) (DoExpr (EBinOp "==" (EBinOp "%" (EVar "n") (ELit (LInt 3))) (ELit (LInt 0))))))) (DoLet false false (PVar "kept") (EApp (EApp (EVar "S.filter") (EVar "visit")) (EApp (EVar "S.fromList") (EListLit (ELit (LInt 5)) (ELit (LInt 3)) (ELit (LInt 9)) (ELit (LInt 1)) (ELit (LInt 7)) (ELit (LInt 2)) (ELit (LInt 8)) (ELit (LInt 4)) (ELit (LInt 6)))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)) (ELit (LInt 6)) (ELit (LInt 7)) (ELit (LInt 8)) (ELit (LInt 9))) (EListLit (ELit (LInt 3)) (ELit (LInt 6)) (ELit (LInt 9))))) (ETuple (EApp (EVar "reverse") (EUnOp "!" (EVar "seen"))) (EApp (EVar "toList") (EVar "kept")))))))
(DTest false "set filter calls the predicate exactly size times" (EBlock (DoLet false false (PVar "calls") (EAnnot (EApp (EVar "Ref") (ELit (LInt 0))) (TyApp (TyCon "Ref") (TyCon "Int")))) (DoLet false true (PVar "count") (ELam ((PVar "n")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1))))) (DoExpr (EBinOp ">" (EVar "n") (ELit (LInt 10))))))) (DoLet false false (PVar "s") (EApp (EVar "S.fromList") (ERangeList (ELit (LInt 1)) (ELit (LInt 20)) true))) (DoLet false false (PVar "kept") (EApp (EApp (EVar "S.filter") (EVar "count")) (EVar "s"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "S.size") (EVar "s")) (ELit (LInt 10)))) (ETuple (EUnOp "!" (EVar "calls")) (EApp (EVar "S.size") (EVar "kept")))))))
(DProp false "set filter agrees with the list filter on toList" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "S.fromList") (EVar "xs"))) (DoLet false true (PVar "p") (ELam ((PVar "n")) (EBinOp "==" (EBinOp "%" (EVar "n") (ELit (LInt 3))) (ELit (LInt 0))))) (DoExpr (EBinOp "==" (EApp (EVar "toList") (EApp (EApp (EVar "S.filter") (EVar "p")) (EVar "s"))) (EApp (EApp (EVar "filter") (EVar "p")) (EApp (EVar "toList") (EVar "s")))))))
(DProp false "set filter keeps a well-formed set" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EVar "S.wellFormed") (EApp (EApp (EVar "S.filter") (ELam ((PVar "n")) (EBinOp "==" (EBinOp "%" (EVar "n") (ELit (LInt 3))) (ELit (LInt 0))))) (EApp (EVar "S.fromList") (EVar "xs")))))
(DProp false "set filter with an always-true predicate keeps every element" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "S.fromList") (EVar "xs"))) (DoExpr (EBinOp "==" (EApp (EVar "toList") (EApp (EApp (EVar "S.filter") (ELam (PWild) (EVar "True"))) (EVar "s"))) (EApp (EVar "toList") (EVar "s"))))))
(DProp false "set filter with an always-false predicate is empty" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EVar "isEmpty") (EApp (EApp (EVar "S.filter") (ELam (PWild) (EVar "False"))) (EApp (EVar "S.fromList") (EVar "xs")))))
(DTypeSig false "buildRange" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "S.Set") (TyCon "Int")))))
(DFunDef false "buildRange" ((PVar "lo") (PVar "hi")) (EIf (EBinOp "<=" (EBinOp "-" (EVar "hi") (EVar "lo")) (ELit (LInt 0))) (EApp (EVar "S.fromList") (EListLit)) (EIf (EBinOp "==" (EBinOp "-" (EVar "hi") (EVar "lo")) (ELit (LInt 1))) (EApp (EVar "S.singleton") (EVar "lo")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "mid") (EBinOp "+" (EVar "lo") (EBinOp "/" (EBinOp "-" (EVar "hi") (EVar "lo")) (ELit (LInt 2))))) (DoExpr (EApp (EApp (EVar "S.union") (EApp (EApp (EVar "buildRange") (EVar "lo")) (EVar "mid"))) (EApp (EApp (EVar "buildRange") (EVar "mid")) (EVar "hi"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "ascendingStep" (TyFun (TyTuple (TyCon "Int") (TyCon "Bool") (TyCon "Int")) (TyFun (TyCon "Int") (TyTuple (TyCon "Int") (TyCon "Bool") (TyCon "Int")))))
(DFunDef false "ascendingStep" ((PTuple (PVar "prev") (PVar "ok") (PVar "n")) (PVar "x")) (ETuple (EVar "x") (EBinOp "&&" (EVar "ok") (EBinOp "<" (EVar "prev") (EVar "x"))) (EBinOp "+" (EVar "n") (ELit (LInt 1)))))
(DTest false "set filter over a set of 100000 keeps the evens" (EBlock (DoLet false false (PVar "kept") (EApp (EApp (EVar "S.filter") (EVar "isEven")) (EApp (EApp (EVar "buildRange") (ELit (LInt 0))) (ELit (LInt 100000))))) (DoLet false false (PTuple PWild (PVar "ordered") (PVar "count")) (EApp (EApp (EApp (EVar "fold") (EVar "ascendingStep")) (ETuple (EUnOp "-" (ELit (LInt 1))) (EVar "True") (ELit (LInt 0)))) (EVar "kept"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 50000)) (ELit (LInt 50000)) (EVar "True") (EVar "True") (EVar "False"))) (ETuple (EApp (EVar "S.size") (EVar "kept")) (EVar "count") (EVar "ordered") (EApp (EApp (EVar "S.has") (ELit (LInt 99998))) (EVar "kept")) (EApp (EApp (EVar "S.has") (ELit (LInt 99999))) (EVar "kept")))))))
# MARK
(DUse false (UseAlias ("set") "S"))
(DUse false (UseAlias ("hash_map") "HM"))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseGroup ("test") ((mem "expectEqual" false) (mem "expectNotEqual" false))))
(DTest false "Hashable Set: equal sets built in different orders hash equal" (EApp (EApp (EVar "expectEqual") (EApp (EMethodRef "hash") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))))) (EApp (EMethodRef "hash") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 3)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 2)))))))
(DTest false "Hashable Set: different elements hash differently" (EApp (EApp (EVar "expectNotEqual") (EApp (EMethodRef "hash") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))))) (EApp (EMethodRef "hash") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 3)))))))
(DTest false "Hashable Set: a Set is a usable HashMap key" (EBlock (DoLet false false (PVar "t") (EApp (EVar "HM.fromList") (EListLit (ETuple (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (ELit (LString "x")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "x")))) (EApp (EApp (EVar "HM.get") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 2)) (ELit (LInt 1))))) (EVar "t"))))))
(DProp false "foldUntil on a Set calls f on what foldUntil on its toList calls f on" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "limit" (TyCon "Int"))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "S.fromList") (EVar "xs"))) (DoLet false false (PVar "seenReal") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "seenModel") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "stepWith") (ELam ((PVar "seen") (PVar "acc") (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "seen")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "seen"))))) (DoExpr (EIf (EBinOp ">" (EBinOp "+" (EVar "acc") (EVar "x")) (EVar "limit")) (EApp (EVar "Break") (EBinOp "+" (EBinOp "*" (EVar "acc") (ELit (LInt 1000))) (EVar "x"))) (EApp (EVar "Continue") (EBinOp "+" (EVar "acc") (EVar "x")))))))) (DoLet false false (PVar "real") (EApp (EApp (EApp (EMethodRef "foldUntil") (EApp (EVar "stepWith") (EVar "seenReal"))) (ELit (LInt 0))) (EVar "s"))) (DoLet false false (PVar "model") (EApp (EApp (EApp (EMethodRef "foldUntil") (EApp (EVar "stepWith") (EVar "seenModel"))) (ELit (LInt 0))) (EApp (EMethodRef "toList") (EVar "s")))) (DoExpr (EBinOp "&&" (EBinOp "==" (EVar "real") (EVar "model")) (EBinOp "==" (EUnOp "!" (EVar "seenReal")) (EUnOp "!" (EVar "seenModel")))))))
(DTest false "foldUntil on a Set that breaks at the first element visits exactly one" (EBlock (DoLet false false (PVar "s") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 3)) (ELit (LInt 1)) (ELit (LInt 2))))) (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "breakFirst") (ELam (PWild (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "seen")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "seen"))))) (DoExpr (EApp (EVar "Break") (EVar "x")))))) (DoLet false false (PVar "result") (EApp (EApp (EApp (EMethodRef "foldUntil") (EVar "breakFirst")) (ELit (LInt 0))) (EVar "s"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 1)) (EListLit (ELit (LInt 1))))) (ETuple (EVar "result") (EUnOp "!" (EVar "seen")))))))
(DTest false "foldUntil on an empty Set is the seed" (EApp (EApp (EVar "expectEqual") (ELit (LInt 7))) (EApp (EApp (EApp (EMethodRef "foldUntil") (ELam (PWild (PVar "x")) (EApp (EVar "Break") (EVar "x")))) (ELit (LInt 7))) (EApp (EVar "S.fromList") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))))))
(DTest false "set filter calls the predicate once per element, in ascending order" (EBlock (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false true (PVar "visit") (ELam ((PVar "n")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "seen")) (EBinOp "::" (EVar "n") (EUnOp "!" (EVar "seen"))))) (DoExpr (EBinOp "==" (EBinOp "%" (EVar "n") (ELit (LInt 3))) (ELit (LInt 0))))))) (DoLet false false (PVar "kept") (EApp (EApp (EVar "S.filter") (EVar "visit")) (EApp (EVar "S.fromList") (EListLit (ELit (LInt 5)) (ELit (LInt 3)) (ELit (LInt 9)) (ELit (LInt 1)) (ELit (LInt 7)) (ELit (LInt 2)) (ELit (LInt 8)) (ELit (LInt 4)) (ELit (LInt 6)))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)) (ELit (LInt 6)) (ELit (LInt 7)) (ELit (LInt 8)) (ELit (LInt 9))) (EListLit (ELit (LInt 3)) (ELit (LInt 6)) (ELit (LInt 9))))) (ETuple (EApp (EVar "reverse") (EUnOp "!" (EVar "seen"))) (EApp (EMethodRef "toList") (EVar "kept")))))))
(DTest false "set filter calls the predicate exactly size times" (EBlock (DoLet false false (PVar "calls") (EAnnot (EApp (EVar "Ref") (ELit (LInt 0))) (TyApp (TyCon "Ref") (TyCon "Int")))) (DoLet false true (PVar "count") (ELam ((PVar "n")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1))))) (DoExpr (EBinOp ">" (EVar "n") (ELit (LInt 10))))))) (DoLet false false (PVar "s") (EApp (EVar "S.fromList") (ERangeList (ELit (LInt 1)) (ELit (LInt 20)) true))) (DoLet false false (PVar "kept") (EApp (EApp (EVar "S.filter") (EDictApp "count")) (EVar "s"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "S.size") (EVar "s")) (ELit (LInt 10)))) (ETuple (EUnOp "!" (EVar "calls")) (EApp (EVar "S.size") (EVar "kept")))))))
(DProp false "set filter agrees with the list filter on toList" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "S.fromList") (EVar "xs"))) (DoLet false true (PVar "p") (ELam ((PVar "n")) (EBinOp "==" (EBinOp "%" (EVar "n") (ELit (LInt 3))) (ELit (LInt 0))))) (DoExpr (EBinOp "==" (EApp (EMethodRef "toList") (EApp (EApp (EVar "S.filter") (EVar "p")) (EVar "s"))) (EApp (EApp (EMethodRef "filter") (EVar "p")) (EApp (EMethodRef "toList") (EVar "s")))))))
(DProp false "set filter keeps a well-formed set" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EVar "S.wellFormed") (EApp (EApp (EVar "S.filter") (ELam ((PVar "n")) (EBinOp "==" (EBinOp "%" (EVar "n") (ELit (LInt 3))) (ELit (LInt 0))))) (EApp (EVar "S.fromList") (EVar "xs")))))
(DProp false "set filter with an always-true predicate keeps every element" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "S.fromList") (EVar "xs"))) (DoExpr (EBinOp "==" (EApp (EMethodRef "toList") (EApp (EApp (EVar "S.filter") (ELam (PWild) (EVar "True"))) (EVar "s"))) (EApp (EMethodRef "toList") (EVar "s"))))))
(DProp false "set filter with an always-false predicate is empty" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EMethodRef "isEmpty") (EApp (EApp (EVar "S.filter") (ELam (PWild) (EVar "False"))) (EApp (EVar "S.fromList") (EVar "xs")))))
(DTypeSig false "buildRange" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "S.Set") (TyCon "Int")))))
(DFunDef false "buildRange" ((PVar "lo") (PVar "hi")) (EIf (EBinOp "<=" (EBinOp "-" (EVar "hi") (EVar "lo")) (ELit (LInt 0))) (EApp (EVar "S.fromList") (EListLit)) (EIf (EBinOp "==" (EBinOp "-" (EVar "hi") (EVar "lo")) (ELit (LInt 1))) (EApp (EVar "S.singleton") (EVar "lo")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "mid") (EBinOp "+" (EVar "lo") (EBinOp "/" (EBinOp "-" (EVar "hi") (EVar "lo")) (ELit (LInt 2))))) (DoExpr (EApp (EApp (EVar "S.union") (EApp (EApp (EVar "buildRange") (EVar "lo")) (EVar "mid"))) (EApp (EApp (EVar "buildRange") (EVar "mid")) (EVar "hi"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "ascendingStep" (TyFun (TyTuple (TyCon "Int") (TyCon "Bool") (TyCon "Int")) (TyFun (TyCon "Int") (TyTuple (TyCon "Int") (TyCon "Bool") (TyCon "Int")))))
(DFunDef false "ascendingStep" ((PTuple (PVar "prev") (PVar "ok") (PVar "n")) (PVar "x")) (ETuple (EVar "x") (EBinOp "&&" (EVar "ok") (EBinOp "<" (EVar "prev") (EVar "x"))) (EBinOp "+" (EVar "n") (ELit (LInt 1)))))
(DTest false "set filter over a set of 100000 keeps the evens" (EBlock (DoLet false false (PVar "kept") (EApp (EApp (EVar "S.filter") (EVar "isEven")) (EApp (EApp (EVar "buildRange") (ELit (LInt 0))) (ELit (LInt 100000))))) (DoLet false false (PTuple PWild (PVar "ordered") (PVar "count")) (EApp (EApp (EApp (EMethodRef "fold") (EVar "ascendingStep")) (ETuple (EUnOp "-" (ELit (LInt 1))) (EVar "True") (ELit (LInt 0)))) (EVar "kept"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 50000)) (ELit (LInt 50000)) (EVar "True") (EVar "True") (EVar "False"))) (ETuple (EApp (EVar "S.size") (EVar "kept")) (EDictApp "count") (EVar "ordered") (EApp (EApp (EVar "S.has") (ELit (LInt 99998))) (EVar "kept")) (EApp (EApp (EVar "S.has") (ELit (LInt 99999))) (EVar "kept")))))))
