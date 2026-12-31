# META
source_lines=237
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/lsp_actions.mdk — the code actions of a document that parses: a
-- quick fix for each published diagnostic and each lint finding that carries a fix,
-- and one action that applies every safe lint fix.
--
-- The language server does not publish lint findings, so an action of one names its
-- rule in its title and refers to no diagnostic.

import driver.diagnostic_value.{Diag(..), Fix(..), eachPlace}
import driver.search_roots.{findProjectRoot}
import driver.package_graph.{entryDirOf}
import frontend.ast.{Loc(..)}
import frontend.syntax_source.{SourceSpan(..)}
import json.{Json(..), asArray, asString, get, jArray}
import string.{startsWith}
import support.path.{canonicalOrSelf}
import support.pinned_paths.{pinnedRefusal}
import support.source_index.{SourceIndex, offsetToSourcePosition}
import tools.lint.{
  Applicability(..),
  Finding,
  allProjectRules,
  allRules,
  fixParsed,
  fixPlaceFor,
  indexForRun,
  lintParseSource,
  lintParsedFindings,
  ruleMetaName,
  runParts,
  testSiblingSource,
}
import tools.lint_cmd.{internalDisabledFor}
import tools.lint_core as L
import tools.lint_walk.{lintStdlibDir}
import tools.lsp_diagnostics.{diagnosticJsonOr, editAction, locSpan}
import tools.lsp_positions.{lspPositionToOffset}
import tools.source_snapshot.{
  SnapshotId, SourceSnapshot(..), matchesSnapshot, snapshotId
}

export
quickFixKind : String
quickFixKind = "quickfix"

fixAllKind : String
fixAllKind = "source.fixAll.medaka"

-- The kinds of action the server offers, as its first reply states them.
export
codeActionKinds : List String
codeActionKinds = [quickFixKind, fixAllKind]

-- Whether the request with [context] asks for actions of [kind]: `only` names
-- kinds, each of which includes the kinds below it, and its absence asks for all.
export
kindAsked : Json -> String -> Bool
kindAsked context kind = match andThen (get "only" context) asArray
  None => True
  Some only =>
    any
      (o => match asString o
        Some name => kind == name || startsWith (name ++ ".") kind
        None => False)
      (toList only)

-- The actions on [range] of the document [snapshot] is of, which parses, is the
-- file at [path] when it is a file, and shows [diags]; and the lint result to hand
-- to the next request as [kept].
export
documentActions : Option KeptLint ->
  SourceSnapshot ->
  Option String ->
  List Diag ->
  Json ->
  Json ->
  <IO> (List Json, Option KeptLint)
documentActions kept snapshot path diags range context =
  let quickAsked = kindAsked context quickFixKind
  let allAsked = kindAsked context fixAllKind
  let linted = match path
    Some file if quickAsked || allAsked => Some (lintOf kept snapshot file)
    _ => None
  let result = optionOr noLint (map (k => k.klResult) linted)
  let quick = match requestSpan snapshot range
    Some span if quickAsked =>
      flatMap (diagnosticAction snapshot span) (flatMap eachPlace diags)
        ++ flatMap (findingAction snapshot span) result.lrFindings
    _ => []
  let all = match path
    Some file if allAsked => fixAllAction snapshot file result.lrFixed
    _ => []
  (quick ++ all, orElse linted kept)

{- | The part of the document a request's `range` is, in offsets. -}
export
requestSpan : SourceSnapshot -> Json -> Option SourceSpan
requestSpan (SourceSnapshot _ _ _ _ index) range = do
  start <- get "start" range
  end <- get "end" range
  map2
    SourceSpan
    (lspPositionToOffset index start)
    (lspPositionToOffset index end)

-- Whether [loc] and the span share a place, an end of either included, so a caret
-- at the edge of a name is on it.
export
touches : SourceIndex -> SourceSpan -> Loc -> Bool
touches index (SourceSpan lo hi) loc = match locSpan index loc
  Some (SourceSpan start end) => start <= hi && lo <= end
  None => False

diagnosticAction : SourceSnapshot -> SourceSpan -> Diag -> List Json
diagnosticAction (snapshot@(SourceSnapshot _ _ _ _ index)) span (diag@(Diag _ _ _ loc _ (Some (Fix fixLoc replacement)) _)) =
  if any (touches index span) (fixLoc :: toList loc) then
    let title =
      if replacement == "" then
        "Remove this text"
      else
        "Replace with " ++ replacement
    toList
      (editAction
        snapshot
        title
        quickFixKind
        [(fixLoc, None, replacement)]
        [
          ("isPreferred", JBool True),
          ("diagnostics", jArray [diagnosticJsonOr index JNull diag]),
        ])
  else
    []
diagnosticAction _ _ _ = []

findingAction : SourceSnapshot -> SourceSpan -> Finding -> List Json
findingAction (snapshot@(SourceSnapshot _ _ _ _ index)) span finding =
  match L.findingFixOf finding
    Some fix =>
      let edits = map (e => (e.feSpan, None, e.feText)) fix.fixEdits
      let places = toList finding.loc ++ map (e => e.feSpan) fix.fixEdits
      if any (touches index span) places then
        toList
          (editAction
            snapshot
            (fixTitle finding.rule fix.fixMessage fix.fixApplicability)
            quickFixKind
            edits
            [("isPreferred", JBool (fix.fixApplicability == Safe))])
      else
        []
    None => []

fixTitle : String -> String -> Applicability -> String
fixTitle rule message Safe = "\{message} (\{rule})"
fixTitle rule message Unsafe = "\{message} (\{rule}, may change behavior)"
fixTitle rule message Suggest = "\{message} (\{rule}, a suggestion to check)"

-- What `medaka lint` would find in one document text saved to its file, and that
-- text with its safe fixes made.
data LintResult = LintResult {
  lrFindings : List Finding,
  lrFixed : Option String,
}

-- Of a document that is no file, which has no project to say what rules are
-- active, and of one whose project's packages are invalid, which has no index.
noLint : LintResult
noLint = LintResult { lrFindings = [], lrFixed = None }

-- The result of one document text.  An editor asks for actions at each move of the
-- caret, and a text is linted once for all of them.  What the result depends on
-- that an edit elsewhere in the editor changes is the text and the test sibling
-- the rules read.
export data KeptLint = KeptLint {
  klDocument : SnapshotId,
  klSibling : String,
  klResult : LintResult,
}

lintOf : Option KeptLint -> SourceSnapshot -> String -> <IO> KeptLint
lintOf kept (snapshot@(SourceSnapshot _ _ _ text _)) path =
  let sibling = testSiblingSource path
  match kept
    Some k if matchesSnapshot k.klDocument snapshot && k.klSibling == sibling =>
      k
    _ => KeptLint {
      klDocument = snapshotId snapshot,
      klSibling = sibling,
      klResult = lintText path text,
    }

lintText : String -> String -> <IO> LintResult
lintText path text =
  let disabled = internalDisabledFor False path ++ projectRulesOff path
  match indexForRun False [] disabled [path]
    Err _ => noLint
    Ok idx => match lintParseSource text
      Err _ => noLint
      Ok (parsed@(decls, _)) =>
        let findings = lintParsedFindings idx disabled [] [] path text parsed
        let place = fixPlaceFor path decls
        let fixed = match fixParsed idx Safe [] disabled place path text parsed
          Ok run =>
            let (out, _) = runParts run
            if out == text then None else Some out
          Err _ => None
        LintResult { lrFindings = findings, lrFixed = fixed }

-- The rules switched off for a file under no manifest: those that read the index of
-- its project, which for such a file is every module below its directory, and that
-- directory may be a home directory or the root.
projectRulesOff : String -> <IO> List String
projectRulesOff path =
  match findProjectRoot (canonicalOrSelf (entryDirOf (lintStdlibDir ()) path))
    Some _ => []
    None =>
      map (r => r.meta) allRules ++ map (r => r.meta) allProjectRules
        |> filter L.needsProjectIndex
        |> map ruleMetaName

-- One edit replaces the whole text, as formatting does.  An editor may be set to
-- run this action on save, so a byte-pinned file is not offered it.  A path that is
-- not on disk yet cannot be listed, so it is not consulted.
fixAllAction : SourceSnapshot -> String -> Option String -> <IO> List Json
fixAllAction (snapshot@(SourceSnapshot _ _ _ text index)) path fixedText =
  let end = offsetToSourcePosition index (stringLength text)
  match (fixedText, end)
    (Some fixed, Some (line, col)) if not
      (fileExists path && isSome (pinnedRefusal path)) =>
      toList
        (editAction
          snapshot
          "Apply every safe lint fix"
          fixAllKind
          [(Loc "" 1 0 line col, None, fixed)]
          [])
    _ => []
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "Diag" true) (mem "Fix" true) (mem "eachPlace" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "findProjectRoot" false))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "entryDirOf" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("frontend" "syntax_source") ((mem "SourceSpan" true))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "asArray" false) (mem "asString" false) (mem "get" false) (mem "jArray" false))))
(DUse false (UseGroup ("string") ((mem "startsWith" false))))
(DUse false (UseGroup ("support" "path") ((mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("support" "pinned_paths") ((mem "pinnedRefusal" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "SourceIndex" false) (mem "offsetToSourcePosition" false))))
(DUse false (UseGroup ("tools" "lint") ((mem "Applicability" true) (mem "Finding" false) (mem "allProjectRules" false) (mem "allRules" false) (mem "fixParsed" false) (mem "fixPlaceFor" false) (mem "indexForRun" false) (mem "lintParseSource" false) (mem "lintParsedFindings" false) (mem "ruleMetaName" false) (mem "runParts" false) (mem "testSiblingSource" false))))
(DUse false (UseGroup ("tools" "lint_cmd") ((mem "internalDisabledFor" false))))
(DUse false (UseAlias ("tools" "lint_core") "L"))
(DUse false (UseGroup ("tools" "lint_walk") ((mem "lintStdlibDir" false))))
(DUse false (UseGroup ("tools" "lsp_diagnostics") ((mem "diagnosticJsonOr" false) (mem "editAction" false) (mem "locSpan" false))))
(DUse false (UseGroup ("tools" "lsp_positions") ((mem "lspPositionToOffset" false))))
(DUse false (UseGroup ("tools" "source_snapshot") ((mem "SnapshotId" false) (mem "SourceSnapshot" true) (mem "matchesSnapshot" false) (mem "snapshotId" false))))
(DTypeSig true "quickFixKind" (TyCon "String"))
(DFunDef false "quickFixKind" () (ELit (LString "quickfix")))
(DTypeSig false "fixAllKind" (TyCon "String"))
(DFunDef false "fixAllKind" () (ELit (LString "source.fixAll.medaka")))
(DTypeSig true "codeActionKinds" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "codeActionKinds" () (EListLit (EVar "quickFixKind") (EVar "fixAllKind")))
(DTypeSig true "kindAsked" (TyFun (TyCon "Json") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "kindAsked" ((PVar "context") (PVar "kind")) (EMatch (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (ELit (LString "only"))) (EVar "context"))) (EVar "asArray")) (arm (PCon "None") () (EVar "True")) (arm (PCon "Some" (PVar "only")) () (EApp (EApp (EVar "any") (ELam ((PVar "o")) (EMatch (EApp (EVar "asString") (EVar "o")) (arm (PCon "Some" (PVar "name")) () (EBinOp "||" (EBinOp "==" (EVar "kind") (EVar "name")) (EApp (EApp (EVar "startsWith") (EBinOp "++" (EVar "name") (ELit (LString ".")))) (EVar "kind")))) (arm (PCon "None") () (EVar "False"))))) (EApp (EVar "toList") (EVar "only"))))))
(DTypeSig true "documentActions" (TyFun (TyApp (TyCon "Option") (TyCon "KeptLint")) (TyFun (TyCon "SourceSnapshot") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "Json")) (TyApp (TyCon "Option") (TyCon "KeptLint")))))))))))
(DFunDef false "documentActions" ((PVar "kept") (PVar "snapshot") (PVar "path") (PVar "diags") (PVar "range") (PVar "context")) (EBlock (DoLet false false (PVar "quickAsked") (EApp (EApp (EVar "kindAsked") (EVar "context")) (EVar "quickFixKind"))) (DoLet false false (PVar "allAsked") (EApp (EApp (EVar "kindAsked") (EVar "context")) (EVar "fixAllKind"))) (DoLet false false (PVar "linted") (EMatch (EVar "path") (arm (PCon "Some" (PVar "file")) ((GBool (EBinOp "||" (EVar "quickAsked") (EVar "allAsked")))) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "lintOf") (EVar "kept")) (EVar "snapshot")) (EVar "file")))) (arm PWild () (EVar "None")))) (DoLet false false (PVar "result") (EApp (EApp (EVar "optionOr") (EVar "noLint")) (EApp (EApp (EVar "map") (ELam ((PVar "k")) (EFieldAccess (EVar "k") "klResult"))) (EVar "linted")))) (DoLet false false (PVar "quick") (EMatch (EApp (EApp (EVar "requestSpan") (EVar "snapshot")) (EVar "range")) (arm (PCon "Some" (PVar "span")) ((GBool (EVar "quickAsked"))) (EBinOp "++" (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "diagnosticAction") (EVar "snapshot")) (EVar "span"))) (EApp (EApp (EVar "flatMap") (EVar "eachPlace")) (EVar "diags"))) (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "findingAction") (EVar "snapshot")) (EVar "span"))) (EFieldAccess (EVar "result") "lrFindings")))) (arm PWild () (EListLit)))) (DoLet false false (PVar "all") (EMatch (EVar "path") (arm (PCon "Some" (PVar "file")) ((GBool (EVar "allAsked"))) (EApp (EApp (EApp (EVar "fixAllAction") (EVar "snapshot")) (EVar "file")) (EFieldAccess (EVar "result") "lrFixed"))) (arm PWild () (EListLit)))) (DoExpr (ETuple (EBinOp "++" (EVar "quick") (EVar "all")) (EApp (EApp (EVar "orElse") (EVar "linted")) (EVar "kept"))))))
(DTypeSig true "requestSpan" (TyFun (TyCon "SourceSnapshot") (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "SourceSpan")))))
(DFunDef false "requestSpan" ((PCon "SourceSnapshot" PWild PWild PWild PWild (PVar "index")) (PVar "range")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "get") (ELit (LString "start"))) (EVar "range"))) (ELam ((PVar "start")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "get") (ELit (LString "end"))) (EVar "range"))) (ELam ((PVar "end")) (EApp (EApp (EApp (EVar "map2") (EVar "SourceSpan")) (EApp (EApp (EVar "lspPositionToOffset") (EVar "index")) (EVar "start"))) (EApp (EApp (EVar "lspPositionToOffset") (EVar "index")) (EVar "end"))))))))
(DTypeSig true "touches" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "SourceSpan") (TyFun (TyCon "Loc") (TyCon "Bool")))))
(DFunDef false "touches" ((PVar "index") (PCon "SourceSpan" (PVar "lo") (PVar "hi")) (PVar "loc")) (EMatch (EApp (EApp (EVar "locSpan") (EVar "index")) (EVar "loc")) (arm (PCon "Some" (PCon "SourceSpan" (PVar "start") (PVar "end"))) () (EBinOp "&&" (EBinOp "<=" (EVar "start") (EVar "hi")) (EBinOp "<=" (EVar "lo") (EVar "end")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "diagnosticAction" (TyFun (TyCon "SourceSnapshot") (TyFun (TyCon "SourceSpan") (TyFun (TyCon "Diag") (TyApp (TyCon "List") (TyCon "Json"))))))
(DFunDef false "diagnosticAction" ((PAs "snapshot" (PCon "SourceSnapshot" PWild PWild PWild PWild (PVar "index"))) (PVar "span") (PAs "diag" (PCon "Diag" PWild PWild PWild (PVar "loc") PWild (PCon "Some" (PCon "Fix" (PVar "fixLoc") (PVar "replacement"))) PWild))) (EIf (EApp (EApp (EVar "any") (EApp (EApp (EVar "touches") (EVar "index")) (EVar "span"))) (EBinOp "::" (EVar "fixLoc") (EApp (EVar "toList") (EVar "loc")))) (EBlock (DoLet false false (PVar "title") (EIf (EBinOp "==" (EVar "replacement") (ELit (LString ""))) (ELit (LString "Remove this text")) (EBinOp "++" (ELit (LString "Replace with ")) (EVar "replacement")))) (DoExpr (EApp (EVar "toList") (EApp (EApp (EApp (EApp (EApp (EVar "editAction") (EVar "snapshot")) (EVar "title")) (EVar "quickFixKind")) (EListLit (ETuple (EVar "fixLoc") (EVar "None") (EVar "replacement")))) (EListLit (ETuple (ELit (LString "isPreferred")) (EApp (EVar "JBool") (EVar "True"))) (ETuple (ELit (LString "diagnostics")) (EApp (EVar "jArray") (EListLit (EApp (EApp (EApp (EVar "diagnosticJsonOr") (EVar "index")) (EVar "JNull")) (EVar "diag")))))))))) (EListLit)))
(DFunDef false "diagnosticAction" (PWild PWild PWild) (EListLit))
(DTypeSig false "findingAction" (TyFun (TyCon "SourceSnapshot") (TyFun (TyCon "SourceSpan") (TyFun (TyCon "Finding") (TyApp (TyCon "List") (TyCon "Json"))))))
(DFunDef false "findingAction" ((PAs "snapshot" (PCon "SourceSnapshot" PWild PWild PWild PWild (PVar "index"))) (PVar "span") (PVar "finding")) (EMatch (EApp (EVar "L.findingFixOf") (EVar "finding")) (arm (PCon "Some" (PVar "fix")) () (EBlock (DoLet false false (PVar "edits") (EApp (EApp (EVar "map") (ELam ((PVar "e")) (ETuple (EFieldAccess (EVar "e") "feSpan") (EVar "None") (EFieldAccess (EVar "e") "feText")))) (EFieldAccess (EVar "fix") "fixEdits"))) (DoLet false false (PVar "places") (EBinOp "++" (EApp (EVar "toList") (EFieldAccess (EVar "finding") "loc")) (EApp (EApp (EVar "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "feSpan"))) (EFieldAccess (EVar "fix") "fixEdits")))) (DoExpr (EIf (EApp (EApp (EVar "any") (EApp (EApp (EVar "touches") (EVar "index")) (EVar "span"))) (EVar "places")) (EApp (EVar "toList") (EApp (EApp (EApp (EApp (EApp (EVar "editAction") (EVar "snapshot")) (EApp (EApp (EApp (EVar "fixTitle") (EFieldAccess (EVar "finding") "rule")) (EFieldAccess (EVar "fix") "fixMessage")) (EFieldAccess (EVar "fix") "fixApplicability"))) (EVar "quickFixKind")) (EVar "edits")) (EListLit (ETuple (ELit (LString "isPreferred")) (EApp (EVar "JBool") (EBinOp "==" (EFieldAccess (EVar "fix") "fixApplicability") (EVar "Safe"))))))) (EListLit))))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "fixTitle" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Applicability") (TyCon "String")))))
(DFunDef false "fixTitle" ((PVar "rule") (PVar "message") (PCon "Safe")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "message"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EVar "rule"))) (ELit (LString ")"))))
(DFunDef false "fixTitle" ((PVar "rule") (PVar "message") (PCon "Unsafe")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "message"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EVar "rule"))) (ELit (LString ", may change behavior)"))))
(DFunDef false "fixTitle" ((PVar "rule") (PVar "message") (PCon "Suggest")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "message"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EVar "rule"))) (ELit (LString ", a suggestion to check)"))))
(DData Private "LintResult" () ((variant "LintResult" (ConNamed (field "lrFindings" (TyApp (TyCon "List") (TyCon "Finding"))) (field "lrFixed" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DTypeSig false "noLint" (TyCon "LintResult"))
(DFunDef false "noLint" () (ERecordCreate "LintResult" ((fa "lrFindings" (EListLit)) (fa "lrFixed" (EVar "None")))))
(DData Abstract "KeptLint" () ((variant "KeptLint" (ConNamed (field "klDocument" (TyCon "SnapshotId")) (field "klSibling" (TyCon "String")) (field "klResult" (TyCon "LintResult"))))) ())
(DTypeSig false "lintOf" (TyFun (TyApp (TyCon "Option") (TyCon "KeptLint")) (TyFun (TyCon "SourceSnapshot") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "KeptLint"))))))
(DFunDef false "lintOf" ((PVar "kept") (PAs "snapshot" (PCon "SourceSnapshot" PWild PWild PWild (PVar "text") PWild)) (PVar "path")) (EBlock (DoLet false false (PVar "sibling") (EApp (EVar "testSiblingSource") (EVar "path"))) (DoExpr (EMatch (EVar "kept") (arm (PCon "Some" (PVar "k")) ((GBool (EBinOp "&&" (EApp (EApp (EVar "matchesSnapshot") (EFieldAccess (EVar "k") "klDocument")) (EVar "snapshot")) (EBinOp "==" (EFieldAccess (EVar "k") "klSibling") (EVar "sibling"))))) (EVar "k")) (arm PWild () (ERecordCreate "KeptLint" ((fa "klDocument" (EApp (EVar "snapshotId") (EVar "snapshot"))) (fa "klSibling" (EVar "sibling")) (fa "klResult" (EApp (EApp (EVar "lintText") (EVar "path")) (EVar "text"))))))))))
(DTypeSig false "lintText" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "LintResult")))))
(DFunDef false "lintText" ((PVar "path") (PVar "text")) (EBlock (DoLet false false (PVar "disabled") (EBinOp "++" (EApp (EApp (EVar "internalDisabledFor") (EVar "False")) (EVar "path")) (EApp (EVar "projectRulesOff") (EVar "path")))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "indexForRun") (EVar "False")) (EListLit)) (EVar "disabled")) (EListLit (EVar "path"))) (arm (PCon "Err" PWild) () (EVar "noLint")) (arm (PCon "Ok" (PVar "idx")) () (EMatch (EApp (EVar "lintParseSource") (EVar "text")) (arm (PCon "Err" PWild) () (EVar "noLint")) (arm (PCon "Ok" (PAs "parsed" (PTuple (PVar "decls") PWild))) () (EBlock (DoLet false false (PVar "findings") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "lintParsedFindings") (EVar "idx")) (EVar "disabled")) (EListLit)) (EListLit)) (EVar "path")) (EVar "text")) (EVar "parsed"))) (DoLet false false (PVar "place") (EApp (EApp (EVar "fixPlaceFor") (EVar "path")) (EVar "decls"))) (DoLet false false (PVar "fixed") (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "fixParsed") (EVar "idx")) (EVar "Safe")) (EListLit)) (EVar "disabled")) (EVar "place")) (EVar "path")) (EVar "text")) (EVar "parsed")) (arm (PCon "Ok" (PVar "run")) () (EBlock (DoLet false false (PTuple (PVar "out") PWild) (EApp (EVar "runParts") (EVar "run"))) (DoExpr (EIf (EBinOp "==" (EVar "out") (EVar "text")) (EVar "None") (EApp (EVar "Some") (EVar "out")))))) (arm (PCon "Err" PWild) () (EVar "None")))) (DoExpr (ERecordCreate "LintResult" ((fa "lrFindings" (EVar "findings")) (fa "lrFixed" (EVar "fixed")))))))))))))
(DTypeSig false "projectRulesOff" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "projectRulesOff" ((PVar "path")) (EMatch (EApp (EVar "findProjectRoot") (EApp (EVar "canonicalOrSelf") (EApp (EApp (EVar "entryDirOf") (EApp (EVar "lintStdlibDir") (ELit LUnit))) (EVar "path")))) (arm (PCon "Some" PWild) () (EListLit)) (arm (PCon "None") () (EBinOp "|>" (EBinOp "|>" (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "meta"))) (EVar "allRules")) (EApp (EApp (EVar "map") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "meta"))) (EVar "allProjectRules"))) (EApp (EVar "filter") (EVar "L.needsProjectIndex"))) (EApp (EVar "map") (EVar "ruleMetaName"))))))
(DTypeSig false "fixAllAction" (TyFun (TyCon "SourceSnapshot") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Json")))))))
(DFunDef false "fixAllAction" ((PAs "snapshot" (PCon "SourceSnapshot" PWild PWild PWild (PVar "text") (PVar "index"))) (PVar "path") (PVar "fixedText")) (EBlock (DoLet false false (PVar "end") (EApp (EApp (EVar "offsetToSourcePosition") (EVar "index")) (EApp (EVar "stringLength") (EVar "text")))) (DoExpr (EMatch (ETuple (EVar "fixedText") (EVar "end")) (arm (PTuple (PCon "Some" (PVar "fixed")) (PCon "Some" (PTuple (PVar "line") (PVar "col")))) ((GBool (EApp (EVar "not") (EBinOp "&&" (EApp (EVar "fileExists") (EVar "path")) (EApp (EVar "isSome") (EApp (EVar "pinnedRefusal") (EVar "path"))))))) (EApp (EVar "toList") (EApp (EApp (EApp (EApp (EApp (EVar "editAction") (EVar "snapshot")) (ELit (LString "Apply every safe lint fix"))) (EVar "fixAllKind")) (EListLit (ETuple (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (ELit (LInt 1))) (ELit (LInt 0))) (EVar "line")) (EVar "col")) (EVar "None") (EVar "fixed")))) (EListLit)))) (arm PWild () (EListLit))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "Diag" true) (mem "Fix" true) (mem "eachPlace" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "findProjectRoot" false))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "entryDirOf" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("frontend" "syntax_source") ((mem "SourceSpan" true))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "asArray" false) (mem "asString" false) (mem "get" false) (mem "jArray" false))))
(DUse false (UseGroup ("string") ((mem "startsWith" false))))
(DUse false (UseGroup ("support" "path") ((mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("support" "pinned_paths") ((mem "pinnedRefusal" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "SourceIndex" false) (mem "offsetToSourcePosition" false))))
(DUse false (UseGroup ("tools" "lint") ((mem "Applicability" true) (mem "Finding" false) (mem "allProjectRules" false) (mem "allRules" false) (mem "fixParsed" false) (mem "fixPlaceFor" false) (mem "indexForRun" false) (mem "lintParseSource" false) (mem "lintParsedFindings" false) (mem "ruleMetaName" false) (mem "runParts" false) (mem "testSiblingSource" false))))
(DUse false (UseGroup ("tools" "lint_cmd") ((mem "internalDisabledFor" false))))
(DUse false (UseAlias ("tools" "lint_core") "L"))
(DUse false (UseGroup ("tools" "lint_walk") ((mem "lintStdlibDir" false))))
(DUse false (UseGroup ("tools" "lsp_diagnostics") ((mem "diagnosticJsonOr" false) (mem "editAction" false) (mem "locSpan" false))))
(DUse false (UseGroup ("tools" "lsp_positions") ((mem "lspPositionToOffset" false))))
(DUse false (UseGroup ("tools" "source_snapshot") ((mem "SnapshotId" false) (mem "SourceSnapshot" true) (mem "matchesSnapshot" false) (mem "snapshotId" false))))
(DTypeSig true "quickFixKind" (TyCon "String"))
(DFunDef false "quickFixKind" () (ELit (LString "quickfix")))
(DTypeSig false "fixAllKind" (TyCon "String"))
(DFunDef false "fixAllKind" () (ELit (LString "source.fixAll.medaka")))
(DTypeSig true "codeActionKinds" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "codeActionKinds" () (EListLit (EVar "quickFixKind") (EVar "fixAllKind")))
(DTypeSig true "kindAsked" (TyFun (TyCon "Json") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "kindAsked" ((PVar "context") (PVar "kind")) (EMatch (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (ELit (LString "only"))) (EVar "context"))) (EVar "asArray")) (arm (PCon "None") () (EVar "True")) (arm (PCon "Some" (PVar "only")) () (EApp (EApp (EDictApp "any") (ELam ((PVar "o")) (EMatch (EApp (EVar "asString") (EVar "o")) (arm (PCon "Some" (PVar "name")) () (EBinOp "||" (EBinOp "==" (EVar "kind") (EVar "name")) (EApp (EApp (EVar "startsWith") (EBinOp "++" (EVar "name") (ELit (LString ".")))) (EVar "kind")))) (arm (PCon "None") () (EVar "False"))))) (EApp (EMethodRef "toList") (EVar "only"))))))
(DTypeSig true "documentActions" (TyFun (TyApp (TyCon "Option") (TyCon "KeptLint")) (TyFun (TyCon "SourceSnapshot") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "Json")) (TyApp (TyCon "Option") (TyCon "KeptLint")))))))))))
(DFunDef false "documentActions" ((PVar "kept") (PVar "snapshot") (PVar "path") (PVar "diags") (PVar "range") (PVar "context")) (EBlock (DoLet false false (PVar "quickAsked") (EApp (EApp (EVar "kindAsked") (EVar "context")) (EVar "quickFixKind"))) (DoLet false false (PVar "allAsked") (EApp (EApp (EVar "kindAsked") (EVar "context")) (EVar "fixAllKind"))) (DoLet false false (PVar "linted") (EMatch (EVar "path") (arm (PCon "Some" (PVar "file")) ((GBool (EBinOp "||" (EVar "quickAsked") (EVar "allAsked")))) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "lintOf") (EVar "kept")) (EVar "snapshot")) (EVar "file")))) (arm PWild () (EVar "None")))) (DoLet false false (PVar "result") (EApp (EApp (EVar "optionOr") (EVar "noLint")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "k")) (EFieldAccess (EVar "k") "klResult"))) (EVar "linted")))) (DoLet false false (PVar "quick") (EMatch (EApp (EApp (EVar "requestSpan") (EVar "snapshot")) (EVar "range")) (arm (PCon "Some" (PVar "span")) ((GBool (EVar "quickAsked"))) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "diagnosticAction") (EVar "snapshot")) (EVar "span"))) (EApp (EApp (EDictApp "flatMap") (EVar "eachPlace")) (EVar "diags"))) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "findingAction") (EVar "snapshot")) (EVar "span"))) (EFieldAccess (EVar "result") "lrFindings")))) (arm PWild () (EListLit)))) (DoLet false false (PVar "all") (EMatch (EVar "path") (arm (PCon "Some" (PVar "file")) ((GBool (EVar "allAsked"))) (EApp (EApp (EApp (EVar "fixAllAction") (EVar "snapshot")) (EVar "file")) (EFieldAccess (EVar "result") "lrFixed"))) (arm PWild () (EListLit)))) (DoExpr (ETuple (EBinOp "++" (EVar "quick") (EDictApp "all")) (EApp (EApp (EMethodRef "orElse") (EVar "linted")) (EVar "kept"))))))
(DTypeSig true "requestSpan" (TyFun (TyCon "SourceSnapshot") (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "SourceSpan")))))
(DFunDef false "requestSpan" ((PCon "SourceSnapshot" PWild PWild PWild PWild (PVar "index")) (PVar "range")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "get") (ELit (LString "start"))) (EVar "range"))) (ELam ((PVar "start")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "get") (ELit (LString "end"))) (EVar "range"))) (ELam ((PVar "end")) (EApp (EApp (EApp (EDictApp "map2") (EVar "SourceSpan")) (EApp (EApp (EVar "lspPositionToOffset") (EMethodRef "index")) (EVar "start"))) (EApp (EApp (EVar "lspPositionToOffset") (EMethodRef "index")) (EVar "end"))))))))
(DTypeSig true "touches" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "SourceSpan") (TyFun (TyCon "Loc") (TyCon "Bool")))))
(DFunDef false "touches" ((PVar "index") (PCon "SourceSpan" (PVar "lo") (PVar "hi")) (PVar "loc")) (EMatch (EApp (EApp (EVar "locSpan") (EMethodRef "index")) (EVar "loc")) (arm (PCon "Some" (PCon "SourceSpan" (PVar "start") (PVar "end"))) () (EBinOp "&&" (EBinOp "<=" (EVar "start") (EVar "hi")) (EBinOp "<=" (EVar "lo") (EVar "end")))) (arm (PCon "None") () (EVar "False"))))
(DTypeSig false "diagnosticAction" (TyFun (TyCon "SourceSnapshot") (TyFun (TyCon "SourceSpan") (TyFun (TyCon "Diag") (TyApp (TyCon "List") (TyCon "Json"))))))
(DFunDef false "diagnosticAction" ((PAs "snapshot" (PCon "SourceSnapshot" PWild PWild PWild PWild (PVar "index"))) (PVar "span") (PAs "diag" (PCon "Diag" PWild PWild PWild (PVar "loc") PWild (PCon "Some" (PCon "Fix" (PVar "fixLoc") (PVar "replacement"))) PWild))) (EIf (EApp (EApp (EDictApp "any") (EApp (EApp (EVar "touches") (EMethodRef "index")) (EVar "span"))) (EBinOp "::" (EVar "fixLoc") (EApp (EMethodRef "toList") (EVar "loc")))) (EBlock (DoLet false false (PVar "title") (EIf (EBinOp "==" (EVar "replacement") (ELit (LString ""))) (ELit (LString "Remove this text")) (EBinOp "++" (ELit (LString "Replace with ")) (EVar "replacement")))) (DoExpr (EApp (EMethodRef "toList") (EApp (EApp (EApp (EApp (EApp (EVar "editAction") (EVar "snapshot")) (EVar "title")) (EVar "quickFixKind")) (EListLit (ETuple (EVar "fixLoc") (EVar "None") (EVar "replacement")))) (EListLit (ETuple (ELit (LString "isPreferred")) (EApp (EVar "JBool") (EVar "True"))) (ETuple (ELit (LString "diagnostics")) (EApp (EVar "jArray") (EListLit (EApp (EApp (EApp (EVar "diagnosticJsonOr") (EMethodRef "index")) (EVar "JNull")) (EVar "diag")))))))))) (EListLit)))
(DFunDef false "diagnosticAction" (PWild PWild PWild) (EListLit))
(DTypeSig false "findingAction" (TyFun (TyCon "SourceSnapshot") (TyFun (TyCon "SourceSpan") (TyFun (TyCon "Finding") (TyApp (TyCon "List") (TyCon "Json"))))))
(DFunDef false "findingAction" ((PAs "snapshot" (PCon "SourceSnapshot" PWild PWild PWild PWild (PVar "index"))) (PVar "span") (PVar "finding")) (EMatch (EApp (EVar "L.findingFixOf") (EVar "finding")) (arm (PCon "Some" (PVar "fix")) () (EBlock (DoLet false false (PVar "edits") (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (ETuple (EFieldAccess (EVar "e") "feSpan") (EVar "None") (EFieldAccess (EVar "e") "feText")))) (EFieldAccess (EVar "fix") "fixEdits"))) (DoLet false false (PVar "places") (EBinOp "++" (EApp (EMethodRef "toList") (EFieldAccess (EVar "finding") "loc")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "feSpan"))) (EFieldAccess (EVar "fix") "fixEdits")))) (DoExpr (EIf (EApp (EApp (EDictApp "any") (EApp (EApp (EVar "touches") (EMethodRef "index")) (EVar "span"))) (EVar "places")) (EApp (EMethodRef "toList") (EApp (EApp (EApp (EApp (EApp (EVar "editAction") (EVar "snapshot")) (EApp (EApp (EApp (EVar "fixTitle") (EFieldAccess (EVar "finding") "rule")) (EFieldAccess (EVar "fix") "fixMessage")) (EFieldAccess (EVar "fix") "fixApplicability"))) (EVar "quickFixKind")) (EVar "edits")) (EListLit (ETuple (ELit (LString "isPreferred")) (EApp (EVar "JBool") (EBinOp "==" (EFieldAccess (EVar "fix") "fixApplicability") (EVar "Safe"))))))) (EListLit))))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "fixTitle" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Applicability") (TyCon "String")))))
(DFunDef false "fixTitle" ((PVar "rule") (PVar "message") (PCon "Safe")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "message"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EVar "rule"))) (ELit (LString ")"))))
(DFunDef false "fixTitle" ((PVar "rule") (PVar "message") (PCon "Unsafe")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "message"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EVar "rule"))) (ELit (LString ", may change behavior)"))))
(DFunDef false "fixTitle" ((PVar "rule") (PVar "message") (PCon "Suggest")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "message"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EVar "rule"))) (ELit (LString ", a suggestion to check)"))))
(DData Private "LintResult" () ((variant "LintResult" (ConNamed (field "lrFindings" (TyApp (TyCon "List") (TyCon "Finding"))) (field "lrFixed" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DTypeSig false "noLint" (TyCon "LintResult"))
(DFunDef false "noLint" () (ERecordCreate "LintResult" ((fa "lrFindings" (EListLit)) (fa "lrFixed" (EVar "None")))))
(DData Abstract "KeptLint" () ((variant "KeptLint" (ConNamed (field "klDocument" (TyCon "SnapshotId")) (field "klSibling" (TyCon "String")) (field "klResult" (TyCon "LintResult"))))) ())
(DTypeSig false "lintOf" (TyFun (TyApp (TyCon "Option") (TyCon "KeptLint")) (TyFun (TyCon "SourceSnapshot") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "KeptLint"))))))
(DFunDef false "lintOf" ((PVar "kept") (PAs "snapshot" (PCon "SourceSnapshot" PWild PWild PWild (PVar "text") PWild)) (PVar "path")) (EBlock (DoLet false false (PVar "sibling") (EApp (EVar "testSiblingSource") (EVar "path"))) (DoExpr (EMatch (EVar "kept") (arm (PCon "Some" (PVar "k")) ((GBool (EBinOp "&&" (EApp (EApp (EVar "matchesSnapshot") (EFieldAccess (EVar "k") "klDocument")) (EVar "snapshot")) (EBinOp "==" (EFieldAccess (EVar "k") "klSibling") (EVar "sibling"))))) (EVar "k")) (arm PWild () (ERecordCreate "KeptLint" ((fa "klDocument" (EApp (EVar "snapshotId") (EVar "snapshot"))) (fa "klSibling" (EVar "sibling")) (fa "klResult" (EApp (EApp (EVar "lintText") (EVar "path")) (EVar "text"))))))))))
(DTypeSig false "lintText" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "LintResult")))))
(DFunDef false "lintText" ((PVar "path") (PVar "text")) (EBlock (DoLet false false (PVar "disabled") (EBinOp "++" (EApp (EApp (EVar "internalDisabledFor") (EVar "False")) (EVar "path")) (EApp (EVar "projectRulesOff") (EVar "path")))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "indexForRun") (EVar "False")) (EListLit)) (EVar "disabled")) (EListLit (EVar "path"))) (arm (PCon "Err" PWild) () (EVar "noLint")) (arm (PCon "Ok" (PVar "idx")) () (EMatch (EApp (EVar "lintParseSource") (EVar "text")) (arm (PCon "Err" PWild) () (EVar "noLint")) (arm (PCon "Ok" (PAs "parsed" (PTuple (PVar "decls") PWild))) () (EBlock (DoLet false false (PVar "findings") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "lintParsedFindings") (EVar "idx")) (EVar "disabled")) (EListLit)) (EListLit)) (EVar "path")) (EVar "text")) (EVar "parsed"))) (DoLet false false (PVar "place") (EApp (EApp (EVar "fixPlaceFor") (EVar "path")) (EVar "decls"))) (DoLet false false (PVar "fixed") (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "fixParsed") (EVar "idx")) (EVar "Safe")) (EListLit)) (EVar "disabled")) (EVar "place")) (EVar "path")) (EVar "text")) (EVar "parsed")) (arm (PCon "Ok" (PVar "run")) () (EBlock (DoLet false false (PTuple (PVar "out") PWild) (EApp (EVar "runParts") (EVar "run"))) (DoExpr (EIf (EBinOp "==" (EVar "out") (EVar "text")) (EVar "None") (EApp (EVar "Some") (EVar "out")))))) (arm (PCon "Err" PWild) () (EVar "None")))) (DoExpr (ERecordCreate "LintResult" ((fa "lrFindings" (EVar "findings")) (fa "lrFixed" (EVar "fixed")))))))))))))
(DTypeSig false "projectRulesOff" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "projectRulesOff" ((PVar "path")) (EMatch (EApp (EVar "findProjectRoot") (EApp (EVar "canonicalOrSelf") (EApp (EApp (EVar "entryDirOf") (EApp (EVar "lintStdlibDir") (ELit LUnit))) (EVar "path")))) (arm (PCon "Some" PWild) () (EListLit)) (arm (PCon "None") () (EBinOp "|>" (EBinOp "|>" (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "meta"))) (EVar "allRules")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "meta"))) (EVar "allProjectRules"))) (EApp (EMethodRef "filter") (EVar "L.needsProjectIndex"))) (EApp (EMethodRef "map") (EVar "ruleMetaName"))))))
(DTypeSig false "fixAllAction" (TyFun (TyCon "SourceSnapshot") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Json")))))))
(DFunDef false "fixAllAction" ((PAs "snapshot" (PCon "SourceSnapshot" PWild PWild PWild (PVar "text") (PVar "index"))) (PVar "path") (PVar "fixedText")) (EBlock (DoLet false false (PVar "end") (EApp (EApp (EVar "offsetToSourcePosition") (EMethodRef "index")) (EApp (EVar "stringLength") (EVar "text")))) (DoExpr (EMatch (ETuple (EVar "fixedText") (EVar "end")) (arm (PTuple (PCon "Some" (PVar "fixed")) (PCon "Some" (PTuple (PVar "line") (PVar "col")))) ((GBool (EApp (EVar "not") (EBinOp "&&" (EApp (EVar "fileExists") (EVar "path")) (EApp (EVar "isSome") (EApp (EVar "pinnedRefusal") (EVar "path"))))))) (EApp (EMethodRef "toList") (EApp (EApp (EApp (EApp (EApp (EVar "editAction") (EVar "snapshot")) (ELit (LString "Apply every safe lint fix"))) (EVar "fixAllKind")) (EListLit (ETuple (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (ELit (LInt 1))) (ELit (LInt 0))) (EVar "line")) (EVar "col")) (EVar "None") (EVar "fixed")))) (EListLit)))) (arm PWild () (EListLit))))))
