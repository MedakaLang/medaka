# META
source_lines=151
stages=DESUGAR,MARK
# SOURCE
-- lint rule rule-bool-simplify: a redundant boolean shape (`if c then True else False`, `x == True`, `not (not x)`). Simplify.

import frontend.ast.{Loc(..), Expr(..), Decl(..)}
import frontend.parser.{Positions(..)}
import driver.diagnostics.{Severity(..)}
import tools.printer.{exprToString}
import tools.lint_core.{
  Applicability(..),
  Category(..),
  Ctx(..),
  FileFacts(..),
  Finding(..),
  Fix,
  Fixability(..),
  Memo,
  Need(..),
  Ratchet(..),
  Rule,
  RuleMeta(..),
  Scope(..),
  StdlibIndex,
  Visitor(..),
  fixLater,
  mkVisitorRule,
}
import tools.lint_pins.{Pins, pinsOf, trustUnpinned}
import tools.lint_shared.{
  rebinds,
  isBoolLit,
  isFalseLit,
  isTrueLit,
  nodeLoc,
  notArgOf,
  replaceNodeFix,
  ruleNameBoolSimplify,
  unwrapLoc,
}

export
rule : Rule
rule =
  mkVisitorRule
    RuleMeta {
      name = ruleNameBoolSimplify,
      summary =
        "redundant boolean shape (`if c then True else False`, `x == True`, `not (not x)`, …). Simplify",
      doc =
        "A boolean expression with a redundant shape: `if c then True else False`, `x == True`, `not (not x)`. Each simplifies to a shorter equivalent. A fix that leaves an operand without the operation that made it a `Bool` is unsafe unless the enclosing declaration has a signature or the operand says its own type.\n\nBefore:\n  if ok then True else False\nAfter:\n  ok",
      category = Complexity,
      scope = Universal,
      ratchet = Gated,
      defaultSeverity = SevWarning,
      fixability = Fixable,
      needs = [NeedsScopes, NeedsStdlibIndex, NeedsWildIndex],
    }
    ruleBoolSimplify
    None

-- build `not e` in the canonical `not <e>` (prelude fn) form the printer renders.
mkNot : Expr -> Expr
mkNot e = EApp (EVar "not") e

-- ── rule: bool-simplify ───────────────────────────────────────────────────────
-- Redundant boolean shapes, each rewritten to an EXACTLY equivalent one:
--   if c then True else False → c        if c then False else True → not c
--   x == True → x        x == False → not x        (also True/False on the LEFT)
--   x /= True → not x    x /= False → x
--   not (not x) → x
-- Excluded (per spec): `if c then True else e` → `c || e` (short-circuit/effect
-- risk).  A comparison with bool literals on BOTH sides is left alone.
boolSimplifyOf : Expr -> Option Expr
boolSimplifyOf (EIf c t el) = boolSimplifyIf c (unwrapLoc t) (unwrapLoc el)
boolSimplifyOf (EBinOp op a b _)
  | op == "==" || op == "/=" = boolSimplifyEq op a b
boolSimplifyOf e = do
  inner <- notArgOf e
  map (y => y) (notArgOf (unwrapLoc inner))

boolSimplifyIf : Expr -> Expr -> Expr -> Option Expr
boolSimplifyIf c t el
  | isTrueLit t && isFalseLit el = Some c
  | isFalseLit t && isTrueLit el = Some (mkNot c)
  | otherwise = None

boolSimplifyEq : String -> Expr -> Expr -> Option Expr
boolSimplifyEq op a b
  | isBoolLit a && isBoolLit b = None
  | isTrueLit b = Some (boolEqResult op a True)
  | isFalseLit b = Some (boolEqResult op a False)
  | isTrueLit a = Some (boolEqResult op b True)
  | isFalseLit a = Some (boolEqResult op b False)
  | otherwise = None

-- the value operand `v`, negated iff (`==` against `False`) or (`/=` against
-- `True`): `keepPositive = (op == "==") == constIsTrue`.
boolEqResult : String -> Expr -> Bool -> Expr
boolEqResult op v constIsTrue = if op == "==" == constIsTrue then v else mkNot v

ruleBoolSimplify : StdlibIndex ->
  String ->
  FileFacts ->
  Positions ->
  List Decl ->
  List Visitor
ruleBoolSimplify idx _ facts _ _ =
  [OnAnyExpr (boolSimplifyAt idx facts (pinsOf idx facts))]

boolSimplifyAt : StdlibIndex -> FileFacts -> Pins -> Ctx -> Expr -> List Finding
boolSimplifyAt idx facts pins ctx e = match boolSimplifyOf e
  Some rewritten => [
    boolSimplifyFinding
      (nodeLoc ctx e)
      rewritten
      (fixLater (_ => boolSimplifyFix idx facts pins ctx e rewritten)),
  ]
  None => []

boolSimplifyFinding : Option Loc -> Expr -> Memo (Option Fix) -> Finding
boolSimplifyFinding loc rewritten fix = Finding {
  rule = ruleNameBoolSimplify,
  message =
    "redundant boolean expression — rewrite as '"
      ++ exprToString rewritten
      ++ "'",
  severity = SevWarning,
  loc = loc,
  fix = fix,
}

-- A rewrite that reads or writes a call to `not` is withheld where the file
-- binds `not` anywhere: the call it introduces could land inside that binding's
-- scope, and the one it removes could be the file's own.  A rewrite that is no call
-- of `not` leaves nothing that makes its operand a `Bool`.
boolSimplifyFix : StdlibIndex ->
  FileFacts ->
  Pins ->
  Ctx ->
  Expr ->
  Expr ->
  Option Fix
boolSimplifyFix idx facts pins ctx e rewritten =
  if touchesNot e rewritten && rebinds idx facts ctx "not" then
    None
  else
    let trust = match notArgOf rewritten
      Some _ => Safe
      None => trustUnpinned pins ctx rewritten
    replaceNodeFix trust "simplify the boolean expression" ctx e rewritten

touchesNot : Expr -> Expr -> Bool
touchesNot e rewritten = isSome (notArgOf e) || isSome (notArgOf rewritten)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true) (mem "Expr" true) (mem "Decl" true))))
(DUse false (UseGroup ("frontend" "parser") ((mem "Positions" true))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Severity" true))))
(DUse false (UseGroup ("tools" "printer") ((mem "exprToString" false))))
(DUse false (UseGroup ("tools" "lint_core") ((mem "Applicability" true) (mem "Category" true) (mem "Ctx" true) (mem "FileFacts" true) (mem "Finding" true) (mem "Fix" false) (mem "Fixability" true) (mem "Memo" false) (mem "Need" true) (mem "Ratchet" true) (mem "Rule" false) (mem "RuleMeta" true) (mem "Scope" true) (mem "StdlibIndex" false) (mem "Visitor" true) (mem "fixLater" false) (mem "mkVisitorRule" false))))
(DUse false (UseGroup ("tools" "lint_pins") ((mem "Pins" false) (mem "pinsOf" false) (mem "trustUnpinned" false))))
(DUse false (UseGroup ("tools" "lint_shared") ((mem "rebinds" false) (mem "isBoolLit" false) (mem "isFalseLit" false) (mem "isTrueLit" false) (mem "nodeLoc" false) (mem "notArgOf" false) (mem "replaceNodeFix" false) (mem "ruleNameBoolSimplify" false) (mem "unwrapLoc" false))))
(DTypeSig true "rule" (TyCon "Rule"))
(DFunDef false "rule" () (EApp (EApp (EApp (EVar "mkVisitorRule") (ERecordCreate "RuleMeta" ((fa "name" (EVar "ruleNameBoolSimplify")) (fa "summary" (ELit (LString "redundant boolean shape (`if c then True else False`, `x == True`, `not (not x)`, …). Simplify"))) (fa "doc" (ELit (LString "A boolean expression with a redundant shape: `if c then True else False`, `x == True`, `not (not x)`. Each simplifies to a shorter equivalent. A fix that leaves an operand without the operation that made it a `Bool` is unsafe unless the enclosing declaration has a signature or the operand says its own type.\n\nBefore:\n  if ok then True else False\nAfter:\n  ok"))) (fa "category" (EVar "Complexity")) (fa "scope" (EVar "Universal")) (fa "ratchet" (EVar "Gated")) (fa "defaultSeverity" (EVar "SevWarning")) (fa "fixability" (EVar "Fixable")) (fa "needs" (EListLit (EVar "NeedsScopes") (EVar "NeedsStdlibIndex") (EVar "NeedsWildIndex")))))) (EVar "ruleBoolSimplify")) (EVar "None")))
(DTypeSig false "mkNot" (TyFun (TyCon "Expr") (TyCon "Expr")))
(DFunDef false "mkNot" ((PVar "e")) (EApp (EApp (EVar "EApp") (EApp (EVar "EVar") (ELit (LString "not")))) (EVar "e")))
(DTypeSig false "boolSimplifyOf" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Expr"))))
(DFunDef false "boolSimplifyOf" ((PCon "EIf" (PVar "c") (PVar "t") (PVar "el"))) (EApp (EApp (EApp (EVar "boolSimplifyIf") (EVar "c")) (EApp (EVar "unwrapLoc") (EVar "t"))) (EApp (EVar "unwrapLoc") (EVar "el"))))
(DFunDef false "boolSimplifyOf" ((PCon "EBinOp" (PVar "op") (PVar "a") (PVar "b") PWild)) (EIf (EBinOp "||" (EBinOp "==" (EVar "op") (ELit (LString "=="))) (EBinOp "==" (EVar "op") (ELit (LString "/=")))) (EApp (EApp (EApp (EVar "boolSimplifyEq") (EVar "op")) (EVar "a")) (EVar "b")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "boolSimplifyOf" ((PVar "e")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "notArgOf") (EVar "e"))) (ELam ((PVar "inner")) (EApp (EApp (EVar "map") (ELam ((PVar "y")) (EVar "y"))) (EApp (EVar "notArgOf") (EApp (EVar "unwrapLoc") (EVar "inner")))))))
(DTypeSig false "boolSimplifyIf" (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Expr"))))))
(DFunDef false "boolSimplifyIf" ((PVar "c") (PVar "t") (PVar "el")) (EIf (EBinOp "&&" (EApp (EVar "isTrueLit") (EVar "t")) (EApp (EVar "isFalseLit") (EVar "el"))) (EApp (EVar "Some") (EVar "c")) (EIf (EBinOp "&&" (EApp (EVar "isFalseLit") (EVar "t")) (EApp (EVar "isTrueLit") (EVar "el"))) (EApp (EVar "Some") (EApp (EVar "mkNot") (EVar "c"))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "boolSimplifyEq" (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Expr"))))))
(DFunDef false "boolSimplifyEq" ((PVar "op") (PVar "a") (PVar "b")) (EIf (EBinOp "&&" (EApp (EVar "isBoolLit") (EVar "a")) (EApp (EVar "isBoolLit") (EVar "b"))) (EVar "None") (EIf (EApp (EVar "isTrueLit") (EVar "b")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "boolEqResult") (EVar "op")) (EVar "a")) (EVar "True"))) (EIf (EApp (EVar "isFalseLit") (EVar "b")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "boolEqResult") (EVar "op")) (EVar "a")) (EVar "False"))) (EIf (EApp (EVar "isTrueLit") (EVar "a")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "boolEqResult") (EVar "op")) (EVar "b")) (EVar "True"))) (EIf (EApp (EVar "isFalseLit") (EVar "a")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "boolEqResult") (EVar "op")) (EVar "b")) (EVar "False"))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))))))
(DTypeSig false "boolEqResult" (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyFun (TyCon "Bool") (TyCon "Expr")))))
(DFunDef false "boolEqResult" ((PVar "op") (PVar "v") (PVar "constIsTrue")) (EIf (EBinOp "==" (EBinOp "==" (EVar "op") (ELit (LString "=="))) (EVar "constIsTrue")) (EVar "v") (EApp (EVar "mkNot") (EVar "v"))))
(DTypeSig false "ruleBoolSimplify" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "String") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Positions") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Visitor"))))))))
(DFunDef false "ruleBoolSimplify" ((PVar "idx") PWild (PVar "facts") PWild PWild) (EListLit (EApp (EVar "OnAnyExpr") (EApp (EApp (EApp (EVar "boolSimplifyAt") (EVar "idx")) (EVar "facts")) (EApp (EApp (EVar "pinsOf") (EVar "idx")) (EVar "facts"))))))
(DTypeSig false "boolSimplifyAt" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Pins") (TyFun (TyCon "Ctx") (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Finding"))))))))
(DFunDef false "boolSimplifyAt" ((PVar "idx") (PVar "facts") (PVar "pins") (PVar "ctx") (PVar "e")) (EMatch (EApp (EVar "boolSimplifyOf") (EVar "e")) (arm (PCon "Some" (PVar "rewritten")) () (EListLit (EApp (EApp (EApp (EVar "boolSimplifyFinding") (EApp (EApp (EVar "nodeLoc") (EVar "ctx")) (EVar "e"))) (EVar "rewritten")) (EApp (EVar "fixLater") (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "boolSimplifyFix") (EVar "idx")) (EVar "facts")) (EVar "pins")) (EVar "ctx")) (EVar "e")) (EVar "rewritten"))))))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "boolSimplifyFinding" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "Memo") (TyApp (TyCon "Option") (TyCon "Fix"))) (TyCon "Finding")))))
(DFunDef false "boolSimplifyFinding" ((PVar "loc") (PVar "rewritten") (PVar "fix")) (ERecordCreate "Finding" ((fa "rule" (EVar "ruleNameBoolSimplify")) (fa "message" (EBinOp "++" (EBinOp "++" (ELit (LString "redundant boolean expression — rewrite as '")) (EApp (EVar "exprToString") (EVar "rewritten"))) (ELit (LString "'")))) (fa "severity" (EVar "SevWarning")) (fa "loc" (EVar "loc")) (fa "fix" (EVar "fix")))))
(DTypeSig false "boolSimplifyFix" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Pins") (TyFun (TyCon "Ctx") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Fix")))))))))
(DFunDef false "boolSimplifyFix" ((PVar "idx") (PVar "facts") (PVar "pins") (PVar "ctx") (PVar "e") (PVar "rewritten")) (EIf (EBinOp "&&" (EApp (EApp (EVar "touchesNot") (EVar "e")) (EVar "rewritten")) (EApp (EApp (EApp (EApp (EVar "rebinds") (EVar "idx")) (EVar "facts")) (EVar "ctx")) (ELit (LString "not")))) (EVar "None") (EBlock (DoLet false false (PVar "trust") (EMatch (EApp (EVar "notArgOf") (EVar "rewritten")) (arm (PCon "Some" PWild) () (EVar "Safe")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "trustUnpinned") (EVar "pins")) (EVar "ctx")) (EVar "rewritten"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "replaceNodeFix") (EVar "trust")) (ELit (LString "simplify the boolean expression"))) (EVar "ctx")) (EVar "e")) (EVar "rewritten"))))))
(DTypeSig false "touchesNot" (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Bool"))))
(DFunDef false "touchesNot" ((PVar "e") (PVar "rewritten")) (EBinOp "||" (EApp (EVar "isSome") (EApp (EVar "notArgOf") (EVar "e"))) (EApp (EVar "isSome") (EApp (EVar "notArgOf") (EVar "rewritten")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true) (mem "Expr" true) (mem "Decl" true))))
(DUse false (UseGroup ("frontend" "parser") ((mem "Positions" true))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Severity" true))))
(DUse false (UseGroup ("tools" "printer") ((mem "exprToString" false))))
(DUse false (UseGroup ("tools" "lint_core") ((mem "Applicability" true) (mem "Category" true) (mem "Ctx" true) (mem "FileFacts" true) (mem "Finding" true) (mem "Fix" false) (mem "Fixability" true) (mem "Memo" false) (mem "Need" true) (mem "Ratchet" true) (mem "Rule" false) (mem "RuleMeta" true) (mem "Scope" true) (mem "StdlibIndex" false) (mem "Visitor" true) (mem "fixLater" false) (mem "mkVisitorRule" false))))
(DUse false (UseGroup ("tools" "lint_pins") ((mem "Pins" false) (mem "pinsOf" false) (mem "trustUnpinned" false))))
(DUse false (UseGroup ("tools" "lint_shared") ((mem "rebinds" false) (mem "isBoolLit" false) (mem "isFalseLit" false) (mem "isTrueLit" false) (mem "nodeLoc" false) (mem "notArgOf" false) (mem "replaceNodeFix" false) (mem "ruleNameBoolSimplify" false) (mem "unwrapLoc" false))))
(DTypeSig true "rule" (TyCon "Rule"))
(DFunDef false "rule" () (EApp (EApp (EApp (EVar "mkVisitorRule") (ERecordCreate "RuleMeta" ((fa "name" (EVar "ruleNameBoolSimplify")) (fa "summary" (ELit (LString "redundant boolean shape (`if c then True else False`, `x == True`, `not (not x)`, …). Simplify"))) (fa "doc" (ELit (LString "A boolean expression with a redundant shape: `if c then True else False`, `x == True`, `not (not x)`. Each simplifies to a shorter equivalent. A fix that leaves an operand without the operation that made it a `Bool` is unsafe unless the enclosing declaration has a signature or the operand says its own type.\n\nBefore:\n  if ok then True else False\nAfter:\n  ok"))) (fa "category" (EVar "Complexity")) (fa "scope" (EVar "Universal")) (fa "ratchet" (EVar "Gated")) (fa "defaultSeverity" (EVar "SevWarning")) (fa "fixability" (EVar "Fixable")) (fa "needs" (EListLit (EVar "NeedsScopes") (EVar "NeedsStdlibIndex") (EVar "NeedsWildIndex")))))) (EVar "ruleBoolSimplify")) (EVar "None")))
(DTypeSig false "mkNot" (TyFun (TyCon "Expr") (TyCon "Expr")))
(DFunDef false "mkNot" ((PVar "e")) (EApp (EApp (EVar "EApp") (EApp (EVar "EVar") (ELit (LString "not")))) (EVar "e")))
(DTypeSig false "boolSimplifyOf" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Expr"))))
(DFunDef false "boolSimplifyOf" ((PCon "EIf" (PVar "c") (PVar "t") (PVar "el"))) (EApp (EApp (EApp (EVar "boolSimplifyIf") (EVar "c")) (EApp (EVar "unwrapLoc") (EVar "t"))) (EApp (EVar "unwrapLoc") (EVar "el"))))
(DFunDef false "boolSimplifyOf" ((PCon "EBinOp" (PVar "op") (PVar "a") (PVar "b") PWild)) (EIf (EBinOp "||" (EBinOp "==" (EVar "op") (ELit (LString "=="))) (EBinOp "==" (EVar "op") (ELit (LString "/=")))) (EApp (EApp (EApp (EVar "boolSimplifyEq") (EVar "op")) (EVar "a")) (EVar "b")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "boolSimplifyOf" ((PVar "e")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "notArgOf") (EVar "e"))) (ELam ((PVar "inner")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "y")) (EVar "y"))) (EApp (EVar "notArgOf") (EApp (EVar "unwrapLoc") (EVar "inner")))))))
(DTypeSig false "boolSimplifyIf" (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Expr"))))))
(DFunDef false "boolSimplifyIf" ((PVar "c") (PVar "t") (PVar "el")) (EIf (EBinOp "&&" (EApp (EVar "isTrueLit") (EVar "t")) (EApp (EVar "isFalseLit") (EVar "el"))) (EApp (EVar "Some") (EVar "c")) (EIf (EBinOp "&&" (EApp (EVar "isFalseLit") (EVar "t")) (EApp (EVar "isTrueLit") (EVar "el"))) (EApp (EVar "Some") (EApp (EVar "mkNot") (EVar "c"))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "boolSimplifyEq" (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Expr"))))))
(DFunDef false "boolSimplifyEq" ((PVar "op") (PVar "a") (PVar "b")) (EIf (EBinOp "&&" (EApp (EVar "isBoolLit") (EVar "a")) (EApp (EVar "isBoolLit") (EVar "b"))) (EVar "None") (EIf (EApp (EVar "isTrueLit") (EVar "b")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "boolEqResult") (EVar "op")) (EVar "a")) (EVar "True"))) (EIf (EApp (EVar "isFalseLit") (EVar "b")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "boolEqResult") (EVar "op")) (EVar "a")) (EVar "False"))) (EIf (EApp (EVar "isTrueLit") (EVar "a")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "boolEqResult") (EVar "op")) (EVar "b")) (EVar "True"))) (EIf (EApp (EVar "isFalseLit") (EVar "a")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "boolEqResult") (EVar "op")) (EVar "b")) (EVar "False"))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))))))
(DTypeSig false "boolEqResult" (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyFun (TyCon "Bool") (TyCon "Expr")))))
(DFunDef false "boolEqResult" ((PVar "op") (PVar "v") (PVar "constIsTrue")) (EIf (EBinOp "==" (EBinOp "==" (EVar "op") (ELit (LString "=="))) (EVar "constIsTrue")) (EVar "v") (EApp (EVar "mkNot") (EVar "v"))))
(DTypeSig false "ruleBoolSimplify" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "String") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Positions") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Visitor"))))))))
(DFunDef false "ruleBoolSimplify" ((PVar "idx") PWild (PVar "facts") PWild PWild) (EListLit (EApp (EVar "OnAnyExpr") (EApp (EApp (EApp (EVar "boolSimplifyAt") (EVar "idx")) (EVar "facts")) (EApp (EApp (EVar "pinsOf") (EVar "idx")) (EVar "facts"))))))
(DTypeSig false "boolSimplifyAt" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Pins") (TyFun (TyCon "Ctx") (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Finding"))))))))
(DFunDef false "boolSimplifyAt" ((PVar "idx") (PVar "facts") (PVar "pins") (PVar "ctx") (PVar "e")) (EMatch (EApp (EVar "boolSimplifyOf") (EVar "e")) (arm (PCon "Some" (PVar "rewritten")) () (EListLit (EApp (EApp (EApp (EVar "boolSimplifyFinding") (EApp (EApp (EVar "nodeLoc") (EVar "ctx")) (EVar "e"))) (EVar "rewritten")) (EApp (EVar "fixLater") (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "boolSimplifyFix") (EVar "idx")) (EVar "facts")) (EVar "pins")) (EVar "ctx")) (EVar "e")) (EVar "rewritten"))))))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "boolSimplifyFinding" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "Memo") (TyApp (TyCon "Option") (TyCon "Fix"))) (TyCon "Finding")))))
(DFunDef false "boolSimplifyFinding" ((PVar "loc") (PVar "rewritten") (PVar "fix")) (ERecordCreate "Finding" ((fa "rule" (EVar "ruleNameBoolSimplify")) (fa "message" (EBinOp "++" (EBinOp "++" (ELit (LString "redundant boolean expression — rewrite as '")) (EApp (EVar "exprToString") (EVar "rewritten"))) (ELit (LString "'")))) (fa "severity" (EVar "SevWarning")) (fa "loc" (EVar "loc")) (fa "fix" (EVar "fix")))))
(DTypeSig false "boolSimplifyFix" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Pins") (TyFun (TyCon "Ctx") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Fix")))))))))
(DFunDef false "boolSimplifyFix" ((PVar "idx") (PVar "facts") (PVar "pins") (PVar "ctx") (PVar "e") (PVar "rewritten")) (EIf (EBinOp "&&" (EApp (EApp (EVar "touchesNot") (EVar "e")) (EVar "rewritten")) (EApp (EApp (EApp (EApp (EVar "rebinds") (EVar "idx")) (EVar "facts")) (EVar "ctx")) (ELit (LString "not")))) (EVar "None") (EBlock (DoLet false false (PVar "trust") (EMatch (EApp (EVar "notArgOf") (EVar "rewritten")) (arm (PCon "Some" PWild) () (EVar "Safe")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "trustUnpinned") (EVar "pins")) (EVar "ctx")) (EVar "rewritten"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "replaceNodeFix") (EVar "trust")) (ELit (LString "simplify the boolean expression"))) (EVar "ctx")) (EVar "e")) (EVar "rewritten"))))))
(DTypeSig false "touchesNot" (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Bool"))))
(DFunDef false "touchesNot" ((PVar "e") (PVar "rewritten")) (EBinOp "||" (EApp (EVar "isSome") (EApp (EVar "notArgOf") (EVar "e"))) (EApp (EVar "isSome") (EApp (EVar "notArgOf") (EVar "rewritten")))))
