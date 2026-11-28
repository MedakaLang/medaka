# META
source_lines=61
stages=DESUGAR,MARK
# SOURCE
-- Stack-depth tests for `stdlib/core.mdk`.
--
-- These build million-element lists, which the interpreter cannot run: it has
-- no tail-call optimisation and caps call depth at 25000. The module is
-- therefore rostered native-only in `test/stdlib_suite_test.mdk`.

import test.{expectEqual, expectAll}

-- # List andThen

test "List andThen is stack safe on a long input" =
  expectEqual 1000000 (length (andThen [1..=1000000] (x => [x])))

test "List andThen is stack safe on a long inner list" =
  expectEqual 1000000 (length (andThen [1] (x => [1..=1000000])))

-- # Long renderings and folds

-- `medaka test --engines wasm` runs this module too: one stack frame per
-- element overflows wasm's stack near 6,000 elements.

-- The reference rendering: the extern `stringJoin` over `intToString`, with
-- none of the renderers under test.
bracketedList : List Int -> String
bracketedList xs = stringConcat ["[", stringJoin ", " (map intToString xs), "]"]

data Box = Box (List Int) deriving (Debug)

million : List Int
million = [1..=1000000]

test "debug of a million-element list matches the joined reference" =
  expectEqual (bracketedList million) (debug million)

test "display of a million-element list matches the joined reference" =
  expectEqual (bracketedList million) (display million)

test "debug of Some around a million-element list leaves the list bare" =
  expectEqual "Some \{bracketedList million}" (debug (Some million))

test "debug of a pair and of a derived record around a million-element list" = expectAll
  [
    expectEqual "(\{bracketedList million}, 1)" (debug (million, 1)),
    expectEqual "Box \{bracketedList million}" (debug (Box million)),
  ]

test "foldRight over a million elements folds from the right" = expectAll [
  expectEqual 500000500000 (foldRight (x acc => acc + x) 0 [1..=1000000]),
  expectEqual 1000000 (length (foldRight (::) [] [1..=1000000])),
]

test "traverse and sequence over a million elements keep every element in order" =
  let xs = [1..=1000000]
  expectAll [
    expectEqual (Some xs) (traverse Some xs),
    expectEqual (Some xs) (sequence (map Some xs)),
    expectEqual (Ok 1000000 : Result String Int) (map length (traverse Ok xs)),
    expectEqual
      (Some 1000000)
      (map arrayLength (traverse Some (arrayFromList xs))),
  ]
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("test") ((mem "expectEqual" false) (mem "expectAll" false))))
(DTest false "List andThen is stack safe on a long input" (EApp (EApp (EVar "expectEqual") (ELit (LInt 1000000))) (EApp (EVar "length") (EApp (EApp (EVar "andThen") (ERangeList (ELit (LInt 1)) (ELit (LInt 1000000)) true)) (ELam ((PVar "x")) (EListLit (EVar "x")))))))
(DTest false "List andThen is stack safe on a long inner list" (EApp (EApp (EVar "expectEqual") (ELit (LInt 1000000))) (EApp (EVar "length") (EApp (EApp (EVar "andThen") (EListLit (ELit (LInt 1)))) (ELam ((PVar "x")) (ERangeList (ELit (LInt 1)) (ELit (LInt 1000000)) true))))))
(DTypeSig false "bracketedList" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "String")))
(DFunDef false "bracketedList" ((PVar "xs")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "[")) (EApp (EApp (EVar "stringJoin") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EVar "intToString")) (EVar "xs"))) (ELit (LString "]")))))
(DData Private "Box" () ((variant "Box" (ConPos (TyApp (TyCon "List") (TyCon "Int"))))) ())
(DImpl true "Debug" ((TyCon "Box")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Box" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Box ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DTypeSig false "million" (TyApp (TyCon "List") (TyCon "Int")))
(DFunDef false "million" () (ERangeList (ELit (LInt 1)) (ELit (LInt 1000000)) true))
(DTest false "debug of a million-element list matches the joined reference" (EApp (EApp (EVar "expectEqual") (EApp (EVar "bracketedList") (EVar "million"))) (EApp (EVar "debug") (EVar "million"))))
(DTest false "display of a million-element list matches the joined reference" (EApp (EApp (EVar "expectEqual") (EApp (EVar "bracketedList") (EVar "million"))) (EApp (EVar "display") (EVar "million"))))
(DTest false "debug of Some around a million-element list leaves the list bare" (EApp (EApp (EVar "expectEqual") (EBinOp "++" (EBinOp "++" (ELit (LString "Some ")) (EApp (EVar "$core.display") (EApp (EVar "bracketedList") (EVar "million")))) (ELit (LString "")))) (EApp (EVar "debug") (EApp (EVar "Some") (EVar "million")))))
(DTest false "debug of a pair and of a derived record around a million-element list" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EApp (EVar "bracketedList") (EVar "million")))) (ELit (LString ", 1)")))) (EApp (EVar "debug") (ETuple (EVar "million") (ELit (LInt 1))))) (EApp (EApp (EVar "expectEqual") (EBinOp "++" (EBinOp "++" (ELit (LString "Box ")) (EApp (EVar "$core.display") (EApp (EVar "bracketedList") (EVar "million")))) (ELit (LString "")))) (EApp (EVar "debug") (EApp (EVar "Box") (EVar "million")))))))
(DTest false "foldRight over a million elements folds from the right" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 500000500000))) (EApp (EApp (EApp (EVar "foldRight") (ELam ((PVar "x") (PVar "acc")) (EBinOp "+" (EVar "acc") (EVar "x")))) (ELit (LInt 0))) (ERangeList (ELit (LInt 1)) (ELit (LInt 1000000)) true))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1000000))) (EApp (EVar "length") (EApp (EApp (EApp (EVar "foldRight") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "::" (EVar "$sec$a") (EVar "$sec$b")))) (EListLit)) (ERangeList (ELit (LInt 1)) (ELit (LInt 1000000)) true)))))))
(DTest false "traverse and sequence over a million elements keep every element in order" (EBlock (DoLet false false (PVar "xs") (ERangeList (ELit (LInt 1)) (ELit (LInt 1000000)) true)) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "xs"))) (EApp (EApp (EVar "traverse") (EVar "Some")) (EVar "xs"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "xs"))) (EApp (EVar "sequence") (EApp (EApp (EVar "map") (EVar "Some")) (EVar "xs")))) (EApp (EApp (EVar "expectEqual") (EAnnot (EApp (EVar "Ok") (ELit (LInt 1000000))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int")))) (EApp (EApp (EVar "map") (EVar "length")) (EApp (EApp (EVar "traverse") (EVar "Ok")) (EVar "xs")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 1000000)))) (EApp (EApp (EVar "map") (EVar "arrayLength")) (EApp (EApp (EVar "traverse") (EVar "Some")) (EApp (EVar "arrayFromList") (EVar "xs"))))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("test") ((mem "expectEqual" false) (mem "expectAll" false))))
(DTest false "List andThen is stack safe on a long input" (EApp (EApp (EVar "expectEqual") (ELit (LInt 1000000))) (EApp (EMethodRef "length") (EApp (EApp (EMethodRef "andThen") (ERangeList (ELit (LInt 1)) (ELit (LInt 1000000)) true)) (ELam ((PVar "x")) (EListLit (EVar "x")))))))
(DTest false "List andThen is stack safe on a long inner list" (EApp (EApp (EVar "expectEqual") (ELit (LInt 1000000))) (EApp (EMethodRef "length") (EApp (EApp (EMethodRef "andThen") (EListLit (ELit (LInt 1)))) (ELam ((PVar "x")) (ERangeList (ELit (LInt 1)) (ELit (LInt 1000000)) true))))))
(DTypeSig false "bracketedList" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "String")))
(DFunDef false "bracketedList" ((PVar "xs")) (EApp (EVar "stringConcat") (EListLit (ELit (LString "[")) (EApp (EApp (EVar "stringJoin") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EVar "intToString")) (EVar "xs"))) (ELit (LString "]")))))
(DData Private "Box" () ((variant "Box" (ConPos (TyApp (TyCon "List") (TyCon "Int"))))) ())
(DImpl true "Debug" ((TyCon "Box")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Box" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Box ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DTypeSig false "million" (TyApp (TyCon "List") (TyCon "Int")))
(DFunDef false "million" () (ERangeList (ELit (LInt 1)) (ELit (LInt 1000000)) true))
(DTest false "debug of a million-element list matches the joined reference" (EApp (EApp (EVar "expectEqual") (EApp (EVar "bracketedList") (EVar "million"))) (EApp (EMethodRef "debug") (EVar "million"))))
(DTest false "display of a million-element list matches the joined reference" (EApp (EApp (EVar "expectEqual") (EApp (EVar "bracketedList") (EVar "million"))) (EApp (EMethodRef "display") (EVar "million"))))
(DTest false "debug of Some around a million-element list leaves the list bare" (EApp (EApp (EVar "expectEqual") (EBinOp "++" (EBinOp "++" (ELit (LString "Some ")) (EApp (EVar "$core.display") (EApp (EVar "bracketedList") (EVar "million")))) (ELit (LString "")))) (EApp (EMethodRef "debug") (EApp (EVar "Some") (EVar "million")))))
(DTest false "debug of a pair and of a derived record around a million-element list" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EApp (EVar "bracketedList") (EVar "million")))) (ELit (LString ", 1)")))) (EApp (EMethodRef "debug") (ETuple (EVar "million") (ELit (LInt 1))))) (EApp (EApp (EVar "expectEqual") (EBinOp "++" (EBinOp "++" (ELit (LString "Box ")) (EApp (EVar "$core.display") (EApp (EVar "bracketedList") (EVar "million")))) (ELit (LString "")))) (EApp (EMethodRef "debug") (EApp (EVar "Box") (EVar "million")))))))
(DTest false "foldRight over a million elements folds from the right" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 500000500000))) (EApp (EApp (EApp (EMethodRef "foldRight") (ELam ((PVar "x") (PVar "acc")) (EBinOp "+" (EVar "acc") (EVar "x")))) (ELit (LInt 0))) (ERangeList (ELit (LInt 1)) (ELit (LInt 1000000)) true))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1000000))) (EApp (EMethodRef "length") (EApp (EApp (EApp (EMethodRef "foldRight") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "::" (EVar "$sec$a") (EVar "$sec$b")))) (EListLit)) (ERangeList (ELit (LInt 1)) (ELit (LInt 1000000)) true)))))))
(DTest false "traverse and sequence over a million elements keep every element in order" (EBlock (DoLet false false (PVar "xs") (ERangeList (ELit (LInt 1)) (ELit (LInt 1000000)) true)) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "xs"))) (EApp (EApp (EMethodRef "traverse") (EVar "Some")) (EVar "xs"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "xs"))) (EApp (EMethodRef "sequence") (EApp (EApp (EMethodRef "map") (EVar "Some")) (EVar "xs")))) (EApp (EApp (EVar "expectEqual") (EAnnot (EApp (EVar "Ok") (ELit (LInt 1000000))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int")))) (EApp (EApp (EMethodRef "map") (EMethodRef "length")) (EApp (EApp (EMethodRef "traverse") (EVar "Ok")) (EVar "xs")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 1000000)))) (EApp (EApp (EMethodRef "map") (EVar "arrayLength")) (EApp (EApp (EMethodRef "traverse") (EVar "Some")) (EApp (EVar "arrayFromList") (EVar "xs"))))))))))
