# META
source_lines=94
stages=DESUGAR,MARK
# SOURCE
-- Large-input tests for `stdlib/diff.mdk`: inputs past the search bound, which
-- are split at a middle snake, and texts of 20,000 lines.
--
-- The interpreter cannot run the 20,000-line texts: it has no tail-call
-- optimisation and caps call depth at 25000. The module is therefore rostered
-- native-only in `test/stdlib_suite_test.mdk`.

import diff.{Edit(..), editScript, unified}
import string.{concat, split, startsWith}
import test.{expectEach, expectEqual}

newSide : List (Edit a) -> List a
newSide script = flatMap pickNew script

pickNew : Edit a -> List a
pickNew (Keep x) = [x]
pickNew (Insert x) = [x]
pickNew (Delete _) = []

oldSide : List (Edit a) -> List a
oldSide script = flatMap pickOld script

pickOld : Edit a -> List a
pickOld (Keep x) = [x]
pickOld (Delete x) = [x]
pickOld (Insert _) = []

keeps : List (Edit a) -> Int
keeps script = count isKeep script

isKeep : Edit a -> Bool
isKeep (Keep _) = True
isKeep _ = False

test "inputs far apart are split under the real bound" =
  let a = [1..=520]
  let b = [1001..=1520]
  let script = editScript a b
  expectEach [
    ("every element is an edit", expectEqual 1040 (length script)),
    ("the old side", expectEqual a (oldSide script)),
    ("the new side", expectEqual b (newSide script)),
  ]

test "inputs that share half their elements are split under the real bound" =
  let a = [1..=1200]
  let b = filter (x => x % 2 == 1) a ++ [2001..=2600]
  let script = editScript a b
  expectEach [
    ("the odd numbers are kept", expectEqual 600 (keeps script)),
    ("the rest are edits", expectEqual 1800 (length script)),
    ("the old side", expectEqual a (oldSide script)),
    ("the new side", expectEqual b (newSide script)),
  ]

-- The lines of a text of `count` lines: `tag` and the line number, with the
-- tag `odd` instead on every tenth line when `tenth` is set.
bigText : String -> String -> Bool -> Int -> String
bigText tag odd tenth count =
  concat (map (bigLine tag odd tenth) [0..=count - 1])

bigLine : String -> String -> Bool -> Int -> String
bigLine tag odd tenth i =
  if tenth && i % 10 == 0 then "\{odd}\{i}\n" else "\{tag}\{i}\n"

-- The number of lines of the result that start with `sign`, header lines apart.
signed : String -> String -> Int
signed sign result = count (isChange sign) (split "\n" result)

isChange : String -> String -> Bool
isChange sign l =
  startsWith sign l && not (startsWith "---" l) && not (startsWith "+++" l)

test "every line of 20,000 changed" =
  let result =
    unified
      3
      ("A", bigText "a" "a" False 20000)
      ("B", bigText "b" "b" False 20000)
  expectEach [
    ("deletions", expectEqual 20000 (signed "-" result)),
    ("insertions", expectEqual 20000 (signed "+" result)),
  ]

test "every tenth line of 20,000 changed" =
  let result =
    unified
      3
      ("A", bigText "a" "x" True 20000)
      ("B", bigText "a" "y" True 20000)
  expectEach [
    ("deletions", expectEqual 2000 (signed "-" result)),
    ("insertions", expectEqual 2000 (signed "+" result)),
  ]
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("diff") ((mem "Edit" true) (mem "editScript" false) (mem "unified" false))))
(DUse false (UseGroup ("string") ((mem "concat" false) (mem "split" false) (mem "startsWith" false))))
(DUse false (UseGroup ("test") ((mem "expectEach" false) (mem "expectEqual" false))))
(DTypeSig false "newSide" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Edit") (TyVar "a"))) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "newSide" ((PVar "script")) (EApp (EApp (EVar "flatMap") (EVar "pickNew")) (EVar "script")))
(DTypeSig false "pickNew" (TyFun (TyApp (TyCon "Edit") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "pickNew" ((PCon "Keep" (PVar "x"))) (EListLit (EVar "x")))
(DFunDef false "pickNew" ((PCon "Insert" (PVar "x"))) (EListLit (EVar "x")))
(DFunDef false "pickNew" ((PCon "Delete" PWild)) (EListLit))
(DTypeSig false "oldSide" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Edit") (TyVar "a"))) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "oldSide" ((PVar "script")) (EApp (EApp (EVar "flatMap") (EVar "pickOld")) (EVar "script")))
(DTypeSig false "pickOld" (TyFun (TyApp (TyCon "Edit") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "pickOld" ((PCon "Keep" (PVar "x"))) (EListLit (EVar "x")))
(DFunDef false "pickOld" ((PCon "Delete" (PVar "x"))) (EListLit (EVar "x")))
(DFunDef false "pickOld" ((PCon "Insert" PWild)) (EListLit))
(DTypeSig false "keeps" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Edit") (TyVar "a"))) (TyCon "Int")))
(DFunDef false "keeps" ((PVar "script")) (EApp (EApp (EVar "count") (EVar "isKeep")) (EVar "script")))
(DTypeSig false "isKeep" (TyFun (TyApp (TyCon "Edit") (TyVar "a")) (TyCon "Bool")))
(DFunDef false "isKeep" ((PCon "Keep" PWild)) (EVar "True"))
(DFunDef false "isKeep" (PWild) (EVar "False"))
(DTest false "inputs far apart are split under the real bound" (EBlock (DoLet false false (PVar "a") (ERangeList (ELit (LInt 1)) (ELit (LInt 520)) true)) (DoLet false false (PVar "b") (ERangeList (ELit (LInt 1001)) (ELit (LInt 1520)) true)) (DoLet false false (PVar "script") (EApp (EApp (EVar "editScript") (EVar "a")) (EVar "b"))) (DoExpr (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "every element is an edit")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1040))) (EApp (EVar "length") (EVar "script")))) (ETuple (ELit (LString "the old side")) (EApp (EApp (EVar "expectEqual") (EVar "a")) (EApp (EVar "oldSide") (EVar "script")))) (ETuple (ELit (LString "the new side")) (EApp (EApp (EVar "expectEqual") (EVar "b")) (EApp (EVar "newSide") (EVar "script")))))))))
(DTest false "inputs that share half their elements are split under the real bound" (EBlock (DoLet false false (PVar "a") (ERangeList (ELit (LInt 1)) (ELit (LInt 1200)) true)) (DoLet false false (PVar "b") (EBinOp "++" (EApp (EApp (EVar "filter") (ELam ((PVar "x")) (EBinOp "==" (EBinOp "%" (EVar "x") (ELit (LInt 2))) (ELit (LInt 1))))) (EVar "a")) (ERangeList (ELit (LInt 2001)) (ELit (LInt 2600)) true))) (DoLet false false (PVar "script") (EApp (EApp (EVar "editScript") (EVar "a")) (EVar "b"))) (DoExpr (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "the odd numbers are kept")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 600))) (EApp (EVar "keeps") (EVar "script")))) (ETuple (ELit (LString "the rest are edits")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1800))) (EApp (EVar "length") (EVar "script")))) (ETuple (ELit (LString "the old side")) (EApp (EApp (EVar "expectEqual") (EVar "a")) (EApp (EVar "oldSide") (EVar "script")))) (ETuple (ELit (LString "the new side")) (EApp (EApp (EVar "expectEqual") (EVar "b")) (EApp (EVar "newSide") (EVar "script")))))))))
(DTypeSig false "bigText" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyCon "Int") (TyCon "String"))))))
(DFunDef false "bigText" ((PVar "tag") (PVar "odd") (PVar "tenth") (PVar "count")) (EApp (EVar "concat") (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "bigLine") (EVar "tag")) (EVar "odd")) (EVar "tenth"))) (ERangeList (ELit (LInt 0)) (EBinOp "-" (EVar "count") (ELit (LInt 1))) true))))
(DTypeSig false "bigLine" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyCon "Int") (TyCon "String"))))))
(DFunDef false "bigLine" ((PVar "tag") (PVar "odd") (PVar "tenth") (PVar "i")) (EIf (EBinOp "&&" (EVar "tenth") (EBinOp "==" (EBinOp "%" (EVar "i") (ELit (LInt 10))) (ELit (LInt 0)))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "odd"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "i"))) (ELit (LString "\n"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "tag"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "i"))) (ELit (LString "\n")))))
(DTypeSig false "signed" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "signed" ((PVar "sign") (PVar "result")) (EApp (EApp (EVar "count") (EApp (EVar "isChange") (EVar "sign"))) (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EVar "result"))))
(DTypeSig false "isChange" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isChange" ((PVar "sign") (PVar "l")) (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "startsWith") (EVar "sign")) (EVar "l")) (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "---"))) (EVar "l")))) (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "+++"))) (EVar "l")))))
(DTest false "every line of 20,000 changed" (EBlock (DoLet false false (PVar "result") (EApp (EApp (EApp (EVar "unified") (ELit (LInt 3))) (ETuple (ELit (LString "A")) (EApp (EApp (EApp (EApp (EVar "bigText") (ELit (LString "a"))) (ELit (LString "a"))) (EVar "False")) (ELit (LInt 20000))))) (ETuple (ELit (LString "B")) (EApp (EApp (EApp (EApp (EVar "bigText") (ELit (LString "b"))) (ELit (LString "b"))) (EVar "False")) (ELit (LInt 20000)))))) (DoExpr (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "deletions")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 20000))) (EApp (EApp (EVar "signed") (ELit (LString "-"))) (EVar "result")))) (ETuple (ELit (LString "insertions")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 20000))) (EApp (EApp (EVar "signed") (ELit (LString "+"))) (EVar "result")))))))))
(DTest false "every tenth line of 20,000 changed" (EBlock (DoLet false false (PVar "result") (EApp (EApp (EApp (EVar "unified") (ELit (LInt 3))) (ETuple (ELit (LString "A")) (EApp (EApp (EApp (EApp (EVar "bigText") (ELit (LString "a"))) (ELit (LString "x"))) (EVar "True")) (ELit (LInt 20000))))) (ETuple (ELit (LString "B")) (EApp (EApp (EApp (EApp (EVar "bigText") (ELit (LString "a"))) (ELit (LString "y"))) (EVar "True")) (ELit (LInt 20000)))))) (DoExpr (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "deletions")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 2000))) (EApp (EApp (EVar "signed") (ELit (LString "-"))) (EVar "result")))) (ETuple (ELit (LString "insertions")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 2000))) (EApp (EApp (EVar "signed") (ELit (LString "+"))) (EVar "result")))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("diff") ((mem "Edit" true) (mem "editScript" false) (mem "unified" false))))
(DUse false (UseGroup ("string") ((mem "concat" false) (mem "split" false) (mem "startsWith" false))))
(DUse false (UseGroup ("test") ((mem "expectEach" false) (mem "expectEqual" false))))
(DTypeSig false "newSide" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Edit") (TyVar "a"))) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "newSide" ((PVar "script")) (EApp (EApp (EDictApp "flatMap") (EVar "pickNew")) (EVar "script")))
(DTypeSig false "pickNew" (TyFun (TyApp (TyCon "Edit") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "pickNew" ((PCon "Keep" (PVar "x"))) (EListLit (EVar "x")))
(DFunDef false "pickNew" ((PCon "Insert" (PVar "x"))) (EListLit (EVar "x")))
(DFunDef false "pickNew" ((PCon "Delete" PWild)) (EListLit))
(DTypeSig false "oldSide" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Edit") (TyVar "a"))) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "oldSide" ((PVar "script")) (EApp (EApp (EDictApp "flatMap") (EVar "pickOld")) (EVar "script")))
(DTypeSig false "pickOld" (TyFun (TyApp (TyCon "Edit") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "pickOld" ((PCon "Keep" (PVar "x"))) (EListLit (EVar "x")))
(DFunDef false "pickOld" ((PCon "Delete" (PVar "x"))) (EListLit (EVar "x")))
(DFunDef false "pickOld" ((PCon "Insert" PWild)) (EListLit))
(DTypeSig false "keeps" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Edit") (TyVar "a"))) (TyCon "Int")))
(DFunDef false "keeps" ((PVar "script")) (EApp (EApp (EDictApp "count") (EVar "isKeep")) (EVar "script")))
(DTypeSig false "isKeep" (TyFun (TyApp (TyCon "Edit") (TyVar "a")) (TyCon "Bool")))
(DFunDef false "isKeep" ((PCon "Keep" PWild)) (EVar "True"))
(DFunDef false "isKeep" (PWild) (EVar "False"))
(DTest false "inputs far apart are split under the real bound" (EBlock (DoLet false false (PVar "a") (ERangeList (ELit (LInt 1)) (ELit (LInt 520)) true)) (DoLet false false (PVar "b") (ERangeList (ELit (LInt 1001)) (ELit (LInt 1520)) true)) (DoLet false false (PVar "script") (EApp (EApp (EVar "editScript") (EVar "a")) (EVar "b"))) (DoExpr (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "every element is an edit")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1040))) (EApp (EMethodRef "length") (EVar "script")))) (ETuple (ELit (LString "the old side")) (EApp (EApp (EVar "expectEqual") (EVar "a")) (EApp (EVar "oldSide") (EVar "script")))) (ETuple (ELit (LString "the new side")) (EApp (EApp (EVar "expectEqual") (EVar "b")) (EApp (EVar "newSide") (EVar "script")))))))))
(DTest false "inputs that share half their elements are split under the real bound" (EBlock (DoLet false false (PVar "a") (ERangeList (ELit (LInt 1)) (ELit (LInt 1200)) true)) (DoLet false false (PVar "b") (EBinOp "++" (EApp (EApp (EMethodRef "filter") (ELam ((PVar "x")) (EBinOp "==" (EBinOp "%" (EVar "x") (ELit (LInt 2))) (ELit (LInt 1))))) (EVar "a")) (ERangeList (ELit (LInt 2001)) (ELit (LInt 2600)) true))) (DoLet false false (PVar "script") (EApp (EApp (EVar "editScript") (EVar "a")) (EVar "b"))) (DoExpr (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "the odd numbers are kept")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 600))) (EApp (EVar "keeps") (EVar "script")))) (ETuple (ELit (LString "the rest are edits")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1800))) (EApp (EMethodRef "length") (EVar "script")))) (ETuple (ELit (LString "the old side")) (EApp (EApp (EVar "expectEqual") (EVar "a")) (EApp (EVar "oldSide") (EVar "script")))) (ETuple (ELit (LString "the new side")) (EApp (EApp (EVar "expectEqual") (EVar "b")) (EApp (EVar "newSide") (EVar "script")))))))))
(DTypeSig false "bigText" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyCon "Int") (TyCon "String"))))))
(DFunDef false "bigText" ((PVar "tag") (PVar "odd") (PVar "tenth") (PVar "count")) (EApp (EVar "concat") (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "bigLine") (EVar "tag")) (EVar "odd")) (EVar "tenth"))) (ERangeList (ELit (LInt 0)) (EBinOp "-" (EDictApp "count") (ELit (LInt 1))) true))))
(DTypeSig false "bigLine" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyCon "Int") (TyCon "String"))))))
(DFunDef false "bigLine" ((PVar "tag") (PVar "odd") (PVar "tenth") (PVar "i")) (EIf (EBinOp "&&" (EVar "tenth") (EBinOp "==" (EBinOp "%" (EVar "i") (ELit (LInt 10))) (ELit (LInt 0)))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "odd"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "i"))) (ELit (LString "\n"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "tag"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "i"))) (ELit (LString "\n")))))
(DTypeSig false "signed" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "signed" ((PVar "sign") (PVar "result")) (EApp (EApp (EDictApp "count") (EApp (EVar "isChange") (EVar "sign"))) (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EVar "result"))))
(DTypeSig false "isChange" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isChange" ((PVar "sign") (PVar "l")) (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "startsWith") (EVar "sign")) (EVar "l")) (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "---"))) (EVar "l")))) (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "+++"))) (EVar "l")))))
(DTest false "every line of 20,000 changed" (EBlock (DoLet false false (PVar "result") (EApp (EApp (EApp (EVar "unified") (ELit (LInt 3))) (ETuple (ELit (LString "A")) (EApp (EApp (EApp (EApp (EVar "bigText") (ELit (LString "a"))) (ELit (LString "a"))) (EVar "False")) (ELit (LInt 20000))))) (ETuple (ELit (LString "B")) (EApp (EApp (EApp (EApp (EVar "bigText") (ELit (LString "b"))) (ELit (LString "b"))) (EVar "False")) (ELit (LInt 20000)))))) (DoExpr (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "deletions")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 20000))) (EApp (EApp (EVar "signed") (ELit (LString "-"))) (EVar "result")))) (ETuple (ELit (LString "insertions")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 20000))) (EApp (EApp (EVar "signed") (ELit (LString "+"))) (EVar "result")))))))))
(DTest false "every tenth line of 20,000 changed" (EBlock (DoLet false false (PVar "result") (EApp (EApp (EApp (EVar "unified") (ELit (LInt 3))) (ETuple (ELit (LString "A")) (EApp (EApp (EApp (EApp (EVar "bigText") (ELit (LString "a"))) (ELit (LString "x"))) (EVar "True")) (ELit (LInt 20000))))) (ETuple (ELit (LString "B")) (EApp (EApp (EApp (EApp (EVar "bigText") (ELit (LString "a"))) (ELit (LString "y"))) (EVar "True")) (ELit (LInt 20000)))))) (DoExpr (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "deletions")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 2000))) (EApp (EApp (EVar "signed") (ELit (LString "-"))) (EVar "result")))) (ETuple (ELit (LString "insertions")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 2000))) (EApp (EApp (EVar "signed") (ELit (LString "+"))) (EVar "result")))))))))
