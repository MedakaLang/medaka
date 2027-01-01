# META
source_lines=133
stages=DESUGAR,MARK
# SOURCE
-- lint rule rule-self-shadow-extern: a top-level binding unconditionally forwards to itself (`f s = f s`, `x = x`), an infinite self-recursion.

import frontend.ast.{Loc(..), Pat(..), Expr(..), Decl(..)}
import frontend.parser.{Positions(..)}
import driver.diagnostics.{Severity(..)}
import support.ordmap.{omEmpty, omFromNames, omHasKey}
import support.util.{filterList, dedupBy}
import tools.lint_core.{
  Category(..),
  FileFacts(..),
  Finding(..),
  Fixability(..),
  Ratchet(..),
  Rule,
  RuleMeta(..),
  Scope(..),
  StdlibIndex,
  mkRule,
  noFix,
  factDeclLocs,
}
import tools.lint_shared.{ruleNameSelfShadowExtern, unwrapLoc}

export
rule : Rule
rule =
  mkRule
    RuleMeta {
      name = ruleNameSelfShadowExtern,
      summary =
        "top-level binding unconditionally forwards to itself (`f s = f s`, `x = x`) — an infinite self-recursion, not a forward to a same-named extern (#266)",
      doc =
        "A definition that only calls itself with the same arguments, so it never returns. This happens when a wrapper is given the name of the function it wraps: inside the module, the name means the new definition. Give the wrapper a name of its own.\n\nBefore:\n  stringLength : String -> Int\n  stringLength s = stringLength s\n\n  main = println (stringLength \"abc\")\nAfter:\n  size : String -> Int\n  size s = stringLength s\n\n  main = println (size \"abc\")",
      category = Correctness,
      scope = Universal,
      ratchet = Gated,
      defaultSeverity = SevWarning,
      fixability = NotFixable,
      needs = [],
    }
    ruleSelfShadowExtern
    None

-- A top-level binding that forwards to itself with no branch that could supply a base
-- case.  The usual shape is an extern re-export under the same name,
-- `stringLength s = stringLength s`, which means the extern and calls itself; its
-- value form is `x = x`.  Both typecheck and overflow the stack when run.
--
-- The predicate is extern-AGNOSTIC — decided from the raw AST alone:
--   * NULLARY binding `x = <body>` fires iff `<body>` is EXACTLY the bare self
--     reference `EVar x` (after stripping ELoc/EAnnot).  That is the forcing loop
--     `x = x`.  `x = f x` / `x = x + 1` are NOT flagged (head isn't the bare self).
--   * N-ARY binding `f a… = <body>` fires iff `<body>` is an application SPINE
--     whose head (after stripping wrappers) is `EVar f` — `f s = f s`,
--     `stringLength s = stringLength s`, `f s = f (s + 1)`: every one loops forever
--     because nothing between the `=` and the self-call can terminate it.
-- A body headed by `if`/`match`/`EGuards`/`let`/lambda is NOT an unconditional
-- self-call (the self-call, if any, sits inside a branch that may also NOT be
-- taken), so legitimate recursion — `fac`, `map`, ANY base-case recursion — is
-- skipped: it never has a bare self-call at the head.  `f x = f` (returns a partial
-- application, no loop) is skipped too — its body is an `EVar`, not an `EApp`.
--
-- To stay sound under MULTI-CLAUSE definitions, a name fires only when EVERY clause
-- of that name is an unconditional self-call: a single non-self clause is a
-- candidate base case (`f [] = 0` beside `f xs = f (tail xs)`), so the whole name
-- is spared.  Purely syntactic, no false-fire risk beyond genuinely-looping code.
ruleSelfShadowExtern : StdlibIndex ->
  String ->
  FileFacts ->
  Positions ->
  List Decl ->
  List Finding
ruleSelfShadowExtern _ _ facts _ _ =
  selfShadowFindings (flatMap selfShadowClauseL (factDeclLocs facts))

selfShadowFindings : List (String, List Pat, Expr, Option Loc) -> List Finding
selfShadowFindings clauses =
  let spared = omFromNames (filterMap terminatingName clauses) omEmpty
  map
    selfShadowFinding
    (filterList
      ((name, _) => not (omHasKey name spared))
      (dedupBy fst (map clauseNameLoc clauses)))

-- one (name, params, body, loc) tuple per top-level DFunDef (through DAttrib)
selfShadowClauseL : (Decl, Option Loc) ->
  List (String, List Pat, Expr, Option Loc)
selfShadowClauseL (DFunDef _ name pats body _ _, loc) =
  [(name, pats, body, loc)]
selfShadowClauseL (DAttrib _ d, loc) = selfShadowClauseL (d, loc)
selfShadowClauseL _ = []

clauseNameLoc : (String, List Pat, Expr, Option Loc) -> (String, Option Loc)
clauseNameLoc (n, _, _, l) = (n, l)

-- The name of a clause that is no unconditional self-call: one is enough to spare it.
terminatingName : (String, List Pat, Expr, Option Loc) -> Option String
terminatingName (name, pats, body, _) =
  if unconditionalSelfCall name pats body then None else Some name

-- nullary: body is exactly the bare self reference; n-ary: body is an application
-- spine whose head is the bare self reference.
unconditionalSelfCall : String -> List Pat -> Expr -> Bool
unconditionalSelfCall name [] body = isBareSelf name (stripWrap body)
unconditionalSelfCall name _ body = isHeadSelfApp name (stripWrap body)

stripWrap : Expr -> Expr
stripWrap e = match unwrapLoc e
  EAnnot inner _ => stripWrap inner
  other => other

isBareSelf : String -> Expr -> Bool
isBareSelf name (EVar w) = name == w
isBareSelf _ _ = False

isHeadSelfApp : String -> Expr -> Bool
isHeadSelfApp name (EApp f _a) = isBareSelf name (appHead (stripWrap f))
isHeadSelfApp _ _ = False

appHead : Expr -> Expr
appHead e = match stripWrap e
  EApp f _ => appHead f
  x => x

selfShadowFinding : (String, Option Loc) -> Finding
selfShadowFinding (name, loc) = Finding {
  rule = ruleNameSelfShadowExtern,
  message =
    "top-level '\{name}' unconditionally calls itself with no base case — an infinite self-recursion, not a forward to a same-named extern/definition. Rename the binding (give it a distinct name) or add a terminating `match`/`if`/guard",
  severity = SevWarning,
  loc = loc,
  fix = noFix,
}
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true) (mem "Pat" true) (mem "Expr" true) (mem "Decl" true))))
(DUse false (UseGroup ("frontend" "parser") ((mem "Positions" true))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Severity" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false))))
(DUse false (UseGroup ("support" "util") ((mem "filterList" false) (mem "dedupBy" false))))
(DUse false (UseGroup ("tools" "lint_core") ((mem "Category" true) (mem "FileFacts" true) (mem "Finding" true) (mem "Fixability" true) (mem "Ratchet" true) (mem "Rule" false) (mem "RuleMeta" true) (mem "Scope" true) (mem "StdlibIndex" false) (mem "mkRule" false) (mem "noFix" false) (mem "factDeclLocs" false))))
(DUse false (UseGroup ("tools" "lint_shared") ((mem "ruleNameSelfShadowExtern" false) (mem "unwrapLoc" false))))
(DTypeSig true "rule" (TyCon "Rule"))
(DFunDef false "rule" () (EApp (EApp (EApp (EVar "mkRule") (ERecordCreate "RuleMeta" ((fa "name" (EVar "ruleNameSelfShadowExtern")) (fa "summary" (ELit (LString "top-level binding unconditionally forwards to itself (`f s = f s`, `x = x`) — an infinite self-recursion, not a forward to a same-named extern (#266)"))) (fa "doc" (ELit (LString "A definition that only calls itself with the same arguments, so it never returns. This happens when a wrapper is given the name of the function it wraps: inside the module, the name means the new definition. Give the wrapper a name of its own.\n\nBefore:\n  stringLength : String -> Int\n  stringLength s = stringLength s\n\n  main = println (stringLength \"abc\")\nAfter:\n  size : String -> Int\n  size s = stringLength s\n\n  main = println (size \"abc\")"))) (fa "category" (EVar "Correctness")) (fa "scope" (EVar "Universal")) (fa "ratchet" (EVar "Gated")) (fa "defaultSeverity" (EVar "SevWarning")) (fa "fixability" (EVar "NotFixable")) (fa "needs" (EListLit))))) (EVar "ruleSelfShadowExtern")) (EVar "None")))
(DTypeSig false "ruleSelfShadowExtern" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "String") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Positions") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Finding"))))))))
(DFunDef false "ruleSelfShadowExtern" (PWild PWild (PVar "facts") PWild PWild) (EApp (EVar "selfShadowFindings") (EApp (EApp (EVar "flatMap") (EVar "selfShadowClauseL")) (EApp (EVar "factDeclLocs") (EVar "facts")))))
(DTypeSig false "selfShadowFindings" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyApp (TyCon "List") (TyCon "Finding"))))
(DFunDef false "selfShadowFindings" ((PVar "clauses")) (EBlock (DoLet false false (PVar "spared") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "filterMap") (EVar "terminatingName")) (EVar "clauses"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "map") (EVar "selfShadowFinding")) (EApp (EApp (EVar "filterList") (ELam ((PTuple (PVar "name") PWild)) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "spared"))))) (EApp (EApp (EVar "dedupBy") (EVar "fst")) (EApp (EApp (EVar "map") (EVar "clauseNameLoc")) (EVar "clauses"))))))))
(DTypeSig false "selfShadowClauseL" (TyFun (TyTuple (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "selfShadowClauseL" ((PTuple (PCon "DFunDef" PWild (PVar "name") (PVar "pats") (PVar "body") PWild PWild) (PVar "loc"))) (EListLit (ETuple (EVar "name") (EVar "pats") (EVar "body") (EVar "loc"))))
(DFunDef false "selfShadowClauseL" ((PTuple (PCon "DAttrib" PWild (PVar "d")) (PVar "loc"))) (EApp (EVar "selfShadowClauseL") (ETuple (EVar "d") (EVar "loc"))))
(DFunDef false "selfShadowClauseL" (PWild) (EListLit))
(DTypeSig false "clauseNameLoc" (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "clauseNameLoc" ((PTuple (PVar "n") PWild PWild (PVar "l"))) (ETuple (EVar "n") (EVar "l")))
(DTypeSig false "terminatingName" (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "terminatingName" ((PTuple (PVar "name") (PVar "pats") (PVar "body") PWild)) (EIf (EApp (EApp (EApp (EVar "unconditionalSelfCall") (EVar "name")) (EVar "pats")) (EVar "body")) (EVar "None") (EApp (EVar "Some") (EVar "name"))))
(DTypeSig false "unconditionalSelfCall" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyCon "Bool")))))
(DFunDef false "unconditionalSelfCall" ((PVar "name") (PList) (PVar "body")) (EApp (EApp (EVar "isBareSelf") (EVar "name")) (EApp (EVar "stripWrap") (EVar "body"))))
(DFunDef false "unconditionalSelfCall" ((PVar "name") PWild (PVar "body")) (EApp (EApp (EVar "isHeadSelfApp") (EVar "name")) (EApp (EVar "stripWrap") (EVar "body"))))
(DTypeSig false "stripWrap" (TyFun (TyCon "Expr") (TyCon "Expr")))
(DFunDef false "stripWrap" ((PVar "e")) (EMatch (EApp (EVar "unwrapLoc") (EVar "e")) (arm (PCon "EAnnot" (PVar "inner") PWild) () (EApp (EVar "stripWrap") (EVar "inner"))) (arm (PVar "other") () (EVar "other"))))
(DTypeSig false "isBareSelf" (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "Bool"))))
(DFunDef false "isBareSelf" ((PVar "name") (PCon "EVar" (PVar "w"))) (EBinOp "==" (EVar "name") (EVar "w")))
(DFunDef false "isBareSelf" (PWild PWild) (EVar "False"))
(DTypeSig false "isHeadSelfApp" (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "Bool"))))
(DFunDef false "isHeadSelfApp" ((PVar "name") (PCon "EApp" (PVar "f") (PVar "_a"))) (EApp (EApp (EVar "isBareSelf") (EVar "name")) (EApp (EVar "appHead") (EApp (EVar "stripWrap") (EVar "f")))))
(DFunDef false "isHeadSelfApp" (PWild PWild) (EVar "False"))
(DTypeSig false "appHead" (TyFun (TyCon "Expr") (TyCon "Expr")))
(DFunDef false "appHead" ((PVar "e")) (EMatch (EApp (EVar "stripWrap") (EVar "e")) (arm (PCon "EApp" (PVar "f") PWild) () (EApp (EVar "appHead") (EVar "f"))) (arm (PVar "x") () (EVar "x"))))
(DTypeSig false "selfShadowFinding" (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyCon "Finding")))
(DFunDef false "selfShadowFinding" ((PTuple (PVar "name") (PVar "loc"))) (ERecordCreate "Finding" ((fa "rule" (EVar "ruleNameSelfShadowExtern")) (fa "message" (EBinOp "++" (EBinOp "++" (ELit (LString "top-level '")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "' unconditionally calls itself with no base case — an infinite self-recursion, not a forward to a same-named extern/definition. Rename the binding (give it a distinct name) or add a terminating `match`/`if`/guard")))) (fa "severity" (EVar "SevWarning")) (fa "loc" (EVar "loc")) (fa "fix" (EVar "noFix")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true) (mem "Pat" true) (mem "Expr" true) (mem "Decl" true))))
(DUse false (UseGroup ("frontend" "parser") ((mem "Positions" true))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Severity" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false))))
(DUse false (UseGroup ("support" "util") ((mem "filterList" false) (mem "dedupBy" false))))
(DUse false (UseGroup ("tools" "lint_core") ((mem "Category" true) (mem "FileFacts" true) (mem "Finding" true) (mem "Fixability" true) (mem "Ratchet" true) (mem "Rule" false) (mem "RuleMeta" true) (mem "Scope" true) (mem "StdlibIndex" false) (mem "mkRule" false) (mem "noFix" false) (mem "factDeclLocs" false))))
(DUse false (UseGroup ("tools" "lint_shared") ((mem "ruleNameSelfShadowExtern" false) (mem "unwrapLoc" false))))
(DTypeSig true "rule" (TyCon "Rule"))
(DFunDef false "rule" () (EApp (EApp (EApp (EVar "mkRule") (ERecordCreate "RuleMeta" ((fa "name" (EVar "ruleNameSelfShadowExtern")) (fa "summary" (ELit (LString "top-level binding unconditionally forwards to itself (`f s = f s`, `x = x`) — an infinite self-recursion, not a forward to a same-named extern (#266)"))) (fa "doc" (ELit (LString "A definition that only calls itself with the same arguments, so it never returns. This happens when a wrapper is given the name of the function it wraps: inside the module, the name means the new definition. Give the wrapper a name of its own.\n\nBefore:\n  stringLength : String -> Int\n  stringLength s = stringLength s\n\n  main = println (stringLength \"abc\")\nAfter:\n  size : String -> Int\n  size s = stringLength s\n\n  main = println (size \"abc\")"))) (fa "category" (EVar "Correctness")) (fa "scope" (EVar "Universal")) (fa "ratchet" (EVar "Gated")) (fa "defaultSeverity" (EVar "SevWarning")) (fa "fixability" (EVar "NotFixable")) (fa "needs" (EListLit))))) (EVar "ruleSelfShadowExtern")) (EVar "None")))
(DTypeSig false "ruleSelfShadowExtern" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "String") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Positions") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Finding"))))))))
(DFunDef false "ruleSelfShadowExtern" (PWild PWild (PVar "facts") PWild PWild) (EApp (EVar "selfShadowFindings") (EApp (EApp (EDictApp "flatMap") (EVar "selfShadowClauseL")) (EApp (EVar "factDeclLocs") (EVar "facts")))))
(DTypeSig false "selfShadowFindings" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc")))) (TyApp (TyCon "List") (TyCon "Finding"))))
(DFunDef false "selfShadowFindings" ((PVar "clauses")) (EBlock (DoLet false false (PVar "spared") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "filterMap") (EVar "terminatingName")) (EVar "clauses"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EMethodRef "map") (EVar "selfShadowFinding")) (EApp (EApp (EVar "filterList") (ELam ((PTuple (PVar "name") PWild)) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "spared"))))) (EApp (EApp (EVar "dedupBy") (EVar "fst")) (EApp (EApp (EMethodRef "map") (EVar "clauseNameLoc")) (EVar "clauses"))))))))
(DTypeSig false "selfShadowClauseL" (TyFun (TyTuple (TyCon "Decl") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc"))))))
(DFunDef false "selfShadowClauseL" ((PTuple (PCon "DFunDef" PWild (PVar "name") (PVar "pats") (PVar "body") PWild PWild) (PVar "loc"))) (EListLit (ETuple (EVar "name") (EVar "pats") (EVar "body") (EVar "loc"))))
(DFunDef false "selfShadowClauseL" ((PTuple (PCon "DAttrib" PWild (PVar "d")) (PVar "loc"))) (EApp (EVar "selfShadowClauseL") (ETuple (EVar "d") (EVar "loc"))))
(DFunDef false "selfShadowClauseL" (PWild) (EListLit))
(DTypeSig false "clauseNameLoc" (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "clauseNameLoc" ((PTuple (PVar "n") PWild PWild (PVar "l"))) (ETuple (EVar "n") (EVar "l")))
(DTypeSig false "terminatingName" (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "terminatingName" ((PTuple (PVar "name") (PVar "pats") (PVar "body") PWild)) (EIf (EApp (EApp (EApp (EVar "unconditionalSelfCall") (EVar "name")) (EVar "pats")) (EVar "body")) (EVar "None") (EApp (EVar "Some") (EVar "name"))))
(DTypeSig false "unconditionalSelfCall" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyCon "Bool")))))
(DFunDef false "unconditionalSelfCall" ((PVar "name") (PList) (PVar "body")) (EApp (EApp (EVar "isBareSelf") (EVar "name")) (EApp (EVar "stripWrap") (EVar "body"))))
(DFunDef false "unconditionalSelfCall" ((PVar "name") PWild (PVar "body")) (EApp (EApp (EVar "isHeadSelfApp") (EVar "name")) (EApp (EVar "stripWrap") (EVar "body"))))
(DTypeSig false "stripWrap" (TyFun (TyCon "Expr") (TyCon "Expr")))
(DFunDef false "stripWrap" ((PVar "e")) (EMatch (EApp (EVar "unwrapLoc") (EVar "e")) (arm (PCon "EAnnot" (PVar "inner") PWild) () (EApp (EVar "stripWrap") (EVar "inner"))) (arm (PVar "other") () (EVar "other"))))
(DTypeSig false "isBareSelf" (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "Bool"))))
(DFunDef false "isBareSelf" ((PVar "name") (PCon "EVar" (PVar "w"))) (EBinOp "==" (EVar "name") (EVar "w")))
(DFunDef false "isBareSelf" (PWild PWild) (EVar "False"))
(DTypeSig false "isHeadSelfApp" (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "Bool"))))
(DFunDef false "isHeadSelfApp" ((PVar "name") (PCon "EApp" (PVar "f") (PVar "_a"))) (EApp (EApp (EVar "isBareSelf") (EVar "name")) (EApp (EVar "appHead") (EApp (EVar "stripWrap") (EVar "f")))))
(DFunDef false "isHeadSelfApp" (PWild PWild) (EVar "False"))
(DTypeSig false "appHead" (TyFun (TyCon "Expr") (TyCon "Expr")))
(DFunDef false "appHead" ((PVar "e")) (EMatch (EApp (EVar "stripWrap") (EVar "e")) (arm (PCon "EApp" (PVar "f") PWild) () (EApp (EVar "appHead") (EVar "f"))) (arm (PVar "x") () (EVar "x"))))
(DTypeSig false "selfShadowFinding" (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc"))) (TyCon "Finding")))
(DFunDef false "selfShadowFinding" ((PTuple (PVar "name") (PVar "loc"))) (ERecordCreate "Finding" ((fa "rule" (EVar "ruleNameSelfShadowExtern")) (fa "message" (EBinOp "++" (EBinOp "++" (ELit (LString "top-level '")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "' unconditionally calls itself with no base case — an infinite self-recursion, not a forward to a same-named extern/definition. Rename the binding (give it a distinct name) or add a terminating `match`/`if`/guard")))) (fa "severity" (EVar "SevWarning")) (fa "loc" (EVar "loc")) (fa "fix" (EVar "noFix")))))
