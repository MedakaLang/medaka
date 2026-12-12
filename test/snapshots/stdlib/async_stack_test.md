# META
source_lines=66
stages=DESUGAR,MARK
# SOURCE
-- Large-input tests for `concurrentAtMost` and `withPermit` of
-- `stdlib/async.mdk`.
--
-- These run lists of 20,000 tasks through a pool or a semaphore, which the tree evaluator
-- cannot do in reasonable time: it has no tail-call optimisation and caps call
-- depth at 25000.  The module is therefore rostered native-only in
-- `test/stdlib_suite_test.mdk`.

import async.{
  Async,
  concurrent,
  concurrentAtMost,
  liftIO,
  newSemaphore,
  runAsync,
  withPermit,
  yield,
}
import list.{isSorted}
import test.{expectAll, expectAtMost, expectEqual, expectTrue}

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

test "20,000 tasks that each take one of 8 permits answer their values in input order" =
  let tasks sem = map (k => withPermit sem (deferPure k)) [0..=19999]
  let values =
    runAsync (deferThen (newSemaphore 8) (sem => concurrent (tasks sem)))
  expectEqual [0..=19999] values

-- Counts itself inside while it yields once, and answers `k`.
holding : Ref Int -> Ref Int -> Int -> Async e Int
holding inside peak k = deferThen (liftIO (u =>
  enterOne inside peak)) (_ => deferThen yield (_ => liftIO (u =>
  leaveOne inside k)))

test "20,000 tasks that each yield inside one of 8 permits answer their values in input order, with at most 8 inside at once" =
  let inside = Ref 0
  let peak = Ref 0
  let task sem k = withPermit sem (holding inside peak k)
  let values =
    runAsync
      (deferThen (newSemaphore 8) (sem =>
        concurrent (map (task sem) [0..=19999])))
  expectAll [expectEqual [0..=19999] values, expectAtMost 8 !peak]

enterOne : Ref Int -> Ref Int -> Unit
enterOne inside peak =
  inside := !inside + 1
  peak := max !peak !inside

leaveOne : Ref Int -> Int -> Int
leaveOne inside k =
  inside := !inside - 1
  k
# DESUGAR
(DUse false (UseGroup ("async") ((mem "Async" false) (mem "concurrent" false) (mem "concurrentAtMost" false) (mem "liftIO" false) (mem "newSemaphore" false) (mem "runAsync" false) (mem "withPermit" false) (mem "yield" false))))
(DUse false (UseGroup ("list") ((mem "isSorted" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectAtMost" false) (mem "expectEqual" false) (mem "expectTrue" false))))
(DTest false "20,000 trivial tasks with a limit of 8 answer their values in input order" (EBlock (DoLet false false (PVar "values") (EApp (EVar "runAsync") (EApp (EApp (EVar "concurrentAtMost") (ELit (LInt 8))) (EApp (EApp (EVar "map") (ELam ((PVar "k")) (EApp (EVar "deferPure") (EVar "k")))) (ERangeList (ELit (LInt 0)) (ELit (LInt 19999)) true))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ERangeList (ELit (LInt 0)) (ELit (LInt 19999)) true)) (EVar "values")))))
(DTest false "20,000 tasks that each yield, with a limit of 8, answer their values in input order" (EBlock (DoLet false false (PVar "tasks") (EApp (EApp (EVar "map") (ELam ((PVar "k")) (EApp (EApp (EVar "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EVar "deferPure") (EBinOp "*" (EVar "k") (ELit (LInt 2)))))))) (ERangeList (ELit (LInt 0)) (ELit (LInt 19999)) true))) (DoLet false false (PVar "values") (EApp (EVar "runAsync") (EApp (EApp (EVar "concurrentAtMost") (ELit (LInt 8))) (EVar "tasks")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 20000))) (EApp (EVar "length") (EVar "values"))) (EApp (EVar "expectTrue") (EApp (EVar "isSorted") (EVar "values"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "sum") (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "*" (EVar "$sec$s") (ELit (LInt 2))))) (ERangeList (ELit (LInt 0)) (ELit (LInt 19999)) true)))) (EApp (EVar "sum") (EVar "values"))))))))
(DTest false "20,000 tasks that each take one of 8 permits answer their values in input order" (EBlock (DoLet false true (PVar "tasks") (ELam ((PVar "sem")) (EApp (EApp (EVar "map") (ELam ((PVar "k")) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EVar "deferPure") (EVar "k"))))) (ERangeList (ELit (LInt 0)) (ELit (LInt 19999)) true)))) (DoLet false false (PVar "values") (EApp (EVar "runAsync") (EApp (EApp (EVar "deferThen") (EApp (EVar "newSemaphore") (ELit (LInt 8)))) (ELam ((PVar "sem")) (EApp (EVar "concurrent") (EApp (EVar "tasks") (EVar "sem"))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ERangeList (ELit (LInt 0)) (ELit (LInt 19999)) true)) (EVar "values")))))
(DTypeSig false "holding" (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int"))))))
(DFunDef false "holding" ((PVar "inside") (PVar "peak") (PVar "k")) (EApp (EApp (EVar "deferThen") (EApp (EVar "liftIO") (ELam ((PVar "u")) (EApp (EApp (EVar "enterOne") (EVar "inside")) (EVar "peak"))))) (ELam (PWild) (EApp (EApp (EVar "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EVar "liftIO") (ELam ((PVar "u")) (EApp (EApp (EVar "leaveOne") (EVar "inside")) (EVar "k")))))))))
(DTest false "20,000 tasks that each yield inside one of 8 permits answer their values in input order, with at most 8 inside at once" (EBlock (DoLet false false (PVar "inside") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "peak") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false true (PVar "task") (ELam ((PVar "sem")) (ELam ((PVar "k")) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EApp (EApp (EVar "holding") (EVar "inside")) (EVar "peak")) (EVar "k")))))) (DoLet false false (PVar "values") (EApp (EVar "runAsync") (EApp (EApp (EVar "deferThen") (EApp (EVar "newSemaphore") (ELit (LInt 8)))) (ELam ((PVar "sem")) (EApp (EVar "concurrent") (EApp (EApp (EVar "map") (EApp (EVar "task") (EVar "sem"))) (ERangeList (ELit (LInt 0)) (ELit (LInt 19999)) true))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ERangeList (ELit (LInt 0)) (ELit (LInt 19999)) true)) (EVar "values")) (EApp (EApp (EVar "expectAtMost") (ELit (LInt 8))) (EUnOp "!" (EVar "peak"))))))))
(DTypeSig false "enterOne" (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyCon "Unit"))))
(DFunDef false "enterOne" ((PVar "inside") (PVar "peak")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "inside")) (EBinOp "+" (EUnOp "!" (EVar "inside")) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "peak")) (EApp (EApp (EVar "max") (EUnOp "!" (EVar "peak"))) (EUnOp "!" (EVar "inside")))))))
(DTypeSig false "leaveOne" (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "leaveOne" ((PVar "inside") (PVar "k")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "inside")) (EBinOp "-" (EUnOp "!" (EVar "inside")) (ELit (LInt 1))))) (DoExpr (EVar "k"))))
# MARK
(DUse false (UseGroup ("async") ((mem "Async" false) (mem "concurrent" false) (mem "concurrentAtMost" false) (mem "liftIO" false) (mem "newSemaphore" false) (mem "runAsync" false) (mem "withPermit" false) (mem "yield" false))))
(DUse false (UseGroup ("list") ((mem "isSorted" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectAtMost" false) (mem "expectEqual" false) (mem "expectTrue" false))))
(DTest false "20,000 trivial tasks with a limit of 8 answer their values in input order" (EBlock (DoLet false false (PVar "values") (EApp (EVar "runAsync") (EApp (EApp (EVar "concurrentAtMost") (ELit (LInt 8))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "k")) (EApp (EMethodRef "deferPure") (EVar "k")))) (ERangeList (ELit (LInt 0)) (ELit (LInt 19999)) true))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ERangeList (ELit (LInt 0)) (ELit (LInt 19999)) true)) (EVar "values")))))
(DTest false "20,000 tasks that each yield, with a limit of 8, answer their values in input order" (EBlock (DoLet false false (PVar "tasks") (EApp (EApp (EMethodRef "map") (ELam ((PVar "k")) (EApp (EApp (EMethodRef "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EMethodRef "deferPure") (EBinOp "*" (EVar "k") (ELit (LInt 2)))))))) (ERangeList (ELit (LInt 0)) (ELit (LInt 19999)) true))) (DoLet false false (PVar "values") (EApp (EVar "runAsync") (EApp (EApp (EVar "concurrentAtMost") (ELit (LInt 8))) (EVar "tasks")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 20000))) (EApp (EMethodRef "length") (EVar "values"))) (EApp (EVar "expectTrue") (EApp (EVar "isSorted") (EVar "values"))) (EApp (EApp (EVar "expectEqual") (EApp (EDictApp "sum") (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "*" (EVar "$sec$s") (ELit (LInt 2))))) (ERangeList (ELit (LInt 0)) (ELit (LInt 19999)) true)))) (EApp (EDictApp "sum") (EVar "values"))))))))
(DTest false "20,000 tasks that each take one of 8 permits answer their values in input order" (EBlock (DoLet false true (PVar "tasks") (ELam ((PVar "sem")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "k")) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EMethodRef "deferPure") (EVar "k"))))) (ERangeList (ELit (LInt 0)) (ELit (LInt 19999)) true)))) (DoLet false false (PVar "values") (EApp (EVar "runAsync") (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "newSemaphore") (ELit (LInt 8)))) (ELam ((PVar "sem")) (EApp (EVar "concurrent") (EApp (EVar "tasks") (EVar "sem"))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ERangeList (ELit (LInt 0)) (ELit (LInt 19999)) true)) (EVar "values")))))
(DTypeSig false "holding" (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Async") (TyVar "e")) (TyCon "Int"))))))
(DFunDef false "holding" ((PVar "inside") (PVar "peak") (PVar "k")) (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "liftIO") (ELam ((PVar "u")) (EApp (EApp (EVar "enterOne") (EVar "inside")) (EVar "peak"))))) (ELam (PWild) (EApp (EApp (EMethodRef "deferThen") (EVar "yield")) (ELam (PWild) (EApp (EVar "liftIO") (ELam ((PVar "u")) (EApp (EApp (EVar "leaveOne") (EVar "inside")) (EVar "k")))))))))
(DTest false "20,000 tasks that each yield inside one of 8 permits answer their values in input order, with at most 8 inside at once" (EBlock (DoLet false false (PVar "inside") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "peak") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false true (PVar "task") (ELam ((PVar "sem")) (ELam ((PVar "k")) (EApp (EApp (EVar "withPermit") (EVar "sem")) (EApp (EApp (EApp (EVar "holding") (EVar "inside")) (EVar "peak")) (EVar "k")))))) (DoLet false false (PVar "values") (EApp (EVar "runAsync") (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "newSemaphore") (ELit (LInt 8)))) (ELam ((PVar "sem")) (EApp (EVar "concurrent") (EApp (EApp (EMethodRef "map") (EApp (EVar "task") (EVar "sem"))) (ERangeList (ELit (LInt 0)) (ELit (LInt 19999)) true))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ERangeList (ELit (LInt 0)) (ELit (LInt 19999)) true)) (EVar "values")) (EApp (EApp (EVar "expectAtMost") (ELit (LInt 8))) (EUnOp "!" (EVar "peak"))))))))
(DTypeSig false "enterOne" (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyCon "Unit"))))
(DFunDef false "enterOne" ((PVar "inside") (PVar "peak")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "inside")) (EBinOp "+" (EUnOp "!" (EVar "inside")) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "peak")) (EApp (EApp (EMethodRef "max") (EUnOp "!" (EVar "peak"))) (EUnOp "!" (EVar "inside")))))))
(DTypeSig false "leaveOne" (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "leaveOne" ((PVar "inside") (PVar "k")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "inside")) (EBinOp "-" (EUnOp "!" (EVar "inside")) (ELit (LInt 1))))) (DoExpr (EVar "k"))))
