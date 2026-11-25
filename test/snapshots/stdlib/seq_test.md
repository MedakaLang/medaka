# META
source_lines=134
stages=DESUGAR,MARK
# SOURCE
import seq as S
import array as A
import test.{expectAll, expectEqual, expectNone, fail}

test "fromList preserves empty and finite inputs" = expectAll [
  expectEqual ([] : List Int) (S.toList (S.fromList [])),
  expectEqual [3, 1, 3, 2] (S.toList (S.fromList [3, 1, 3, 2])),
]

test "next returns one value and a usable remaining sequence" =
  let calls = Ref 0
  let source =
    S.unfold
      (n =>
        calls := !calls + 1
        if n < 2 then Some (n, n + 1) else None)
      0
  match S.next source
    None => fail "first value missing"
    Some (first, rest) =>
      let firstCalls = !calls
      let tail = S.toList rest
      expectAll [
        expectEqual 0 first,
        expectEqual 1 firstCalls,
        expectEqual [1] tail,
        expectEqual 3 !calls,
      ]

test "take handles nonpositive and oversized counts" =
  let source = S.fromList [1, 2, 3]
  expectAll [
    expectEqual ([] : List Int) (S.toList (S.take (-1) source)),
    expectEqual ([] : List Int) (S.toList (S.take 0 source)),
    expectEqual [1, 2, 3] (S.toList (S.take 5 source)),
  ]

test "take leaves its source untouched until consumed and stops at its limit" =
  let calls = Ref 0
  let source =
    S.unfold
      (n =>
        calls := !calls + 1
        Some (n, n + 1))
      0
  let limited = S.take 3 source
  let before = !calls
  let result = S.toList limited
  let after = !calls
  let empty = S.toList (S.take 0 source)
  expectAll [
    expectEqual 0 before,
    expectEqual [0, 1, 2] result,
    expectEqual 3 after,
    expectEqual ([] : List Int) empty,
    expectEqual 3 !calls,
  ]

test "finding a match stops before the following element" =
  let visited = Ref []
  let source =
    S.unfold
      (n =>
        visited := n :: !visited
        Some (n, n + 1))
      0
  let found = S.find (== 3) source
  expectAll [expectEqual (Some 3) found, expectEqual [3, 2, 1, 0] !visited]

test "a sequence can be traversed again from the same value" =
  let calls = Ref 0
  let source =
    S.unfold
      (n =>
        calls := !calls + 1
        if n < 3 then Some (n, n + 1) else None)
      0
  let first = S.toList source
  let firstCalls = !calls
  let second = S.toList source
  expectAll [
    expectEqual [0, 1, 2] first,
    expectEqual first second,
    expectEqual 4 firstCalls,
    expectEqual 8 !calls,
  ]

test "map and filter remain lazy and run in element order" =
  let mapped = Ref []
  let tested = Ref []
  let source =
    S.fromList [1, 2, 3, 4, 5]
      |> S.map (x =>
        mapped := x :: !mapped
        x * 2)
      |> S.filter (x =>
        tested := x :: !tested
        x >= 6)
  let before = (!mapped, !tested)
  let found = S.find (> 0) source
  expectAll [
    expectEqual ([] : List Int, [] : List Int) before,
    expectEqual (Some 6) found,
    expectEqual [3, 2, 1] !mapped,
    expectEqual [6, 4, 2] !tested,
  ]

test "find returns None when no element matches" =
  expectNone (S.find (> 9) (S.fromList [1, 2, 3]))

test "filter can skip a long rejected prefix" =
  let source = S.unfold (n => Some (n, n + 1)) 0
  expectEqual (Some 30000) (S.find (_ => True) (S.filter (>= 30000) source))

test "a long finite sequence folds and materializes in order" =
  let source = S.take 30000 (S.unfold (n => Some (n, n + 1)) 1)
  let values = arrayFromList (S.toList source)
  expectAll [
    expectEqual 30000 (arrayLength values),
    expectEqual (Some 1) (A.get 0 values),
    expectEqual (Some 30000) (A.get 29999 values),
    expectEqual 450015000 (S.fold (+) 0 source),
  ]

test "fold visits elements in order with the provided seed" =
  expectEqual
    "seed:1:2:3"
    (S.fold (acc n => "\{acc}:\{intToString n}") "seed" (S.fromList [1, 2, 3]))

prop "mapping over a sequence agrees with mapping over a list" (xs : List Int) =
  S.toList (S.map (+ 1) (S.fromList xs)) == map (+ 1) xs

prop "filtering a sequence agrees with filtering a list" (xs : List Int) =
  S.toList (S.filter (> 0) (S.fromList xs)) == filter (> 0) xs
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("seq") "S"))
(DUse false (UseAlias ("array") "A"))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false) (mem "expectNone" false) (mem "fail" false))))
(DTest false "fromList preserves empty and finite inputs" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EVar "S.toList") (EApp (EVar "S.fromList") (EListLit)))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 3)) (ELit (LInt 1)) (ELit (LInt 3)) (ELit (LInt 2)))) (EApp (EVar "S.toList") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 3)) (ELit (LInt 1)) (ELit (LInt 3)) (ELit (LInt 2)))))))))
(DTest false "next returns one value and a usable remaining sequence" (EBlock (DoLet false false (PVar "calls") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "source") (EApp (EApp (EVar "S.unfold") (ELam ((PVar "n")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1))))) (DoExpr (EIf (EBinOp "<" (EVar "n") (ELit (LInt 2))) (EApp (EVar "Some") (ETuple (EVar "n") (EBinOp "+" (EVar "n") (ELit (LInt 1))))) (EVar "None")))))) (ELit (LInt 0)))) (DoExpr (EMatch (EApp (EVar "S.next") (EVar "source")) (arm (PCon "None") () (EApp (EVar "fail") (ELit (LString "first value missing")))) (arm (PCon "Some" (PTuple (PVar "first") (PVar "rest"))) () (EBlock (DoLet false false (PVar "firstCalls") (EUnOp "!" (EVar "calls"))) (DoLet false false (PVar "tail") (EApp (EVar "S.toList") (EVar "rest"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EVar "first")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EVar "firstCalls")) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)))) (EVar "tail")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 3))) (EUnOp "!" (EVar "calls"))))))))))))
(DTest false "take handles nonpositive and oversized counts" (EBlock (DoLet false false (PVar "source") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.take") (EUnOp "-" (ELit (LInt 1)))) (EVar "source")))) (EApp (EApp (EVar "expectEqual") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.take") (ELit (LInt 0))) (EVar "source")))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.take") (ELit (LInt 5))) (EVar "source")))))))))
(DTest false "take leaves its source untouched until consumed and stops at its limit" (EBlock (DoLet false false (PVar "calls") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "source") (EApp (EApp (EVar "S.unfold") (ELam ((PVar "n")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1))))) (DoExpr (EApp (EVar "Some") (ETuple (EVar "n") (EBinOp "+" (EVar "n") (ELit (LInt 1))))))))) (ELit (LInt 0)))) (DoLet false false (PVar "limited") (EApp (EApp (EVar "S.take") (ELit (LInt 3))) (EVar "source"))) (DoLet false false (PVar "before") (EUnOp "!" (EVar "calls"))) (DoLet false false (PVar "result") (EApp (EVar "S.toList") (EVar "limited"))) (DoLet false false (PVar "after") (EUnOp "!" (EVar "calls"))) (DoLet false false (PVar "empty") (EApp (EVar "S.toList") (EApp (EApp (EVar "S.take") (ELit (LInt 0))) (EVar "source")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EVar "before")) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)))) (EVar "result")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 3))) (EVar "after")) (EApp (EApp (EVar "expectEqual") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (EVar "empty")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 3))) (EUnOp "!" (EVar "calls"))))))))
(DTest false "finding a match stops before the following element" (EBlock (DoLet false false (PVar "visited") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "source") (EApp (EApp (EVar "S.unfold") (ELam ((PVar "n")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "visited")) (EBinOp "::" (EVar "n") (EUnOp "!" (EVar "visited"))))) (DoExpr (EApp (EVar "Some") (ETuple (EVar "n") (EBinOp "+" (EVar "n") (ELit (LInt 1))))))))) (ELit (LInt 0)))) (DoLet false false (PVar "found") (EApp (EApp (EVar "S.find") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LInt 3))))) (EVar "source"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 3)))) (EVar "found")) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 3)) (ELit (LInt 2)) (ELit (LInt 1)) (ELit (LInt 0)))) (EUnOp "!" (EVar "visited"))))))))
(DTest false "a sequence can be traversed again from the same value" (EBlock (DoLet false false (PVar "calls") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "source") (EApp (EApp (EVar "S.unfold") (ELam ((PVar "n")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1))))) (DoExpr (EIf (EBinOp "<" (EVar "n") (ELit (LInt 3))) (EApp (EVar "Some") (ETuple (EVar "n") (EBinOp "+" (EVar "n") (ELit (LInt 1))))) (EVar "None")))))) (ELit (LInt 0)))) (DoLet false false (PVar "first") (EApp (EVar "S.toList") (EVar "source"))) (DoLet false false (PVar "firstCalls") (EUnOp "!" (EVar "calls"))) (DoLet false false (PVar "second") (EApp (EVar "S.toList") (EVar "source"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)))) (EVar "first")) (EApp (EApp (EVar "expectEqual") (EVar "first")) (EVar "second")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 4))) (EVar "firstCalls")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 8))) (EUnOp "!" (EVar "calls"))))))))
(DTest false "map and filter remain lazy and run in element order" (EBlock (DoLet false false (PVar "mapped") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "tested") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "source") (EBinOp "|>" (EBinOp "|>" (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)))) (EApp (EVar "S.map") (ELam ((PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "mapped")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "mapped"))))) (DoExpr (EBinOp "*" (EVar "x") (ELit (LInt 2)))))))) (EApp (EVar "S.filter") (ELam ((PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "tested")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "tested"))))) (DoExpr (EBinOp ">=" (EVar "x") (ELit (LInt 6))))))))) (DoLet false false (PVar "before") (ETuple (EUnOp "!" (EVar "mapped")) (EUnOp "!" (EVar "tested")))) (DoLet false false (PVar "found") (EApp (EApp (EVar "S.find") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 0))))) (EVar "source"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ETuple (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int"))) (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int"))))) (EVar "before")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 6)))) (EVar "found")) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 3)) (ELit (LInt 2)) (ELit (LInt 1)))) (EUnOp "!" (EVar "mapped"))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 6)) (ELit (LInt 4)) (ELit (LInt 2)))) (EUnOp "!" (EVar "tested"))))))))
(DTest false "find returns None when no element matches" (EApp (EVar "expectNone") (EApp (EApp (EVar "S.find") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 9))))) (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))))))
(DTest false "filter can skip a long rejected prefix" (EBlock (DoLet false false (PVar "source") (EApp (EApp (EVar "S.unfold") (ELam ((PVar "n")) (EApp (EVar "Some") (ETuple (EVar "n") (EBinOp "+" (EVar "n") (ELit (LInt 1))))))) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 30000)))) (EApp (EApp (EVar "S.find") (ELam (PWild) (EVar "True"))) (EApp (EApp (EVar "S.filter") (ELam ((PVar "$sec$s")) (EBinOp ">=" (EVar "$sec$s") (ELit (LInt 30000))))) (EVar "source")))))))
(DTest false "a long finite sequence folds and materializes in order" (EBlock (DoLet false false (PVar "source") (EApp (EApp (EVar "S.take") (ELit (LInt 30000))) (EApp (EApp (EVar "S.unfold") (ELam ((PVar "n")) (EApp (EVar "Some") (ETuple (EVar "n") (EBinOp "+" (EVar "n") (ELit (LInt 1))))))) (ELit (LInt 1))))) (DoLet false false (PVar "values") (EApp (EVar "arrayFromList") (EApp (EVar "S.toList") (EVar "source")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 30000))) (EApp (EVar "arrayLength") (EVar "values"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 1)))) (EApp (EApp (EVar "A.get") (ELit (LInt 0))) (EVar "values"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 30000)))) (EApp (EApp (EVar "A.get") (ELit (LInt 29999))) (EVar "values"))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 450015000))) (EApp (EApp (EApp (EVar "S.fold") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))) (ELit (LInt 0))) (EVar "source"))))))))
(DTest false "fold visits elements in order with the provided seed" (EApp (EApp (EVar "expectEqual") (ELit (LString "seed:1:2:3"))) (EApp (EApp (EApp (EVar "S.fold") (ELam ((PVar "acc") (PVar "n")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "acc"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ""))))) (ELit (LString "seed"))) (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))))))
(DProp false "mapping over a sequence agrees with mapping over a list" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "S.toList") (EApp (EApp (EVar "S.map") (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (ELit (LInt 1))))) (EApp (EVar "S.fromList") (EVar "xs")))) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (ELit (LInt 1))))) (EVar "xs"))))
(DProp false "filtering a sequence agrees with filtering a list" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "S.toList") (EApp (EApp (EVar "S.filter") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 0))))) (EApp (EVar "S.fromList") (EVar "xs")))) (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 0))))) (EVar "xs"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("seq") "S"))
(DUse false (UseAlias ("array") "A"))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false) (mem "expectNone" false) (mem "fail" false))))
(DTest false "fromList preserves empty and finite inputs" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EVar "S.toList") (EApp (EVar "S.fromList") (EListLit)))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 3)) (ELit (LInt 1)) (ELit (LInt 3)) (ELit (LInt 2)))) (EApp (EVar "S.toList") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 3)) (ELit (LInt 1)) (ELit (LInt 3)) (ELit (LInt 2)))))))))
(DTest false "next returns one value and a usable remaining sequence" (EBlock (DoLet false false (PVar "calls") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "source") (EApp (EApp (EVar "S.unfold") (ELam ((PVar "n")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1))))) (DoExpr (EIf (EBinOp "<" (EVar "n") (ELit (LInt 2))) (EApp (EVar "Some") (ETuple (EVar "n") (EBinOp "+" (EVar "n") (ELit (LInt 1))))) (EVar "None")))))) (ELit (LInt 0)))) (DoExpr (EMatch (EApp (EVar "S.next") (EVar "source")) (arm (PCon "None") () (EApp (EVar "fail") (ELit (LString "first value missing")))) (arm (PCon "Some" (PTuple (PVar "first") (PVar "rest"))) () (EBlock (DoLet false false (PVar "firstCalls") (EUnOp "!" (EVar "calls"))) (DoLet false false (PVar "tail") (EApp (EVar "S.toList") (EVar "rest"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EVar "first")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EVar "firstCalls")) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)))) (EVar "tail")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 3))) (EUnOp "!" (EVar "calls"))))))))))))
(DTest false "take handles nonpositive and oversized counts" (EBlock (DoLet false false (PVar "source") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.take") (EUnOp "-" (ELit (LInt 1)))) (EVar "source")))) (EApp (EApp (EVar "expectEqual") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.take") (ELit (LInt 0))) (EVar "source")))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EVar "S.toList") (EApp (EApp (EVar "S.take") (ELit (LInt 5))) (EVar "source")))))))))
(DTest false "take leaves its source untouched until consumed and stops at its limit" (EBlock (DoLet false false (PVar "calls") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "source") (EApp (EApp (EVar "S.unfold") (ELam ((PVar "n")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1))))) (DoExpr (EApp (EVar "Some") (ETuple (EVar "n") (EBinOp "+" (EVar "n") (ELit (LInt 1))))))))) (ELit (LInt 0)))) (DoLet false false (PVar "limited") (EApp (EApp (EVar "S.take") (ELit (LInt 3))) (EVar "source"))) (DoLet false false (PVar "before") (EUnOp "!" (EVar "calls"))) (DoLet false false (PVar "result") (EApp (EVar "S.toList") (EVar "limited"))) (DoLet false false (PVar "after") (EUnOp "!" (EVar "calls"))) (DoLet false false (PVar "empty") (EApp (EVar "S.toList") (EApp (EApp (EVar "S.take") (ELit (LInt 0))) (EVar "source")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EVar "before")) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)))) (EVar "result")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 3))) (EVar "after")) (EApp (EApp (EVar "expectEqual") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (EMethodRef "empty")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 3))) (EUnOp "!" (EVar "calls"))))))))
(DTest false "finding a match stops before the following element" (EBlock (DoLet false false (PVar "visited") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "source") (EApp (EApp (EVar "S.unfold") (ELam ((PVar "n")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "visited")) (EBinOp "::" (EVar "n") (EUnOp "!" (EVar "visited"))))) (DoExpr (EApp (EVar "Some") (ETuple (EVar "n") (EBinOp "+" (EVar "n") (ELit (LInt 1))))))))) (ELit (LInt 0)))) (DoLet false false (PVar "found") (EApp (EApp (EVar "S.find") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LInt 3))))) (EVar "source"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 3)))) (EVar "found")) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 3)) (ELit (LInt 2)) (ELit (LInt 1)) (ELit (LInt 0)))) (EUnOp "!" (EVar "visited"))))))))
(DTest false "a sequence can be traversed again from the same value" (EBlock (DoLet false false (PVar "calls") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "source") (EApp (EApp (EVar "S.unfold") (ELam ((PVar "n")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1))))) (DoExpr (EIf (EBinOp "<" (EVar "n") (ELit (LInt 3))) (EApp (EVar "Some") (ETuple (EVar "n") (EBinOp "+" (EVar "n") (ELit (LInt 1))))) (EVar "None")))))) (ELit (LInt 0)))) (DoLet false false (PVar "first") (EApp (EVar "S.toList") (EVar "source"))) (DoLet false false (PVar "firstCalls") (EUnOp "!" (EVar "calls"))) (DoLet false false (PVar "second") (EApp (EVar "S.toList") (EVar "source"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)))) (EVar "first")) (EApp (EApp (EVar "expectEqual") (EVar "first")) (EVar "second")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 4))) (EVar "firstCalls")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 8))) (EUnOp "!" (EVar "calls"))))))))
(DTest false "map and filter remain lazy and run in element order" (EBlock (DoLet false false (PVar "mapped") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "tested") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "source") (EBinOp "|>" (EBinOp "|>" (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)))) (EApp (EVar "S.map") (ELam ((PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "mapped")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "mapped"))))) (DoExpr (EBinOp "*" (EVar "x") (ELit (LInt 2)))))))) (EApp (EVar "S.filter") (ELam ((PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "tested")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "tested"))))) (DoExpr (EBinOp ">=" (EVar "x") (ELit (LInt 6))))))))) (DoLet false false (PVar "before") (ETuple (EUnOp "!" (EVar "mapped")) (EUnOp "!" (EVar "tested")))) (DoLet false false (PVar "found") (EApp (EApp (EVar "S.find") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 0))))) (EVar "source"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ETuple (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int"))) (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int"))))) (EVar "before")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 6)))) (EVar "found")) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 3)) (ELit (LInt 2)) (ELit (LInt 1)))) (EUnOp "!" (EVar "mapped"))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 6)) (ELit (LInt 4)) (ELit (LInt 2)))) (EUnOp "!" (EVar "tested"))))))))
(DTest false "find returns None when no element matches" (EApp (EVar "expectNone") (EApp (EApp (EVar "S.find") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 9))))) (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))))))
(DTest false "filter can skip a long rejected prefix" (EBlock (DoLet false false (PVar "source") (EApp (EApp (EVar "S.unfold") (ELam ((PVar "n")) (EApp (EVar "Some") (ETuple (EVar "n") (EBinOp "+" (EVar "n") (ELit (LInt 1))))))) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 30000)))) (EApp (EApp (EVar "S.find") (ELam (PWild) (EVar "True"))) (EApp (EApp (EVar "S.filter") (ELam ((PVar "$sec$s")) (EBinOp ">=" (EVar "$sec$s") (ELit (LInt 30000))))) (EVar "source")))))))
(DTest false "a long finite sequence folds and materializes in order" (EBlock (DoLet false false (PVar "source") (EApp (EApp (EVar "S.take") (ELit (LInt 30000))) (EApp (EApp (EVar "S.unfold") (ELam ((PVar "n")) (EApp (EVar "Some") (ETuple (EVar "n") (EBinOp "+" (EVar "n") (ELit (LInt 1))))))) (ELit (LInt 1))))) (DoLet false false (PVar "values") (EApp (EVar "arrayFromList") (EApp (EVar "S.toList") (EVar "source")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 30000))) (EApp (EVar "arrayLength") (EVar "values"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 1)))) (EApp (EApp (EVar "A.get") (ELit (LInt 0))) (EVar "values"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 30000)))) (EApp (EApp (EVar "A.get") (ELit (LInt 29999))) (EVar "values"))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 450015000))) (EApp (EApp (EApp (EVar "S.fold") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))) (ELit (LInt 0))) (EVar "source"))))))))
(DTest false "fold visits elements in order with the provided seed" (EApp (EApp (EVar "expectEqual") (ELit (LString "seed:1:2:3"))) (EApp (EApp (EApp (EVar "S.fold") (ELam ((PVar "acc") (PVar "n")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "acc"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ""))))) (ELit (LString "seed"))) (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))))))
(DProp false "mapping over a sequence agrees with mapping over a list" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "S.toList") (EApp (EApp (EVar "S.map") (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (ELit (LInt 1))))) (EApp (EVar "S.fromList") (EVar "xs")))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (ELit (LInt 1))))) (EVar "xs"))))
(DProp false "filtering a sequence agrees with filtering a list" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "S.toList") (EApp (EApp (EVar "S.filter") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 0))))) (EApp (EVar "S.fromList") (EVar "xs")))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 0))))) (EVar "xs"))))
