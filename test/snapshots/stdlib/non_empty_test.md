# META
source_lines=226
stages=DESUGAR,MARK
# SOURCE
-- Tests for `last`, `tail`, `reduce`, `cons`, `reverse`, `sort`, `sortBy`,
-- `sortOn`, `zip`, `groupBy` and `group` in `stdlib/non_empty.mdk`.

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

-- # cons

test "cons puts the element in front" =
  expectEqual
    (NonEmpty 0 [1, 2], NonEmpty 0 [9])
    (N.cons 0 (NonEmpty 1 [2]), N.cons 0 (N.singleton 9))

prop "cons agrees with list cons" (x : Int) (y : Int) (ys : List Int) =
  toList (N.cons x (NonEmpty y ys)) == x :: y :: ys

-- # reverse

test "reverse of one, two and several elements" =
  expectEqual
    (NonEmpty 7 [], NonEmpty 2 [1], NonEmpty 3 [2, 1])
    (
      N.reverse (N.singleton 7),
      N.reverse (NonEmpty 1 [2]),
      N.reverse (NonEmpty 1 [2, 3]),
    )

prop "reverse agrees with list.reverse and twice is the identity" (x : Int) (xs : List Int) =
  let ne = NonEmpty x xs
  toList (N.reverse ne) == L.reverse (toList ne)
    && N.reverse (N.reverse ne) == ne

-- `list.reverse` takes one interpreter frame per element, so this length stays
-- under the interpreter's depth limit.

test "reverse of 20000 elements keeps both ends" =
  let ne = NonEmpty 1 [2..=20000]
  let r = N.reverse ne
  expectEqual (20000, 1, 20000) (N.head r, N.last r, length r)

-- # sort, sortBy and sortOn

test "sort orders ascending and keeps duplicates" =
  expectEqual
    (NonEmpty 1 [1, 2, 3], NonEmpty 7 [])
    (N.sort (NonEmpty 3 [1, 2, 1]), N.sort (N.singleton 7))

test "sortBy sorts by the comparator, and stably" =
  expectEqual
    (NonEmpty 3 [2, 1], NonEmpty (1, "b") [(1, "a"), (2, "c")])
    (
      N.sortBy (x y => compare y x) (NonEmpty 1 [3, 2]),
      N.sortBy
        ((a, _) (b, _) => compare a b)
        (NonEmpty (2, "c") [(1, "b"), (1, "a")]),
    )

test "sortOn sorts by the key, and stably" =
  expectEqual
    (NonEmpty 3 [2, 1], NonEmpty ("b", 1) [("a", 1), ("c", 2)])
    (
      N.sortOn (0 - _) (NonEmpty 1 [3, 2]),
      N.sortOn snd (NonEmpty ("c", 2) [("b", 1), ("a", 1)]),
    )

test "sortBy calls the comparator on the elements" =
  let calls : Ref Int = Ref 0
  let cmp a b =
    calls := !calls + 1
    compare a b
  let sorted = N.sortBy cmp (NonEmpty 3 [1, 2])
  expectEqual (NonEmpty 1 [2, 3], True) (sorted, !calls > 0)

test "sortOn computes the key once per element" =
  let calls : Ref Int = Ref 0
  let key x =
    calls := !calls + 1
    x
  let sorted = N.sortOn key (NonEmpty 3 [1, 2])
  expectEqual (NonEmpty 1 [2, 3], 3) (sorted, !calls)

prop "sort agrees with list.sort" (x : Int) (xs : List Int) =
  let ne = NonEmpty x xs
  toList (N.sort ne) == L.sort (toList ne)

prop "sortBy agrees with list.sortBy" (x : Int) (xs : List Int) =
  let ne = NonEmpty x xs
  let cmp = a b => compare (a % 4) (b % 4)
  toList (N.sortBy cmp ne) == L.sortBy cmp (toList ne)

prop "sortOn agrees with list.sortOn" (x : Int) (xs : List Int) =
  let ne = NonEmpty x xs
  toList (N.sortOn (a => a % 4) ne) == L.sortOn (a => a % 4) (toList ne)

prop "sort puts minimum first and maximum last" (x : Int) (xs : List Int) =
  let sorted = N.sort (NonEmpty x xs)
  N.head sorted == N.minimum sorted && N.last sorted == N.maximum sorted

-- # zip

test "zip stops at the shorter one" =
  expectEqual
    (NonEmpty (1, "a") [(2, "b")], NonEmpty (1, "a") [], NonEmpty (1, "a") [])
    (
      N.zip (NonEmpty 1 [2, 3]) (NonEmpty "a" ["b"]),
      N.zip (N.singleton 1) (NonEmpty "a" ["b"]),
      N.zip (NonEmpty 1 [2]) (N.singleton "a"),
    )

prop "zip agrees with list.zip" (x : Int) (xs : List Int) (y : Int) (ys : List Int) =
  let a = NonEmpty x xs
  let b = NonEmpty y ys
  toList (N.zip a b) == L.zip (toList a) (toList b)

-- # groupBy and group

test "group collects runs of equal neighbours, each non-empty" =
  expectEqual
    [NonEmpty 1 [1], NonEmpty 2 [], NonEmpty 3 [3, 3]]
    (N.group [1, 1, 2, 3, 3, 3])

test "group of an empty list is empty and of one element is a singleton" =
  expectEqual
    ([] : List (NonEmpty Int), [NonEmpty 5 []])
    (N.group [], N.group [5])

test "group keeps equal elements apart when they are not neighbours" =
  expectEqual [NonEmpty 1 [], NonEmpty 2 [], NonEmpty 1 []] (N.group [1, 2, 1])

test "groupBy compares each element with the first of its run" =
  expectEqual
    [NonEmpty 1 [2, 3], NonEmpty 5 [6]]
    (N.groupBy (a b => b - a < 3) [1, 2, 3, 5, 6])

test "groupBy calls the relation and keeps the groups in order" =
  let calls : Ref Int = Ref 0
  let same a b =
    calls := !calls + 1
    a == b
  let groups = N.groupBy same [1, 1, 2]
  expectEqual ([NonEmpty 1 [1], NonEmpty 2 []], 2) (groups, !calls)

prop "group agrees with list.group" (xs : List Int) =
  map toList (N.group xs) == L.group xs

prop "groupBy agrees with list.groupBy" (xs : List Int) =
  let same = a b => a % 3 == b % 3
  map toList (N.groupBy same xs) == L.groupBy same xs

prop "group concatenated recovers the list" (xs : List Int) =
  flat (map toList (N.group xs)) == xs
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
(DTest false "cons puts the element in front" (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EApp (EVar "NonEmpty") (ELit (LInt 0))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (EApp (EApp (EVar "NonEmpty") (ELit (LInt 0))) (EListLit (ELit (LInt 9)))))) (ETuple (EApp (EApp (EVar "N.cons") (ELit (LInt 0))) (EApp (EApp (EVar "NonEmpty") (ELit (LInt 1))) (EListLit (ELit (LInt 2))))) (EApp (EApp (EVar "N.cons") (ELit (LInt 0))) (EApp (EVar "N.singleton") (ELit (LInt 9)))))))
(DProp false "cons agrees with list cons" ((pp "x" (TyCon "Int")) (pp "y" (TyCon "Int")) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "toList") (EApp (EApp (EVar "N.cons") (EVar "x")) (EApp (EApp (EVar "NonEmpty") (EVar "y")) (EVar "ys")))) (EBinOp "::" (EVar "x") (EBinOp "::" (EVar "y") (EVar "ys")))))
(DTest false "reverse of one, two and several elements" (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EApp (EVar "NonEmpty") (ELit (LInt 7))) (EListLit)) (EApp (EApp (EVar "NonEmpty") (ELit (LInt 2))) (EListLit (ELit (LInt 1)))) (EApp (EApp (EVar "NonEmpty") (ELit (LInt 3))) (EListLit (ELit (LInt 2)) (ELit (LInt 1)))))) (ETuple (EApp (EVar "N.reverse") (EApp (EVar "N.singleton") (ELit (LInt 7)))) (EApp (EVar "N.reverse") (EApp (EApp (EVar "NonEmpty") (ELit (LInt 1))) (EListLit (ELit (LInt 2))))) (EApp (EVar "N.reverse") (EApp (EApp (EVar "NonEmpty") (ELit (LInt 1))) (EListLit (ELit (LInt 2)) (ELit (LInt 3))))))))
(DProp false "reverse agrees with list.reverse and twice is the identity" ((pp "x" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "ne") (EApp (EApp (EVar "NonEmpty") (EVar "x")) (EVar "xs"))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EVar "toList") (EApp (EVar "N.reverse") (EVar "ne"))) (EApp (EVar "L.reverse") (EApp (EVar "toList") (EVar "ne")))) (EBinOp "==" (EApp (EVar "N.reverse") (EApp (EVar "N.reverse") (EVar "ne"))) (EVar "ne"))))))
(DTest false "reverse of 20000 elements keeps both ends" (EBlock (DoLet false false (PVar "ne") (EApp (EApp (EVar "NonEmpty") (ELit (LInt 1))) (ERangeList (ELit (LInt 2)) (ELit (LInt 20000)) true))) (DoLet false false (PVar "r") (EApp (EVar "N.reverse") (EVar "ne"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 20000)) (ELit (LInt 1)) (ELit (LInt 20000)))) (ETuple (EApp (EVar "N.head") (EVar "r")) (EApp (EVar "N.last") (EVar "r")) (EApp (EVar "length") (EVar "r")))))))
(DTest false "sort orders ascending and keeps duplicates" (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EApp (EVar "NonEmpty") (ELit (LInt 1))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EApp (EVar "NonEmpty") (ELit (LInt 7))) (EListLit)))) (ETuple (EApp (EVar "N.sort") (EApp (EApp (EVar "NonEmpty") (ELit (LInt 3))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 1))))) (EApp (EVar "N.sort") (EApp (EVar "N.singleton") (ELit (LInt 7)))))))
(DTest false "sortBy sorts by the comparator, and stably" (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EApp (EVar "NonEmpty") (ELit (LInt 3))) (EListLit (ELit (LInt 2)) (ELit (LInt 1)))) (EApp (EApp (EVar "NonEmpty") (ETuple (ELit (LInt 1)) (ELit (LString "b")))) (EListLit (ETuple (ELit (LInt 1)) (ELit (LString "a"))) (ETuple (ELit (LInt 2)) (ELit (LString "c"))))))) (ETuple (EApp (EApp (EVar "N.sortBy") (ELam ((PVar "x") (PVar "y")) (EApp (EApp (EVar "compare") (EVar "y")) (EVar "x")))) (EApp (EApp (EVar "NonEmpty") (ELit (LInt 1))) (EListLit (ELit (LInt 3)) (ELit (LInt 2))))) (EApp (EApp (EVar "N.sortBy") (ELam ((PTuple (PVar "a") PWild) (PTuple (PVar "b") PWild)) (EApp (EApp (EVar "compare") (EVar "a")) (EVar "b")))) (EApp (EApp (EVar "NonEmpty") (ETuple (ELit (LInt 2)) (ELit (LString "c")))) (EListLit (ETuple (ELit (LInt 1)) (ELit (LString "b"))) (ETuple (ELit (LInt 1)) (ELit (LString "a")))))))))
(DTest false "sortOn sorts by the key, and stably" (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EApp (EVar "NonEmpty") (ELit (LInt 3))) (EListLit (ELit (LInt 2)) (ELit (LInt 1)))) (EApp (EApp (EVar "NonEmpty") (ETuple (ELit (LString "b")) (ELit (LInt 1)))) (EListLit (ETuple (ELit (LString "a")) (ELit (LInt 1))) (ETuple (ELit (LString "c")) (ELit (LInt 2))))))) (ETuple (EApp (EApp (EVar "N.sortOn") (ELam ((PVar "$sec$s")) (EBinOp "-" (ELit (LInt 0)) (EVar "$sec$s")))) (EApp (EApp (EVar "NonEmpty") (ELit (LInt 1))) (EListLit (ELit (LInt 3)) (ELit (LInt 2))))) (EApp (EApp (EVar "N.sortOn") (EVar "snd")) (EApp (EApp (EVar "NonEmpty") (ETuple (ELit (LString "c")) (ELit (LInt 2)))) (EListLit (ETuple (ELit (LString "b")) (ELit (LInt 1))) (ETuple (ELit (LString "a")) (ELit (LInt 1)))))))))
(DTest false "sortBy calls the comparator on the elements" (EBlock (DoLet false false (PVar "calls") (EAnnot (EApp (EVar "Ref") (ELit (LInt 0))) (TyApp (TyCon "Ref") (TyCon "Int")))) (DoLet false true (PVar "cmp") (ELam ((PVar "a")) (ELam ((PVar "b")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "compare") (EVar "a")) (EVar "b"))))))) (DoLet false false (PVar "sorted") (EApp (EApp (EVar "N.sortBy") (EVar "cmp")) (EApp (EApp (EVar "NonEmpty") (ELit (LInt 3))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EApp (EVar "NonEmpty") (ELit (LInt 1))) (EListLit (ELit (LInt 2)) (ELit (LInt 3)))) (EVar "True"))) (ETuple (EVar "sorted") (EBinOp ">" (EUnOp "!" (EVar "calls")) (ELit (LInt 0))))))))
(DTest false "sortOn computes the key once per element" (EBlock (DoLet false false (PVar "calls") (EAnnot (EApp (EVar "Ref") (ELit (LInt 0))) (TyApp (TyCon "Ref") (TyCon "Int")))) (DoLet false true (PVar "key") (ELam ((PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1))))) (DoExpr (EVar "x"))))) (DoLet false false (PVar "sorted") (EApp (EApp (EVar "N.sortOn") (EVar "key")) (EApp (EApp (EVar "NonEmpty") (ELit (LInt 3))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EApp (EVar "NonEmpty") (ELit (LInt 1))) (EListLit (ELit (LInt 2)) (ELit (LInt 3)))) (ELit (LInt 3)))) (ETuple (EVar "sorted") (EUnOp "!" (EVar "calls")))))))
(DProp false "sort agrees with list.sort" ((pp "x" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "ne") (EApp (EApp (EVar "NonEmpty") (EVar "x")) (EVar "xs"))) (DoExpr (EBinOp "==" (EApp (EVar "toList") (EApp (EVar "N.sort") (EVar "ne"))) (EApp (EVar "L.sort") (EApp (EVar "toList") (EVar "ne")))))))
(DProp false "sortBy agrees with list.sortBy" ((pp "x" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "ne") (EApp (EApp (EVar "NonEmpty") (EVar "x")) (EVar "xs"))) (DoLet false false (PVar "cmp") (ELam ((PVar "a") (PVar "b")) (EApp (EApp (EVar "compare") (EBinOp "%" (EVar "a") (ELit (LInt 4)))) (EBinOp "%" (EVar "b") (ELit (LInt 4)))))) (DoExpr (EBinOp "==" (EApp (EVar "toList") (EApp (EApp (EVar "N.sortBy") (EVar "cmp")) (EVar "ne"))) (EApp (EApp (EVar "L.sortBy") (EVar "cmp")) (EApp (EVar "toList") (EVar "ne")))))))
(DProp false "sortOn agrees with list.sortOn" ((pp "x" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "ne") (EApp (EApp (EVar "NonEmpty") (EVar "x")) (EVar "xs"))) (DoExpr (EBinOp "==" (EApp (EVar "toList") (EApp (EApp (EVar "N.sortOn") (ELam ((PVar "a")) (EBinOp "%" (EVar "a") (ELit (LInt 4))))) (EVar "ne"))) (EApp (EApp (EVar "L.sortOn") (ELam ((PVar "a")) (EBinOp "%" (EVar "a") (ELit (LInt 4))))) (EApp (EVar "toList") (EVar "ne")))))))
(DProp false "sort puts minimum first and maximum last" ((pp "x" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "sorted") (EApp (EVar "N.sort") (EApp (EApp (EVar "NonEmpty") (EVar "x")) (EVar "xs")))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EVar "N.head") (EVar "sorted")) (EApp (EVar "N.minimum") (EVar "sorted"))) (EBinOp "==" (EApp (EVar "N.last") (EVar "sorted")) (EApp (EVar "N.maximum") (EVar "sorted")))))))
(DTest false "zip stops at the shorter one" (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EApp (EVar "NonEmpty") (ETuple (ELit (LInt 1)) (ELit (LString "a")))) (EListLit (ETuple (ELit (LInt 2)) (ELit (LString "b"))))) (EApp (EApp (EVar "NonEmpty") (ETuple (ELit (LInt 1)) (ELit (LString "a")))) (EListLit)) (EApp (EApp (EVar "NonEmpty") (ETuple (ELit (LInt 1)) (ELit (LString "a")))) (EListLit)))) (ETuple (EApp (EApp (EVar "N.zip") (EApp (EApp (EVar "NonEmpty") (ELit (LInt 1))) (EListLit (ELit (LInt 2)) (ELit (LInt 3))))) (EApp (EApp (EVar "NonEmpty") (ELit (LString "a"))) (EListLit (ELit (LString "b"))))) (EApp (EApp (EVar "N.zip") (EApp (EVar "N.singleton") (ELit (LInt 1)))) (EApp (EApp (EVar "NonEmpty") (ELit (LString "a"))) (EListLit (ELit (LString "b"))))) (EApp (EApp (EVar "N.zip") (EApp (EApp (EVar "NonEmpty") (ELit (LInt 1))) (EListLit (ELit (LInt 2))))) (EApp (EVar "N.singleton") (ELit (LString "a")))))))
(DProp false "zip agrees with list.zip" ((pp "x" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "y" (TyCon "Int")) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "NonEmpty") (EVar "x")) (EVar "xs"))) (DoLet false false (PVar "b") (EApp (EApp (EVar "NonEmpty") (EVar "y")) (EVar "ys"))) (DoExpr (EBinOp "==" (EApp (EVar "toList") (EApp (EApp (EVar "N.zip") (EVar "a")) (EVar "b"))) (EApp (EApp (EVar "L.zip") (EApp (EVar "toList") (EVar "a"))) (EApp (EVar "toList") (EVar "b")))))))
(DTest false "group collects runs of equal neighbours, each non-empty" (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EApp (EVar "NonEmpty") (ELit (LInt 1))) (EListLit (ELit (LInt 1)))) (EApp (EApp (EVar "NonEmpty") (ELit (LInt 2))) (EListLit)) (EApp (EApp (EVar "NonEmpty") (ELit (LInt 3))) (EListLit (ELit (LInt 3)) (ELit (LInt 3)))))) (EApp (EVar "N.group") (EListLit (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 3)) (ELit (LInt 3))))))
(DTest false "group of an empty list is empty and of one element is a singleton" (EApp (EApp (EVar "expectEqual") (ETuple (EAnnot (EListLit) (TyApp (TyCon "List") (TyApp (TyCon "NonEmpty") (TyCon "Int")))) (EListLit (EApp (EApp (EVar "NonEmpty") (ELit (LInt 5))) (EListLit))))) (ETuple (EApp (EVar "N.group") (EListLit)) (EApp (EVar "N.group") (EListLit (ELit (LInt 5)))))))
(DTest false "group keeps equal elements apart when they are not neighbours" (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EApp (EVar "NonEmpty") (ELit (LInt 1))) (EListLit)) (EApp (EApp (EVar "NonEmpty") (ELit (LInt 2))) (EListLit)) (EApp (EApp (EVar "NonEmpty") (ELit (LInt 1))) (EListLit)))) (EApp (EVar "N.group") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 1))))))
(DTest false "groupBy compares each element with the first of its run" (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EApp (EVar "NonEmpty") (ELit (LInt 1))) (EListLit (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EApp (EVar "NonEmpty") (ELit (LInt 5))) (EListLit (ELit (LInt 6)))))) (EApp (EApp (EVar "N.groupBy") (ELam ((PVar "a") (PVar "b")) (EBinOp "<" (EBinOp "-" (EVar "b") (EVar "a")) (ELit (LInt 3))))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 5)) (ELit (LInt 6))))))
(DTest false "groupBy calls the relation and keeps the groups in order" (EBlock (DoLet false false (PVar "calls") (EAnnot (EApp (EVar "Ref") (ELit (LInt 0))) (TyApp (TyCon "Ref") (TyCon "Int")))) (DoLet false true (PVar "same") (ELam ((PVar "a")) (ELam ((PVar "b")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1))))) (DoExpr (EBinOp "==" (EVar "a") (EVar "b"))))))) (DoLet false false (PVar "groups") (EApp (EApp (EVar "N.groupBy") (EVar "same")) (EListLit (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 2))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (EApp (EApp (EVar "NonEmpty") (ELit (LInt 1))) (EListLit (ELit (LInt 1)))) (EApp (EApp (EVar "NonEmpty") (ELit (LInt 2))) (EListLit))) (ELit (LInt 2)))) (ETuple (EVar "groups") (EUnOp "!" (EVar "calls")))))))
(DProp false "group agrees with list.group" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EApp (EVar "map") (EVar "toList")) (EApp (EVar "N.group") (EVar "xs"))) (EApp (EVar "L.group") (EVar "xs"))))
(DProp false "groupBy agrees with list.groupBy" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "same") (ELam ((PVar "a") (PVar "b")) (EBinOp "==" (EBinOp "%" (EVar "a") (ELit (LInt 3))) (EBinOp "%" (EVar "b") (ELit (LInt 3)))))) (DoExpr (EBinOp "==" (EApp (EApp (EVar "map") (EVar "toList")) (EApp (EApp (EVar "N.groupBy") (EVar "same")) (EVar "xs"))) (EApp (EApp (EVar "L.groupBy") (EVar "same")) (EVar "xs"))))))
(DProp false "group concatenated recovers the list" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "flat") (EApp (EApp (EVar "map") (EVar "toList")) (EApp (EVar "N.group") (EVar "xs")))) (EVar "xs")))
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
(DTest false "cons puts the element in front" (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EApp (EVar "NonEmpty") (ELit (LInt 0))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (EApp (EApp (EVar "NonEmpty") (ELit (LInt 0))) (EListLit (ELit (LInt 9)))))) (ETuple (EApp (EApp (EVar "N.cons") (ELit (LInt 0))) (EApp (EApp (EVar "NonEmpty") (ELit (LInt 1))) (EListLit (ELit (LInt 2))))) (EApp (EApp (EVar "N.cons") (ELit (LInt 0))) (EApp (EVar "N.singleton") (ELit (LInt 9)))))))
(DProp false "cons agrees with list cons" ((pp "x" (TyCon "Int")) (pp "y" (TyCon "Int")) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EMethodRef "toList") (EApp (EApp (EVar "N.cons") (EVar "x")) (EApp (EApp (EVar "NonEmpty") (EVar "y")) (EVar "ys")))) (EBinOp "::" (EVar "x") (EBinOp "::" (EVar "y") (EVar "ys")))))
(DTest false "reverse of one, two and several elements" (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EApp (EVar "NonEmpty") (ELit (LInt 7))) (EListLit)) (EApp (EApp (EVar "NonEmpty") (ELit (LInt 2))) (EListLit (ELit (LInt 1)))) (EApp (EApp (EVar "NonEmpty") (ELit (LInt 3))) (EListLit (ELit (LInt 2)) (ELit (LInt 1)))))) (ETuple (EApp (EVar "N.reverse") (EApp (EVar "N.singleton") (ELit (LInt 7)))) (EApp (EVar "N.reverse") (EApp (EApp (EVar "NonEmpty") (ELit (LInt 1))) (EListLit (ELit (LInt 2))))) (EApp (EVar "N.reverse") (EApp (EApp (EVar "NonEmpty") (ELit (LInt 1))) (EListLit (ELit (LInt 2)) (ELit (LInt 3))))))))
(DProp false "reverse agrees with list.reverse and twice is the identity" ((pp "x" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "ne") (EApp (EApp (EVar "NonEmpty") (EVar "x")) (EVar "xs"))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EMethodRef "toList") (EApp (EVar "N.reverse") (EVar "ne"))) (EApp (EVar "L.reverse") (EApp (EMethodRef "toList") (EVar "ne")))) (EBinOp "==" (EApp (EVar "N.reverse") (EApp (EVar "N.reverse") (EVar "ne"))) (EVar "ne"))))))
(DTest false "reverse of 20000 elements keeps both ends" (EBlock (DoLet false false (PVar "ne") (EApp (EApp (EVar "NonEmpty") (ELit (LInt 1))) (ERangeList (ELit (LInt 2)) (ELit (LInt 20000)) true))) (DoLet false false (PVar "r") (EApp (EVar "N.reverse") (EVar "ne"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 20000)) (ELit (LInt 1)) (ELit (LInt 20000)))) (ETuple (EApp (EVar "N.head") (EVar "r")) (EApp (EVar "N.last") (EVar "r")) (EApp (EMethodRef "length") (EVar "r")))))))
(DTest false "sort orders ascending and keeps duplicates" (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EApp (EVar "NonEmpty") (ELit (LInt 1))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EApp (EVar "NonEmpty") (ELit (LInt 7))) (EListLit)))) (ETuple (EApp (EVar "N.sort") (EApp (EApp (EVar "NonEmpty") (ELit (LInt 3))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 1))))) (EApp (EVar "N.sort") (EApp (EVar "N.singleton") (ELit (LInt 7)))))))
(DTest false "sortBy sorts by the comparator, and stably" (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EApp (EVar "NonEmpty") (ELit (LInt 3))) (EListLit (ELit (LInt 2)) (ELit (LInt 1)))) (EApp (EApp (EVar "NonEmpty") (ETuple (ELit (LInt 1)) (ELit (LString "b")))) (EListLit (ETuple (ELit (LInt 1)) (ELit (LString "a"))) (ETuple (ELit (LInt 2)) (ELit (LString "c"))))))) (ETuple (EApp (EApp (EVar "N.sortBy") (ELam ((PVar "x") (PVar "y")) (EApp (EApp (EMethodRef "compare") (EVar "y")) (EVar "x")))) (EApp (EApp (EVar "NonEmpty") (ELit (LInt 1))) (EListLit (ELit (LInt 3)) (ELit (LInt 2))))) (EApp (EApp (EVar "N.sortBy") (ELam ((PTuple (PVar "a") PWild) (PTuple (PVar "b") PWild)) (EApp (EApp (EMethodRef "compare") (EVar "a")) (EVar "b")))) (EApp (EApp (EVar "NonEmpty") (ETuple (ELit (LInt 2)) (ELit (LString "c")))) (EListLit (ETuple (ELit (LInt 1)) (ELit (LString "b"))) (ETuple (ELit (LInt 1)) (ELit (LString "a")))))))))
(DTest false "sortOn sorts by the key, and stably" (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EApp (EVar "NonEmpty") (ELit (LInt 3))) (EListLit (ELit (LInt 2)) (ELit (LInt 1)))) (EApp (EApp (EVar "NonEmpty") (ETuple (ELit (LString "b")) (ELit (LInt 1)))) (EListLit (ETuple (ELit (LString "a")) (ELit (LInt 1))) (ETuple (ELit (LString "c")) (ELit (LInt 2))))))) (ETuple (EApp (EApp (EVar "N.sortOn") (ELam ((PVar "$sec$s")) (EBinOp "-" (ELit (LInt 0)) (EVar "$sec$s")))) (EApp (EApp (EVar "NonEmpty") (ELit (LInt 1))) (EListLit (ELit (LInt 3)) (ELit (LInt 2))))) (EApp (EApp (EVar "N.sortOn") (EVar "snd")) (EApp (EApp (EVar "NonEmpty") (ETuple (ELit (LString "c")) (ELit (LInt 2)))) (EListLit (ETuple (ELit (LString "b")) (ELit (LInt 1))) (ETuple (ELit (LString "a")) (ELit (LInt 1)))))))))
(DTest false "sortBy calls the comparator on the elements" (EBlock (DoLet false false (PVar "calls") (EAnnot (EApp (EVar "Ref") (ELit (LInt 0))) (TyApp (TyCon "Ref") (TyCon "Int")))) (DoLet false true (PVar "cmp") (ELam ((PVar "a")) (ELam ((PVar "b")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EMethodRef "compare") (EVar "a")) (EVar "b"))))))) (DoLet false false (PVar "sorted") (EApp (EApp (EVar "N.sortBy") (EVar "cmp")) (EApp (EApp (EVar "NonEmpty") (ELit (LInt 3))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EApp (EVar "NonEmpty") (ELit (LInt 1))) (EListLit (ELit (LInt 2)) (ELit (LInt 3)))) (EVar "True"))) (ETuple (EVar "sorted") (EBinOp ">" (EUnOp "!" (EVar "calls")) (ELit (LInt 0))))))))
(DTest false "sortOn computes the key once per element" (EBlock (DoLet false false (PVar "calls") (EAnnot (EApp (EVar "Ref") (ELit (LInt 0))) (TyApp (TyCon "Ref") (TyCon "Int")))) (DoLet false true (PVar "key") (ELam ((PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1))))) (DoExpr (EVar "x"))))) (DoLet false false (PVar "sorted") (EApp (EApp (EVar "N.sortOn") (EVar "key")) (EApp (EApp (EVar "NonEmpty") (ELit (LInt 3))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EApp (EVar "NonEmpty") (ELit (LInt 1))) (EListLit (ELit (LInt 2)) (ELit (LInt 3)))) (ELit (LInt 3)))) (ETuple (EVar "sorted") (EUnOp "!" (EVar "calls")))))))
(DProp false "sort agrees with list.sort" ((pp "x" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "ne") (EApp (EApp (EVar "NonEmpty") (EVar "x")) (EVar "xs"))) (DoExpr (EBinOp "==" (EApp (EMethodRef "toList") (EApp (EVar "N.sort") (EVar "ne"))) (EApp (EVar "L.sort") (EApp (EMethodRef "toList") (EVar "ne")))))))
(DProp false "sortBy agrees with list.sortBy" ((pp "x" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "ne") (EApp (EApp (EVar "NonEmpty") (EVar "x")) (EVar "xs"))) (DoLet false false (PVar "cmp") (ELam ((PVar "a") (PVar "b")) (EApp (EApp (EMethodRef "compare") (EBinOp "%" (EVar "a") (ELit (LInt 4)))) (EBinOp "%" (EVar "b") (ELit (LInt 4)))))) (DoExpr (EBinOp "==" (EApp (EMethodRef "toList") (EApp (EApp (EVar "N.sortBy") (EVar "cmp")) (EVar "ne"))) (EApp (EApp (EVar "L.sortBy") (EVar "cmp")) (EApp (EMethodRef "toList") (EVar "ne")))))))
(DProp false "sortOn agrees with list.sortOn" ((pp "x" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "ne") (EApp (EApp (EVar "NonEmpty") (EVar "x")) (EVar "xs"))) (DoExpr (EBinOp "==" (EApp (EMethodRef "toList") (EApp (EApp (EVar "N.sortOn") (ELam ((PVar "a")) (EBinOp "%" (EVar "a") (ELit (LInt 4))))) (EVar "ne"))) (EApp (EApp (EVar "L.sortOn") (ELam ((PVar "a")) (EBinOp "%" (EVar "a") (ELit (LInt 4))))) (EApp (EMethodRef "toList") (EVar "ne")))))))
(DProp false "sort puts minimum first and maximum last" ((pp "x" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "sorted") (EApp (EVar "N.sort") (EApp (EApp (EVar "NonEmpty") (EVar "x")) (EVar "xs")))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EVar "N.head") (EVar "sorted")) (EApp (EVar "N.minimum") (EVar "sorted"))) (EBinOp "==" (EApp (EVar "N.last") (EVar "sorted")) (EApp (EVar "N.maximum") (EVar "sorted")))))))
(DTest false "zip stops at the shorter one" (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EApp (EVar "NonEmpty") (ETuple (ELit (LInt 1)) (ELit (LString "a")))) (EListLit (ETuple (ELit (LInt 2)) (ELit (LString "b"))))) (EApp (EApp (EVar "NonEmpty") (ETuple (ELit (LInt 1)) (ELit (LString "a")))) (EListLit)) (EApp (EApp (EVar "NonEmpty") (ETuple (ELit (LInt 1)) (ELit (LString "a")))) (EListLit)))) (ETuple (EApp (EApp (EVar "N.zip") (EApp (EApp (EVar "NonEmpty") (ELit (LInt 1))) (EListLit (ELit (LInt 2)) (ELit (LInt 3))))) (EApp (EApp (EVar "NonEmpty") (ELit (LString "a"))) (EListLit (ELit (LString "b"))))) (EApp (EApp (EVar "N.zip") (EApp (EVar "N.singleton") (ELit (LInt 1)))) (EApp (EApp (EVar "NonEmpty") (ELit (LString "a"))) (EListLit (ELit (LString "b"))))) (EApp (EApp (EVar "N.zip") (EApp (EApp (EVar "NonEmpty") (ELit (LInt 1))) (EListLit (ELit (LInt 2))))) (EApp (EVar "N.singleton") (ELit (LString "a")))))))
(DProp false "zip agrees with list.zip" ((pp "x" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "y" (TyCon "Int")) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "NonEmpty") (EVar "x")) (EVar "xs"))) (DoLet false false (PVar "b") (EApp (EApp (EVar "NonEmpty") (EVar "y")) (EVar "ys"))) (DoExpr (EBinOp "==" (EApp (EMethodRef "toList") (EApp (EApp (EVar "N.zip") (EVar "a")) (EVar "b"))) (EApp (EApp (EVar "L.zip") (EApp (EMethodRef "toList") (EVar "a"))) (EApp (EMethodRef "toList") (EVar "b")))))))
(DTest false "group collects runs of equal neighbours, each non-empty" (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EApp (EVar "NonEmpty") (ELit (LInt 1))) (EListLit (ELit (LInt 1)))) (EApp (EApp (EVar "NonEmpty") (ELit (LInt 2))) (EListLit)) (EApp (EApp (EVar "NonEmpty") (ELit (LInt 3))) (EListLit (ELit (LInt 3)) (ELit (LInt 3)))))) (EApp (EVar "N.group") (EListLit (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 3)) (ELit (LInt 3))))))
(DTest false "group of an empty list is empty and of one element is a singleton" (EApp (EApp (EVar "expectEqual") (ETuple (EAnnot (EListLit) (TyApp (TyCon "List") (TyApp (TyCon "NonEmpty") (TyCon "Int")))) (EListLit (EApp (EApp (EVar "NonEmpty") (ELit (LInt 5))) (EListLit))))) (ETuple (EApp (EVar "N.group") (EListLit)) (EApp (EVar "N.group") (EListLit (ELit (LInt 5)))))))
(DTest false "group keeps equal elements apart when they are not neighbours" (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EApp (EVar "NonEmpty") (ELit (LInt 1))) (EListLit)) (EApp (EApp (EVar "NonEmpty") (ELit (LInt 2))) (EListLit)) (EApp (EApp (EVar "NonEmpty") (ELit (LInt 1))) (EListLit)))) (EApp (EVar "N.group") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 1))))))
(DTest false "groupBy compares each element with the first of its run" (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EApp (EVar "NonEmpty") (ELit (LInt 1))) (EListLit (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EApp (EVar "NonEmpty") (ELit (LInt 5))) (EListLit (ELit (LInt 6)))))) (EApp (EApp (EVar "N.groupBy") (ELam ((PVar "a") (PVar "b")) (EBinOp "<" (EBinOp "-" (EVar "b") (EVar "a")) (ELit (LInt 3))))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 5)) (ELit (LInt 6))))))
(DTest false "groupBy calls the relation and keeps the groups in order" (EBlock (DoLet false false (PVar "calls") (EAnnot (EApp (EVar "Ref") (ELit (LInt 0))) (TyApp (TyCon "Ref") (TyCon "Int")))) (DoLet false true (PVar "same") (ELam ((PVar "a")) (ELam ((PVar "b")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1))))) (DoExpr (EBinOp "==" (EVar "a") (EVar "b"))))))) (DoLet false false (PVar "groups") (EApp (EApp (EVar "N.groupBy") (EVar "same")) (EListLit (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 2))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (EApp (EApp (EVar "NonEmpty") (ELit (LInt 1))) (EListLit (ELit (LInt 1)))) (EApp (EApp (EVar "NonEmpty") (ELit (LInt 2))) (EListLit))) (ELit (LInt 2)))) (ETuple (EVar "groups") (EUnOp "!" (EVar "calls")))))))
(DProp false "group agrees with list.group" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EApp (EMethodRef "map") (EMethodRef "toList")) (EApp (EVar "N.group") (EVar "xs"))) (EApp (EVar "L.group") (EVar "xs"))))
(DProp false "groupBy agrees with list.groupBy" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "same") (ELam ((PVar "a") (PVar "b")) (EBinOp "==" (EBinOp "%" (EVar "a") (ELit (LInt 3))) (EBinOp "%" (EVar "b") (ELit (LInt 3)))))) (DoExpr (EBinOp "==" (EApp (EApp (EMethodRef "map") (EMethodRef "toList")) (EApp (EApp (EVar "N.groupBy") (EVar "same")) (EVar "xs"))) (EApp (EApp (EVar "L.groupBy") (EVar "same")) (EVar "xs"))))))
(DProp false "group concatenated recovers the list" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EDictApp "flat") (EApp (EApp (EMethodRef "map") (EMethodRef "toList")) (EApp (EVar "N.group") (EVar "xs")))) (EVar "xs")))
