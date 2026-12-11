# META
source_lines=35
stages=DESUGAR,MARK
# SOURCE
-- Large-input tests for `sort` and `sortBy` of `stdlib/list.mdk`.
--
-- These build and sort lists of 200,000 elements, which the interpreter
-- cannot run: it has no tail-call optimisation and caps call depth at 25000.
-- The module is therefore rostered native-only in
-- `test/stdlib_suite_test.mdk`.

import list.{isSorted, mapWithIndex, sort, sortBy}
import test.{expectAll, expectEqual, expectTrue}

-- `n` Ints in `[0, range)` in no order: successive multiples of a step taken
-- modulo a prime, so neighbours rise and fall and no long run is in order.
scattered : Int -> Int -> List Int
scattered n range = map (i => i * 618033 % 1000003 % range) [1..=n]

test "200,000 scattered Ints sort into order and keep their elements" =
  let xs = scattered 200000 1000000
  let sorted = sort xs
  expectAll [
    expectEqual 200000 (length sorted),
    expectTrue (isSorted sorted),
    expectEqual (sum xs) (sum sorted),
  ]

test "200,000 pairs sort by their first component and keep equal ones in order" =
  let keys = scattered 200000 50
  let tagged = mapWithIndex (i k => (k, i)) keys
  let sorted = sortBy (a b => compare (fst a) (fst b)) tagged
  expectAll
    [
      expectEqual 200000 (length sorted),
      -- Stable: among equal keys the positions still ascend, which is the
      -- order of the pairs as whole values.
      expectTrue (isSorted sorted),
    ]
# DESUGAR
(DUse false (UseGroup ("list") ((mem "isSorted" false) (mem "mapWithIndex" false) (mem "sort" false) (mem "sortBy" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false) (mem "expectTrue" false))))
(DTypeSig false "scattered" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "scattered" ((PVar "n") (PVar "range")) (EApp (EApp (EVar "map") (ELam ((PVar "i")) (EBinOp "%" (EBinOp "%" (EBinOp "*" (EVar "i") (ELit (LInt 618033))) (ELit (LInt 1000003))) (EVar "range")))) (ERangeList (ELit (LInt 1)) (EVar "n") true)))
(DTest false "200,000 scattered Ints sort into order and keep their elements" (EBlock (DoLet false false (PVar "xs") (EApp (EApp (EVar "scattered") (ELit (LInt 200000))) (ELit (LInt 1000000)))) (DoLet false false (PVar "sorted") (EApp (EVar "sort") (EVar "xs"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 200000))) (EApp (EVar "length") (EVar "sorted"))) (EApp (EVar "expectTrue") (EApp (EVar "isSorted") (EVar "sorted"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "sum") (EVar "xs"))) (EApp (EVar "sum") (EVar "sorted"))))))))
(DTest false "200,000 pairs sort by their first component and keep equal ones in order" (EBlock (DoLet false false (PVar "keys") (EApp (EApp (EVar "scattered") (ELit (LInt 200000))) (ELit (LInt 50)))) (DoLet false false (PVar "tagged") (EApp (EApp (EVar "mapWithIndex") (ELam ((PVar "i") (PVar "k")) (ETuple (EVar "k") (EVar "i")))) (EVar "keys"))) (DoLet false false (PVar "sorted") (EApp (EApp (EVar "sortBy") (ELam ((PVar "a") (PVar "b")) (EApp (EApp (EVar "compare") (EApp (EVar "fst") (EVar "a"))) (EApp (EVar "fst") (EVar "b"))))) (EVar "tagged"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 200000))) (EApp (EVar "length") (EVar "sorted"))) (EApp (EVar "expectTrue") (EApp (EVar "isSorted") (EVar "sorted"))))))))
# MARK
(DUse false (UseGroup ("list") ((mem "isSorted" false) (mem "mapWithIndex" false) (mem "sort" false) (mem "sortBy" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false) (mem "expectTrue" false))))
(DTypeSig false "scattered" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "scattered" ((PVar "n") (PVar "range")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (EBinOp "%" (EBinOp "%" (EBinOp "*" (EVar "i") (ELit (LInt 618033))) (ELit (LInt 1000003))) (EVar "range")))) (ERangeList (ELit (LInt 1)) (EVar "n") true)))
(DTest false "200,000 scattered Ints sort into order and keep their elements" (EBlock (DoLet false false (PVar "xs") (EApp (EApp (EVar "scattered") (ELit (LInt 200000))) (ELit (LInt 1000000)))) (DoLet false false (PVar "sorted") (EApp (EVar "sort") (EVar "xs"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 200000))) (EApp (EMethodRef "length") (EVar "sorted"))) (EApp (EVar "expectTrue") (EApp (EVar "isSorted") (EVar "sorted"))) (EApp (EApp (EVar "expectEqual") (EApp (EDictApp "sum") (EVar "xs"))) (EApp (EDictApp "sum") (EVar "sorted"))))))))
(DTest false "200,000 pairs sort by their first component and keep equal ones in order" (EBlock (DoLet false false (PVar "keys") (EApp (EApp (EVar "scattered") (ELit (LInt 200000))) (ELit (LInt 50)))) (DoLet false false (PVar "tagged") (EApp (EApp (EVar "mapWithIndex") (ELam ((PVar "i") (PVar "k")) (ETuple (EVar "k") (EVar "i")))) (EVar "keys"))) (DoLet false false (PVar "sorted") (EApp (EApp (EVar "sortBy") (ELam ((PVar "a") (PVar "b")) (EApp (EApp (EMethodRef "compare") (EApp (EVar "fst") (EVar "a"))) (EApp (EVar "fst") (EVar "b"))))) (EVar "tagged"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 200000))) (EApp (EMethodRef "length") (EVar "sorted"))) (EApp (EVar "expectTrue") (EApp (EVar "isSorted") (EVar "sorted"))))))))
