# META
source_lines=24
stages=DESUGAR,MARK
# SOURCE
-- Large-input tests for `concurrentAtMost` of `stdlib/async.mdk`.
--
-- These run lists of 20,000 tasks through a pool, which the tree evaluator
-- cannot do in reasonable time: it has no tail-call optimisation and caps call
-- depth at 25000.  The module is therefore rostered native-only in
-- `test/stdlib_suite_test.mdk`.

import async.{concurrentAtMost, runAsync, yield}
import list.{isSorted}
import test.{expectAll, expectEqual, expectTrue}

test "20,000 trivial tasks with a limit of 8 answer their values in input order" =
  let values =
    runAsync (concurrentAtMost 8 (map (k => deferPure k) [0..=19999]))
  expectEqual [0..=19999] values

test "20,000 tasks that each yield, with a limit of 8, answer their values in input order" =
  let tasks = map (k => deferThen yield (_ => deferPure (k * 2))) [0..=19999]
  let values = runAsync (concurrentAtMost 8 tasks)
  expectAll [
    expectEqual 20000 (length values),
    expectTrue (isSorted values),
    expectEqual (sum (map (* 2) [0..=19999])) (sum values),
  ]
# DESUGAR
(DUse false (UseGroup ("async") ((mem "concurrentAtMost" false) (mem "runAsync" false) (mem "yield" false))))
(DUse false (UseGroup ("list") ((mem "isSorted" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false) (mem "expectTrue" false))))
(DTest false "20,000 trivial tasks with a limit of 8 answer their values in input order" (EBlock (DoLet false false (PVar "values") (EApp (EVar "runAsync") (EApp (EApp (EVar "concurrentAtMost") (ELit (LInt 8))) (EApp (EApp (EVar "map") (ELam ((PVar "k")) (EApp (EVar "deferPure") (EVar "k")))) (ERangeList (ELit (LInt 0)) (ELit (LInt 19999)) true))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ERangeList (ELit (LInt 0)) (ELit (LInt 19999)) true)) (EVar "values")))))
(DTest false "20,000 tasks that each yield, with a limit of 8, answer their values in input order" (EBlock (DoLet false false (PVar "tasks") (EApp (EApp (EVar "map") (ELam ((PVar "k")) (EApp (EApp (EVar "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EVar "deferPure") (EBinOp "*" (EVar "k") (ELit (LInt 2)))))))) (ERangeList (ELit (LInt 0)) (ELit (LInt 19999)) true))) (DoLet false false (PVar "values") (EApp (EVar "runAsync") (EApp (EApp (EVar "concurrentAtMost") (ELit (LInt 8))) (EVar "tasks")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 20000))) (EApp (EVar "length") (EVar "values"))) (EApp (EVar "expectTrue") (EApp (EVar "isSorted") (EVar "values"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "sum") (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "*" (EVar "$sec$s") (ELit (LInt 2))))) (ERangeList (ELit (LInt 0)) (ELit (LInt 19999)) true)))) (EApp (EVar "sum") (EVar "values"))))))))
# MARK
(DUse false (UseGroup ("async") ((mem "concurrentAtMost" false) (mem "runAsync" false) (mem "yield" false))))
(DUse false (UseGroup ("list") ((mem "isSorted" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false) (mem "expectTrue" false))))
(DTest false "20,000 trivial tasks with a limit of 8 answer their values in input order" (EBlock (DoLet false false (PVar "values") (EApp (EVar "runAsync") (EApp (EApp (EVar "concurrentAtMost") (ELit (LInt 8))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "k")) (EApp (EMethodRef "deferPure") (EVar "k")))) (ERangeList (ELit (LInt 0)) (ELit (LInt 19999)) true))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ERangeList (ELit (LInt 0)) (ELit (LInt 19999)) true)) (EVar "values")))))
(DTest false "20,000 tasks that each yield, with a limit of 8, answer their values in input order" (EBlock (DoLet false false (PVar "tasks") (EApp (EApp (EMethodRef "map") (ELam ((PVar "k")) (EApp (EApp (EMethodRef "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EMethodRef "deferPure") (EBinOp "*" (EVar "k") (ELit (LInt 2)))))))) (ERangeList (ELit (LInt 0)) (ELit (LInt 19999)) true))) (DoLet false false (PVar "values") (EApp (EVar "runAsync") (EApp (EApp (EVar "concurrentAtMost") (ELit (LInt 8))) (EVar "tasks")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 20000))) (EApp (EMethodRef "length") (EVar "values"))) (EApp (EVar "expectTrue") (EApp (EVar "isSorted") (EVar "values"))) (EApp (EApp (EVar "expectEqual") (EApp (EDictApp "sum") (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "*" (EVar "$sec$s") (ELit (LInt 2))))) (ERangeList (ELit (LInt 0)) (ELit (LInt 19999)) true)))) (EApp (EDictApp "sum") (EVar "values"))))))))
