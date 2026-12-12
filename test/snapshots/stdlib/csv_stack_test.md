# META
source_lines=46
stages=DESUGAR,MARK
# SOURCE
-- Large-input tests for `parse` of `stdlib/csv.mdk`.
--
-- These read texts of 100,000 and of a million lines, which the interpreter
-- cannot run: its row loop meets the call-depth limit of 25000 once per row.
-- The module is therefore rostered native-only in
-- `test/stdlib_suite_test.mdk`.

import csv.{parse}
import list.{last}
import string.{concat, repeat}
import test.{expectEach, expectEqual}

-- Built from repeated chunks so that no list here is longer than 1,000.
oneColumn : String
oneColumn = repeat 1000 (concat (map (i => "v\{i}\n") [1..=1000]))

eightColumns : String
eightColumns =
  repeat 500 (concat (map (i => "a\{i},b,c,d,e,f,g,\"h\{i}\"\r\n") [1..=200]))

fieldCount : List (List String) -> Int
fieldCount rows = sum (map length rows)

test "a one-column file of a million lines reads to that many rows" = expectEach
  [
    ("rows", expectEqual (Ok 1000000) (map length (parse oneColumn))),
    ("fields", expectEqual (Ok 1000000) (map fieldCount (parse oneColumn))),
    (
      "last row",
      expectEqual
        (Ok (Some ["v1000"]))
        (map (rows => last rows) (parse oneColumn)),
    ),
  ]

test "an eight-column file of 100,000 lines reads to that many rows" = expectEach
  [
    ("rows", expectEqual (Ok 100000) (map length (parse eightColumns))),
    ("fields", expectEqual (Ok 800000) (map fieldCount (parse eightColumns))),
    (
      "last row",
      expectEqual
        (Ok (Some ["a200", "b", "c", "d", "e", "f", "g", "h200"]))
        (map (rows => last rows) (parse eightColumns)),
    ),
  ]
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("csv") ((mem "parse" false))))
(DUse false (UseGroup ("list") ((mem "last" false))))
(DUse false (UseGroup ("string") ((mem "concat" false) (mem "repeat" false))))
(DUse false (UseGroup ("test") ((mem "expectEach" false) (mem "expectEqual" false))))
(DTypeSig false "oneColumn" (TyCon "String"))
(DFunDef false "oneColumn" () (EApp (EApp (EVar "repeat") (ELit (LInt 1000))) (EApp (EVar "concat") (EApp (EApp (EVar "map") (ELam ((PVar "i")) (EBinOp "++" (EBinOp "++" (ELit (LString "v")) (EApp (EVar "$core.display") (EVar "i"))) (ELit (LString "\n"))))) (ERangeList (ELit (LInt 1)) (ELit (LInt 1000)) true)))))
(DTypeSig false "eightColumns" (TyCon "String"))
(DFunDef false "eightColumns" () (EApp (EApp (EVar "repeat") (ELit (LInt 500))) (EApp (EVar "concat") (EApp (EApp (EVar "map") (ELam ((PVar "i")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "a")) (EApp (EVar "$core.display") (EVar "i"))) (ELit (LString ",b,c,d,e,f,g,\"h"))) (EApp (EVar "$core.display") (EVar "i"))) (ELit (LString "\"\r\n"))))) (ERangeList (ELit (LInt 1)) (ELit (LInt 200)) true)))))
(DTypeSig false "fieldCount" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String"))) (TyCon "Int")))
(DFunDef false "fieldCount" ((PVar "rows")) (EApp (EVar "sum") (EApp (EApp (EVar "map") (EVar "length")) (EVar "rows"))))
(DTest false "a one-column file of a million lines reads to that many rows" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "rows")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 1000000)))) (EApp (EApp (EVar "map") (EVar "length")) (EApp (EVar "parse") (EVar "oneColumn"))))) (ETuple (ELit (LString "fields")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 1000000)))) (EApp (EApp (EVar "map") (EVar "fieldCount")) (EApp (EVar "parse") (EVar "oneColumn"))))) (ETuple (ELit (LString "last row")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Some") (EListLit (ELit (LString "v1000")))))) (EApp (EApp (EVar "map") (ELam ((PVar "rows")) (EApp (EVar "last") (EVar "rows")))) (EApp (EVar "parse") (EVar "oneColumn"))))))))
(DTest false "an eight-column file of 100,000 lines reads to that many rows" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "rows")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 100000)))) (EApp (EApp (EVar "map") (EVar "length")) (EApp (EVar "parse") (EVar "eightColumns"))))) (ETuple (ELit (LString "fields")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 800000)))) (EApp (EApp (EVar "map") (EVar "fieldCount")) (EApp (EVar "parse") (EVar "eightColumns"))))) (ETuple (ELit (LString "last row")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Some") (EListLit (ELit (LString "a200")) (ELit (LString "b")) (ELit (LString "c")) (ELit (LString "d")) (ELit (LString "e")) (ELit (LString "f")) (ELit (LString "g")) (ELit (LString "h200")))))) (EApp (EApp (EVar "map") (ELam ((PVar "rows")) (EApp (EVar "last") (EVar "rows")))) (EApp (EVar "parse") (EVar "eightColumns"))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("csv") ((mem "parse" false))))
(DUse false (UseGroup ("list") ((mem "last" false))))
(DUse false (UseGroup ("string") ((mem "concat" false) (mem "repeat" false))))
(DUse false (UseGroup ("test") ((mem "expectEach" false) (mem "expectEqual" false))))
(DTypeSig false "oneColumn" (TyCon "String"))
(DFunDef false "oneColumn" () (EApp (EApp (EVar "repeat") (ELit (LInt 1000))) (EApp (EVar "concat") (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (EBinOp "++" (EBinOp "++" (ELit (LString "v")) (EApp (EVar "$core.display") (EVar "i"))) (ELit (LString "\n"))))) (ERangeList (ELit (LInt 1)) (ELit (LInt 1000)) true)))))
(DTypeSig false "eightColumns" (TyCon "String"))
(DFunDef false "eightColumns" () (EApp (EApp (EVar "repeat") (ELit (LInt 500))) (EApp (EVar "concat") (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "a")) (EApp (EVar "$core.display") (EVar "i"))) (ELit (LString ",b,c,d,e,f,g,\"h"))) (EApp (EVar "$core.display") (EVar "i"))) (ELit (LString "\"\r\n"))))) (ERangeList (ELit (LInt 1)) (ELit (LInt 200)) true)))))
(DTypeSig false "fieldCount" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String"))) (TyCon "Int")))
(DFunDef false "fieldCount" ((PVar "rows")) (EApp (EDictApp "sum") (EApp (EApp (EMethodRef "map") (EMethodRef "length")) (EVar "rows"))))
(DTest false "a one-column file of a million lines reads to that many rows" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "rows")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 1000000)))) (EApp (EApp (EMethodRef "map") (EMethodRef "length")) (EApp (EVar "parse") (EVar "oneColumn"))))) (ETuple (ELit (LString "fields")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 1000000)))) (EApp (EApp (EMethodRef "map") (EVar "fieldCount")) (EApp (EVar "parse") (EVar "oneColumn"))))) (ETuple (ELit (LString "last row")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Some") (EListLit (ELit (LString "v1000")))))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "rows")) (EApp (EVar "last") (EVar "rows")))) (EApp (EVar "parse") (EVar "oneColumn"))))))))
(DTest false "an eight-column file of 100,000 lines reads to that many rows" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "rows")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 100000)))) (EApp (EApp (EMethodRef "map") (EMethodRef "length")) (EApp (EVar "parse") (EVar "eightColumns"))))) (ETuple (ELit (LString "fields")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 800000)))) (EApp (EApp (EMethodRef "map") (EVar "fieldCount")) (EApp (EVar "parse") (EVar "eightColumns"))))) (ETuple (ELit (LString "last row")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Some") (EListLit (ELit (LString "a200")) (ELit (LString "b")) (ELit (LString "c")) (ELit (LString "d")) (ELit (LString "e")) (ELit (LString "f")) (ELit (LString "g")) (ELit (LString "h200")))))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "rows")) (EApp (EVar "last") (EVar "rows")))) (EApp (EVar "parse") (EVar "eightColumns"))))))))
