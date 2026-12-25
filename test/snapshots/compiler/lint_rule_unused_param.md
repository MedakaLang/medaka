# META
source_lines=236
stages=DESUGAR,MARK
# SOURCE
-- lint rule rule-unused-param: a function, method or `prop` parameter that no use in its clause resolves to. Rename it `_name` to say it is unused.

import driver.diagnostics.{Severity(..)}
import frontend.ast.{
  locLine,
  Decl(..),
  Expr(..),
  FunClause(..),
  LetBind(..),
  Loc(..),
  Pat(..),
  PropParam(..),
  RecPatField(..),
}
import frontend.ast_walk.{BodyOwner(..), DeclBody(..), childExprs, declBodies}
import frontend.parser.{
  DeclPos,
  Positions(..),
  declPosEndLine,
  declPosLine,
  positionsDecls,
}
import string.{contains as holdsText, length as strLength, sliceClamped}
import array.{get as arrayGet}
import tools.lint_core.{
  Applicability(..),
  Category(..),
  FileFacts(..),
  Finding(..),
  Fix(..),
  FixEdit(..),
  Fixability(..),
  Need(..),
  Ratchet(..),
  Rule,
  RuleMeta(..),
  Scope(..),
  StdlibIndex,
  factLines,
  factScopes,
  fixLater,
  mkRule,
}
import tools.lint_scope.{
  Binder(..),
  BinderKind(..),
  NameSite(..),
  SiteKind(..),
  FileScopes,
  binderOf,
  bindersNamedIn,
  ownerNameSites,
  patNameSites,
  unusedBinders,
  usesNamedIn,
}
import tools.lint_shared.{ruleNameUnusedParam, sourceLine}

export
rule : Rule
rule =
  mkRule
    RuleMeta {
      name = ruleNameUnusedParam,
      summary =
        "a function, method or `prop` parameter that nothing in its clause uses",
      doc =
        "A parameter that no use in its clause resolves to is dead weight, and a reader cannot tell it from one that matters. Renaming it `_name` says it is intentionally unused, and a name starting with `_` is not reported. Function, impl-method, interface-default, `prop`, `where` and top-level `let rec` clause parameters are checked; the parameters of a `let rec` written inside a block, and lambda, `let`, match-arm and `do`-bind binders, are not. The fix renames every place the binder is written (each alternative of an or-pattern names it). An unused as-binder `x@p` is not renamed: the fix drops `x@` and keeps the pattern. The rename is only suggested, not applied, when `_name` is already used in the declaration, and for a record pun, where renaming the binder would rename the field: the suggestion then reads `field = _name`.\n\nBefore:\n  area w h = w * 2\nAfter:\n  area w _h = w * 2",
      category = Style,
      scope = Universal,
      ratchet = Gated,
      defaultSeverity = SevWarning,
      fixability = Fixable,
      needs = [NeedsScopes],
    }
    ruleUnusedParam
    None

ruleUnusedParam : StdlibIndex ->
  String ->
  FileFacts ->
  Positions ->
  List Decl ->
  List Finding
ruleUnusedParam _ _ facts pos prog =
  let fs = factScopes facts
  let unused = filter (b => b.binderKind == BParam) (unusedBinders fs)
  if isEmpty unused then
    []
  else
    let sites = flatMap declNameSites prog
    flatMap (paramFinding facts pos sites) unused

-- The parameter sites of one declaration: those of each body's owner, then
-- those of every `where` or `let rec` clause nested in a body.
declNameSites : Decl -> List NameSite
declNameSites d = flatMap bodyNameSites (declBodies d)

bodyNameSites : DeclBody -> List NameSite
bodyNameSites (DeclBody owner body) = ownerNameSites owner ++ exprNameSites body

exprNameSites : Expr -> List NameSite
exprNameSites e = groupNameSites e ++ flatMap exprNameSites (childExprs e)

groupNameSites : Expr -> List NameSite
groupNameSites (ELetGroup binds _) = flatMap bindNameSites binds
groupNameSites _ = []

bindNameSites : LetBind -> List NameSite
bindNameSites (LetBind _ clauses _ _) = flatMap clauseNameSites clauses

clauseNameSites : FunClause -> List NameSite
clauseNameSites (FunClause ps _) = flatMap patNameSites ps

-- One finding per unused parameter, at its binder token.
paramFinding : FileFacts -> Positions -> List NameSite -> Binder -> List Finding
paramFinding facts pos sites b =
  let fs = factScopes facts
  let mine = filter (binderIs fs b) sites
  [
    Finding {
      rule = ruleNameUnusedParam,
      message =
        "parameter '\{b.binderName}' is never used. Rename it to '_\{b.binderName}' to mark it intentionally unused",
      severity = SevWarning,
      loc = Some b.binderSpan,
      fix = fixLater (_ => paramFix facts (declLines pos b) b mine),
    },
  ]

-- A site belongs to the binder when the scope model resolves its position to it.
binderIs : FileScopes -> Binder -> NameSite -> Bool
binderIs fs b (NameSite _ l _) = match binderOf fs l
  Some c => c.binderId == b.binderId
  None => False

-- The first and last line of the top-level declaration that holds the binder.
declLines : Positions -> Binder -> (Int, Int)
declLines pos b =
  let line = locLine b.binderSpan
  optionOr
    (1, maxLine)
    (find
      (r => fst r <= line && line <= snd r)
      (map declPosRange (positionsDecls pos)))

-- Past any line a source can have, so a binder no declaration holds is checked
-- against the whole file.
maxLine : Int
maxLine = 1073741824

declPosRange : DeclPos -> (Int, Int)
declPosRange d = (declPosLine d, declPosEndLine d)

-- The fix of every site of the binder.  An unused as-binder that is only ever
-- written as one drops its `x@`.  Otherwise the sites are renamed.  No fix when
-- the walk did not place the binder's own token, or a site is not exactly its
-- name's width: the edit would then land on the wrong text.  Nor one when the
-- declaration writes `${name}`, which `rule-shell-interpolation` takes for a
-- misspelled use of the parameter.  A suggestion instead of a fix when a pun is
-- among the sites, or `_name` is already used in the declaration.
paramFix : FileFacts -> (Int, Int) -> Binder -> List NameSite -> Option Fix
paramFix facts range b mine =
  let name = b.binderName
  let hasPun = any (s => siteKind s == SitePun) mine
  if not (any (s => siteLoc s == b.binderSpan) mine)
    || not (all (exactName name) mine)
    || shellMentions facts range name then
    None
  else if all (s => siteKind s == SiteAs) mine then
    dropAsFix (factLines facts) mine
  else if hasPun || collides (factScopes facts) range name then
    Some (renameFix Suggest name mine)
  else
    Some (renameFix Safe name mine)

-- Whether a line of the range holds `${name`.
shellMentions : FileFacts -> (Int, Int) -> String -> Bool
shellMentions facts (lo, hi) name =
  holdsText "${\{name}" facts.ffSrc
    && any
      (n => any (holdsText "${\{name}") (sourceLine facts n))
      [lo..=min hi (arrayLength (factLines facts))]

renameFix : Applicability -> String -> List NameSite -> Fix
renameFix applicability name mine = Fix {
  fixApplicability = applicability,
  fixEdits = map (s => FixEdit (siteLoc s) (renamedText name s)) mine,
  fixMessage = "rename the unused parameter",
}

renamedText : String -> NameSite -> String
renamedText name (NameSite _ _ kind) =
  if kind == SitePun then "\{name} = _\{name}" else "_\{name}"

-- Deleting `x@` from each site.  No fix unless an `@` stands right after every
-- name token, since the parser keeps only the name's span.
dropAsFix : Array String -> List NameSite -> Option Fix
dropAsFix lines mine =
  if all (atFollows lines) mine then
    Some Fix {
      fixApplicability = Safe,
      fixEdits = map dropAsEdit mine,
      fixMessage = "drop the unused as-binder and keep its pattern",
    }
  else
    None

dropAsEdit : NameSite -> FixEdit
dropAsEdit (NameSite _ (Loc f sl sc el ec) _) =
  FixEdit (Loc f sl sc el (ec + 1)) ""

atFollows : Array String -> NameSite -> Bool
atFollows lines (NameSite _ (Loc _ _ _ el ec) _) = match arrayGet (el - 1) lines
  Some text => sliceClamped ec (ec + 1) text == "@"
  None => False

-- `_name` already names a binder or a use on a line of the declaration, so the
-- rename could clash with it or capture it.
collides : FileScopes -> (Int, Int) -> String -> Bool
collides fs (lo, hi) name =
  let renamed = "_" ++ name
  not (isEmpty (bindersNamedIn fs lo hi renamed))
    || not (isEmpty (usesNamedIn fs lo hi renamed))

-- The site spans its name token: one line, as many columns as the name has
-- characters.
exactName : String -> NameSite -> Bool
exactName name (NameSite _ (Loc _ sl sc el ec) _) =
  sl == el && ec - sc == strLength name

siteLoc : NameSite -> Loc
siteLoc (NameSite _ l _) = l

siteKind : NameSite -> SiteKind
siteKind (NameSite _ _ kind) = kind
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Severity" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "locLine" false) (mem "Decl" true) (mem "Expr" true) (mem "FunClause" true) (mem "LetBind" true) (mem "Loc" true) (mem "Pat" true) (mem "PropParam" true) (mem "RecPatField" true))))
(DUse false (UseGroup ("frontend" "ast_walk") ((mem "BodyOwner" true) (mem "DeclBody" true) (mem "childExprs" false) (mem "declBodies" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "DeclPos" false) (mem "Positions" true) (mem "declPosEndLine" false) (mem "declPosLine" false) (mem "positionsDecls" false))))
(DUse false (UseGroup ("string") ((mem "contains" false "holdsText") (mem "length" false "strLength") (mem "sliceClamped" false))))
(DUse false (UseGroup ("array") ((mem "get" false "arrayGet"))))
(DUse false (UseGroup ("tools" "lint_core") ((mem "Applicability" true) (mem "Category" true) (mem "FileFacts" true) (mem "Finding" true) (mem "Fix" true) (mem "FixEdit" true) (mem "Fixability" true) (mem "Need" true) (mem "Ratchet" true) (mem "Rule" false) (mem "RuleMeta" true) (mem "Scope" true) (mem "StdlibIndex" false) (mem "factLines" false) (mem "factScopes" false) (mem "fixLater" false) (mem "mkRule" false))))
(DUse false (UseGroup ("tools" "lint_scope") ((mem "Binder" true) (mem "BinderKind" true) (mem "NameSite" true) (mem "SiteKind" true) (mem "FileScopes" false) (mem "binderOf" false) (mem "bindersNamedIn" false) (mem "ownerNameSites" false) (mem "patNameSites" false) (mem "unusedBinders" false) (mem "usesNamedIn" false))))
(DUse false (UseGroup ("tools" "lint_shared") ((mem "ruleNameUnusedParam" false) (mem "sourceLine" false))))
(DTypeSig true "rule" (TyCon "Rule"))
(DFunDef false "rule" () (EApp (EApp (EApp (EVar "mkRule") (ERecordCreate "RuleMeta" ((fa "name" (EVar "ruleNameUnusedParam")) (fa "summary" (ELit (LString "a function, method or `prop` parameter that nothing in its clause uses"))) (fa "doc" (ELit (LString "A parameter that no use in its clause resolves to is dead weight, and a reader cannot tell it from one that matters. Renaming it `_name` says it is intentionally unused, and a name starting with `_` is not reported. Function, impl-method, interface-default, `prop`, `where` and top-level `let rec` clause parameters are checked; the parameters of a `let rec` written inside a block, and lambda, `let`, match-arm and `do`-bind binders, are not. The fix renames every place the binder is written (each alternative of an or-pattern names it). An unused as-binder `x@p` is not renamed: the fix drops `x@` and keeps the pattern. The rename is only suggested, not applied, when `_name` is already used in the declaration, and for a record pun, where renaming the binder would rename the field: the suggestion then reads `field = _name`.\n\nBefore:\n  area w h = w * 2\nAfter:\n  area w _h = w * 2"))) (fa "category" (EVar "Style")) (fa "scope" (EVar "Universal")) (fa "ratchet" (EVar "Gated")) (fa "defaultSeverity" (EVar "SevWarning")) (fa "fixability" (EVar "Fixable")) (fa "needs" (EListLit (EVar "NeedsScopes")))))) (EVar "ruleUnusedParam")) (EVar "None")))
(DTypeSig false "ruleUnusedParam" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "String") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Positions") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Finding"))))))))
(DFunDef false "ruleUnusedParam" (PWild PWild (PVar "facts") (PVar "pos") (PVar "prog")) (EBlock (DoLet false false (PVar "fs") (EApp (EVar "factScopes") (EVar "facts"))) (DoLet false false (PVar "unused") (EApp (EApp (EVar "filter") (ELam ((PVar "b")) (EBinOp "==" (EFieldAccess (EVar "b") "binderKind") (EVar "BParam")))) (EApp (EVar "unusedBinders") (EVar "fs")))) (DoExpr (EIf (EApp (EVar "isEmpty") (EVar "unused")) (EListLit) (EBlock (DoLet false false (PVar "sites") (EApp (EApp (EVar "flatMap") (EVar "declNameSites")) (EVar "prog"))) (DoExpr (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "paramFinding") (EVar "facts")) (EVar "pos")) (EVar "sites"))) (EVar "unused"))))))))
(DTypeSig false "declNameSites" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "NameSite"))))
(DFunDef false "declNameSites" ((PVar "d")) (EApp (EApp (EVar "flatMap") (EVar "bodyNameSites")) (EApp (EVar "declBodies") (EVar "d"))))
(DTypeSig false "bodyNameSites" (TyFun (TyCon "DeclBody") (TyApp (TyCon "List") (TyCon "NameSite"))))
(DFunDef false "bodyNameSites" ((PCon "DeclBody" (PVar "owner") (PVar "body"))) (EBinOp "++" (EApp (EVar "ownerNameSites") (EVar "owner")) (EApp (EVar "exprNameSites") (EVar "body"))))
(DTypeSig false "exprNameSites" (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "NameSite"))))
(DFunDef false "exprNameSites" ((PVar "e")) (EBinOp "++" (EApp (EVar "groupNameSites") (EVar "e")) (EApp (EApp (EVar "flatMap") (EVar "exprNameSites")) (EApp (EVar "childExprs") (EVar "e")))))
(DTypeSig false "groupNameSites" (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "NameSite"))))
(DFunDef false "groupNameSites" ((PCon "ELetGroup" (PVar "binds") PWild)) (EApp (EApp (EVar "flatMap") (EVar "bindNameSites")) (EVar "binds")))
(DFunDef false "groupNameSites" (PWild) (EListLit))
(DTypeSig false "bindNameSites" (TyFun (TyCon "LetBind") (TyApp (TyCon "List") (TyCon "NameSite"))))
(DFunDef false "bindNameSites" ((PCon "LetBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EVar "flatMap") (EVar "clauseNameSites")) (EVar "clauses")))
(DTypeSig false "clauseNameSites" (TyFun (TyCon "FunClause") (TyApp (TyCon "List") (TyCon "NameSite"))))
(DFunDef false "clauseNameSites" ((PCon "FunClause" (PVar "ps") PWild)) (EApp (EApp (EVar "flatMap") (EVar "patNameSites")) (EVar "ps")))
(DTypeSig false "paramFinding" (TyFun (TyCon "FileFacts") (TyFun (TyCon "Positions") (TyFun (TyApp (TyCon "List") (TyCon "NameSite")) (TyFun (TyCon "Binder") (TyApp (TyCon "List") (TyCon "Finding")))))))
(DFunDef false "paramFinding" ((PVar "facts") (PVar "pos") (PVar "sites") (PVar "b")) (EBlock (DoLet false false (PVar "fs") (EApp (EVar "factScopes") (EVar "facts"))) (DoLet false false (PVar "mine") (EApp (EApp (EVar "filter") (EApp (EApp (EVar "binderIs") (EVar "fs")) (EVar "b"))) (EVar "sites"))) (DoExpr (EListLit (ERecordCreate "Finding" ((fa "rule" (EVar "ruleNameUnusedParam")) (fa "message" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "parameter '")) (EApp (EVar "$core.display") (EFieldAccess (EVar "b") "binderName"))) (ELit (LString "' is never used. Rename it to '_"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "b") "binderName"))) (ELit (LString "' to mark it intentionally unused")))) (fa "severity" (EVar "SevWarning")) (fa "loc" (EApp (EVar "Some") (EFieldAccess (EVar "b") "binderSpan"))) (fa "fix" (EApp (EVar "fixLater") (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "paramFix") (EVar "facts")) (EApp (EApp (EVar "declLines") (EVar "pos")) (EVar "b"))) (EVar "b")) (EVar "mine")))))))))))
(DTypeSig false "binderIs" (TyFun (TyCon "FileScopes") (TyFun (TyCon "Binder") (TyFun (TyCon "NameSite") (TyCon "Bool")))))
(DFunDef false "binderIs" ((PVar "fs") (PVar "b") (PCon "NameSite" PWild (PVar "l") PWild)) (EMatch (EApp (EApp (EVar "binderOf") (EVar "fs")) (EVar "l")) (arm (PCon "Some" (PVar "c")) () (EBinOp "==" (EFieldAccess (EVar "c") "binderId") (EFieldAccess (EVar "b") "binderId"))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "declLines" (TyFun (TyCon "Positions") (TyFun (TyCon "Binder") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "declLines" ((PVar "pos") (PVar "b")) (EBlock (DoLet false false (PVar "line") (EApp (EVar "locLine") (EFieldAccess (EVar "b") "binderSpan"))) (DoExpr (EApp (EApp (EVar "optionOr") (ETuple (ELit (LInt 1)) (EVar "maxLine"))) (EApp (EApp (EVar "find") (ELam ((PVar "r")) (EBinOp "&&" (EBinOp "<=" (EApp (EVar "fst") (EVar "r")) (EVar "line")) (EBinOp "<=" (EVar "line") (EApp (EVar "snd") (EVar "r")))))) (EApp (EApp (EVar "map") (EVar "declPosRange")) (EApp (EVar "positionsDecls") (EVar "pos"))))))))
(DTypeSig false "maxLine" (TyCon "Int"))
(DFunDef false "maxLine" () (ELit (LInt 1073741824)))
(DTypeSig false "declPosRange" (TyFun (TyCon "DeclPos") (TyTuple (TyCon "Int") (TyCon "Int"))))
(DFunDef false "declPosRange" ((PVar "d")) (ETuple (EApp (EVar "declPosLine") (EVar "d")) (EApp (EVar "declPosEndLine") (EVar "d"))))
(DTypeSig false "paramFix" (TyFun (TyCon "FileFacts") (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyFun (TyCon "Binder") (TyFun (TyApp (TyCon "List") (TyCon "NameSite")) (TyApp (TyCon "Option") (TyCon "Fix")))))))
(DFunDef false "paramFix" ((PVar "facts") (PVar "range") (PVar "b") (PVar "mine")) (EBlock (DoLet false false (PVar "name") (EFieldAccess (EVar "b") "binderName")) (DoLet false false (PVar "hasPun") (EApp (EApp (EVar "any") (ELam ((PVar "s")) (EBinOp "==" (EApp (EVar "siteKind") (EVar "s")) (EVar "SitePun")))) (EVar "mine"))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "s")) (EBinOp "==" (EApp (EVar "siteLoc") (EVar "s")) (EFieldAccess (EVar "b") "binderSpan")))) (EVar "mine"))) (EApp (EVar "not") (EApp (EApp (EVar "all") (EApp (EVar "exactName") (EVar "name"))) (EVar "mine")))) (EApp (EApp (EApp (EVar "shellMentions") (EVar "facts")) (EVar "range")) (EVar "name"))) (EVar "None") (EIf (EApp (EApp (EVar "all") (ELam ((PVar "s")) (EBinOp "==" (EApp (EVar "siteKind") (EVar "s")) (EVar "SiteAs")))) (EVar "mine")) (EApp (EApp (EVar "dropAsFix") (EApp (EVar "factLines") (EVar "facts"))) (EVar "mine")) (EIf (EBinOp "||" (EVar "hasPun") (EApp (EApp (EApp (EVar "collides") (EApp (EVar "factScopes") (EVar "facts"))) (EVar "range")) (EVar "name"))) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "renameFix") (EVar "Suggest")) (EVar "name")) (EVar "mine"))) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "renameFix") (EVar "Safe")) (EVar "name")) (EVar "mine")))))))))
(DTypeSig false "shellMentions" (TyFun (TyCon "FileFacts") (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "shellMentions" ((PVar "facts") (PTuple (PVar "lo") (PVar "hi")) (PVar "name")) (EBinOp "&&" (EApp (EApp (EVar "holdsText") (EBinOp "++" (EBinOp "++" (ELit (LString "${")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))) (EFieldAccess (EVar "facts") "ffSrc")) (EApp (EApp (EVar "any") (ELam ((PVar "n")) (EApp (EApp (EVar "any") (EApp (EVar "holdsText") (EBinOp "++" (EBinOp "++" (ELit (LString "${")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))) (EApp (EApp (EVar "sourceLine") (EVar "facts")) (EVar "n"))))) (ERangeList (EVar "lo") (EApp (EApp (EVar "min") (EVar "hi")) (EApp (EVar "arrayLength") (EApp (EVar "factLines") (EVar "facts")))) true))))
(DTypeSig false "renameFix" (TyFun (TyCon "Applicability") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "NameSite")) (TyCon "Fix")))))
(DFunDef false "renameFix" ((PVar "applicability") (PVar "name") (PVar "mine")) (ERecordCreate "Fix" ((fa "fixApplicability" (EVar "applicability")) (fa "fixEdits" (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EApp (EApp (EVar "FixEdit") (EApp (EVar "siteLoc") (EVar "s"))) (EApp (EApp (EVar "renamedText") (EVar "name")) (EVar "s"))))) (EVar "mine"))) (fa "fixMessage" (ELit (LString "rename the unused parameter"))))))
(DTypeSig false "renamedText" (TyFun (TyCon "String") (TyFun (TyCon "NameSite") (TyCon "String"))))
(DFunDef false "renamedText" ((PVar "name") (PCon "NameSite" PWild PWild (PVar "kind"))) (EIf (EBinOp "==" (EVar "kind") (EVar "SitePun")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " = _"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "_")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))))
(DTypeSig false "dropAsFix" (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "NameSite")) (TyApp (TyCon "Option") (TyCon "Fix")))))
(DFunDef false "dropAsFix" ((PVar "lines") (PVar "mine")) (EIf (EApp (EApp (EVar "all") (EApp (EVar "atFollows") (EVar "lines"))) (EVar "mine")) (EApp (EVar "Some") (ERecordCreate "Fix" ((fa "fixApplicability" (EVar "Safe")) (fa "fixEdits" (EApp (EApp (EVar "map") (EVar "dropAsEdit")) (EVar "mine"))) (fa "fixMessage" (ELit (LString "drop the unused as-binder and keep its pattern")))))) (EVar "None")))
(DTypeSig false "dropAsEdit" (TyFun (TyCon "NameSite") (TyCon "FixEdit")))
(DFunDef false "dropAsEdit" ((PCon "NameSite" PWild (PCon "Loc" (PVar "f") (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec")) PWild)) (EApp (EApp (EVar "FixEdit") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "f")) (EVar "sl")) (EVar "sc")) (EVar "el")) (EBinOp "+" (EVar "ec") (ELit (LInt 1))))) (ELit (LString ""))))
(DTypeSig false "atFollows" (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyCon "NameSite") (TyCon "Bool"))))
(DFunDef false "atFollows" ((PVar "lines") (PCon "NameSite" PWild (PCon "Loc" PWild PWild PWild (PVar "el") (PVar "ec")) PWild)) (EMatch (EApp (EApp (EVar "arrayGet") (EBinOp "-" (EVar "el") (ELit (LInt 1)))) (EVar "lines")) (arm (PCon "Some" (PVar "text")) () (EBinOp "==" (EApp (EApp (EApp (EVar "sliceClamped") (EVar "ec")) (EBinOp "+" (EVar "ec") (ELit (LInt 1)))) (EVar "text")) (ELit (LString "@")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "collides" (TyFun (TyCon "FileScopes") (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "collides" ((PVar "fs") (PTuple (PVar "lo") (PVar "hi")) (PVar "name")) (EBlock (DoLet false false (PVar "renamed") (EBinOp "++" (ELit (LString "_")) (EVar "name"))) (DoExpr (EBinOp "||" (EApp (EVar "not") (EApp (EVar "isEmpty") (EApp (EApp (EApp (EApp (EVar "bindersNamedIn") (EVar "fs")) (EVar "lo")) (EVar "hi")) (EVar "renamed")))) (EApp (EVar "not") (EApp (EVar "isEmpty") (EApp (EApp (EApp (EApp (EVar "usesNamedIn") (EVar "fs")) (EVar "lo")) (EVar "hi")) (EVar "renamed"))))))))
(DTypeSig false "exactName" (TyFun (TyCon "String") (TyFun (TyCon "NameSite") (TyCon "Bool"))))
(DFunDef false "exactName" ((PVar "name") (PCon "NameSite" PWild (PCon "Loc" PWild (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec")) PWild)) (EBinOp "&&" (EBinOp "==" (EVar "sl") (EVar "el")) (EBinOp "==" (EBinOp "-" (EVar "ec") (EVar "sc")) (EApp (EVar "strLength") (EVar "name")))))
(DTypeSig false "siteLoc" (TyFun (TyCon "NameSite") (TyCon "Loc")))
(DFunDef false "siteLoc" ((PCon "NameSite" PWild (PVar "l") PWild)) (EVar "l"))
(DTypeSig false "siteKind" (TyFun (TyCon "NameSite") (TyCon "SiteKind")))
(DFunDef false "siteKind" ((PCon "NameSite" PWild PWild (PVar "kind"))) (EVar "kind"))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Severity" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "locLine" false) (mem "Decl" true) (mem "Expr" true) (mem "FunClause" true) (mem "LetBind" true) (mem "Loc" true) (mem "Pat" true) (mem "PropParam" true) (mem "RecPatField" true))))
(DUse false (UseGroup ("frontend" "ast_walk") ((mem "BodyOwner" true) (mem "DeclBody" true) (mem "childExprs" false) (mem "declBodies" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "DeclPos" false) (mem "Positions" true) (mem "declPosEndLine" false) (mem "declPosLine" false) (mem "positionsDecls" false))))
(DUse false (UseGroup ("string") ((mem "contains" false "holdsText") (mem "length" false "strLength") (mem "sliceClamped" false))))
(DUse false (UseGroup ("array") ((mem "get" false "arrayGet"))))
(DUse false (UseGroup ("tools" "lint_core") ((mem "Applicability" true) (mem "Category" true) (mem "FileFacts" true) (mem "Finding" true) (mem "Fix" true) (mem "FixEdit" true) (mem "Fixability" true) (mem "Need" true) (mem "Ratchet" true) (mem "Rule" false) (mem "RuleMeta" true) (mem "Scope" true) (mem "StdlibIndex" false) (mem "factLines" false) (mem "factScopes" false) (mem "fixLater" false) (mem "mkRule" false))))
(DUse false (UseGroup ("tools" "lint_scope") ((mem "Binder" true) (mem "BinderKind" true) (mem "NameSite" true) (mem "SiteKind" true) (mem "FileScopes" false) (mem "binderOf" false) (mem "bindersNamedIn" false) (mem "ownerNameSites" false) (mem "patNameSites" false) (mem "unusedBinders" false) (mem "usesNamedIn" false))))
(DUse false (UseGroup ("tools" "lint_shared") ((mem "ruleNameUnusedParam" false) (mem "sourceLine" false))))
(DTypeSig true "rule" (TyCon "Rule"))
(DFunDef false "rule" () (EApp (EApp (EApp (EVar "mkRule") (ERecordCreate "RuleMeta" ((fa "name" (EVar "ruleNameUnusedParam")) (fa "summary" (ELit (LString "a function, method or `prop` parameter that nothing in its clause uses"))) (fa "doc" (ELit (LString "A parameter that no use in its clause resolves to is dead weight, and a reader cannot tell it from one that matters. Renaming it `_name` says it is intentionally unused, and a name starting with `_` is not reported. Function, impl-method, interface-default, `prop`, `where` and top-level `let rec` clause parameters are checked; the parameters of a `let rec` written inside a block, and lambda, `let`, match-arm and `do`-bind binders, are not. The fix renames every place the binder is written (each alternative of an or-pattern names it). An unused as-binder `x@p` is not renamed: the fix drops `x@` and keeps the pattern. The rename is only suggested, not applied, when `_name` is already used in the declaration, and for a record pun, where renaming the binder would rename the field: the suggestion then reads `field = _name`.\n\nBefore:\n  area w h = w * 2\nAfter:\n  area w _h = w * 2"))) (fa "category" (EVar "Style")) (fa "scope" (EVar "Universal")) (fa "ratchet" (EVar "Gated")) (fa "defaultSeverity" (EVar "SevWarning")) (fa "fixability" (EVar "Fixable")) (fa "needs" (EListLit (EVar "NeedsScopes")))))) (EVar "ruleUnusedParam")) (EVar "None")))
(DTypeSig false "ruleUnusedParam" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "String") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Positions") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Finding"))))))))
(DFunDef false "ruleUnusedParam" (PWild PWild (PVar "facts") (PVar "pos") (PVar "prog")) (EBlock (DoLet false false (PVar "fs") (EApp (EVar "factScopes") (EVar "facts"))) (DoLet false false (PVar "unused") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "b")) (EBinOp "==" (EFieldAccess (EVar "b") "binderKind") (EVar "BParam")))) (EApp (EVar "unusedBinders") (EVar "fs")))) (DoExpr (EIf (EApp (EMethodRef "isEmpty") (EVar "unused")) (EListLit) (EBlock (DoLet false false (PVar "sites") (EApp (EApp (EDictApp "flatMap") (EVar "declNameSites")) (EVar "prog"))) (DoExpr (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "paramFinding") (EVar "facts")) (EVar "pos")) (EVar "sites"))) (EVar "unused"))))))))
(DTypeSig false "declNameSites" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyCon "NameSite"))))
(DFunDef false "declNameSites" ((PVar "d")) (EApp (EApp (EDictApp "flatMap") (EVar "bodyNameSites")) (EApp (EVar "declBodies") (EVar "d"))))
(DTypeSig false "bodyNameSites" (TyFun (TyCon "DeclBody") (TyApp (TyCon "List") (TyCon "NameSite"))))
(DFunDef false "bodyNameSites" ((PCon "DeclBody" (PVar "owner") (PVar "body"))) (EBinOp "++" (EApp (EVar "ownerNameSites") (EVar "owner")) (EApp (EVar "exprNameSites") (EVar "body"))))
(DTypeSig false "exprNameSites" (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "NameSite"))))
(DFunDef false "exprNameSites" ((PVar "e")) (EBinOp "++" (EApp (EVar "groupNameSites") (EVar "e")) (EApp (EApp (EDictApp "flatMap") (EVar "exprNameSites")) (EApp (EVar "childExprs") (EVar "e")))))
(DTypeSig false "groupNameSites" (TyFun (TyCon "Expr") (TyApp (TyCon "List") (TyCon "NameSite"))))
(DFunDef false "groupNameSites" ((PCon "ELetGroup" (PVar "binds") PWild)) (EApp (EApp (EDictApp "flatMap") (EVar "bindNameSites")) (EVar "binds")))
(DFunDef false "groupNameSites" (PWild) (EListLit))
(DTypeSig false "bindNameSites" (TyFun (TyCon "LetBind") (TyApp (TyCon "List") (TyCon "NameSite"))))
(DFunDef false "bindNameSites" ((PCon "LetBind" PWild (PVar "clauses") PWild PWild)) (EApp (EApp (EDictApp "flatMap") (EVar "clauseNameSites")) (EVar "clauses")))
(DTypeSig false "clauseNameSites" (TyFun (TyCon "FunClause") (TyApp (TyCon "List") (TyCon "NameSite"))))
(DFunDef false "clauseNameSites" ((PCon "FunClause" (PVar "ps") PWild)) (EApp (EApp (EDictApp "flatMap") (EVar "patNameSites")) (EVar "ps")))
(DTypeSig false "paramFinding" (TyFun (TyCon "FileFacts") (TyFun (TyCon "Positions") (TyFun (TyApp (TyCon "List") (TyCon "NameSite")) (TyFun (TyCon "Binder") (TyApp (TyCon "List") (TyCon "Finding")))))))
(DFunDef false "paramFinding" ((PVar "facts") (PVar "pos") (PVar "sites") (PVar "b")) (EBlock (DoLet false false (PVar "fs") (EApp (EVar "factScopes") (EVar "facts"))) (DoLet false false (PVar "mine") (EApp (EApp (EMethodRef "filter") (EApp (EApp (EVar "binderIs") (EVar "fs")) (EVar "b"))) (EVar "sites"))) (DoExpr (EListLit (ERecordCreate "Finding" ((fa "rule" (EVar "ruleNameUnusedParam")) (fa "message" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "parameter '")) (EApp (EVar "$core.display") (EFieldAccess (EVar "b") "binderName"))) (ELit (LString "' is never used. Rename it to '_"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "b") "binderName"))) (ELit (LString "' to mark it intentionally unused")))) (fa "severity" (EVar "SevWarning")) (fa "loc" (EApp (EVar "Some") (EFieldAccess (EVar "b") "binderSpan"))) (fa "fix" (EApp (EVar "fixLater") (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "paramFix") (EVar "facts")) (EApp (EApp (EVar "declLines") (EVar "pos")) (EVar "b"))) (EVar "b")) (EVar "mine")))))))))))
(DTypeSig false "binderIs" (TyFun (TyCon "FileScopes") (TyFun (TyCon "Binder") (TyFun (TyCon "NameSite") (TyCon "Bool")))))
(DFunDef false "binderIs" ((PVar "fs") (PVar "b") (PCon "NameSite" PWild (PVar "l") PWild)) (EMatch (EApp (EApp (EVar "binderOf") (EVar "fs")) (EVar "l")) (arm (PCon "Some" (PVar "c")) () (EBinOp "==" (EFieldAccess (EVar "c") "binderId") (EFieldAccess (EVar "b") "binderId"))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "declLines" (TyFun (TyCon "Positions") (TyFun (TyCon "Binder") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "declLines" ((PVar "pos") (PVar "b")) (EBlock (DoLet false false (PVar "line") (EApp (EVar "locLine") (EFieldAccess (EVar "b") "binderSpan"))) (DoExpr (EApp (EApp (EVar "optionOr") (ETuple (ELit (LInt 1)) (EVar "maxLine"))) (EApp (EApp (EDictApp "find") (ELam ((PVar "r")) (EBinOp "&&" (EBinOp "<=" (EApp (EVar "fst") (EVar "r")) (EVar "line")) (EBinOp "<=" (EVar "line") (EApp (EVar "snd") (EVar "r")))))) (EApp (EApp (EMethodRef "map") (EVar "declPosRange")) (EApp (EVar "positionsDecls") (EVar "pos"))))))))
(DTypeSig false "maxLine" (TyCon "Int"))
(DFunDef false "maxLine" () (ELit (LInt 1073741824)))
(DTypeSig false "declPosRange" (TyFun (TyCon "DeclPos") (TyTuple (TyCon "Int") (TyCon "Int"))))
(DFunDef false "declPosRange" ((PVar "d")) (ETuple (EApp (EVar "declPosLine") (EVar "d")) (EApp (EVar "declPosEndLine") (EVar "d"))))
(DTypeSig false "paramFix" (TyFun (TyCon "FileFacts") (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyFun (TyCon "Binder") (TyFun (TyApp (TyCon "List") (TyCon "NameSite")) (TyApp (TyCon "Option") (TyCon "Fix")))))))
(DFunDef false "paramFix" ((PVar "facts") (PVar "range") (PVar "b") (PVar "mine")) (EBlock (DoLet false false (PVar "name") (EFieldAccess (EVar "b") "binderName")) (DoLet false false (PVar "hasPun") (EApp (EApp (EDictApp "any") (ELam ((PVar "s")) (EBinOp "==" (EApp (EVar "siteKind") (EVar "s")) (EVar "SitePun")))) (EVar "mine"))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "s")) (EBinOp "==" (EApp (EVar "siteLoc") (EVar "s")) (EFieldAccess (EVar "b") "binderSpan")))) (EVar "mine"))) (EApp (EVar "not") (EApp (EApp (EDictApp "all") (EApp (EVar "exactName") (EVar "name"))) (EVar "mine")))) (EApp (EApp (EApp (EVar "shellMentions") (EVar "facts")) (EVar "range")) (EVar "name"))) (EVar "None") (EIf (EApp (EApp (EDictApp "all") (ELam ((PVar "s")) (EBinOp "==" (EApp (EVar "siteKind") (EVar "s")) (EVar "SiteAs")))) (EVar "mine")) (EApp (EApp (EVar "dropAsFix") (EApp (EVar "factLines") (EVar "facts"))) (EVar "mine")) (EIf (EBinOp "||" (EVar "hasPun") (EApp (EApp (EApp (EVar "collides") (EApp (EVar "factScopes") (EVar "facts"))) (EVar "range")) (EVar "name"))) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "renameFix") (EVar "Suggest")) (EVar "name")) (EVar "mine"))) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "renameFix") (EVar "Safe")) (EVar "name")) (EVar "mine")))))))))
(DTypeSig false "shellMentions" (TyFun (TyCon "FileFacts") (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "shellMentions" ((PVar "facts") (PTuple (PVar "lo") (PVar "hi")) (PVar "name")) (EBinOp "&&" (EApp (EApp (EVar "holdsText") (EBinOp "++" (EBinOp "++" (ELit (LString "${")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))) (EFieldAccess (EVar "facts") "ffSrc")) (EApp (EApp (EDictApp "any") (ELam ((PVar "n")) (EApp (EApp (EDictApp "any") (EApp (EVar "holdsText") (EBinOp "++" (EBinOp "++" (ELit (LString "${")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))))) (EApp (EApp (EVar "sourceLine") (EVar "facts")) (EVar "n"))))) (ERangeList (EVar "lo") (EApp (EApp (EMethodRef "min") (EVar "hi")) (EApp (EVar "arrayLength") (EApp (EVar "factLines") (EVar "facts")))) true))))
(DTypeSig false "renameFix" (TyFun (TyCon "Applicability") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "NameSite")) (TyCon "Fix")))))
(DFunDef false "renameFix" ((PVar "applicability") (PVar "name") (PVar "mine")) (ERecordCreate "Fix" ((fa "fixApplicability" (EVar "applicability")) (fa "fixEdits" (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EApp (EApp (EVar "FixEdit") (EApp (EVar "siteLoc") (EVar "s"))) (EApp (EApp (EVar "renamedText") (EVar "name")) (EVar "s"))))) (EVar "mine"))) (fa "fixMessage" (ELit (LString "rename the unused parameter"))))))
(DTypeSig false "renamedText" (TyFun (TyCon "String") (TyFun (TyCon "NameSite") (TyCon "String"))))
(DFunDef false "renamedText" ((PVar "name") (PCon "NameSite" PWild PWild (PVar "kind"))) (EIf (EBinOp "==" (EVar "kind") (EVar "SitePun")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " = _"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "_")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))))
(DTypeSig false "dropAsFix" (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "NameSite")) (TyApp (TyCon "Option") (TyCon "Fix")))))
(DFunDef false "dropAsFix" ((PVar "lines") (PVar "mine")) (EIf (EApp (EApp (EDictApp "all") (EApp (EVar "atFollows") (EVar "lines"))) (EVar "mine")) (EApp (EVar "Some") (ERecordCreate "Fix" ((fa "fixApplicability" (EVar "Safe")) (fa "fixEdits" (EApp (EApp (EMethodRef "map") (EVar "dropAsEdit")) (EVar "mine"))) (fa "fixMessage" (ELit (LString "drop the unused as-binder and keep its pattern")))))) (EVar "None")))
(DTypeSig false "dropAsEdit" (TyFun (TyCon "NameSite") (TyCon "FixEdit")))
(DFunDef false "dropAsEdit" ((PCon "NameSite" PWild (PCon "Loc" (PVar "f") (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec")) PWild)) (EApp (EApp (EVar "FixEdit") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "f")) (EVar "sl")) (EVar "sc")) (EVar "el")) (EBinOp "+" (EVar "ec") (ELit (LInt 1))))) (ELit (LString ""))))
(DTypeSig false "atFollows" (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyCon "NameSite") (TyCon "Bool"))))
(DFunDef false "atFollows" ((PVar "lines") (PCon "NameSite" PWild (PCon "Loc" PWild PWild PWild (PVar "el") (PVar "ec")) PWild)) (EMatch (EApp (EApp (EVar "arrayGet") (EBinOp "-" (EVar "el") (ELit (LInt 1)))) (EVar "lines")) (arm (PCon "Some" (PVar "text")) () (EBinOp "==" (EApp (EApp (EApp (EVar "sliceClamped") (EVar "ec")) (EBinOp "+" (EVar "ec") (ELit (LInt 1)))) (EVar "text")) (ELit (LString "@")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "collides" (TyFun (TyCon "FileScopes") (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "collides" ((PVar "fs") (PTuple (PVar "lo") (PVar "hi")) (PVar "name")) (EBlock (DoLet false false (PVar "renamed") (EBinOp "++" (ELit (LString "_")) (EVar "name"))) (DoExpr (EBinOp "||" (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EApp (EApp (EApp (EApp (EVar "bindersNamedIn") (EVar "fs")) (EVar "lo")) (EVar "hi")) (EVar "renamed")))) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EApp (EApp (EApp (EApp (EVar "usesNamedIn") (EVar "fs")) (EVar "lo")) (EVar "hi")) (EVar "renamed"))))))))
(DTypeSig false "exactName" (TyFun (TyCon "String") (TyFun (TyCon "NameSite") (TyCon "Bool"))))
(DFunDef false "exactName" ((PVar "name") (PCon "NameSite" PWild (PCon "Loc" PWild (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec")) PWild)) (EBinOp "&&" (EBinOp "==" (EVar "sl") (EVar "el")) (EBinOp "==" (EBinOp "-" (EVar "ec") (EVar "sc")) (EApp (EVar "strLength") (EVar "name")))))
(DTypeSig false "siteLoc" (TyFun (TyCon "NameSite") (TyCon "Loc")))
(DFunDef false "siteLoc" ((PCon "NameSite" PWild (PVar "l") PWild)) (EVar "l"))
(DTypeSig false "siteKind" (TyFun (TyCon "NameSite") (TyCon "SiteKind")))
(DFunDef false "siteKind" ((PCon "NameSite" PWild PWild (PVar "kind"))) (EVar "kind"))
