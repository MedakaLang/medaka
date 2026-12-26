# META
source_lines=141
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/test_manifest.mdk — the tests of a file as functions, for
-- `medaka manifest --tests`.
--
-- A `test` block, a property and a doctest example are not bindings: no name
-- reaches one, so the analysis `manifest` reads has no entry to ask a row of.
-- This module writes each as a function after the file's own source, as the
-- native test probes do (`tools/native_test_decls.mdk`), and names them, so
-- the verb asks for the manifest of each and joins the answers.
--
-- The functions are checked and never run.  An example that does not parse is
-- left out: `medaka test` reports it as an error and runs nothing for it.

import frontend.ast.{
  Decl(..), Expr(..), Pat(..), PropParam(..), bareDecl, noBinderId, noDeclLoc
}
import frontend.parser.{parseResult}
import tools.doctest.{Example(..), exampleInput, exampleLine, synthSrcNamed}
import tools.printer.{declToString}
import string.{contains}
import support.util.{joinNl}

-- A function written for one test: its name, and the test as a reader of the
-- file knows it.
public export data TestEntry = TestEntry { teName : String, teWhat : String }

-- [tsSource] is the file's source with a function for each of [tsEntries]
-- after it, and [tsLastLine] the last line of the file's own text.
public export data TestsSource = TestsSource {
  tsSource : String,
  tsEntries : List TestEntry,
  tsLastLine : Int,
}

-- The source [src] of a file that declares [decls] and holds the doctest
-- examples [examples], with a function for each `test` block, each property
-- and each example that parses.
export
testsSource : String -> List Decl -> List Example -> TestsSource
testsSource src decls examples =
  let prefix = freshPrefix src "__manifest_test_"
  let written =
    numbered
      prefix
      0
      (flatMap declFunction decls ++ flatMap exampleFunction examples)
  TestsSource {
    tsSource = joinNl (src :: "" :: flatMap (w => [snd w, ""]) written),
    tsEntries = map fst written,
    tsLastLine = lineCount src,
  }

-- A name no declaration of [src] begins with: [prefix], lengthened until
-- the source does not hold it.
freshPrefix : String -> String -> String
freshPrefix src prefix =
  if contains prefix src then freshPrefix src "\{prefix}x" else prefix

lineCount : String -> Int
lineCount src =
  fold (n c => if c == '\n' then n + 1 else n) 1 (stringToChars src)

-- Each function under its own name: what it stands for, and its text for the
-- name it is given.
numbered : String ->
  Int ->
  List (String, String -> String) ->
  List (TestEntry, String)
numbered _ _ [] = []
numbered prefix i ((what, text) :: rest) =
  let name = "\{prefix}\{intToString i}_"
  (TestEntry { teName = name, teWhat = what }, text name)
    :: numbered prefix (i + 1) rest

-- A `test` block is a function of one ignored argument.  A property is a
-- lambda over its parameters at the types it writes, since a definition's own
-- parameters carry no types.  One under an attribute is run as the bare one
-- is, so it is read as the bare one.
declFunction : Decl -> List (String, String -> String)
declFunction d = bareFunction (bareDecl d)

bareFunction : Decl -> List (String, String -> String)
bareFunction (DTest _ name _ body) =
  [("the test \"\{name}\"", fn => functionText fn [PWild] body)]
bareFunction (DProp _ name params _ body) =
  [("the property \"\{name}\"", fn => propertyText fn params body)]
bareFunction _ = []

propertyText : String -> List PropParam -> Expr -> String
propertyText fn [] body = functionText fn [PWild] body
propertyText fn params body =
  declToString
    (DFunDef
      False
      fn
      []
      (ELam (map typedParam params) body)
      noDeclLoc
      noBinderId)

typedParam : PropParam -> Pat
typedParam (PropParam x at binder ty) = PAnn (PVar x at binder) ty

functionText : String -> List Pat -> Expr -> String
functionText fn params body =
  declToString (DFunDef False fn params body noDeclLoc noBinderId)

-- An example is the body of a function of no argument, written as the native
-- doctest probe writes one that prints nothing.
exampleFunction : Example -> List (String, String -> String)
exampleFunction ex =
  let text fn =
    synthSrcNamed "" fn (Example (exampleInput ex) None (exampleLine ex))
  match parseResult (text "example")
    Ok _ =>
      [("the doctest example at line \{intToString (exampleLine ex)}", text)]
    Err _ => []

-- The entries of [source] that [text] names, each as a line that says which
-- test the name stands for: what a diagnostic about a function written here
-- needs beside it.
export
entriesNamedIn : TestsSource -> String -> List String
entriesNamedIn source text =
  flatMap
    (e =>
      if contains e.teName text then ["`\{e.teName}` is \{e.teWhat}"] else [])
    source.tsEntries

-- A refusal of the tests' functions, with what a reader needs to place it: the
-- functions stand after the file's last line, and each one named is a test.
export
testsRefusal : TestsSource -> String -> String
testsRefusal tests refusal = match entriesNamedIn tests refusal
  [] => refusal
  named =>
    joinNl
      ([
          refusal,
          "note: the tests are checked as functions written after line \{intToString tests.tsLastLine}, the file's last:",
        ]
        ++ map ("  " ++ _) named)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Expr" true) (mem "Pat" true) (mem "PropParam" true) (mem "bareDecl" false) (mem "noBinderId" false) (mem "noDeclLoc" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseResult" false))))
(DUse false (UseGroup ("tools" "doctest") ((mem "Example" true) (mem "exampleInput" false) (mem "exampleLine" false) (mem "synthSrcNamed" false))))
(DUse false (UseGroup ("tools" "printer") ((mem "declToString" false))))
(DUse false (UseGroup ("string") ((mem "contains" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false))))
(DData Public "TestEntry" () ((variant "TestEntry" (ConNamed (field "teName" (TyCon "String")) (field "teWhat" (TyCon "String"))))) ())
(DData Public "TestsSource" () ((variant "TestsSource" (ConNamed (field "tsSource" (TyCon "String")) (field "tsEntries" (TyApp (TyCon "List") (TyCon "TestEntry"))) (field "tsLastLine" (TyCon "Int"))))) ())
(DTypeSig true "testsSource" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyCon "TestsSource")))))
(DFunDef false "testsSource" ((PVar "src") (PVar "decls") (PVar "examples")) (EBlock (DoLet false false (PVar "prefix") (EApp (EApp (EVar "freshPrefix") (EVar "src")) (ELit (LString "__manifest_test_")))) (DoLet false false (PVar "written") (EApp (EApp (EApp (EVar "numbered") (EVar "prefix")) (ELit (LInt 0))) (EBinOp "++" (EApp (EApp (EVar "flatMap") (EVar "declFunction")) (EVar "decls")) (EApp (EApp (EVar "flatMap") (EVar "exampleFunction")) (EVar "examples"))))) (DoExpr (ERecordCreate "TestsSource" ((fa "tsSource" (EApp (EVar "joinNl") (EBinOp "::" (EVar "src") (EBinOp "::" (ELit (LString "")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "w")) (EListLit (EApp (EVar "snd") (EVar "w")) (ELit (LString ""))))) (EVar "written")))))) (fa "tsEntries" (EApp (EApp (EVar "map") (EVar "fst")) (EVar "written"))) (fa "tsLastLine" (EApp (EVar "lineCount") (EVar "src"))))))))
(DTypeSig false "freshPrefix" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "freshPrefix" ((PVar "src") (PVar "prefix")) (EIf (EApp (EApp (EVar "contains") (EVar "prefix")) (EVar "src")) (EApp (EApp (EVar "freshPrefix") (EVar "src")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "prefix"))) (ELit (LString "x")))) (EVar "prefix")))
(DTypeSig false "lineCount" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "lineCount" ((PVar "src")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "n") (PVar "c")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\n"))) (EBinOp "+" (EVar "n") (ELit (LInt 1))) (EVar "n")))) (ELit (LInt 1))) (EApp (EVar "stringToChars") (EVar "src"))))
(DTypeSig false "numbered" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))) (TyApp (TyCon "List") (TyTuple (TyCon "TestEntry") (TyCon "String")))))))
(DFunDef false "numbered" (PWild PWild (PList)) (EListLit))
(DFunDef false "numbered" ((PVar "prefix") (PVar "i") (PCons (PTuple (PVar "what") (PVar "text")) (PVar "rest"))) (EBlock (DoLet false false (PVar "name") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "prefix"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "_")))) (DoExpr (EBinOp "::" (ETuple (ERecordCreate "TestEntry" ((fa "teName" (EVar "name")) (fa "teWhat" (EVar "what")))) (EApp (EVar "text") (EVar "name"))) (EApp (EApp (EApp (EVar "numbered") (EVar "prefix")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest"))))))
(DTypeSig false "declFunction" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))))
(DFunDef false "declFunction" ((PVar "d")) (EApp (EVar "bareFunction") (EApp (EVar "bareDecl") (EVar "d"))))
(DTypeSig false "bareFunction" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))))
(DFunDef false "bareFunction" ((PCon "DTest" PWild (PVar "name") PWild (PVar "body"))) (EListLit (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "the test \"")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "\""))) (ELam ((PVar "fn")) (EApp (EApp (EApp (EVar "functionText") (EVar "fn")) (EListLit (EVar "PWild"))) (EVar "body"))))))
(DFunDef false "bareFunction" ((PCon "DProp" PWild (PVar "name") (PVar "params") PWild (PVar "body"))) (EListLit (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "the property \"")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "\""))) (ELam ((PVar "fn")) (EApp (EApp (EApp (EVar "propertyText") (EVar "fn")) (EVar "params")) (EVar "body"))))))
(DFunDef false "bareFunction" (PWild) (EListLit))
(DTypeSig false "propertyText" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PropParam")) (TyFun (TyCon "Expr") (TyCon "String")))))
(DFunDef false "propertyText" ((PVar "fn") (PList) (PVar "body")) (EApp (EApp (EApp (EVar "functionText") (EVar "fn")) (EListLit (EVar "PWild"))) (EVar "body")))
(DFunDef false "propertyText" ((PVar "fn") (PVar "params") (PVar "body")) (EApp (EVar "declToString") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DFunDef") (EVar "False")) (EVar "fn")) (EListLit)) (EApp (EApp (EVar "ELam") (EApp (EApp (EVar "map") (EVar "typedParam")) (EVar "params"))) (EVar "body"))) (EVar "noDeclLoc")) (EVar "noBinderId"))))
(DTypeSig false "typedParam" (TyFun (TyCon "PropParam") (TyCon "Pat")))
(DFunDef false "typedParam" ((PCon "PropParam" (PVar "x") (PVar "at") (PVar "binder") (PVar "ty"))) (EApp (EApp (EVar "PAnn") (EApp (EApp (EApp (EVar "PVar") (EVar "x")) (EVar "at")) (EVar "binder"))) (EVar "ty")))
(DTypeSig false "functionText" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyCon "String")))))
(DFunDef false "functionText" ((PVar "fn") (PVar "params") (PVar "body")) (EApp (EVar "declToString") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DFunDef") (EVar "False")) (EVar "fn")) (EVar "params")) (EVar "body")) (EVar "noDeclLoc")) (EVar "noBinderId"))))
(DTypeSig false "exampleFunction" (TyFun (TyCon "Example") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))))
(DFunDef false "exampleFunction" ((PVar "ex")) (EBlock (DoLet false true (PVar "text") (ELam ((PVar "fn")) (EApp (EApp (EApp (EVar "synthSrcNamed") (ELit (LString ""))) (EVar "fn")) (EApp (EApp (EApp (EVar "Example") (EApp (EVar "exampleInput") (EVar "ex"))) (EVar "None")) (EApp (EVar "exampleLine") (EVar "ex")))))) (DoExpr (EMatch (EApp (EVar "parseResult") (EApp (EVar "text") (ELit (LString "example")))) (arm (PCon "Ok" PWild) () (EListLit (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "the doctest example at line ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "exampleLine") (EVar "ex"))))) (ELit (LString ""))) (EVar "text")))) (arm (PCon "Err" PWild) () (EListLit))))))
(DTypeSig true "entriesNamedIn" (TyFun (TyCon "TestsSource") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "entriesNamedIn" ((PVar "source") (PVar "text")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "e")) (EIf (EApp (EApp (EVar "contains") (EFieldAccess (EVar "e") "teName")) (EVar "text")) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EFieldAccess (EVar "e") "teName"))) (ELit (LString "` is "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "e") "teWhat"))) (ELit (LString "")))) (EListLit)))) (EFieldAccess (EVar "source") "tsEntries")))
(DTypeSig true "testsRefusal" (TyFun (TyCon "TestsSource") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "testsRefusal" ((PVar "tests") (PVar "refusal")) (EMatch (EApp (EApp (EVar "entriesNamedIn") (EVar "tests")) (EVar "refusal")) (arm (PList) () (EVar "refusal")) (arm (PVar "named") () (EApp (EVar "joinNl") (EBinOp "++" (EListLit (EVar "refusal") (EBinOp "++" (EBinOp "++" (ELit (LString "note: the tests are checked as functions written after line ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "tests") "tsLastLine")))) (ELit (LString ", the file's last:")))) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (ELit (LString "  ")) (EVar "$sec$s")))) (EVar "named")))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Expr" true) (mem "Pat" true) (mem "PropParam" true) (mem "bareDecl" false) (mem "noBinderId" false) (mem "noDeclLoc" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseResult" false))))
(DUse false (UseGroup ("tools" "doctest") ((mem "Example" true) (mem "exampleInput" false) (mem "exampleLine" false) (mem "synthSrcNamed" false))))
(DUse false (UseGroup ("tools" "printer") ((mem "declToString" false))))
(DUse false (UseGroup ("string") ((mem "contains" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false))))
(DData Public "TestEntry" () ((variant "TestEntry" (ConNamed (field "teName" (TyCon "String")) (field "teWhat" (TyCon "String"))))) ())
(DData Public "TestsSource" () ((variant "TestsSource" (ConNamed (field "tsSource" (TyCon "String")) (field "tsEntries" (TyApp (TyCon "List") (TyCon "TestEntry"))) (field "tsLastLine" (TyCon "Int"))))) ())
(DTypeSig true "testsSource" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "Example")) (TyCon "TestsSource")))))
(DFunDef false "testsSource" ((PVar "src") (PVar "decls") (PVar "examples")) (EBlock (DoLet false false (PVar "prefix") (EApp (EApp (EVar "freshPrefix") (EVar "src")) (ELit (LString "__manifest_test_")))) (DoLet false false (PVar "written") (EApp (EApp (EApp (EVar "numbered") (EVar "prefix")) (ELit (LInt 0))) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EVar "declFunction")) (EVar "decls")) (EApp (EApp (EDictApp "flatMap") (EVar "exampleFunction")) (EVar "examples"))))) (DoExpr (ERecordCreate "TestsSource" ((fa "tsSource" (EApp (EVar "joinNl") (EBinOp "::" (EVar "src") (EBinOp "::" (ELit (LString "")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "w")) (EListLit (EApp (EVar "snd") (EVar "w")) (ELit (LString ""))))) (EVar "written")))))) (fa "tsEntries" (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "written"))) (fa "tsLastLine" (EApp (EVar "lineCount") (EVar "src"))))))))
(DTypeSig false "freshPrefix" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "freshPrefix" ((PVar "src") (PVar "prefix")) (EIf (EApp (EApp (EVar "contains") (EVar "prefix")) (EVar "src")) (EApp (EApp (EVar "freshPrefix") (EVar "src")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "prefix"))) (ELit (LString "x")))) (EVar "prefix")))
(DTypeSig false "lineCount" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "lineCount" ((PVar "src")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "n") (PVar "c")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\n"))) (EBinOp "+" (EVar "n") (ELit (LInt 1))) (EVar "n")))) (ELit (LInt 1))) (EApp (EVar "stringToChars") (EVar "src"))))
(DTypeSig false "numbered" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))) (TyApp (TyCon "List") (TyTuple (TyCon "TestEntry") (TyCon "String")))))))
(DFunDef false "numbered" (PWild PWild (PList)) (EListLit))
(DFunDef false "numbered" ((PVar "prefix") (PVar "i") (PCons (PTuple (PVar "what") (PVar "text")) (PVar "rest"))) (EBlock (DoLet false false (PVar "name") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "prefix"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "_")))) (DoExpr (EBinOp "::" (ETuple (ERecordCreate "TestEntry" ((fa "teName" (EVar "name")) (fa "teWhat" (EVar "what")))) (EApp (EVar "text") (EVar "name"))) (EApp (EApp (EApp (EVar "numbered") (EVar "prefix")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest"))))))
(DTypeSig false "declFunction" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))))
(DFunDef false "declFunction" ((PVar "d")) (EApp (EVar "bareFunction") (EApp (EVar "bareDecl") (EVar "d"))))
(DTypeSig false "bareFunction" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))))
(DFunDef false "bareFunction" ((PCon "DTest" PWild (PVar "name") PWild (PVar "body"))) (EListLit (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "the test \"")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "\""))) (ELam ((PVar "fn")) (EApp (EApp (EApp (EVar "functionText") (EVar "fn")) (EListLit (EVar "PWild"))) (EVar "body"))))))
(DFunDef false "bareFunction" ((PCon "DProp" PWild (PVar "name") (PVar "params") PWild (PVar "body"))) (EListLit (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "the property \"")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "\""))) (ELam ((PVar "fn")) (EApp (EApp (EApp (EVar "propertyText") (EVar "fn")) (EVar "params")) (EVar "body"))))))
(DFunDef false "bareFunction" (PWild) (EListLit))
(DTypeSig false "propertyText" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "PropParam")) (TyFun (TyCon "Expr") (TyCon "String")))))
(DFunDef false "propertyText" ((PVar "fn") (PList) (PVar "body")) (EApp (EApp (EApp (EVar "functionText") (EVar "fn")) (EListLit (EVar "PWild"))) (EVar "body")))
(DFunDef false "propertyText" ((PVar "fn") (PVar "params") (PVar "body")) (EApp (EVar "declToString") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DFunDef") (EVar "False")) (EVar "fn")) (EListLit)) (EApp (EApp (EVar "ELam") (EApp (EApp (EMethodRef "map") (EVar "typedParam")) (EVar "params"))) (EVar "body"))) (EVar "noDeclLoc")) (EVar "noBinderId"))))
(DTypeSig false "typedParam" (TyFun (TyCon "PropParam") (TyCon "Pat")))
(DFunDef false "typedParam" ((PCon "PropParam" (PVar "x") (PVar "at") (PVar "binder") (PVar "ty"))) (EApp (EApp (EVar "PAnn") (EApp (EApp (EApp (EVar "PVar") (EVar "x")) (EVar "at")) (EVar "binder"))) (EVar "ty")))
(DTypeSig false "functionText" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyCon "String")))))
(DFunDef false "functionText" ((PVar "fn") (PVar "params") (PVar "body")) (EApp (EVar "declToString") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "DFunDef") (EVar "False")) (EVar "fn")) (EVar "params")) (EVar "body")) (EVar "noDeclLoc")) (EVar "noBinderId"))))
(DTypeSig false "exampleFunction" (TyFun (TyCon "Example") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))))
(DFunDef false "exampleFunction" ((PVar "ex")) (EBlock (DoLet false true (PVar "text") (ELam ((PVar "fn")) (EApp (EApp (EApp (EVar "synthSrcNamed") (ELit (LString ""))) (EVar "fn")) (EApp (EApp (EApp (EVar "Example") (EApp (EVar "exampleInput") (EVar "ex"))) (EVar "None")) (EApp (EVar "exampleLine") (EVar "ex")))))) (DoExpr (EMatch (EApp (EVar "parseResult") (EApp (EVar "text") (ELit (LString "example")))) (arm (PCon "Ok" PWild) () (EListLit (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "the doctest example at line ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "exampleLine") (EVar "ex"))))) (ELit (LString ""))) (EVar "text")))) (arm (PCon "Err" PWild) () (EListLit))))))
(DTypeSig true "entriesNamedIn" (TyFun (TyCon "TestsSource") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "entriesNamedIn" ((PVar "source") (PVar "text")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "e")) (EIf (EApp (EApp (EVar "contains") (EFieldAccess (EVar "e") "teName")) (EVar "text")) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EFieldAccess (EVar "e") "teName"))) (ELit (LString "` is "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "e") "teWhat"))) (ELit (LString "")))) (EListLit)))) (EFieldAccess (EVar "source") "tsEntries")))
(DTypeSig true "testsRefusal" (TyFun (TyCon "TestsSource") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "testsRefusal" ((PVar "tests") (PVar "refusal")) (EMatch (EApp (EApp (EVar "entriesNamedIn") (EVar "tests")) (EVar "refusal")) (arm (PList) () (EVar "refusal")) (arm (PVar "named") () (EApp (EVar "joinNl") (EBinOp "++" (EListLit (EVar "refusal") (EBinOp "++" (EBinOp "++" (ELit (LString "note: the tests are checked as functions written after line ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EFieldAccess (EVar "tests") "tsLastLine")))) (ELit (LString ", the file's last:")))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (ELit (LString "  ")) (EVar "$sec$s")))) (EVar "named")))))))
