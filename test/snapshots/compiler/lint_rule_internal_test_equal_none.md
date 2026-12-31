# META
source_lines=142
stages=DESUGAR,MARK
# SOURCE
-- lint rule rule-test-equal-none: `expectEqual None e`. Prefer `expectNone e`.

import frontend.ast.{Loc(..), Expr(..), Decl(..), variantName}
import frontend.parser.{Positions(..)}
import driver.diagnostics.{Severity(..)}
import tools.lint_core.{
  Applicability(..),
  Category(..),
  Ctx,
  FileFacts(..),
  Finding(..),
  Fix(..),
  FixEdit(..),
  Fixability(..),
  Memo,
  Need(..),
  Ratchet(..),
  Rule,
  RuleMeta(..),
  Scope(..),
  StdlibIndex,
  Visitor,
  factScopes,
  mkVisitorRule,
}
import tools.lint_scope.{
  Binder(..), BinderKind(..), binderOf, bindersNamed, importUses
}
import tools.lint_shared.{
  exprRuleEditVisitors,
  isEVarNamed,
  noExcl,
  replaceNodeFix,
  ruleNameTestEqualNone,
  unwrapLoc,
  usesModuleName,
  varSite,
}

export
rule : Rule
rule =
  mkVisitorRule
    RuleMeta {
      name = ruleNameTestEqualNone,
      summary = "`expectEqual None e`. Prefer `expectNone e`",
      doc =
        "`expectEqual None e` is what `expectNone e` is for. Both pass on `None` alone and report the same operands, and `expectNone` asks for no `Eq` instance. Only the message for a `Some` that prints long differs: `expectEqual` shortens its first line and prints both operands below it. `expectEqual e None` is not reported, since the rewrite would swap which operand a failure calls expected. `--fix` imports `expectNone` where it has to, and leaves a call alone where `expectEqual` is not `test`'s own or `expectNone` is another name of the file.\n\nBefore:\n  expectEqual None (find even [1, 3])\nAfter:\n  expectNone (find even [1, 3])",
      category = Style,
      scope = Internal,
      ratchet = Baselined,
      defaultSeverity = SevWarning,
      fixability = Fixable,
      needs = [NeedsScopes, NeedsWildIndex],
    }
    ruleTestEqualNone
    None

-- The node matched is `expectEqual None` alone, so `e |> expectEqual None` and
-- `map (expectEqual None) es` are found like the full call.
testEqualNoneOf : Expr -> Option Expr
testEqualNoneOf (EApp hd arg) =
  if isEVarNamed "expectEqual" hd && isEVarNamed "None" (unwrapLoc arg) then
    Some (EVar "expectNone")
  else
    None
testEqualNoneOf _ = None

-- In a file that declares a `None` of its own, `None` is not `Option`'s.
ruleTestEqualNone : StdlibIndex ->
  String ->
  FileFacts ->
  Positions ->
  List Decl ->
  List Visitor
ruleTestEqualNone idx _ facts _ decls
  | any declaresNone decls = []
  | otherwise =
    exprRuleEditVisitors
      noExcl
      testEqualNoneOf
      (testEqualNoneFix idx facts)
      testEqualNoneFinding

declaresNone : Decl -> Bool
declaresNone (DData { dataCtors, ... }) =
  any (v => variantName v == "None") dataCtors
declaresNone _ = False

testEqualNoneFinding : Option Loc -> Expr -> Memo (Option Fix) -> Finding
testEqualNoneFinding loc _ fix = Finding {
  rule = ruleNameTestEqualNone,
  message = "`expectEqual None e` is `expectNone e`",
  severity = SevWarning,
  loc = loc,
  fix = fix,
}

-- The rewrite, with the edit of the import list it needs.  Every finding of a file
-- that does not import `expectNone` yet carries the same import edit: one is applied,
-- and the next pass of `--fix` finds the name imported.
testEqualNoneFix : StdlibIndex -> FileFacts -> Ctx -> Expr -> Expr -> Option Fix
testEqualNoneFix idx facts ctx (e@(EApp hd _)) rewritten =
  if usesModuleName idx facts "test" hd then do
    imported <- importEdits facts hd
    fix <- replaceNodeFix Safe "use `expectNone`" ctx e rewritten
    Some ({ fix | fixEdits = fix.fixEdits ++ imported })
  else
    None
testEqualNoneFix _ _ _ _ _ = None

-- What makes `expectNone` name `test`'s verb in the file, given a use [hd] of `test`'s
-- `expectEqual`: `None` when the file binds the name to anything else.
importEdits : FileFacts -> Expr -> Option (List FixEdit)
importEdits facts hd =
  let bound = bindersNamed (factScopes facts) "expectNone"
  if not (all isTestExpectNone bound) then
    None
  else if not (isEmpty bound) then
    Some []
  else
    let listed = andThen (varSite hd) (binderOf (factScopes facts))
    Some (option [] (b => [importEdit facts b]) listed)

isTestExpectNone : Binder -> Bool
isTestExpectNone b =
  b.binderKind == BImport
    && b.binderFrom == ["test"]
    && b.binderOrigin == "expectNone"

-- `expectNone` beside the import list's `expectEqual`, or in its place when the call
-- being rewritten is all that uses it.
importEdit : FileFacts -> Binder -> FixEdit
importEdit facts expectEqual =
  let uses =
    find
      ((b, _) => b.binderId == expectEqual.binderId)
      (importUses (factScopes facts))
  FixEdit expectEqual.binderSpan (if map snd uses == Some 1 then
    "expectNone"
  else
    "expectEqual, expectNone")
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true) (mem "Expr" true) (mem "Decl" true) (mem "variantName" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "Positions" true))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Severity" true))))
(DUse false (UseGroup ("tools" "lint_core") ((mem "Applicability" true) (mem "Category" true) (mem "Ctx" false) (mem "FileFacts" true) (mem "Finding" true) (mem "Fix" true) (mem "FixEdit" true) (mem "Fixability" true) (mem "Memo" false) (mem "Need" true) (mem "Ratchet" true) (mem "Rule" false) (mem "RuleMeta" true) (mem "Scope" true) (mem "StdlibIndex" false) (mem "Visitor" false) (mem "factScopes" false) (mem "mkVisitorRule" false))))
(DUse false (UseGroup ("tools" "lint_scope") ((mem "Binder" true) (mem "BinderKind" true) (mem "binderOf" false) (mem "bindersNamed" false) (mem "importUses" false))))
(DUse false (UseGroup ("tools" "lint_shared") ((mem "exprRuleEditVisitors" false) (mem "isEVarNamed" false) (mem "noExcl" false) (mem "replaceNodeFix" false) (mem "ruleNameTestEqualNone" false) (mem "unwrapLoc" false) (mem "usesModuleName" false) (mem "varSite" false))))
(DTypeSig true "rule" (TyCon "Rule"))
(DFunDef false "rule" () (EApp (EApp (EApp (EVar "mkVisitorRule") (ERecordCreate "RuleMeta" ((fa "name" (EVar "ruleNameTestEqualNone")) (fa "summary" (ELit (LString "`expectEqual None e`. Prefer `expectNone e`"))) (fa "doc" (ELit (LString "`expectEqual None e` is what `expectNone e` is for. Both pass on `None` alone and report the same operands, and `expectNone` asks for no `Eq` instance. Only the message for a `Some` that prints long differs: `expectEqual` shortens its first line and prints both operands below it. `expectEqual e None` is not reported, since the rewrite would swap which operand a failure calls expected. `--fix` imports `expectNone` where it has to, and leaves a call alone where `expectEqual` is not `test`'s own or `expectNone` is another name of the file.\n\nBefore:\n  expectEqual None (find even [1, 3])\nAfter:\n  expectNone (find even [1, 3])"))) (fa "category" (EVar "Style")) (fa "scope" (EVar "Internal")) (fa "ratchet" (EVar "Baselined")) (fa "defaultSeverity" (EVar "SevWarning")) (fa "fixability" (EVar "Fixable")) (fa "needs" (EListLit (EVar "NeedsScopes") (EVar "NeedsWildIndex")))))) (EVar "ruleTestEqualNone")) (EVar "None")))
(DTypeSig false "testEqualNoneOf" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Expr"))))
(DFunDef false "testEqualNoneOf" ((PCon "EApp" (PVar "hd") (PVar "arg"))) (EIf (EBinOp "&&" (EApp (EApp (EVar "isEVarNamed") (ELit (LString "expectEqual"))) (EVar "hd")) (EApp (EApp (EVar "isEVarNamed") (ELit (LString "None"))) (EApp (EVar "unwrapLoc") (EVar "arg")))) (EApp (EVar "Some") (EApp (EVar "EVar") (ELit (LString "expectNone")))) (EVar "None")))
(DFunDef false "testEqualNoneOf" (PWild) (EVar "None"))
(DTypeSig false "ruleTestEqualNone" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "String") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Positions") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Visitor"))))))))
(DFunDef false "ruleTestEqualNone" ((PVar "idx") PWild (PVar "facts") PWild (PVar "decls")) (EIf (EApp (EApp (EVar "any") (EVar "declaresNone")) (EVar "decls")) (EListLit) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "exprRuleEditVisitors") (EVar "noExcl")) (EVar "testEqualNoneOf")) (EApp (EApp (EVar "testEqualNoneFix") (EVar "idx")) (EVar "facts"))) (EVar "testEqualNoneFinding")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "declaresNone" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "declaresNone" ((PRec "DData" ((rf "dataCtors" None)) true)) (EApp (EApp (EVar "any") (ELam ((PVar "v")) (EBinOp "==" (EApp (EVar "variantName") (EVar "v")) (ELit (LString "None"))))) (EVar "dataCtors")))
(DFunDef false "declaresNone" (PWild) (EVar "False"))
(DTypeSig false "testEqualNoneFinding" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "Memo") (TyApp (TyCon "Option") (TyCon "Fix"))) (TyCon "Finding")))))
(DFunDef false "testEqualNoneFinding" ((PVar "loc") PWild (PVar "fix")) (ERecordCreate "Finding" ((fa "rule" (EVar "ruleNameTestEqualNone")) (fa "message" (ELit (LString "`expectEqual None e` is `expectNone e`"))) (fa "severity" (EVar "SevWarning")) (fa "loc" (EVar "loc")) (fa "fix" (EVar "fix")))))
(DTypeSig false "testEqualNoneFix" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Ctx") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Fix"))))))))
(DFunDef false "testEqualNoneFix" ((PVar "idx") (PVar "facts") (PVar "ctx") (PAs "e" (PCon "EApp" (PVar "hd") PWild)) (PVar "rewritten")) (EIf (EApp (EApp (EApp (EApp (EVar "usesModuleName") (EVar "idx")) (EVar "facts")) (ELit (LString "test"))) (EVar "hd")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "importEdits") (EVar "facts")) (EVar "hd"))) (ELam ((PVar "imported")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "replaceNodeFix") (EVar "Safe")) (ELit (LString "use `expectNone`"))) (EVar "ctx")) (EVar "e")) (EVar "rewritten"))) (ELam ((PVar "fix")) (EApp (EVar "Some") (ERecordUpdate (EVar "fix") ((fa "fixEdits" (EBinOp "++" (EFieldAccess (EVar "fix") "fixEdits") (EVar "imported")))))))))) (EVar "None")))
(DFunDef false "testEqualNoneFix" (PWild PWild PWild PWild PWild) (EVar "None"))
(DTypeSig false "importEdits" (TyFun (TyCon "FileFacts") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "FixEdit"))))))
(DFunDef false "importEdits" ((PVar "facts") (PVar "hd")) (EBlock (DoLet false false (PVar "bound") (EApp (EApp (EVar "bindersNamed") (EApp (EVar "factScopes") (EVar "facts"))) (ELit (LString "expectNone")))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EVar "all") (EVar "isTestExpectNone")) (EVar "bound"))) (EVar "None") (EIf (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "bound"))) (EApp (EVar "Some") (EListLit)) (EBlock (DoLet false false (PVar "listed") (EApp (EApp (EVar "andThen") (EApp (EVar "varSite") (EVar "hd"))) (EApp (EVar "binderOf") (EApp (EVar "factScopes") (EVar "facts"))))) (DoExpr (EApp (EVar "Some") (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "b")) (EListLit (EApp (EApp (EVar "importEdit") (EVar "facts")) (EVar "b"))))) (EVar "listed"))))))))))
(DTypeSig false "isTestExpectNone" (TyFun (TyCon "Binder") (TyCon "Bool")))
(DFunDef false "isTestExpectNone" ((PVar "b")) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "b") "binderKind") (EVar "BImport")) (EBinOp "==" (EFieldAccess (EVar "b") "binderFrom") (EListLit (ELit (LString "test"))))) (EBinOp "==" (EFieldAccess (EVar "b") "binderOrigin") (ELit (LString "expectNone")))))
(DTypeSig false "importEdit" (TyFun (TyCon "FileFacts") (TyFun (TyCon "Binder") (TyCon "FixEdit"))))
(DFunDef false "importEdit" ((PVar "facts") (PVar "expectEqual")) (EBlock (DoLet false false (PVar "uses") (EApp (EApp (EVar "find") (ELam ((PTuple (PVar "b") PWild)) (EBinOp "==" (EFieldAccess (EVar "b") "binderId") (EFieldAccess (EVar "expectEqual") "binderId")))) (EApp (EVar "importUses") (EApp (EVar "factScopes") (EVar "facts"))))) (DoExpr (EApp (EApp (EVar "FixEdit") (EFieldAccess (EVar "expectEqual") "binderSpan")) (EIf (EBinOp "==" (EApp (EApp (EVar "map") (EVar "snd")) (EVar "uses")) (EApp (EVar "Some") (ELit (LInt 1)))) (ELit (LString "expectNone")) (ELit (LString "expectEqual, expectNone")))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true) (mem "Expr" true) (mem "Decl" true) (mem "variantName" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "Positions" true))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Severity" true))))
(DUse false (UseGroup ("tools" "lint_core") ((mem "Applicability" true) (mem "Category" true) (mem "Ctx" false) (mem "FileFacts" true) (mem "Finding" true) (mem "Fix" true) (mem "FixEdit" true) (mem "Fixability" true) (mem "Memo" false) (mem "Need" true) (mem "Ratchet" true) (mem "Rule" false) (mem "RuleMeta" true) (mem "Scope" true) (mem "StdlibIndex" false) (mem "Visitor" false) (mem "factScopes" false) (mem "mkVisitorRule" false))))
(DUse false (UseGroup ("tools" "lint_scope") ((mem "Binder" true) (mem "BinderKind" true) (mem "binderOf" false) (mem "bindersNamed" false) (mem "importUses" false))))
(DUse false (UseGroup ("tools" "lint_shared") ((mem "exprRuleEditVisitors" false) (mem "isEVarNamed" false) (mem "noExcl" false) (mem "replaceNodeFix" false) (mem "ruleNameTestEqualNone" false) (mem "unwrapLoc" false) (mem "usesModuleName" false) (mem "varSite" false))))
(DTypeSig true "rule" (TyCon "Rule"))
(DFunDef false "rule" () (EApp (EApp (EApp (EVar "mkVisitorRule") (ERecordCreate "RuleMeta" ((fa "name" (EVar "ruleNameTestEqualNone")) (fa "summary" (ELit (LString "`expectEqual None e`. Prefer `expectNone e`"))) (fa "doc" (ELit (LString "`expectEqual None e` is what `expectNone e` is for. Both pass on `None` alone and report the same operands, and `expectNone` asks for no `Eq` instance. Only the message for a `Some` that prints long differs: `expectEqual` shortens its first line and prints both operands below it. `expectEqual e None` is not reported, since the rewrite would swap which operand a failure calls expected. `--fix` imports `expectNone` where it has to, and leaves a call alone where `expectEqual` is not `test`'s own or `expectNone` is another name of the file.\n\nBefore:\n  expectEqual None (find even [1, 3])\nAfter:\n  expectNone (find even [1, 3])"))) (fa "category" (EVar "Style")) (fa "scope" (EVar "Internal")) (fa "ratchet" (EVar "Baselined")) (fa "defaultSeverity" (EVar "SevWarning")) (fa "fixability" (EVar "Fixable")) (fa "needs" (EListLit (EVar "NeedsScopes") (EVar "NeedsWildIndex")))))) (EVar "ruleTestEqualNone")) (EVar "None")))
(DTypeSig false "testEqualNoneOf" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Expr"))))
(DFunDef false "testEqualNoneOf" ((PCon "EApp" (PVar "hd") (PVar "arg"))) (EIf (EBinOp "&&" (EApp (EApp (EVar "isEVarNamed") (ELit (LString "expectEqual"))) (EVar "hd")) (EApp (EApp (EVar "isEVarNamed") (ELit (LString "None"))) (EApp (EVar "unwrapLoc") (EVar "arg")))) (EApp (EVar "Some") (EApp (EVar "EVar") (ELit (LString "expectNone")))) (EVar "None")))
(DFunDef false "testEqualNoneOf" (PWild) (EVar "None"))
(DTypeSig false "ruleTestEqualNone" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "String") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Positions") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Visitor"))))))))
(DFunDef false "ruleTestEqualNone" ((PVar "idx") PWild (PVar "facts") PWild (PVar "decls")) (EIf (EApp (EApp (EDictApp "any") (EVar "declaresNone")) (EVar "decls")) (EListLit) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "exprRuleEditVisitors") (EVar "noExcl")) (EVar "testEqualNoneOf")) (EApp (EApp (EVar "testEqualNoneFix") (EVar "idx")) (EVar "facts"))) (EVar "testEqualNoneFinding")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "declaresNone" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "declaresNone" ((PRec "DData" ((rf "dataCtors" None)) true)) (EApp (EApp (EDictApp "any") (ELam ((PVar "v")) (EBinOp "==" (EApp (EVar "variantName") (EVar "v")) (ELit (LString "None"))))) (EVar "dataCtors")))
(DFunDef false "declaresNone" (PWild) (EVar "False"))
(DTypeSig false "testEqualNoneFinding" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "Memo") (TyApp (TyCon "Option") (TyCon "Fix"))) (TyCon "Finding")))))
(DFunDef false "testEqualNoneFinding" ((PVar "loc") PWild (PVar "fix")) (ERecordCreate "Finding" ((fa "rule" (EVar "ruleNameTestEqualNone")) (fa "message" (ELit (LString "`expectEqual None e` is `expectNone e`"))) (fa "severity" (EVar "SevWarning")) (fa "loc" (EVar "loc")) (fa "fix" (EVar "fix")))))
(DTypeSig false "testEqualNoneFix" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Ctx") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Fix"))))))))
(DFunDef false "testEqualNoneFix" ((PVar "idx") (PVar "facts") (PVar "ctx") (PAs "e" (PCon "EApp" (PVar "hd") PWild)) (PVar "rewritten")) (EIf (EApp (EApp (EApp (EApp (EVar "usesModuleName") (EVar "idx")) (EVar "facts")) (ELit (LString "test"))) (EVar "hd")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "importEdits") (EVar "facts")) (EVar "hd"))) (ELam ((PVar "imported")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "replaceNodeFix") (EVar "Safe")) (ELit (LString "use `expectNone`"))) (EVar "ctx")) (EVar "e")) (EVar "rewritten"))) (ELam ((PVar "fix")) (EApp (EVar "Some") (ERecordUpdate (EVar "fix") ((fa "fixEdits" (EBinOp "++" (EFieldAccess (EVar "fix") "fixEdits") (EVar "imported")))))))))) (EVar "None")))
(DFunDef false "testEqualNoneFix" (PWild PWild PWild PWild PWild) (EVar "None"))
(DTypeSig false "importEdits" (TyFun (TyCon "FileFacts") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "FixEdit"))))))
(DFunDef false "importEdits" ((PVar "facts") (PVar "hd")) (EBlock (DoLet false false (PVar "bound") (EApp (EApp (EVar "bindersNamed") (EApp (EVar "factScopes") (EVar "facts"))) (ELit (LString "expectNone")))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EDictApp "all") (EVar "isTestExpectNone")) (EVar "bound"))) (EVar "None") (EIf (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "bound"))) (EApp (EVar "Some") (EListLit)) (EBlock (DoLet false false (PVar "listed") (EApp (EApp (EMethodRef "andThen") (EApp (EVar "varSite") (EVar "hd"))) (EApp (EVar "binderOf") (EApp (EVar "factScopes") (EVar "facts"))))) (DoExpr (EApp (EVar "Some") (EApp (EApp (EApp (EVar "option") (EListLit)) (ELam ((PVar "b")) (EListLit (EApp (EApp (EVar "importEdit") (EVar "facts")) (EVar "b"))))) (EVar "listed"))))))))))
(DTypeSig false "isTestExpectNone" (TyFun (TyCon "Binder") (TyCon "Bool")))
(DFunDef false "isTestExpectNone" ((PVar "b")) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "b") "binderKind") (EVar "BImport")) (EBinOp "==" (EFieldAccess (EVar "b") "binderFrom") (EListLit (ELit (LString "test"))))) (EBinOp "==" (EFieldAccess (EVar "b") "binderOrigin") (ELit (LString "expectNone")))))
(DTypeSig false "importEdit" (TyFun (TyCon "FileFacts") (TyFun (TyCon "Binder") (TyCon "FixEdit"))))
(DFunDef false "importEdit" ((PVar "facts") (PVar "expectEqual")) (EBlock (DoLet false false (PVar "uses") (EApp (EApp (EDictApp "find") (ELam ((PTuple (PVar "b") PWild)) (EBinOp "==" (EFieldAccess (EVar "b") "binderId") (EFieldAccess (EVar "expectEqual") "binderId")))) (EApp (EVar "importUses") (EApp (EVar "factScopes") (EVar "facts"))))) (DoExpr (EApp (EApp (EVar "FixEdit") (EFieldAccess (EVar "expectEqual") "binderSpan")) (EIf (EBinOp "==" (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "uses")) (EApp (EVar "Some") (ELit (LInt 1)))) (ELit (LString "expectNone")) (ELit (LString "expectEqual, expectNone")))))))
