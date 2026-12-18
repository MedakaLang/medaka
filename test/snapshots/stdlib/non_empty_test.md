# META
source_lines=79
stages=DESUGAR,MARK
# SOURCE
-- Tests for `last`, `tail` and `reduce` in `stdlib/non_empty.mdk`.

import non_empty as N
import non_empty.{NonEmpty(..)}
import list as L
import test.{Expectation, expectAll, expectEqual}

-- # Agreement with the list functions

prop "last agrees with list.last" (x : Int) (xs : List Int) =
  let ne = NonEmpty x xs
  Some (N.last ne) == L.last (toList ne)

prop "tail agrees with list.tail" (x : Int) (xs : List Int) =
  let ne = NonEmpty x xs
  Some (N.tail ne) == L.tail (toList ne)

prop "reduce agrees with list.reduce" (x : Int) (xs : List Int) =
  let ne = NonEmpty x xs
  Some (N.reduce (-) ne) == L.reduce (-) (toList ne)

-- # Fold direction

-- `reduce` folds from the left, so an operator that is not commutative or
-- not associative still sees the earlier element on the left.

test "reduce folds from the left with a non-commutative operator" =
  expectEqual
    (7, "abc")
    (
      N.reduce (-) (NonEmpty 10 [1, 2]),
      N.reduce (++) (NonEmpty "a" ["b", "c"]),
    )

-- The callback sees the accumulator and the next element, in list order.
-- The result is bound before the Ref is read, so the walk has run by then.

test "reduce calls the callback once per element, left to right" =
  let seen : Ref (List (Int, Int)) = Ref []
  let step acc y =
    seen := (acc, y) :: !seen
    acc * 10 + y
  let result = N.reduce step (NonEmpty 1 [2, 3, 4])
  expectEqual (1234, [(1, 2), (12, 3), (123, 4)]) (result, L.reverse !seen)

-- # Chunk boundaries

-- The walk is chunked by 1,024 elements. These tails are 1,023, 1,024, 1,025
-- and 2,048 elements long, which straddle the chunk edge.
-- reduce (-) over 1, 2 .. n is 1 - (2 + .. + n) = 2 - n(n+1)/2.

closedDiff : Int -> Int
closedDiff n = 2 - n * (n + 1) / 2

boundaryCheck : Int -> Expectation
boundaryCheck n =
  let ne = NonEmpty 1 [2..=n]
  expectEqual (n, closedDiff n) (N.last ne, N.reduce (-) ne)

test "last and reduce match the closed forms at the chunk boundaries" =
  expectAll (map boundaryCheck [1024, 1025, 1026, 2049])

-- # Size

big : Int
big = 100000

test "last and reduce over 100000 elements" =
  let ne = NonEmpty 1 [2..=big]
  expectEqual
    (big, big * (big + 1) / 2, 2 - big * (big + 1) / 2)
    (N.last ne, N.reduce (+) ne, N.reduce (-) ne)

-- `tail` is checked without a core walk over the 99,999-element tail: its
-- head and its last element are what show it kept the whole list.

test "tail over 100000 elements keeps its head and its last element" =
  let rest = N.tail (NonEmpty 1 [2..=big])
  expectEqual (Some 2, big) (L.head rest, N.last (NonEmpty 0 rest))
# DESUGAR
(DUse false (UseAlias ("non_empty") "N"))
(DUse false (UseGroup ("non_empty") ((mem "NonEmpty" true))))
(DUse false (UseAlias ("list") "L"))
(DUse false (UseGroup ("test") ((mem "Expectation" false) (mem "expectAll" false) (mem "expectEqual" false))))
(DProp false "last agrees with list.last" ((pp "x" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "ne") (EApp (EApp (EVar "NonEmpty") (EVar "x")) (EVar "xs"))) (DoExpr (EBinOp "==" (EApp (EVar "Some") (EApp (EVar "N.last") (EVar "ne"))) (EApp (EVar "L.last") (EApp (EVar "toList") (EVar "ne")))))))
(DProp false "tail agrees with list.tail" ((pp "x" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "ne") (EApp (EApp (EVar "NonEmpty") (EVar "x")) (EVar "xs"))) (DoExpr (EBinOp "==" (EApp (EVar "Some") (EApp (EVar "N.tail") (EVar "ne"))) (EApp (EVar "L.tail") (EApp (EVar "toList") (EVar "ne")))))))
(DProp false "reduce agrees with list.reduce" ((pp "x" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "ne") (EApp (EApp (EVar "NonEmpty") (EVar "x")) (EVar "xs"))) (DoExpr (EBinOp "==" (EApp (EVar "Some") (EApp (EApp (EVar "N.reduce") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "-" (EVar "$sec$a") (EVar "$sec$b")))) (EVar "ne"))) (EApp (EApp (EVar "L.reduce") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "-" (EVar "$sec$a") (EVar "$sec$b")))) (EApp (EVar "toList") (EVar "ne")))))))
(DTest false "reduce folds from the left with a non-commutative operator" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 7)) (ELit (LString "abc")))) (ETuple (EApp (EApp (EVar "N.reduce") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "-" (EVar "$sec$a") (EVar "$sec$b")))) (EApp (EApp (EVar "NonEmpty") (ELit (LInt 10))) (EListLit (ELit (LInt 1)) (ELit (LInt 2))))) (EApp (EApp (EVar "N.reduce") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "++" (EVar "$sec$a") (EVar "$sec$b")))) (EApp (EApp (EVar "NonEmpty") (ELit (LString "a"))) (EListLit (ELit (LString "b")) (ELit (LString "c"))))))))
(DTest false "reduce calls the callback once per element, left to right" (EBlock (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))))) (DoLet false true (PVar "step") (ELam ((PVar "acc")) (ELam ((PVar "y")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (ETuple (EVar "acc") (EVar "y")) (EUnOp "!" (EVar "seen"))))) (DoExpr (EBinOp "+" (EBinOp "*" (EVar "acc") (ELit (LInt 10))) (EVar "y"))))))) (DoLet false false (PVar "result") (EApp (EApp (EVar "N.reduce") (EVar "step")) (EApp (EApp (EVar "NonEmpty") (ELit (LInt 1))) (EListLit (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 1234)) (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 2))) (ETuple (ELit (LInt 12)) (ELit (LInt 3))) (ETuple (ELit (LInt 123)) (ELit (LInt 4)))))) (ETuple (EVar "result") (EApp (EVar "L.reverse") (EUnOp "!" (EVar "seen"))))))))
(DTypeSig false "closedDiff" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "closedDiff" ((PVar "n")) (EBinOp "-" (ELit (LInt 2)) (EBinOp "/" (EBinOp "*" (EVar "n") (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (ELit (LInt 2)))))
(DTypeSig false "boundaryCheck" (TyFun (TyCon "Int") (TyCon "Expectation")))
(DFunDef false "boundaryCheck" ((PVar "n")) (EBlock (DoLet false false (PVar "ne") (EApp (EApp (EVar "NonEmpty") (ELit (LInt 1))) (ERangeList (ELit (LInt 2)) (EVar "n") true))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "n") (EApp (EVar "closedDiff") (EVar "n")))) (ETuple (EApp (EVar "N.last") (EVar "ne")) (EApp (EApp (EVar "N.reduce") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "-" (EVar "$sec$a") (EVar "$sec$b")))) (EVar "ne")))))))
(DTest false "last and reduce match the closed forms at the chunk boundaries" (EApp (EVar "expectAll") (EApp (EApp (EVar "map") (EVar "boundaryCheck")) (EListLit (ELit (LInt 1024)) (ELit (LInt 1025)) (ELit (LInt 1026)) (ELit (LInt 2049))))))
(DTypeSig false "big" (TyCon "Int"))
(DFunDef false "big" () (ELit (LInt 100000)))
(DTest false "last and reduce over 100000 elements" (EBlock (DoLet false false (PVar "ne") (EApp (EApp (EVar "NonEmpty") (ELit (LInt 1))) (ERangeList (ELit (LInt 2)) (EVar "big") true))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "big") (EBinOp "/" (EBinOp "*" (EVar "big") (EBinOp "+" (EVar "big") (ELit (LInt 1)))) (ELit (LInt 2))) (EBinOp "-" (ELit (LInt 2)) (EBinOp "/" (EBinOp "*" (EVar "big") (EBinOp "+" (EVar "big") (ELit (LInt 1)))) (ELit (LInt 2)))))) (ETuple (EApp (EVar "N.last") (EVar "ne")) (EApp (EApp (EVar "N.reduce") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))) (EVar "ne")) (EApp (EApp (EVar "N.reduce") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "-" (EVar "$sec$a") (EVar "$sec$b")))) (EVar "ne")))))))
(DTest false "tail over 100000 elements keeps its head and its last element" (EBlock (DoLet false false (PVar "rest") (EApp (EVar "N.tail") (EApp (EApp (EVar "NonEmpty") (ELit (LInt 1))) (ERangeList (ELit (LInt 2)) (EVar "big") true)))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 2))) (EVar "big"))) (ETuple (EApp (EVar "L.head") (EVar "rest")) (EApp (EVar "N.last") (EApp (EApp (EVar "NonEmpty") (ELit (LInt 0))) (EVar "rest"))))))))
# MARK
(DUse false (UseAlias ("non_empty") "N"))
(DUse false (UseGroup ("non_empty") ((mem "NonEmpty" true))))
(DUse false (UseAlias ("list") "L"))
(DUse false (UseGroup ("test") ((mem "Expectation" false) (mem "expectAll" false) (mem "expectEqual" false))))
(DProp false "last agrees with list.last" ((pp "x" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "ne") (EApp (EApp (EVar "NonEmpty") (EVar "x")) (EVar "xs"))) (DoExpr (EBinOp "==" (EApp (EVar "Some") (EApp (EVar "N.last") (EVar "ne"))) (EApp (EVar "L.last") (EApp (EMethodRef "toList") (EVar "ne")))))))
(DProp false "tail agrees with list.tail" ((pp "x" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "ne") (EApp (EApp (EVar "NonEmpty") (EVar "x")) (EVar "xs"))) (DoExpr (EBinOp "==" (EApp (EVar "Some") (EApp (EVar "N.tail") (EVar "ne"))) (EApp (EVar "L.tail") (EApp (EMethodRef "toList") (EVar "ne")))))))
(DProp false "reduce agrees with list.reduce" ((pp "x" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "ne") (EApp (EApp (EVar "NonEmpty") (EVar "x")) (EVar "xs"))) (DoExpr (EBinOp "==" (EApp (EVar "Some") (EApp (EApp (EVar "N.reduce") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "-" (EVar "$sec$a") (EVar "$sec$b")))) (EVar "ne"))) (EApp (EApp (EVar "L.reduce") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "-" (EVar "$sec$a") (EVar "$sec$b")))) (EApp (EMethodRef "toList") (EVar "ne")))))))
(DTest false "reduce folds from the left with a non-commutative operator" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 7)) (ELit (LString "abc")))) (ETuple (EApp (EApp (EVar "N.reduce") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "-" (EVar "$sec$a") (EVar "$sec$b")))) (EApp (EApp (EVar "NonEmpty") (ELit (LInt 10))) (EListLit (ELit (LInt 1)) (ELit (LInt 2))))) (EApp (EApp (EVar "N.reduce") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "++" (EVar "$sec$a") (EVar "$sec$b")))) (EApp (EApp (EVar "NonEmpty") (ELit (LString "a"))) (EListLit (ELit (LString "b")) (ELit (LString "c"))))))))
(DTest false "reduce calls the callback once per element, left to right" (EBlock (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))))) (DoLet false true (PVar "step") (ELam ((PVar "acc")) (ELam ((PVar "y")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (ETuple (EVar "acc") (EVar "y")) (EUnOp "!" (EVar "seen"))))) (DoExpr (EBinOp "+" (EBinOp "*" (EVar "acc") (ELit (LInt 10))) (EVar "y"))))))) (DoLet false false (PVar "result") (EApp (EApp (EVar "N.reduce") (EVar "step")) (EApp (EApp (EVar "NonEmpty") (ELit (LInt 1))) (EListLit (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 1234)) (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 2))) (ETuple (ELit (LInt 12)) (ELit (LInt 3))) (ETuple (ELit (LInt 123)) (ELit (LInt 4)))))) (ETuple (EVar "result") (EApp (EVar "L.reverse") (EUnOp "!" (EVar "seen"))))))))
(DTypeSig false "closedDiff" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "closedDiff" ((PVar "n")) (EBinOp "-" (ELit (LInt 2)) (EBinOp "/" (EBinOp "*" (EVar "n") (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (ELit (LInt 2)))))
(DTypeSig false "boundaryCheck" (TyFun (TyCon "Int") (TyCon "Expectation")))
(DFunDef false "boundaryCheck" ((PVar "n")) (EBlock (DoLet false false (PVar "ne") (EApp (EApp (EVar "NonEmpty") (ELit (LInt 1))) (ERangeList (ELit (LInt 2)) (EVar "n") true))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "n") (EApp (EVar "closedDiff") (EVar "n")))) (ETuple (EApp (EVar "N.last") (EVar "ne")) (EApp (EApp (EVar "N.reduce") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "-" (EVar "$sec$a") (EVar "$sec$b")))) (EVar "ne")))))))
(DTest false "last and reduce match the closed forms at the chunk boundaries" (EApp (EVar "expectAll") (EApp (EApp (EMethodRef "map") (EVar "boundaryCheck")) (EListLit (ELit (LInt 1024)) (ELit (LInt 1025)) (ELit (LInt 1026)) (ELit (LInt 2049))))))
(DTypeSig false "big" (TyCon "Int"))
(DFunDef false "big" () (ELit (LInt 100000)))
(DTest false "last and reduce over 100000 elements" (EBlock (DoLet false false (PVar "ne") (EApp (EApp (EVar "NonEmpty") (ELit (LInt 1))) (ERangeList (ELit (LInt 2)) (EVar "big") true))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "big") (EBinOp "/" (EBinOp "*" (EVar "big") (EBinOp "+" (EVar "big") (ELit (LInt 1)))) (ELit (LInt 2))) (EBinOp "-" (ELit (LInt 2)) (EBinOp "/" (EBinOp "*" (EVar "big") (EBinOp "+" (EVar "big") (ELit (LInt 1)))) (ELit (LInt 2)))))) (ETuple (EApp (EVar "N.last") (EVar "ne")) (EApp (EApp (EVar "N.reduce") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))) (EVar "ne")) (EApp (EApp (EVar "N.reduce") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "-" (EVar "$sec$a") (EVar "$sec$b")))) (EVar "ne")))))))
(DTest false "tail over 100000 elements keeps its head and its last element" (EBlock (DoLet false false (PVar "rest") (EApp (EVar "N.tail") (EApp (EApp (EVar "NonEmpty") (ELit (LInt 1))) (ERangeList (ELit (LInt 2)) (EVar "big") true)))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 2))) (EVar "big"))) (ETuple (EApp (EVar "L.head") (EVar "rest")) (EApp (EVar "N.last") (EApp (EApp (EVar "NonEmpty") (ELit (LInt 0))) (EVar "rest"))))))))
