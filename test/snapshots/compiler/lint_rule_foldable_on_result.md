# META
source_lines=194
stages=DESUGAR,MARK
# SOURCE
-- lint rule rule-foldable-on-result: a function of a `Foldable` container called on a Result, which it reads as a container of one element or none. Match on the Result, or propagate its error, and call the function on the value inside.

import driver.diagnostics.{Severity(..)}
import frontend.ast.{Constraint(..), Decl, Expr(..), Loc, Ty(..)}
import frontend.ast_walk.{ExprKind(..)}
import frontend.parser.{Positions(..)}
import list.{indexed}
import tools.lint_calls.{
  DiscardClass(..),
  Verdict(..),
  discardClass,
  headRows,
  headVerdict,
  lastSegment,
}
import tools.lint_core.{
  Category(..),
  Ctx,
  FileFacts,
  Finding(..),
  Fixability(..),
  Need(..),
  Ratchet(..),
  Rule,
  RuleMeta(..),
  Scope(..),
  StdlibIndex,
  Visitor(..),
  factScopes,
  mkVisitorRule,
  noFix,
  projectIndexOf,
}
import tools.lint_index.{IndexRow(..), ProjectIndex, RowKind(..), rowSig}
import tools.lint_scope.{FileScopes}
import tools.lint_shared.{
  factFilePath, nodeLoc, ruleNameFoldableOnResult, unwrapLoc
}

export
rule : Rule
rule =
  mkVisitorRule
    RuleMeta {
      name = ruleNameFoldableOnResult,
      summary =
        "a function of a `Foldable` container (`length`, `any`, `fold`, `sum`, ...) called on a Result, which holds one element or none. Match on the Result or propagate its error first",
      doc =
        "A `Result` passed to a function that works on collections, such as `length`, `sum` or `isEmpty`. A `Result` counts as a collection of one element when it is `Ok` and of none when it is `Err`. So `length` of a `Result` that holds a list answers 1, whatever the length of the list, and an error looks like an empty list. Take the value out first.\n\nThe argument is reported when it is an `Ok`, an `Err` or a call to a function whose signature says it returns a `Result`. A variable is not, and neither is an `Option`, which is often used as a collection on purpose.\n\nBefore:\n  parseRows : String -> Result String (List String)\n  parseRows text = if text == \"\" then Err \"no rows\" else Ok [text]\n\n  main = println (length (parseRows \"a\"))\nAfter:\n  parseRows : String -> Result String (List String)\n  parseRows text = if text == \"\" then Err \"no rows\" else Ok [text]\n\n  main = match parseRows \"a\"\n    Ok rows => println (length rows)\n    Err message => println message",
      category = Suspicious,
      scope = Universal,
      ratchet = Gated,
      defaultSeverity = SevWarning,
      fixability = NotFixable,
      needs = [NeedsScopes, NeedsProjectIndex],
    }
    ruleFoldableOnResult
    None

ruleFoldableOnResult : StdlibIndex ->
  String ->
  FileFacts ->
  Positions ->
  List Decl ->
  List Visitor
ruleFoldableOnResult idx path facts _ _ =
  let ix = projectIndexOf idx
  let scopes = factScopes facts
  let file = factFilePath facts path
  [OnExpr [KApp, KBinOp] (foldableCall ix scopes file)]

-- The findings of the call [e], one at most.  A partial application is not a
-- call: the application that saturates it is visited on its own.
foldableCall : ProjectIndex ->
  FileScopes ->
  String ->
  Ctx ->
  Expr ->
  List Finding
foldableCall ix scopes file ctx e =
  let (hd, args) = callSpine e []
  if not (any mayBeResult args) then
    []
  else match headRows ix scopes file hd
    Ok [row] if mayFold row => match rowSig row
      Some ty if length (paramTypes ty) == length args
        && any
          (foldsResult ix scopes file (foldableSlots row ty))
          (indexed args) => [finding (calledAs hd) (nodeLoc ctx e)]
      _ => []
    _ => []

-- Whether [row] is of a kind that can take a container it folds: asked before
-- its signature, which is decoded on every read.
mayFold : IndexRow -> Bool
mayFold row = match row.ixrKind
  RkMethod => row.ixrModule == "core" && row.ixrParent == "Foldable"
  RkValue => True
  _ => False

foldsResult : ProjectIndex ->
  FileScopes ->
  String ->
  List Int ->
  (Int, Expr) ->
  Bool
foldsResult ix scopes file slots (i, arg) =
  elem i slots && isResult ix scopes file arg

-- The head of a call and its arguments, `x |> f a` read as `f a x` and an
-- annotated call as the call.
callSpine : Expr -> List Expr -> (Expr, List Expr)
callSpine e args = match unwrapLoc e
  EApp f x => callSpine f (x :: args)
  EBinOp "|>" x f _ => callSpine f (x :: args)
  EAnnot inner _ if isEmpty args => callSpine inner args
  _ => (e, args)

-- Whether [arg] has the shape of a call, the one shape `isResult` answers for:
-- asked first, because it reads no index.
mayBeResult : Expr -> Bool
mayBeResult arg = match unwrapLoc arg
  EApp _ _ => True
  EBinOp "|>" _ _ _ => True
  EAnnot inner _ => mayBeResult inner
  _ => False

-- Whether [arg] is an `Ok` or `Err` of the prelude, or a saturated call whose
-- declared result is a `Result`.
isResult : ProjectIndex -> FileScopes -> String -> Expr -> Bool
isResult ix scopes file arg =
  let (hd, args) = callSpine arg []
  match headRows ix scopes file hd
    Ok [IndexRow { ixrKind = RkCtor, ixrModule = "core", ixrParent = "Result", ... }] =>
      True
    _ => match headVerdict ix scopes file hd (length args)
      Discard ty => discardClass ty == ClassResult
      Abstain _ => False

-- The positions of the arguments a function of the type [ty] takes as a
-- container it folds.  A method of `Foldable` applies one variable to an
-- argument, the interface's own; a function names the variable in its
-- constraint.
foldableSlots : IndexRow -> Ty -> List Int
foldableSlots row ty = match row.ixrKind
  RkMethod => slotsOf (const True) ty
  _ => match foldedVars ty
    [] => []
    vars => slotsOf (v => elem v vars) ty

slotsOf : (String -> Bool) -> Ty -> List Int
slotsOf wanted ty =
  filterMap
    ((i, param) => match appliedVar param
      Some v if wanted v => Some i
      _ => None)
    (indexed (paramTypes ty))

-- The type variable a parameter type applies, as `t` in `t a`.
appliedVar : Ty -> Option String
appliedVar (TyApp (TyVar v) _) = Some v
appliedVar _ = None

foldedVars : Ty -> List String
foldedVars (TyConstrained cs _) = filterMap foldedVar cs
foldedVars _ = []

foldedVar : Constraint -> Option String
foldedVar c = match c.constraintArgs
  [TyVar v] if lastSegment c.constraintHead == "Foldable" => Some v
  _ => None

-- The parameter types of a signature, outermost first.
paramTypes : Ty -> List Ty
paramTypes (TyConstrained _ t) = paramTypes t
paramTypes (TyNamed _ t _) = paramTypes t
paramTypes (TyEffect _ _ t) = paramTypes t
paramTypes (TyFun a b) = a :: paramTypes b
paramTypes _ = []

calledAs : Expr -> String
calledAs hd = match unwrapLoc hd
  EVar name => name
  _ => "this call"

finding : String -> Option Loc -> Finding
finding name loc = Finding {
  rule = ruleNameFoldableOnResult,
  message =
    "`\{name}` reads a Result as a container of one element (`Ok`) or none (`Err`), never the value inside. Match on the Result, or propagate its error, and call `\{name}` on the value",
  severity = SevWarning,
  loc = loc,
  fix = noFix,
}
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Severity" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Constraint" true) (mem "Decl" false) (mem "Expr" true) (mem "Loc" false) (mem "Ty" true))))
(DUse false (UseGroup ("frontend" "ast_walk") ((mem "ExprKind" true))))
(DUse false (UseGroup ("frontend" "parser") ((mem "Positions" true))))
(DUse false (UseGroup ("list") ((mem "indexed" false))))
(DUse false (UseGroup ("tools" "lint_calls") ((mem "DiscardClass" true) (mem "Verdict" true) (mem "discardClass" false) (mem "headRows" false) (mem "headVerdict" false) (mem "lastSegment" false))))
(DUse false (UseGroup ("tools" "lint_core") ((mem "Category" true) (mem "Ctx" false) (mem "FileFacts" false) (mem "Finding" true) (mem "Fixability" true) (mem "Need" true) (mem "Ratchet" true) (mem "Rule" false) (mem "RuleMeta" true) (mem "Scope" true) (mem "StdlibIndex" false) (mem "Visitor" true) (mem "factScopes" false) (mem "mkVisitorRule" false) (mem "noFix" false) (mem "projectIndexOf" false))))
(DUse false (UseGroup ("tools" "lint_index") ((mem "IndexRow" true) (mem "ProjectIndex" false) (mem "RowKind" true) (mem "rowSig" false))))
(DUse false (UseGroup ("tools" "lint_scope") ((mem "FileScopes" false))))
(DUse false (UseGroup ("tools" "lint_shared") ((mem "factFilePath" false) (mem "nodeLoc" false) (mem "ruleNameFoldableOnResult" false) (mem "unwrapLoc" false))))
(DTypeSig true "rule" (TyCon "Rule"))
(DFunDef false "rule" () (EApp (EApp (EApp (EVar "mkVisitorRule") (ERecordCreate "RuleMeta" ((fa "name" (EVar "ruleNameFoldableOnResult")) (fa "summary" (ELit (LString "a function of a `Foldable` container (`length`, `any`, `fold`, `sum`, ...) called on a Result, which holds one element or none. Match on the Result or propagate its error first"))) (fa "doc" (ELit (LString "A `Result` passed to a function that works on collections, such as `length`, `sum` or `isEmpty`. A `Result` counts as a collection of one element when it is `Ok` and of none when it is `Err`. So `length` of a `Result` that holds a list answers 1, whatever the length of the list, and an error looks like an empty list. Take the value out first.\n\nThe argument is reported when it is an `Ok`, an `Err` or a call to a function whose signature says it returns a `Result`. A variable is not, and neither is an `Option`, which is often used as a collection on purpose.\n\nBefore:\n  parseRows : String -> Result String (List String)\n  parseRows text = if text == \"\" then Err \"no rows\" else Ok [text]\n\n  main = println (length (parseRows \"a\"))\nAfter:\n  parseRows : String -> Result String (List String)\n  parseRows text = if text == \"\" then Err \"no rows\" else Ok [text]\n\n  main = match parseRows \"a\"\n    Ok rows => println (length rows)\n    Err message => println message"))) (fa "category" (EVar "Suspicious")) (fa "scope" (EVar "Universal")) (fa "ratchet" (EVar "Gated")) (fa "defaultSeverity" (EVar "SevWarning")) (fa "fixability" (EVar "NotFixable")) (fa "needs" (EListLit (EVar "NeedsScopes") (EVar "NeedsProjectIndex")))))) (EVar "ruleFoldableOnResult")) (EVar "None")))
(DTypeSig false "ruleFoldableOnResult" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "String") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Positions") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Visitor"))))))))
(DFunDef false "ruleFoldableOnResult" ((PVar "idx") (PVar "path") (PVar "facts") PWild PWild) (EBlock (DoLet false false (PVar "ix") (EApp (EVar "projectIndexOf") (EVar "idx"))) (DoLet false false (PVar "scopes") (EApp (EVar "factScopes") (EVar "facts"))) (DoLet false false (PVar "file") (EApp (EApp (EVar "factFilePath") (EVar "facts")) (EVar "path"))) (DoExpr (EListLit (EApp (EApp (EVar "OnExpr") (EListLit (EVar "KApp") (EVar "KBinOp"))) (EApp (EApp (EApp (EVar "foldableCall") (EVar "ix")) (EVar "scopes")) (EVar "file")))))))
(DTypeSig false "foldableCall" (TyFun (TyCon "ProjectIndex") (TyFun (TyCon "FileScopes") (TyFun (TyCon "String") (TyFun (TyCon "Ctx") (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Finding"))))))))
(DFunDef false "foldableCall" ((PVar "ix") (PVar "scopes") (PVar "file") (PVar "ctx") (PVar "e")) (EBlock (DoLet false false (PTuple (PVar "hd") (PVar "args")) (EApp (EApp (EVar "callSpine") (EVar "e")) (EListLit))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EVar "any") (EVar "mayBeResult")) (EVar "args"))) (EListLit) (EMatch (EApp (EApp (EApp (EApp (EVar "headRows") (EVar "ix")) (EVar "scopes")) (EVar "file")) (EVar "hd")) (arm (PCon "Ok" (PList (PVar "row"))) ((GBool (EApp (EVar "mayFold") (EVar "row")))) (EMatch (EApp (EVar "rowSig") (EVar "row")) (arm (PCon "Some" (PVar "ty")) ((GBool (EBinOp "&&" (EBinOp "==" (EApp (EVar "length") (EApp (EVar "paramTypes") (EVar "ty"))) (EApp (EVar "length") (EVar "args"))) (EApp (EApp (EVar "any") (EApp (EApp (EApp (EApp (EVar "foldsResult") (EVar "ix")) (EVar "scopes")) (EVar "file")) (EApp (EApp (EVar "foldableSlots") (EVar "row")) (EVar "ty")))) (EApp (EVar "indexed") (EVar "args")))))) (EListLit (EApp (EApp (EVar "finding") (EApp (EVar "calledAs") (EVar "hd"))) (EApp (EApp (EVar "nodeLoc") (EVar "ctx")) (EVar "e"))))) (arm PWild () (EListLit)))) (arm PWild () (EListLit)))))))
(DTypeSig false "mayFold" (TyFun (TyCon "IndexRow") (TyCon "Bool")))
(DFunDef false "mayFold" ((PVar "row")) (EMatch (EFieldAccess (EVar "row") "ixrKind") (arm (PCon "RkMethod") () (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "row") "ixrModule") (ELit (LString "core"))) (EBinOp "==" (EFieldAccess (EVar "row") "ixrParent") (ELit (LString "Foldable"))))) (arm (PCon "RkValue") () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "foldsResult" (TyFun (TyCon "ProjectIndex") (TyFun (TyCon "FileScopes") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyTuple (TyCon "Int") (TyCon "Expr")) (TyCon "Bool")))))))
(DFunDef false "foldsResult" ((PVar "ix") (PVar "scopes") (PVar "file") (PVar "slots") (PTuple (PVar "i") (PVar "arg"))) (EBinOp "&&" (EApp (EApp (EVar "elem") (EVar "i")) (EVar "slots")) (EApp (EApp (EApp (EApp (EVar "isResult") (EVar "ix")) (EVar "scopes")) (EVar "file")) (EVar "arg"))))
(DTypeSig false "callSpine" (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyTuple (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Expr"))))))
(DFunDef false "callSpine" ((PVar "e") (PVar "args")) (EMatch (EApp (EVar "unwrapLoc") (EVar "e")) (arm (PCon "EApp" (PVar "f") (PVar "x")) () (EApp (EApp (EVar "callSpine") (EVar "f")) (EBinOp "::" (EVar "x") (EVar "args")))) (arm (PCon "EBinOp" (PLit (LString "|>")) (PVar "x") (PVar "f") PWild) () (EApp (EApp (EVar "callSpine") (EVar "f")) (EBinOp "::" (EVar "x") (EVar "args")))) (arm (PCon "EAnnot" (PVar "inner") PWild) ((GBool (EApp (EVar "isEmpty") (EVar "args")))) (EApp (EApp (EVar "callSpine") (EVar "inner")) (EVar "args"))) (arm PWild () (ETuple (EVar "e") (EVar "args")))))
(DTypeSig false "mayBeResult" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "mayBeResult" ((PVar "arg")) (EMatch (EApp (EVar "unwrapLoc") (EVar "arg")) (arm (PCon "EApp" PWild PWild) () (EVar "True")) (arm (PCon "EBinOp" (PLit (LString "|>")) PWild PWild PWild) () (EVar "True")) (arm (PCon "EAnnot" (PVar "inner") PWild) () (EApp (EVar "mayBeResult") (EVar "inner"))) (arm PWild () (EVar "False"))))
(DTypeSig false "isResult" (TyFun (TyCon "ProjectIndex") (TyFun (TyCon "FileScopes") (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "Bool"))))))
(DFunDef false "isResult" ((PVar "ix") (PVar "scopes") (PVar "file") (PVar "arg")) (EBlock (DoLet false false (PTuple (PVar "hd") (PVar "args")) (EApp (EApp (EVar "callSpine") (EVar "arg")) (EListLit))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "headRows") (EVar "ix")) (EVar "scopes")) (EVar "file")) (EVar "hd")) (arm (PCon "Ok" (PList (PRec "IndexRow" ((rf "ixrKind" (PCon "RkCtor")) (rf "ixrModule" (PLit (LString "core"))) (rf "ixrParent" (PLit (LString "Result")))) true))) () (EVar "True")) (arm PWild () (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "headVerdict") (EVar "ix")) (EVar "scopes")) (EVar "file")) (EVar "hd")) (EApp (EVar "length") (EVar "args"))) (arm (PCon "Discard" (PVar "ty")) () (EBinOp "==" (EApp (EVar "discardClass") (EVar "ty")) (EVar "ClassResult"))) (arm (PCon "Abstain" PWild) () (EVar "False"))))))))
(DTypeSig false "foldableSlots" (TyFun (TyCon "IndexRow") (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "foldableSlots" ((PVar "row") (PVar "ty")) (EMatch (EFieldAccess (EVar "row") "ixrKind") (arm (PCon "RkMethod") () (EApp (EApp (EVar "slotsOf") (EApp (EVar "const") (EVar "True"))) (EVar "ty"))) (arm PWild () (EMatch (EApp (EVar "foldedVars") (EVar "ty")) (arm (PList) () (EListLit)) (arm (PVar "vars") () (EApp (EApp (EVar "slotsOf") (ELam ((PVar "v")) (EApp (EApp (EVar "elem") (EVar "v")) (EVar "vars")))) (EVar "ty")))))))
(DTypeSig false "slotsOf" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "slotsOf" ((PVar "wanted") (PVar "ty")) (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "i") (PVar "param"))) (EMatch (EApp (EVar "appliedVar") (EVar "param")) (arm (PCon "Some" (PVar "v")) ((GBool (EApp (EVar "wanted") (EVar "v")))) (EApp (EVar "Some") (EVar "i"))) (arm PWild () (EVar "None"))))) (EApp (EVar "indexed") (EApp (EVar "paramTypes") (EVar "ty")))))
(DTypeSig false "appliedVar" (TyFun (TyCon "Ty") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "appliedVar" ((PCon "TyApp" (PCon "TyVar" (PVar "v")) PWild)) (EApp (EVar "Some") (EVar "v")))
(DFunDef false "appliedVar" (PWild) (EVar "None"))
(DTypeSig false "foldedVars" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "foldedVars" ((PCon "TyConstrained" (PVar "cs") PWild)) (EApp (EApp (EVar "filterMap") (EVar "foldedVar")) (EVar "cs")))
(DFunDef false "foldedVars" (PWild) (EListLit))
(DTypeSig false "foldedVar" (TyFun (TyCon "Constraint") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "foldedVar" ((PVar "c")) (EMatch (EFieldAccess (EVar "c") "constraintArgs") (arm (PList (PCon "TyVar" (PVar "v"))) ((GBool (EBinOp "==" (EApp (EVar "lastSegment") (EFieldAccess (EVar "c") "constraintHead")) (ELit (LString "Foldable"))))) (EApp (EVar "Some") (EVar "v"))) (arm PWild () (EVar "None"))))
(DTypeSig false "paramTypes" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "Ty"))))
(DFunDef false "paramTypes" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "paramTypes") (EVar "t")))
(DFunDef false "paramTypes" ((PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EVar "paramTypes") (EVar "t")))
(DFunDef false "paramTypes" ((PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EVar "paramTypes") (EVar "t")))
(DFunDef false "paramTypes" ((PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "::" (EVar "a") (EApp (EVar "paramTypes") (EVar "b"))))
(DFunDef false "paramTypes" (PWild) (EListLit))
(DTypeSig false "calledAs" (TyFun (TyCon "Expr") (TyCon "String")))
(DFunDef false "calledAs" ((PVar "hd")) (EMatch (EApp (EVar "unwrapLoc") (EVar "hd")) (arm (PCon "EVar" (PVar "name")) () (EVar "name")) (arm PWild () (ELit (LString "this call")))))
(DTypeSig false "finding" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Finding"))))
(DFunDef false "finding" ((PVar "name") (PVar "loc")) (ERecordCreate "Finding" ((fa "rule" (EVar "ruleNameFoldableOnResult")) (fa "message" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` reads a Result as a container of one element (`Ok`) or none (`Err`), never the value inside. Match on the Result, or propagate its error, and call `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` on the value")))) (fa "severity" (EVar "SevWarning")) (fa "loc" (EVar "loc")) (fa "fix" (EVar "noFix")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Severity" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Constraint" true) (mem "Decl" false) (mem "Expr" true) (mem "Loc" false) (mem "Ty" true))))
(DUse false (UseGroup ("frontend" "ast_walk") ((mem "ExprKind" true))))
(DUse false (UseGroup ("frontend" "parser") ((mem "Positions" true))))
(DUse false (UseGroup ("list") ((mem "indexed" false))))
(DUse false (UseGroup ("tools" "lint_calls") ((mem "DiscardClass" true) (mem "Verdict" true) (mem "discardClass" false) (mem "headRows" false) (mem "headVerdict" false) (mem "lastSegment" false))))
(DUse false (UseGroup ("tools" "lint_core") ((mem "Category" true) (mem "Ctx" false) (mem "FileFacts" false) (mem "Finding" true) (mem "Fixability" true) (mem "Need" true) (mem "Ratchet" true) (mem "Rule" false) (mem "RuleMeta" true) (mem "Scope" true) (mem "StdlibIndex" false) (mem "Visitor" true) (mem "factScopes" false) (mem "mkVisitorRule" false) (mem "noFix" false) (mem "projectIndexOf" false))))
(DUse false (UseGroup ("tools" "lint_index") ((mem "IndexRow" true) (mem "ProjectIndex" false) (mem "RowKind" true) (mem "rowSig" false))))
(DUse false (UseGroup ("tools" "lint_scope") ((mem "FileScopes" false))))
(DUse false (UseGroup ("tools" "lint_shared") ((mem "factFilePath" false) (mem "nodeLoc" false) (mem "ruleNameFoldableOnResult" false) (mem "unwrapLoc" false))))
(DTypeSig true "rule" (TyCon "Rule"))
(DFunDef false "rule" () (EApp (EApp (EApp (EVar "mkVisitorRule") (ERecordCreate "RuleMeta" ((fa "name" (EVar "ruleNameFoldableOnResult")) (fa "summary" (ELit (LString "a function of a `Foldable` container (`length`, `any`, `fold`, `sum`, ...) called on a Result, which holds one element or none. Match on the Result or propagate its error first"))) (fa "doc" (ELit (LString "A `Result` passed to a function that works on collections, such as `length`, `sum` or `isEmpty`. A `Result` counts as a collection of one element when it is `Ok` and of none when it is `Err`. So `length` of a `Result` that holds a list answers 1, whatever the length of the list, and an error looks like an empty list. Take the value out first.\n\nThe argument is reported when it is an `Ok`, an `Err` or a call to a function whose signature says it returns a `Result`. A variable is not, and neither is an `Option`, which is often used as a collection on purpose.\n\nBefore:\n  parseRows : String -> Result String (List String)\n  parseRows text = if text == \"\" then Err \"no rows\" else Ok [text]\n\n  main = println (length (parseRows \"a\"))\nAfter:\n  parseRows : String -> Result String (List String)\n  parseRows text = if text == \"\" then Err \"no rows\" else Ok [text]\n\n  main = match parseRows \"a\"\n    Ok rows => println (length rows)\n    Err message => println message"))) (fa "category" (EVar "Suspicious")) (fa "scope" (EVar "Universal")) (fa "ratchet" (EVar "Gated")) (fa "defaultSeverity" (EVar "SevWarning")) (fa "fixability" (EVar "NotFixable")) (fa "needs" (EListLit (EVar "NeedsScopes") (EVar "NeedsProjectIndex")))))) (EVar "ruleFoldableOnResult")) (EVar "None")))
(DTypeSig false "ruleFoldableOnResult" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "String") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Positions") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Visitor"))))))))
(DFunDef false "ruleFoldableOnResult" ((PVar "idx") (PVar "path") (PVar "facts") PWild PWild) (EBlock (DoLet false false (PVar "ix") (EApp (EVar "projectIndexOf") (EVar "idx"))) (DoLet false false (PVar "scopes") (EApp (EVar "factScopes") (EVar "facts"))) (DoLet false false (PVar "file") (EApp (EApp (EVar "factFilePath") (EVar "facts")) (EVar "path"))) (DoExpr (EListLit (EApp (EApp (EVar "OnExpr") (EListLit (EVar "KApp") (EVar "KBinOp"))) (EApp (EApp (EApp (EVar "foldableCall") (EVar "ix")) (EVar "scopes")) (EVar "file")))))))
(DTypeSig false "foldableCall" (TyFun (TyCon "ProjectIndex") (TyFun (TyCon "FileScopes") (TyFun (TyCon "String") (TyFun (TyCon "Ctx") (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Finding"))))))))
(DFunDef false "foldableCall" ((PVar "ix") (PVar "scopes") (PVar "file") (PVar "ctx") (PVar "e")) (EBlock (DoLet false false (PTuple (PVar "hd") (PVar "args")) (EApp (EApp (EVar "callSpine") (EVar "e")) (EListLit))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EDictApp "any") (EVar "mayBeResult")) (EVar "args"))) (EListLit) (EMatch (EApp (EApp (EApp (EApp (EVar "headRows") (EVar "ix")) (EVar "scopes")) (EVar "file")) (EVar "hd")) (arm (PCon "Ok" (PList (PVar "row"))) ((GBool (EApp (EVar "mayFold") (EVar "row")))) (EMatch (EApp (EVar "rowSig") (EVar "row")) (arm (PCon "Some" (PVar "ty")) ((GBool (EBinOp "&&" (EBinOp "==" (EApp (EMethodRef "length") (EApp (EVar "paramTypes") (EVar "ty"))) (EApp (EMethodRef "length") (EVar "args"))) (EApp (EApp (EDictApp "any") (EApp (EApp (EApp (EApp (EVar "foldsResult") (EVar "ix")) (EVar "scopes")) (EVar "file")) (EApp (EApp (EVar "foldableSlots") (EVar "row")) (EVar "ty")))) (EApp (EVar "indexed") (EVar "args")))))) (EListLit (EApp (EApp (EVar "finding") (EApp (EVar "calledAs") (EVar "hd"))) (EApp (EApp (EVar "nodeLoc") (EVar "ctx")) (EVar "e"))))) (arm PWild () (EListLit)))) (arm PWild () (EListLit)))))))
(DTypeSig false "mayFold" (TyFun (TyCon "IndexRow") (TyCon "Bool")))
(DFunDef false "mayFold" ((PVar "row")) (EMatch (EFieldAccess (EVar "row") "ixrKind") (arm (PCon "RkMethod") () (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "row") "ixrModule") (ELit (LString "core"))) (EBinOp "==" (EFieldAccess (EVar "row") "ixrParent") (ELit (LString "Foldable"))))) (arm (PCon "RkValue") () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "foldsResult" (TyFun (TyCon "ProjectIndex") (TyFun (TyCon "FileScopes") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyTuple (TyCon "Int") (TyCon "Expr")) (TyCon "Bool")))))))
(DFunDef false "foldsResult" ((PVar "ix") (PVar "scopes") (PVar "file") (PVar "slots") (PTuple (PVar "i") (PVar "arg"))) (EBinOp "&&" (EApp (EApp (EDictApp "elem") (EVar "i")) (EVar "slots")) (EApp (EApp (EApp (EApp (EVar "isResult") (EVar "ix")) (EVar "scopes")) (EVar "file")) (EVar "arg"))))
(DTypeSig false "callSpine" (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyTuple (TyCon "Expr") (TyApp (TyCon "List") (TyCon "Expr"))))))
(DFunDef false "callSpine" ((PVar "e") (PVar "args")) (EMatch (EApp (EVar "unwrapLoc") (EVar "e")) (arm (PCon "EApp" (PVar "f") (PVar "x")) () (EApp (EApp (EVar "callSpine") (EVar "f")) (EBinOp "::" (EVar "x") (EVar "args")))) (arm (PCon "EBinOp" (PLit (LString "|>")) (PVar "x") (PVar "f") PWild) () (EApp (EApp (EVar "callSpine") (EVar "f")) (EBinOp "::" (EVar "x") (EVar "args")))) (arm (PCon "EAnnot" (PVar "inner") PWild) ((GBool (EApp (EMethodRef "isEmpty") (EVar "args")))) (EApp (EApp (EVar "callSpine") (EVar "inner")) (EVar "args"))) (arm PWild () (ETuple (EVar "e") (EVar "args")))))
(DTypeSig false "mayBeResult" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "mayBeResult" ((PVar "arg")) (EMatch (EApp (EVar "unwrapLoc") (EVar "arg")) (arm (PCon "EApp" PWild PWild) () (EVar "True")) (arm (PCon "EBinOp" (PLit (LString "|>")) PWild PWild PWild) () (EVar "True")) (arm (PCon "EAnnot" (PVar "inner") PWild) () (EApp (EVar "mayBeResult") (EVar "inner"))) (arm PWild () (EVar "False"))))
(DTypeSig false "isResult" (TyFun (TyCon "ProjectIndex") (TyFun (TyCon "FileScopes") (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "Bool"))))))
(DFunDef false "isResult" ((PVar "ix") (PVar "scopes") (PVar "file") (PVar "arg")) (EBlock (DoLet false false (PTuple (PVar "hd") (PVar "args")) (EApp (EApp (EVar "callSpine") (EVar "arg")) (EListLit))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "headRows") (EVar "ix")) (EVar "scopes")) (EVar "file")) (EVar "hd")) (arm (PCon "Ok" (PList (PRec "IndexRow" ((rf "ixrKind" (PCon "RkCtor")) (rf "ixrModule" (PLit (LString "core"))) (rf "ixrParent" (PLit (LString "Result")))) true))) () (EVar "True")) (arm PWild () (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "headVerdict") (EVar "ix")) (EVar "scopes")) (EVar "file")) (EVar "hd")) (EApp (EMethodRef "length") (EVar "args"))) (arm (PCon "Discard" (PVar "ty")) () (EBinOp "==" (EApp (EVar "discardClass") (EVar "ty")) (EVar "ClassResult"))) (arm (PCon "Abstain" PWild) () (EVar "False"))))))))
(DTypeSig false "foldableSlots" (TyFun (TyCon "IndexRow") (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "foldableSlots" ((PVar "row") (PVar "ty")) (EMatch (EFieldAccess (EVar "row") "ixrKind") (arm (PCon "RkMethod") () (EApp (EApp (EVar "slotsOf") (EApp (EVar "const") (EVar "True"))) (EVar "ty"))) (arm PWild () (EMatch (EApp (EVar "foldedVars") (EVar "ty")) (arm (PList) () (EListLit)) (arm (PVar "vars") () (EApp (EApp (EVar "slotsOf") (ELam ((PVar "v")) (EApp (EApp (EDictApp "elem") (EVar "v")) (EVar "vars")))) (EVar "ty")))))))
(DTypeSig false "slotsOf" (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "slotsOf" ((PVar "wanted") (PVar "ty")) (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "i") (PVar "param"))) (EMatch (EApp (EVar "appliedVar") (EVar "param")) (arm (PCon "Some" (PVar "v")) ((GBool (EApp (EVar "wanted") (EVar "v")))) (EApp (EVar "Some") (EVar "i"))) (arm PWild () (EVar "None"))))) (EApp (EVar "indexed") (EApp (EVar "paramTypes") (EVar "ty")))))
(DTypeSig false "appliedVar" (TyFun (TyCon "Ty") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "appliedVar" ((PCon "TyApp" (PCon "TyVar" (PVar "v")) PWild)) (EApp (EVar "Some") (EVar "v")))
(DFunDef false "appliedVar" (PWild) (EVar "None"))
(DTypeSig false "foldedVars" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "foldedVars" ((PCon "TyConstrained" (PVar "cs") PWild)) (EApp (EApp (EMethodRef "filterMap") (EVar "foldedVar")) (EVar "cs")))
(DFunDef false "foldedVars" (PWild) (EListLit))
(DTypeSig false "foldedVar" (TyFun (TyCon "Constraint") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "foldedVar" ((PVar "c")) (EMatch (EFieldAccess (EVar "c") "constraintArgs") (arm (PList (PCon "TyVar" (PVar "v"))) ((GBool (EBinOp "==" (EApp (EVar "lastSegment") (EFieldAccess (EVar "c") "constraintHead")) (ELit (LString "Foldable"))))) (EApp (EVar "Some") (EVar "v"))) (arm PWild () (EVar "None"))))
(DTypeSig false "paramTypes" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "Ty"))))
(DFunDef false "paramTypes" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "paramTypes") (EVar "t")))
(DFunDef false "paramTypes" ((PCon "TyNamed" PWild (PVar "t") PWild)) (EApp (EVar "paramTypes") (EVar "t")))
(DFunDef false "paramTypes" ((PCon "TyEffect" PWild PWild (PVar "t"))) (EApp (EVar "paramTypes") (EVar "t")))
(DFunDef false "paramTypes" ((PCon "TyFun" (PVar "a") (PVar "b"))) (EBinOp "::" (EVar "a") (EApp (EVar "paramTypes") (EVar "b"))))
(DFunDef false "paramTypes" (PWild) (EListLit))
(DTypeSig false "calledAs" (TyFun (TyCon "Expr") (TyCon "String")))
(DFunDef false "calledAs" ((PVar "hd")) (EMatch (EApp (EVar "unwrapLoc") (EVar "hd")) (arm (PCon "EVar" (PVar "name")) () (EVar "name")) (arm PWild () (ELit (LString "this call")))))
(DTypeSig false "finding" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Finding"))))
(DFunDef false "finding" ((PVar "name") (PVar "loc")) (ERecordCreate "Finding" ((fa "rule" (EVar "ruleNameFoldableOnResult")) (fa "message" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` reads a Result as a container of one element (`Ok`) or none (`Err`), never the value inside. Match on the Result, or propagate its error, and call `"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` on the value")))) (fa "severity" (EVar "SevWarning")) (fa "loc" (EVar "loc")) (fa "fix" (EVar "noFix")))))
