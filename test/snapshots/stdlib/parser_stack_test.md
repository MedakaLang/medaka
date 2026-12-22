# META
source_lines=41
stages=DESUGAR,MARK
# SOURCE
-- Long-input tests for `stdlib/parser.mdk`.
--
-- `many`, `sepBy` and `chain` read 100,000 items here, which the interpreter
-- cannot run: it has no tail-call optimisation and caps call depth at 25000.
-- This file is therefore rostered native-only in `test/stdlib_suite_test.mdk`.

import parser.{Parser, chain, char, digit, many, run, sepBy}
import string as String
import test.{expectEqual}

-- An operator parser returning `f`.
operator : Char -> (Int -> Int -> Int) -> Parser (Int -> Int -> Int)
operator c f = deferMap (_ => f) (char c)

test "many reads 100,000 items" =
  expectEqual
    (Ok 100000)
    (run (deferMap length (many (char 'a'))) (String.repeat 100000 "a"))

test "sepBy reads 100,000 items" =
  expectEqual
    (Ok 100000)
    (run
      (deferMap length (sepBy digit (char ',')))
      ("7" ++ String.repeat 99999 ",7"))

test "chain reads 100,000 operands" =
  expectEqual
    (Ok 100000)
    (run
      (chain (deferMap (_ => 1) digit) (operator '+' (+)))
      ("1" ++ String.repeat 99999 "+1"))

test "an error after 100,000 lines has the right line" =
  expectEqual
    (Err "line 100001, column 1: unexpected 'x', expected 'a' or end of input")
    (mapErr
      display
      (run
        (many (deferThen (char 'a') (_ => char '\n')))
        (String.repeat 100000 "a\n" ++ "x")))
# DESUGAR
(DUse false (UseGroup ("parser") ((mem "Parser" false) (mem "chain" false) (mem "char" false) (mem "digit" false) (mem "many" false) (mem "run" false) (mem "sepBy" false))))
(DUse false (UseAlias ("string") "String"))
(DUse false (UseGroup ("test") ((mem "expectEqual" false))))
(DTypeSig false "operator" (TyFun (TyCon "Char") (TyFun (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "Parser") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))))
(DFunDef false "operator" ((PVar "c") (PVar "f")) (EApp (EApp (EVar "deferMap") (ELam (PWild) (EVar "f"))) (EApp (EVar "char") (EVar "c"))))
(DTest false "many reads 100,000 items" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 100000)))) (EApp (EApp (EVar "run") (EApp (EApp (EVar "deferMap") (EVar "length")) (EApp (EVar "many") (EApp (EVar "char") (ELit (LChar "a")))))) (EApp (EApp (EVar "String.repeat") (ELit (LInt 100000))) (ELit (LString "a"))))))
(DTest false "sepBy reads 100,000 items" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 100000)))) (EApp (EApp (EVar "run") (EApp (EApp (EVar "deferMap") (EVar "length")) (EApp (EApp (EVar "sepBy") (EVar "digit")) (EApp (EVar "char") (ELit (LChar ",")))))) (EBinOp "++" (ELit (LString "7")) (EApp (EApp (EVar "String.repeat") (ELit (LInt 99999))) (ELit (LString ",7")))))))
(DTest false "chain reads 100,000 operands" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 100000)))) (EApp (EApp (EVar "run") (EApp (EApp (EVar "chain") (EApp (EApp (EVar "deferMap") (ELam (PWild) (ELit (LInt 1)))) (EVar "digit"))) (EApp (EApp (EVar "operator") (ELit (LChar "+"))) (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))))) (EBinOp "++" (ELit (LString "1")) (EApp (EApp (EVar "String.repeat") (ELit (LInt 99999))) (ELit (LString "+1")))))))
(DTest false "an error after 100,000 lines has the right line" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 100001, column 1: unexpected 'x', expected 'a' or end of input")))) (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EApp (EVar "run") (EApp (EVar "many") (EApp (EApp (EVar "deferThen") (EApp (EVar "char") (ELit (LChar "a")))) (ELam (PWild) (EApp (EVar "char") (ELit (LChar "\n"))))))) (EBinOp "++" (EApp (EApp (EVar "String.repeat") (ELit (LInt 100000))) (ELit (LString "a\n"))) (ELit (LString "x")))))))
# MARK
(DUse false (UseGroup ("parser") ((mem "Parser" false) (mem "chain" false) (mem "char" false) (mem "digit" false) (mem "many" false) (mem "run" false) (mem "sepBy" false))))
(DUse false (UseAlias ("string") "String"))
(DUse false (UseGroup ("test") ((mem "expectEqual" false))))
(DTypeSig false "operator" (TyFun (TyCon "Char") (TyFun (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "Parser") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))))
(DFunDef false "operator" ((PVar "c") (PVar "f")) (EApp (EApp (EMethodRef "deferMap") (ELam (PWild) (EVar "f"))) (EApp (EVar "char") (EVar "c"))))
(DTest false "many reads 100,000 items" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 100000)))) (EApp (EApp (EVar "run") (EApp (EApp (EMethodRef "deferMap") (EMethodRef "length")) (EApp (EVar "many") (EApp (EVar "char") (ELit (LChar "a")))))) (EApp (EApp (EVar "String.repeat") (ELit (LInt 100000))) (ELit (LString "a"))))))
(DTest false "sepBy reads 100,000 items" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 100000)))) (EApp (EApp (EVar "run") (EApp (EApp (EMethodRef "deferMap") (EMethodRef "length")) (EApp (EApp (EVar "sepBy") (EVar "digit")) (EApp (EVar "char") (ELit (LChar ",")))))) (EBinOp "++" (ELit (LString "7")) (EApp (EApp (EVar "String.repeat") (ELit (LInt 99999))) (ELit (LString ",7")))))))
(DTest false "chain reads 100,000 operands" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 100000)))) (EApp (EApp (EVar "run") (EApp (EApp (EVar "chain") (EApp (EApp (EMethodRef "deferMap") (ELam (PWild) (ELit (LInt 1)))) (EVar "digit"))) (EApp (EApp (EVar "operator") (ELit (LChar "+"))) (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))))) (EBinOp "++" (ELit (LString "1")) (EApp (EApp (EVar "String.repeat") (ELit (LInt 99999))) (ELit (LString "+1")))))))
(DTest false "an error after 100,000 lines has the right line" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (ELit (LString "line 100001, column 1: unexpected 'x', expected 'a' or end of input")))) (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EApp (EVar "run") (EApp (EVar "many") (EApp (EApp (EMethodRef "deferThen") (EApp (EVar "char") (ELit (LChar "a")))) (ELam (PWild) (EApp (EVar "char") (ELit (LChar "\n"))))))) (EBinOp "++" (EApp (EApp (EVar "String.repeat") (ELit (LInt 100000))) (ELit (LString "a\n"))) (ELit (LString "x")))))))
