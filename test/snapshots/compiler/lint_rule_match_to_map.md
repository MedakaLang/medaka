# META
source_lines=166
stages=DESUGAR,MARK
# SOURCE
-- lint rule rule-match-to-map: a 2-arm `match` on Option/Result that re-wraps the success constructor and passes the failure through. Prefer `map`.

import frontend.ast.{
  Loc(..),
  Pat(..),
  Arm(..),
  Expr(..),
  Decl(..),
}
import frontend.parser.{Positions(..)}
import driver.diagnostics.{Severity(..)}
import support.util.{isEmptyL}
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
  Visitor,
  mkVisitorRule,
}
import tools.lint_pins.{Pins, pinsOf, trustUnpinned}
import tools.lint_shared.{
  etaNameFn,
  bindingOf,
  rebinds,
  exprRuleEditVisitors,
  isEVarNamed,
  isNilPCon,
  matchToMapErrPassthru,
  matchToMapTransform,
  matchSpan,
  noExcl,
  replaceFix,
  ruleNameMatchToMap,
  unwrapLoc,
}

export
rule : Rule
rule =
  mkVisitorRule
    RuleMeta {
      name = ruleNameMatchToMap,
      summary =
        "2-arm `match` on Option/Result that reconstructs the failure ctor and re-wraps the success ctor. That IS a functor `map` (hlint 'use fmap')",
      doc =
        "A `match` on an `Option` or a `Result` that changes the value inside `Some` or `Ok` and passes `None` or `Err` on as it is. `map` does that.\n\nBefore:\n  withDelivery : Option Int -> Option Int\n  withDelivery price = match price\n    Some p => Some (p + 5)\n    None => None\n\n  main = println (debug (withDelivery (Some 20)))\nAfter:\n  withDelivery : Option Int -> Option Int\n  withDelivery price = map (+ 5) price\n\n  main = println (debug (withDelivery (Some 20)))",
      category = Style,
      scope = Universal,
      ratchet = Gated,
      defaultSeverity = SevWarning,
      fixability = FixableSometimesUnsafe,
      needs = [NeedsScopes, NeedsStdlibIndex, NeedsWildIndex],
    }
    ruleMatchToMap
    None

-- build the map function: eta-reduce `p => f p` to `f` (reusing `etaNameFn`),
-- else a lambda over the (possibly non-simple) binder pattern.
matchToMapFn : Pat -> Expr -> Expr
matchToMapFn (PVar x l bid) expr = match etaNameFn x expr
  Some f => f
  None => ELam [PVar x l bid] expr
matchToMapFn binder expr = ELam [binder] expr

matchToMapCall : Pat -> Expr -> Expr -> Expr
matchToMapCall binder expr scrut =
  EApp (EApp (EVar "map") (matchToMapFn binder expr)) scrut

-- Option map: (noneArm, someArm) in this order.
matchToMapOption : Expr -> Arm -> Arm -> Option Expr
matchToMapOption scrut (Arm pn gn bn) (Arm ps gs bs)
  | isEmptyL gn && isEmptyL gs && isNilPCon "None" pn && isEVarNamed "None" bn =
    map
      ((binder, expr) => matchToMapCall binder expr scrut)
      (matchToMapTransform "Some" ps bs)
  | otherwise = None

-- Result map: (errArm, okArm) in this order.
matchToMapResult : Expr -> Arm -> Arm -> Option Expr
matchToMapResult scrut (Arm pe ge be) (Arm po go bo)
  | isEmptyL ge && isEmptyL go && matchToMapErrPassthru pe be =
    map
      ((binder, expr) => matchToMapCall binder expr scrut)
      (matchToMapTransform "Ok" po bo)
  | otherwise = None

-- try both ctor-pairs in both arm orders.
matchToMapPair : Expr -> Arm -> Arm -> Option Expr
matchToMapPair scrut a1 a2 =
  orElse
    (matchToMapOption scrut a1 a2)
    (orElse
      (matchToMapOption scrut a2 a1)
      (orElse (matchToMapResult scrut a1 a2) (matchToMapResult scrut a2 a1)))

-- detector (matches the RAW `EMatch`, never its `ELoc` wrapper).
matchToMapOf : Expr -> Option Expr
matchToMapOf (EMatch scrut arms) = match arms
  [a1, a2] => matchToMapPair scrut a1 a2
  _ => None
matchToMapOf _ = None

ruleMatchToMap : StdlibIndex ->
  String ->
  FileFacts ->
  Positions ->
  List Decl ->
  List Visitor
ruleMatchToMap idx _ facts _ _ =
  exprRuleEditVisitors
    noExcl
    matchToMapOf
    (matchToMapEdit idx facts (pinsOf idx facts))
    matchToMapFinding

matchToMapFinding : Option Loc -> Expr -> Memo (Option Fix) -> Finding
matchToMapFinding loc rewritten fix = Finding {
  rule = ruleNameMatchToMap,
  message =
    "2-arm match maps over an Option/Result — rewrite as '"
      ++ exprToString rewritten
      ++ "'",
  severity = SevWarning,
  loc = loc,
  fix = fix,
}

-- The fix replaces the whole `match` with the `map` call.  The call is `map`, so the
-- fix is withheld where the file binds `map`, which would capture it.  The arms'
-- constructors are not rebindable and need no guard.  They made the value matched on
-- an `Option` or a `Result`; `map` takes any `Mappable`.
matchToMapEdit : StdlibIndex ->
  FileFacts ->
  Pins ->
  Ctx ->
  Expr ->
  Expr ->
  Option Fix
matchToMapEdit idx facts pins ctx e rewritten =
  if rebinds idx facts ctx "map" then
    None
  else
    replaceFix
      (mapTrust pins ctx e)
      "use map"
      (matchSpan facts ctx e)
      (bindingOf rewritten)
      ctx
      (exprToString rewritten)

mapTrust : Pins -> Ctx -> Expr -> Applicability
mapTrust pins ctx e = match unwrapLoc e
  EMatch scrut _ => trustUnpinned pins ctx scrut
  _ => Unsafe
# DESUGAR
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true) (mem "Pat" true) (mem "Arm" true) (mem "Expr" true) (mem "Decl" true))))
(DUse false (UseGroup ("frontend" "parser") ((mem "Positions" true))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Severity" true))))
(DUse false (UseGroup ("support" "util") ((mem "isEmptyL" false))))
(DUse false (UseGroup ("tools" "printer") ((mem "exprToString" false))))
(DUse false (UseGroup ("tools" "lint_core") ((mem "Applicability" true) (mem "Category" true) (mem "Ctx" true) (mem "FileFacts" true) (mem "Finding" true) (mem "Fix" false) (mem "Fixability" true) (mem "Memo" false) (mem "Need" true) (mem "Ratchet" true) (mem "Rule" false) (mem "RuleMeta" true) (mem "Scope" true) (mem "StdlibIndex" false) (mem "Visitor" false) (mem "mkVisitorRule" false))))
(DUse false (UseGroup ("tools" "lint_pins") ((mem "Pins" false) (mem "pinsOf" false) (mem "trustUnpinned" false))))
(DUse false (UseGroup ("tools" "lint_shared") ((mem "etaNameFn" false) (mem "bindingOf" false) (mem "rebinds" false) (mem "exprRuleEditVisitors" false) (mem "isEVarNamed" false) (mem "isNilPCon" false) (mem "matchToMapErrPassthru" false) (mem "matchToMapTransform" false) (mem "matchSpan" false) (mem "noExcl" false) (mem "replaceFix" false) (mem "ruleNameMatchToMap" false) (mem "unwrapLoc" false))))
(DTypeSig true "rule" (TyCon "Rule"))
(DFunDef false "rule" () (EApp (EApp (EApp (EVar "mkVisitorRule") (ERecordCreate "RuleMeta" ((fa "name" (EVar "ruleNameMatchToMap")) (fa "summary" (ELit (LString "2-arm `match` on Option/Result that reconstructs the failure ctor and re-wraps the success ctor. That IS a functor `map` (hlint 'use fmap')"))) (fa "doc" (ELit (LString "A `match` on an `Option` or a `Result` that changes the value inside `Some` or `Ok` and passes `None` or `Err` on as it is. `map` does that.\n\nBefore:\n  withDelivery : Option Int -> Option Int\n  withDelivery price = match price\n    Some p => Some (p + 5)\n    None => None\n\n  main = println (debug (withDelivery (Some 20)))\nAfter:\n  withDelivery : Option Int -> Option Int\n  withDelivery price = map (+ 5) price\n\n  main = println (debug (withDelivery (Some 20)))"))) (fa "category" (EVar "Style")) (fa "scope" (EVar "Universal")) (fa "ratchet" (EVar "Gated")) (fa "defaultSeverity" (EVar "SevWarning")) (fa "fixability" (EVar "FixableSometimesUnsafe")) (fa "needs" (EListLit (EVar "NeedsScopes") (EVar "NeedsStdlibIndex") (EVar "NeedsWildIndex")))))) (EVar "ruleMatchToMap")) (EVar "None")))
(DTypeSig false "matchToMapFn" (TyFun (TyCon "Pat") (TyFun (TyCon "Expr") (TyCon "Expr"))))
(DFunDef false "matchToMapFn" ((PCon "PVar" (PVar "x") (PVar "l") (PVar "bid")) (PVar "expr")) (EMatch (EApp (EApp (EVar "etaNameFn") (EVar "x")) (EVar "expr")) (arm (PCon "Some" (PVar "f")) () (EVar "f")) (arm (PCon "None") () (EApp (EApp (EVar "ELam") (EListLit (EApp (EApp (EApp (EVar "PVar") (EVar "x")) (EVar "l")) (EVar "bid")))) (EVar "expr")))))
(DFunDef false "matchToMapFn" ((PVar "binder") (PVar "expr")) (EApp (EApp (EVar "ELam") (EListLit (EVar "binder"))) (EVar "expr")))
(DTypeSig false "matchToMapCall" (TyFun (TyCon "Pat") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Expr")))))
(DFunDef false "matchToMapCall" ((PVar "binder") (PVar "expr") (PVar "scrut")) (EApp (EApp (EVar "EApp") (EApp (EApp (EVar "EApp") (EApp (EVar "EVar") (ELit (LString "map")))) (EApp (EApp (EVar "matchToMapFn") (EVar "binder")) (EVar "expr")))) (EVar "scrut")))
(DTypeSig false "matchToMapOption" (TyFun (TyCon "Expr") (TyFun (TyCon "Arm") (TyFun (TyCon "Arm") (TyApp (TyCon "Option") (TyCon "Expr"))))))
(DFunDef false "matchToMapOption" ((PVar "scrut") (PCon "Arm" (PVar "pn") (PVar "gn") (PVar "bn")) (PCon "Arm" (PVar "ps") (PVar "gs") (PVar "bs"))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isEmptyL") (EVar "gn")) (EApp (EVar "isEmptyL") (EVar "gs"))) (EApp (EApp (EVar "isNilPCon") (ELit (LString "None"))) (EVar "pn"))) (EApp (EApp (EVar "isEVarNamed") (ELit (LString "None"))) (EVar "bn"))) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "binder") (PVar "expr"))) (EApp (EApp (EApp (EVar "matchToMapCall") (EVar "binder")) (EVar "expr")) (EVar "scrut")))) (EApp (EApp (EApp (EVar "matchToMapTransform") (ELit (LString "Some"))) (EVar "ps")) (EVar "bs"))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "matchToMapResult" (TyFun (TyCon "Expr") (TyFun (TyCon "Arm") (TyFun (TyCon "Arm") (TyApp (TyCon "Option") (TyCon "Expr"))))))
(DFunDef false "matchToMapResult" ((PVar "scrut") (PCon "Arm" (PVar "pe") (PVar "ge") (PVar "be")) (PCon "Arm" (PVar "po") (PVar "go") (PVar "bo"))) (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isEmptyL") (EVar "ge")) (EApp (EVar "isEmptyL") (EVar "go"))) (EApp (EApp (EVar "matchToMapErrPassthru") (EVar "pe")) (EVar "be"))) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "binder") (PVar "expr"))) (EApp (EApp (EApp (EVar "matchToMapCall") (EVar "binder")) (EVar "expr")) (EVar "scrut")))) (EApp (EApp (EApp (EVar "matchToMapTransform") (ELit (LString "Ok"))) (EVar "po")) (EVar "bo"))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "matchToMapPair" (TyFun (TyCon "Expr") (TyFun (TyCon "Arm") (TyFun (TyCon "Arm") (TyApp (TyCon "Option") (TyCon "Expr"))))))
(DFunDef false "matchToMapPair" ((PVar "scrut") (PVar "a1") (PVar "a2")) (EApp (EApp (EVar "orElse") (EApp (EApp (EApp (EVar "matchToMapOption") (EVar "scrut")) (EVar "a1")) (EVar "a2"))) (EApp (EApp (EVar "orElse") (EApp (EApp (EApp (EVar "matchToMapOption") (EVar "scrut")) (EVar "a2")) (EVar "a1"))) (EApp (EApp (EVar "orElse") (EApp (EApp (EApp (EVar "matchToMapResult") (EVar "scrut")) (EVar "a1")) (EVar "a2"))) (EApp (EApp (EApp (EVar "matchToMapResult") (EVar "scrut")) (EVar "a2")) (EVar "a1"))))))
(DTypeSig false "matchToMapOf" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Expr"))))
(DFunDef false "matchToMapOf" ((PCon "EMatch" (PVar "scrut") (PVar "arms"))) (EMatch (EVar "arms") (arm (PList (PVar "a1") (PVar "a2")) () (EApp (EApp (EApp (EVar "matchToMapPair") (EVar "scrut")) (EVar "a1")) (EVar "a2"))) (arm PWild () (EVar "None"))))
(DFunDef false "matchToMapOf" (PWild) (EVar "None"))
(DTypeSig false "ruleMatchToMap" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "String") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Positions") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Visitor"))))))))
(DFunDef false "ruleMatchToMap" ((PVar "idx") PWild (PVar "facts") PWild PWild) (EApp (EApp (EApp (EApp (EVar "exprRuleEditVisitors") (EVar "noExcl")) (EVar "matchToMapOf")) (EApp (EApp (EApp (EVar "matchToMapEdit") (EVar "idx")) (EVar "facts")) (EApp (EApp (EVar "pinsOf") (EVar "idx")) (EVar "facts")))) (EVar "matchToMapFinding")))
(DTypeSig false "matchToMapFinding" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "Memo") (TyApp (TyCon "Option") (TyCon "Fix"))) (TyCon "Finding")))))
(DFunDef false "matchToMapFinding" ((PVar "loc") (PVar "rewritten") (PVar "fix")) (ERecordCreate "Finding" ((fa "rule" (EVar "ruleNameMatchToMap")) (fa "message" (EBinOp "++" (EBinOp "++" (ELit (LString "2-arm match maps over an Option/Result — rewrite as '")) (EApp (EVar "exprToString") (EVar "rewritten"))) (ELit (LString "'")))) (fa "severity" (EVar "SevWarning")) (fa "loc" (EVar "loc")) (fa "fix" (EVar "fix")))))
(DTypeSig false "matchToMapEdit" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Pins") (TyFun (TyCon "Ctx") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Fix")))))))))
(DFunDef false "matchToMapEdit" ((PVar "idx") (PVar "facts") (PVar "pins") (PVar "ctx") (PVar "e") (PVar "rewritten")) (EIf (EApp (EApp (EApp (EApp (EVar "rebinds") (EVar "idx")) (EVar "facts")) (EVar "ctx")) (ELit (LString "map"))) (EVar "None") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "replaceFix") (EApp (EApp (EApp (EVar "mapTrust") (EVar "pins")) (EVar "ctx")) (EVar "e"))) (ELit (LString "use map"))) (EApp (EApp (EApp (EVar "matchSpan") (EVar "facts")) (EVar "ctx")) (EVar "e"))) (EApp (EVar "bindingOf") (EVar "rewritten"))) (EVar "ctx")) (EApp (EVar "exprToString") (EVar "rewritten")))))
(DTypeSig false "mapTrust" (TyFun (TyCon "Pins") (TyFun (TyCon "Ctx") (TyFun (TyCon "Expr") (TyCon "Applicability")))))
(DFunDef false "mapTrust" ((PVar "pins") (PVar "ctx") (PVar "e")) (EMatch (EApp (EVar "unwrapLoc") (EVar "e")) (arm (PCon "EMatch" (PVar "scrut") PWild) () (EApp (EApp (EApp (EVar "trustUnpinned") (EVar "pins")) (EVar "ctx")) (EVar "scrut"))) (arm PWild () (EVar "Unsafe"))))
# MARK
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true) (mem "Pat" true) (mem "Arm" true) (mem "Expr" true) (mem "Decl" true))))
(DUse false (UseGroup ("frontend" "parser") ((mem "Positions" true))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Severity" true))))
(DUse false (UseGroup ("support" "util") ((mem "isEmptyL" false))))
(DUse false (UseGroup ("tools" "printer") ((mem "exprToString" false))))
(DUse false (UseGroup ("tools" "lint_core") ((mem "Applicability" true) (mem "Category" true) (mem "Ctx" true) (mem "FileFacts" true) (mem "Finding" true) (mem "Fix" false) (mem "Fixability" true) (mem "Memo" false) (mem "Need" true) (mem "Ratchet" true) (mem "Rule" false) (mem "RuleMeta" true) (mem "Scope" true) (mem "StdlibIndex" false) (mem "Visitor" false) (mem "mkVisitorRule" false))))
(DUse false (UseGroup ("tools" "lint_pins") ((mem "Pins" false) (mem "pinsOf" false) (mem "trustUnpinned" false))))
(DUse false (UseGroup ("tools" "lint_shared") ((mem "etaNameFn" false) (mem "bindingOf" false) (mem "rebinds" false) (mem "exprRuleEditVisitors" false) (mem "isEVarNamed" false) (mem "isNilPCon" false) (mem "matchToMapErrPassthru" false) (mem "matchToMapTransform" false) (mem "matchSpan" false) (mem "noExcl" false) (mem "replaceFix" false) (mem "ruleNameMatchToMap" false) (mem "unwrapLoc" false))))
(DTypeSig true "rule" (TyCon "Rule"))
(DFunDef false "rule" () (EApp (EApp (EApp (EVar "mkVisitorRule") (ERecordCreate "RuleMeta" ((fa "name" (EVar "ruleNameMatchToMap")) (fa "summary" (ELit (LString "2-arm `match` on Option/Result that reconstructs the failure ctor and re-wraps the success ctor. That IS a functor `map` (hlint 'use fmap')"))) (fa "doc" (ELit (LString "A `match` on an `Option` or a `Result` that changes the value inside `Some` or `Ok` and passes `None` or `Err` on as it is. `map` does that.\n\nBefore:\n  withDelivery : Option Int -> Option Int\n  withDelivery price = match price\n    Some p => Some (p + 5)\n    None => None\n\n  main = println (debug (withDelivery (Some 20)))\nAfter:\n  withDelivery : Option Int -> Option Int\n  withDelivery price = map (+ 5) price\n\n  main = println (debug (withDelivery (Some 20)))"))) (fa "category" (EVar "Style")) (fa "scope" (EVar "Universal")) (fa "ratchet" (EVar "Gated")) (fa "defaultSeverity" (EVar "SevWarning")) (fa "fixability" (EVar "FixableSometimesUnsafe")) (fa "needs" (EListLit (EVar "NeedsScopes") (EVar "NeedsStdlibIndex") (EVar "NeedsWildIndex")))))) (EVar "ruleMatchToMap")) (EVar "None")))
(DTypeSig false "matchToMapFn" (TyFun (TyCon "Pat") (TyFun (TyCon "Expr") (TyCon "Expr"))))
(DFunDef false "matchToMapFn" ((PCon "PVar" (PVar "x") (PVar "l") (PVar "bid")) (PVar "expr")) (EMatch (EApp (EApp (EVar "etaNameFn") (EVar "x")) (EVar "expr")) (arm (PCon "Some" (PVar "f")) () (EVar "f")) (arm (PCon "None") () (EApp (EApp (EVar "ELam") (EListLit (EApp (EApp (EApp (EVar "PVar") (EVar "x")) (EVar "l")) (EVar "bid")))) (EVar "expr")))))
(DFunDef false "matchToMapFn" ((PVar "binder") (PVar "expr")) (EApp (EApp (EVar "ELam") (EListLit (EVar "binder"))) (EVar "expr")))
(DTypeSig false "matchToMapCall" (TyFun (TyCon "Pat") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Expr")))))
(DFunDef false "matchToMapCall" ((PVar "binder") (PVar "expr") (PVar "scrut")) (EApp (EApp (EVar "EApp") (EApp (EApp (EVar "EApp") (EApp (EVar "EVar") (ELit (LString "map")))) (EApp (EApp (EVar "matchToMapFn") (EVar "binder")) (EVar "expr")))) (EVar "scrut")))
(DTypeSig false "matchToMapOption" (TyFun (TyCon "Expr") (TyFun (TyCon "Arm") (TyFun (TyCon "Arm") (TyApp (TyCon "Option") (TyCon "Expr"))))))
(DFunDef false "matchToMapOption" ((PVar "scrut") (PCon "Arm" (PVar "pn") (PVar "gn") (PVar "bn")) (PCon "Arm" (PVar "ps") (PVar "gs") (PVar "bs"))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isEmptyL") (EVar "gn")) (EApp (EVar "isEmptyL") (EVar "gs"))) (EApp (EApp (EVar "isNilPCon") (ELit (LString "None"))) (EVar "pn"))) (EApp (EApp (EVar "isEVarNamed") (ELit (LString "None"))) (EVar "bn"))) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "binder") (PVar "expr"))) (EApp (EApp (EApp (EVar "matchToMapCall") (EVar "binder")) (EVar "expr")) (EVar "scrut")))) (EApp (EApp (EApp (EVar "matchToMapTransform") (ELit (LString "Some"))) (EVar "ps")) (EVar "bs"))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "matchToMapResult" (TyFun (TyCon "Expr") (TyFun (TyCon "Arm") (TyFun (TyCon "Arm") (TyApp (TyCon "Option") (TyCon "Expr"))))))
(DFunDef false "matchToMapResult" ((PVar "scrut") (PCon "Arm" (PVar "pe") (PVar "ge") (PVar "be")) (PCon "Arm" (PVar "po") (PVar "go") (PVar "bo"))) (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isEmptyL") (EVar "ge")) (EApp (EVar "isEmptyL") (EVar "go"))) (EApp (EApp (EVar "matchToMapErrPassthru") (EVar "pe")) (EVar "be"))) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "binder") (PVar "expr"))) (EApp (EApp (EApp (EVar "matchToMapCall") (EVar "binder")) (EVar "expr")) (EVar "scrut")))) (EApp (EApp (EApp (EVar "matchToMapTransform") (ELit (LString "Ok"))) (EVar "po")) (EVar "bo"))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "matchToMapPair" (TyFun (TyCon "Expr") (TyFun (TyCon "Arm") (TyFun (TyCon "Arm") (TyApp (TyCon "Option") (TyCon "Expr"))))))
(DFunDef false "matchToMapPair" ((PVar "scrut") (PVar "a1") (PVar "a2")) (EApp (EApp (EMethodRef "orElse") (EApp (EApp (EApp (EVar "matchToMapOption") (EVar "scrut")) (EVar "a1")) (EVar "a2"))) (EApp (EApp (EMethodRef "orElse") (EApp (EApp (EApp (EVar "matchToMapOption") (EVar "scrut")) (EVar "a2")) (EVar "a1"))) (EApp (EApp (EMethodRef "orElse") (EApp (EApp (EApp (EVar "matchToMapResult") (EVar "scrut")) (EVar "a1")) (EVar "a2"))) (EApp (EApp (EApp (EVar "matchToMapResult") (EVar "scrut")) (EVar "a2")) (EVar "a1"))))))
(DTypeSig false "matchToMapOf" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Expr"))))
(DFunDef false "matchToMapOf" ((PCon "EMatch" (PVar "scrut") (PVar "arms"))) (EMatch (EVar "arms") (arm (PList (PVar "a1") (PVar "a2")) () (EApp (EApp (EApp (EVar "matchToMapPair") (EVar "scrut")) (EVar "a1")) (EVar "a2"))) (arm PWild () (EVar "None"))))
(DFunDef false "matchToMapOf" (PWild) (EVar "None"))
(DTypeSig false "ruleMatchToMap" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "String") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Positions") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Visitor"))))))))
(DFunDef false "ruleMatchToMap" ((PVar "idx") PWild (PVar "facts") PWild PWild) (EApp (EApp (EApp (EApp (EVar "exprRuleEditVisitors") (EVar "noExcl")) (EVar "matchToMapOf")) (EApp (EApp (EApp (EVar "matchToMapEdit") (EVar "idx")) (EVar "facts")) (EApp (EApp (EVar "pinsOf") (EVar "idx")) (EVar "facts")))) (EVar "matchToMapFinding")))
(DTypeSig false "matchToMapFinding" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "Memo") (TyApp (TyCon "Option") (TyCon "Fix"))) (TyCon "Finding")))))
(DFunDef false "matchToMapFinding" ((PVar "loc") (PVar "rewritten") (PVar "fix")) (ERecordCreate "Finding" ((fa "rule" (EVar "ruleNameMatchToMap")) (fa "message" (EBinOp "++" (EBinOp "++" (ELit (LString "2-arm match maps over an Option/Result — rewrite as '")) (EApp (EVar "exprToString") (EVar "rewritten"))) (ELit (LString "'")))) (fa "severity" (EVar "SevWarning")) (fa "loc" (EVar "loc")) (fa "fix" (EVar "fix")))))
(DTypeSig false "matchToMapEdit" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Pins") (TyFun (TyCon "Ctx") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Fix")))))))))
(DFunDef false "matchToMapEdit" ((PVar "idx") (PVar "facts") (PVar "pins") (PVar "ctx") (PVar "e") (PVar "rewritten")) (EIf (EApp (EApp (EApp (EApp (EVar "rebinds") (EVar "idx")) (EVar "facts")) (EVar "ctx")) (ELit (LString "map"))) (EVar "None") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "replaceFix") (EApp (EApp (EApp (EVar "mapTrust") (EVar "pins")) (EVar "ctx")) (EVar "e"))) (ELit (LString "use map"))) (EApp (EApp (EApp (EVar "matchSpan") (EVar "facts")) (EVar "ctx")) (EVar "e"))) (EApp (EVar "bindingOf") (EVar "rewritten"))) (EVar "ctx")) (EApp (EVar "exprToString") (EVar "rewritten")))))
(DTypeSig false "mapTrust" (TyFun (TyCon "Pins") (TyFun (TyCon "Ctx") (TyFun (TyCon "Expr") (TyCon "Applicability")))))
(DFunDef false "mapTrust" ((PVar "pins") (PVar "ctx") (PVar "e")) (EMatch (EApp (EVar "unwrapLoc") (EVar "e")) (arm (PCon "EMatch" (PVar "scrut") PWild) () (EApp (EApp (EApp (EVar "trustUnpinned") (EVar "pins")) (EVar "ctx")) (EVar "scrut"))) (arm PWild () (EVar "Unsafe"))))
