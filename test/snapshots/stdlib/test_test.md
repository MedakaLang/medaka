# META
source_lines=55
stages=DESUGAR,MARK
# SOURCE
import test.{Expectation(..), expectEqual, expectOkThen, expectTrue}
import test_process.{withScratchDir}
import string.{contains, lines}
import list.{drop, head}

-- The message of [x], or "" when it passed.
messageOf : Expectation -> String
messageOf (Fail message _ _) = message
messageOf (Pass _ _) = ""

longList : List Int
longList = [1..=60]

changedAt31 : List Int
changedAt31 = [1..=30] ++ [0] ++ [32..=60]

test "a short failure is one line naming both values" =
  expectEqual
    "expected [1, 2] but got [1, 3]"
    (messageOf (expectEqual [1, 2] [1, 3]))

test "a long failure starts where the two renderings first differ" =
  let message = messageOf (expectEqual longList changedAt31)
  expectEqual
    (Some
      "the printed forms first differ at character 113: expected `…21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31, 32, 33, 34, 35, 36, 37, 38, 39, 40, …` but got `…21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 0, 32, 33, 34, 35, 36, 37, 38, 39, 40, 4…`")
    (head (lines message))

test "a long failure gives both values in full on lines of their own" =
  let message = messageOf (expectEqual longList changedAt31)
  expectEqual
    ["expected: \{debug longList}", "got: \{debug changedAt31}"]
    (drop 1 (lines message))

test "a failure too long to print whole gives the lengths instead" =
  let message = messageOf (expectEqual [1..=2000] [0..=1999])
  expectEqual
    [
      "the printed forms are 10893 and 10890 characters long, too long to print whole",
    ]
    (drop 1 (lines message))

test "a long value that the other one starts with differs where the shorter ends" =
  let message = messageOf (expectEqual [1..=60] [1..=59])
  expectTrue (contains "first differ at character" message)

test "a passing comparison has no message" =
  expectEqual "" (messageOf (expectEqual longList [1..=60]))

test "expectOkThen hands the value on to a continuation that performs effects" = withScratchDir
  (dir =>
    let path = "\{dir}/note"
    expectOkThen
      (_ => expectEqual (Ok "kept") (readFile path))
      (writeFile path "kept"))
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("test") ((mem "Expectation" true) (mem "expectEqual" false) (mem "expectOkThen" false) (mem "expectTrue" false))))
(DUse false (UseGroup ("test_process") ((mem "withScratchDir" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "lines" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "head" false))))
(DTypeSig false "messageOf" (TyFun (TyCon "Expectation") (TyCon "String")))
(DFunDef false "messageOf" ((PCon "Fail" (PVar "message") PWild PWild)) (EVar "message"))
(DFunDef false "messageOf" ((PCon "Pass" PWild PWild)) (ELit (LString "")))
(DTypeSig false "longList" (TyApp (TyCon "List") (TyCon "Int")))
(DFunDef false "longList" () (ERangeList (ELit (LInt 1)) (ELit (LInt 60)) true))
(DTypeSig false "changedAt31" (TyApp (TyCon "List") (TyCon "Int")))
(DFunDef false "changedAt31" () (EBinOp "++" (EBinOp "++" (ERangeList (ELit (LInt 1)) (ELit (LInt 30)) true) (EListLit (ELit (LInt 0)))) (ERangeList (ELit (LInt 32)) (ELit (LInt 60)) true)))
(DTest false "a short failure is one line naming both values" (EApp (EApp (EVar "expectEqual") (ELit (LString "expected [1, 2] but got [1, 3]"))) (EApp (EVar "messageOf") (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (EListLit (ELit (LInt 1)) (ELit (LInt 3)))))))
(DTest false "a long failure starts where the two renderings first differ" (EBlock (DoLet false false (PVar "message") (EApp (EVar "messageOf") (EApp (EApp (EVar "expectEqual") (EVar "longList")) (EVar "changedAt31")))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "the printed forms first differ at character 113: expected `…21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31, 32, 33, 34, 35, 36, 37, 38, 39, 40, …` but got `…21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 0, 32, 33, 34, 35, 36, 37, 38, 39, 40, 4…`")))) (EApp (EVar "head") (EApp (EVar "lines") (EVar "message")))))))
(DTest false "a long failure gives both values in full on lines of their own" (EBlock (DoLet false false (PVar "message") (EApp (EVar "messageOf") (EApp (EApp (EVar "expectEqual") (EVar "longList")) (EVar "changedAt31")))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "expected: ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "longList")))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "got: ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "changedAt31")))) (ELit (LString ""))))) (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EApp (EVar "lines") (EVar "message")))))))
(DTest false "a failure too long to print whole gives the lengths instead" (EBlock (DoLet false false (PVar "message") (EApp (EVar "messageOf") (EApp (EApp (EVar "expectEqual") (ERangeList (ELit (LInt 1)) (ELit (LInt 2000)) true)) (ERangeList (ELit (LInt 0)) (ELit (LInt 1999)) true)))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "the printed forms are 10893 and 10890 characters long, too long to print whole")))) (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EApp (EVar "lines") (EVar "message")))))))
(DTest false "a long value that the other one starts with differs where the shorter ends" (EBlock (DoLet false false (PVar "message") (EApp (EVar "messageOf") (EApp (EApp (EVar "expectEqual") (ERangeList (ELit (LInt 1)) (ELit (LInt 60)) true)) (ERangeList (ELit (LInt 1)) (ELit (LInt 59)) true)))) (DoExpr (EApp (EVar "expectTrue") (EApp (EApp (EVar "contains") (ELit (LString "first differ at character"))) (EVar "message"))))))
(DTest false "a passing comparison has no message" (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EVar "messageOf") (EApp (EApp (EVar "expectEqual") (EVar "longList")) (ERangeList (ELit (LInt 1)) (ELit (LInt 60)) true)))))
(DTest false "expectOkThen hands the value on to a continuation that performs effects" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/note")))) (DoExpr (EApp (EApp (EVar "expectOkThen") (ELam (PWild) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "kept")))) (EApp (EVar "readFile") (EVar "path"))))) (EApp (EApp (EVar "writeFile") (EVar "path")) (ELit (LString "kept")))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("test") ((mem "Expectation" true) (mem "expectEqual" false) (mem "expectOkThen" false) (mem "expectTrue" false))))
(DUse false (UseGroup ("test_process") ((mem "withScratchDir" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "lines" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "head" false))))
(DTypeSig false "messageOf" (TyFun (TyCon "Expectation") (TyCon "String")))
(DFunDef false "messageOf" ((PCon "Fail" (PVar "message") PWild PWild)) (EVar "message"))
(DFunDef false "messageOf" ((PCon "Pass" PWild PWild)) (ELit (LString "")))
(DTypeSig false "longList" (TyApp (TyCon "List") (TyCon "Int")))
(DFunDef false "longList" () (ERangeList (ELit (LInt 1)) (ELit (LInt 60)) true))
(DTypeSig false "changedAt31" (TyApp (TyCon "List") (TyCon "Int")))
(DFunDef false "changedAt31" () (EBinOp "++" (EBinOp "++" (ERangeList (ELit (LInt 1)) (ELit (LInt 30)) true) (EListLit (ELit (LInt 0)))) (ERangeList (ELit (LInt 32)) (ELit (LInt 60)) true)))
(DTest false "a short failure is one line naming both values" (EApp (EApp (EVar "expectEqual") (ELit (LString "expected [1, 2] but got [1, 3]"))) (EApp (EVar "messageOf") (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (EListLit (ELit (LInt 1)) (ELit (LInt 3)))))))
(DTest false "a long failure starts where the two renderings first differ" (EBlock (DoLet false false (PVar "message") (EApp (EVar "messageOf") (EApp (EApp (EVar "expectEqual") (EVar "longList")) (EVar "changedAt31")))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "the printed forms first differ at character 113: expected `…21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31, 32, 33, 34, 35, 36, 37, 38, 39, 40, …` but got `…21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 0, 32, 33, 34, 35, 36, 37, 38, 39, 40, 4…`")))) (EApp (EVar "head") (EApp (EVar "lines") (EVar "message")))))))
(DTest false "a long failure gives both values in full on lines of their own" (EBlock (DoLet false false (PVar "message") (EApp (EVar "messageOf") (EApp (EApp (EVar "expectEqual") (EVar "longList")) (EVar "changedAt31")))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "expected: ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "longList")))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "got: ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "changedAt31")))) (ELit (LString ""))))) (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EApp (EVar "lines") (EVar "message")))))))
(DTest false "a failure too long to print whole gives the lengths instead" (EBlock (DoLet false false (PVar "message") (EApp (EVar "messageOf") (EApp (EApp (EVar "expectEqual") (ERangeList (ELit (LInt 1)) (ELit (LInt 2000)) true)) (ERangeList (ELit (LInt 0)) (ELit (LInt 1999)) true)))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "the printed forms are 10893 and 10890 characters long, too long to print whole")))) (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EApp (EVar "lines") (EVar "message")))))))
(DTest false "a long value that the other one starts with differs where the shorter ends" (EBlock (DoLet false false (PVar "message") (EApp (EVar "messageOf") (EApp (EApp (EVar "expectEqual") (ERangeList (ELit (LInt 1)) (ELit (LInt 60)) true)) (ERangeList (ELit (LInt 1)) (ELit (LInt 59)) true)))) (DoExpr (EApp (EVar "expectTrue") (EApp (EApp (EVar "contains") (ELit (LString "first differ at character"))) (EVar "message"))))))
(DTest false "a passing comparison has no message" (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EVar "messageOf") (EApp (EApp (EVar "expectEqual") (EVar "longList")) (ERangeList (ELit (LInt 1)) (ELit (LInt 60)) true)))))
(DTest false "expectOkThen hands the value on to a continuation that performs effects" (EApp (EVar "withScratchDir") (ELam ((PVar "dir")) (EBlock (DoLet false false (PVar "path") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/note")))) (DoExpr (EApp (EApp (EVar "expectOkThen") (ELam (PWild) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LString "kept")))) (EApp (EVar "readFile") (EVar "path"))))) (EApp (EApp (EVar "writeFile") (EVar "path")) (ELit (LString "kept")))))))))
