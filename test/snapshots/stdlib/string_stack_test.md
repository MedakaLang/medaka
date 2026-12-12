# META
source_lines=16
stages=DESUGAR,MARK
# SOURCE
-- Stack-depth tests for the character-predicate functions of `stdlib/string.mdk`.
--
-- These walk a million-character string, which the interpreter cannot run: it
-- has no tail-call optimisation and caps call depth at 25000. The module is
-- therefore rostered native-only in `test/stdlib_suite_test.mdk`.

import string as S
import test.{expectAll, expectEqual, expectTrue}

test "the loops run over a million characters" =
  let big = S.repeat 1000000 "a"
  expectAll [
    expectTrue (S.all (== 'a') big),
    expectEqual 1000000 (S.countWhere (== 'a') big),
    expectEqual 1000000 (stringLength (S.takeWhile (== 'a') big)),
  ]
# DESUGAR
(DUse false (UseAlias ("string") "S"))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false) (mem "expectTrue" false))))
(DTest false "the loops run over a million characters" (EBlock (DoLet false false (PVar "big") (EApp (EApp (EVar "S.repeat") (ELit (LInt 1000000))) (ELit (LString "a")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectTrue") (EApp (EApp (EVar "S.all") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LChar "a"))))) (EVar "big"))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1000000))) (EApp (EApp (EVar "S.countWhere") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LChar "a"))))) (EVar "big"))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1000000))) (EApp (EVar "stringLength") (EApp (EApp (EVar "S.takeWhile") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LChar "a"))))) (EVar "big")))))))))
# MARK
(DUse false (UseAlias ("string") "S"))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false) (mem "expectTrue" false))))
(DTest false "the loops run over a million characters" (EBlock (DoLet false false (PVar "big") (EApp (EApp (EVar "S.repeat") (ELit (LInt 1000000))) (ELit (LString "a")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectTrue") (EApp (EApp (EVar "S.all") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LChar "a"))))) (EVar "big"))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1000000))) (EApp (EApp (EVar "S.countWhere") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LChar "a"))))) (EVar "big"))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1000000))) (EApp (EVar "stringLength") (EApp (EApp (EVar "S.takeWhile") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LChar "a"))))) (EVar "big")))))))))
