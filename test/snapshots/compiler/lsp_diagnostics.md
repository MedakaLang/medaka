# META
source_lines=203
stages=DESUGAR,MARK
# SOURCE
import driver.diag_json.{fixEditsJson}
import driver.diagnostic_value.{
  Diag(..), Places(..), Fix(..), DiagId(..), diagIdText, Severity(..), shownDiag
}
import support.source_index.{
  SourceIndex, sourcePositionToOffset, indexSource, offsetToUtf16Position
}
import tools.lsp_positions.{locToLspRange, jRangeOfLoc}
import tools.source_snapshot.{SourceSnapshot(..), SnapshotId(..), snapshotId}
import tools.source_edits.{SourceEdit(..), validateSourceEdits}
import frontend.syntax_source.{SourceSpan(..)}
import frontend.ast.{Loc(..)}
import frontend.parse_diagnostic.{
  ParseDiagnostic, ParseEdit(..), EditApplicability(..), diagnosticCode,
  diagnosticLoc, diagnosticEdits
}
import json.{Json(..), jObject, jArray}
import string.{contains}
import driver.diagnostics.{Diag, eachPlace}
import tools.syntax_queries.{jRange}

severityCode : Severity -> Int
severityCode SevError = 1
severityCode SevWarning = 2

-- Editors show only `message`, so the help follows it on its own line, unless
-- the message already says it.
lspMessage : String -> Option String -> String
lspMessage msg (Some h)
  | contains h msg = msg
  | otherwise = "\{msg}\nhelp: \{h}"
lspMessage msg None = msg

fields : Json -> Diag -> List (String, Json)
fields range diag = match shownDiag diag
  Diag sev code msg _ help _ _ =>
    [
        ("range", range),
        ("severity", JInt (severityCode sev)),
        ("source", JString "medaka"),
        ("message", JString (lspMessage msg help)),
        ("code", JString (diagIdText code)),
      ]
      ++ (match help
        Some h => [("help", JString h)]
        None => [])

export
diagnosticWithRange : Json -> Diag -> Json
diagnosticWithRange range d = jObject (fields range d)

fixLocs : Fix -> List Loc
fixLocs (Fix loc _) = [loc]
fixLocs (FixEdits _ edits) = map fst edits

-- A fix with any location outside its text is omitted whole: a replacement at
-- a range the text never had edits the wrong text, and half a multi-edit fix
-- applies half a change. The diagnostic itself stays published.
fixField : SourceIndex -> Option Fix -> List (String, Json)
fixField index (Some fix) =
  if all (loc => isSome (locToLspRange index loc)) (fixLocs fix) then
    [("fix", fixJson index fix)]
  else
    []
fixField _ None = []

-- Total only for a fix whose locations all fit: `fixField` checks first.
fixJson : SourceIndex -> Fix -> Json
fixJson index (Fix loc replacement) = jObject [
  ("range", jRangeOfLoc index loc),
  ("replacement", JString replacement),
]
fixJson index (FixEdits applicability edits) =
  fixEditsJson (jRangeOfLoc index) applicability edits

export
diagnosticJsonOr : SourceIndex -> Json -> Diag -> Json
diagnosticJsonOr index fallback (Diag sev code msg loc help fix _) =
  let range = match loc
    Some l => optionOr fallback (locToLspRange index l)
    None => fallback
  let d = Diag sev code msg loc help fix Alone
  jObject (fields range d ++ fixField index fix)

export
snapshotJson : SourceSnapshot -> Json
snapshotJson snapshot = match snapshotId snapshot
  SnapshotId uri generation => jObject [
    ("uri", JString uri),
    ("generation", JInt generation),
  ]

export
parseDiagnosticJson : SourceSnapshot -> Json -> Diag -> ParseDiagnostic -> Json
parseDiagnosticJson snapshot fallback d pd = match snapshot
  SourceSnapshot _ _ _ _ index => match d
    Diag _ code _ loc _ _ _ =>
      let base = diagnosticJsonOr index fallback d
      let matching =
        code == Coded (diagnosticCode pd)
          && (match loc
            Some l =>
              locToLspRange index l == locToLspRange index (diagnosticLoc pd)
            None => False)
      if matching
        && not (isEmpty (parseDiagnosticActions snapshot [pd])) then match base
        JObject fields =>
          jObject (toList fields ++ [("data", snapshotJson snapshot)])
        _ => base
      else
        base

-- The offsets of [loc] in [index]'s text, when the text has that place.
export
locSpan : SourceIndex -> Loc -> Option SourceSpan
locSpan index (Loc _ sl sc el ec) =
  map2
    SourceSpan
    (sourcePositionToOffset index sl sc)
    (sourcePositionToOffset index el ec)

actionForEdit : SourceSnapshot -> ParseEdit -> List Json
actionForEdit snapshot (ParseEdit loc expected replacement applicability)
  | applicability == MachineApplicable =
    toList
      (editAction
        snapshot
        ("Replace with " ++ replacement)
        "quickfix"
        [(loc, Some expected, replacement)]
        [])
  | otherwise = []

-- The code action that makes every one of [edits] in the document [snapshot] is
-- of, or none when one has no place there, two overlap, or the text at one is not
-- the text it expects.  [more] is the action's further fields.
export
editAction : SourceSnapshot ->
  String ->
  String ->
  List (Loc, Option String, String) ->
  List (String, Json) ->
  Option Json
editAction (snapshot@(SourceSnapshot uri version _ _ index)) title kind edits more =
  do
    sources <- traverse (sourceEditOf snapshot) edits
    _ <- okOf (validateSourceEdits snapshot sources)
    let textEdits =
      map
        ((loc, _, replacement) => jObject [
          ("range", jRangeOfLoc index loc),
          ("newText", JString replacement),
        ])
        edits
    let document = jObject [
      ("uri", JString uri),
      ("version", optionOr JNull (map JInt version)),
    ]
    let change =
      jObject [("textDocument", document), ("edits", jArray textEdits)]
    Some
      (jObject
        ([
            ("title", JString title),
            ("kind", JString kind),
            ("edit", jObject [("documentChanges", jArray [change])]),
          ]
          ++ more))

okOf : Result e a -> Option a
okOf (Ok a) = Some a
okOf (Err _) = None

sourceEditOf : SourceSnapshot ->
  (Loc, Option String, String) ->
  Option SourceEdit
sourceEditOf (snapshot@(SourceSnapshot _ _ _ text index)) (loc, expected, replacement) =
  do
    (SourceSpan start end) <- locSpan index loc
    let old = optionOrElse (_ => stringSlice start end text) expected
    Some
      (SourceEdit (snapshotId snapshot) (SourceSpan start end) old replacement)

export
parseDiagnosticActions : SourceSnapshot -> List ParseDiagnostic -> List Json
parseDiagnosticActions snapshot diagnostics =
  flatMap
    (d => flatMap (actionForEdit snapshot) (diagnosticEdits d))
    diagnostics

-- The range of a diagnostic with no place: from the start of the text to its last line.
export
wholeDocRange : String -> Json
wholeDocRange src =
  match offsetToUtf16Position (indexSource src) (stringLength src)
    Some (line, _) => jRange 0 0 line 0
    None => JNull

export
diagsToJson : String -> List Diag -> List Json
diagsToJson src diags =
  let index = indexSource src
  map (diagnosticJsonOr index (wholeDocRange src)) (flatMap eachPlace diags)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "diag_json") ((mem "fixEditsJson" false))))
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "Diag" true) (mem "Places" true) (mem "Fix" true) (mem "DiagId" true) (mem "diagIdText" false) (mem "Severity" true) (mem "shownDiag" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "SourceIndex" false) (mem "sourcePositionToOffset" false) (mem "indexSource" false) (mem "offsetToUtf16Position" false))))
(DUse false (UseGroup ("tools" "lsp_positions") ((mem "locToLspRange" false) (mem "jRangeOfLoc" false))))
(DUse false (UseGroup ("tools" "source_snapshot") ((mem "SourceSnapshot" true) (mem "SnapshotId" true) (mem "snapshotId" false))))
(DUse false (UseGroup ("tools" "source_edits") ((mem "SourceEdit" true) (mem "validateSourceEdits" false))))
(DUse false (UseGroup ("frontend" "syntax_source") ((mem "SourceSpan" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("frontend" "parse_diagnostic") ((mem "ParseDiagnostic" false) (mem "ParseEdit" true) (mem "EditApplicability" true) (mem "diagnosticCode" false) (mem "diagnosticLoc" false) (mem "diagnosticEdits" false))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jObject" false) (mem "jArray" false))))
(DUse false (UseGroup ("string") ((mem "contains" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Diag" false) (mem "eachPlace" false))))
(DUse false (UseGroup ("tools" "syntax_queries") ((mem "jRange" false))))
(DTypeSig false "severityCode" (TyFun (TyCon "Severity") (TyCon "Int")))
(DFunDef false "severityCode" ((PCon "SevError")) (ELit (LInt 1)))
(DFunDef false "severityCode" ((PCon "SevWarning")) (ELit (LInt 2)))
(DTypeSig false "lspMessage" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String"))))
(DFunDef false "lspMessage" ((PVar "msg") (PCon "Some" (PVar "h"))) (EIf (EApp (EApp (EVar "contains") (EVar "h")) (EVar "msg")) (EVar "msg") (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString "\nhelp: "))) (EApp (EVar "$core.display") (EVar "h"))) (ELit (LString ""))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "lspMessage" ((PVar "msg") (PCon "None")) (EVar "msg"))
(DTypeSig false "fields" (TyFun (TyCon "Json") (TyFun (TyCon "Diag") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))))
(DFunDef false "fields" ((PVar "range") (PVar "diag")) (EMatch (EApp (EVar "shownDiag") (EVar "diag")) (arm (PCon "Diag" (PVar "sev") (PVar "code") (PVar "msg") PWild (PVar "help") PWild PWild) () (EBinOp "++" (EListLit (ETuple (ELit (LString "range")) (EVar "range")) (ETuple (ELit (LString "severity")) (EApp (EVar "JInt") (EApp (EVar "severityCode") (EVar "sev")))) (ETuple (ELit (LString "source")) (EApp (EVar "JString") (ELit (LString "medaka")))) (ETuple (ELit (LString "message")) (EApp (EVar "JString") (EApp (EApp (EVar "lspMessage") (EVar "msg")) (EVar "help")))) (ETuple (ELit (LString "code")) (EApp (EVar "JString") (EApp (EVar "diagIdText") (EVar "code"))))) (EMatch (EVar "help") (arm (PCon "Some" (PVar "h")) () (EListLit (ETuple (ELit (LString "help")) (EApp (EVar "JString") (EVar "h"))))) (arm (PCon "None") () (EListLit)))))))
(DTypeSig true "diagnosticWithRange" (TyFun (TyCon "Json") (TyFun (TyCon "Diag") (TyCon "Json"))))
(DFunDef false "diagnosticWithRange" ((PVar "range") (PVar "d")) (EApp (EVar "jObject") (EApp (EApp (EVar "fields") (EVar "range")) (EVar "d"))))
(DTypeSig false "fixLocs" (TyFun (TyCon "Fix") (TyApp (TyCon "List") (TyCon "Loc"))))
(DFunDef false "fixLocs" ((PCon "Fix" (PVar "loc") PWild)) (EListLit (EVar "loc")))
(DFunDef false "fixLocs" ((PCon "FixEdits" PWild (PVar "edits"))) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "edits")))
(DTypeSig false "fixField" (TyFun (TyCon "SourceIndex") (TyFun (TyApp (TyCon "Option") (TyCon "Fix")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))))
(DFunDef false "fixField" ((PVar "index") (PCon "Some" (PVar "fix"))) (EIf (EApp (EApp (EVar "all") (ELam ((PVar "loc")) (EApp (EVar "isSome") (EApp (EApp (EVar "locToLspRange") (EVar "index")) (EVar "loc"))))) (EApp (EVar "fixLocs") (EVar "fix"))) (EListLit (ETuple (ELit (LString "fix")) (EApp (EApp (EVar "fixJson") (EVar "index")) (EVar "fix")))) (EListLit)))
(DFunDef false "fixField" (PWild (PCon "None")) (EListLit))
(DTypeSig false "fixJson" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "Fix") (TyCon "Json"))))
(DFunDef false "fixJson" ((PVar "index") (PCon "Fix" (PVar "loc") (PVar "replacement"))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "range")) (EApp (EApp (EVar "jRangeOfLoc") (EVar "index")) (EVar "loc"))) (ETuple (ELit (LString "replacement")) (EApp (EVar "JString") (EVar "replacement"))))))
(DFunDef false "fixJson" ((PVar "index") (PCon "FixEdits" (PVar "applicability") (PVar "edits"))) (EApp (EApp (EApp (EVar "fixEditsJson") (EApp (EVar "jRangeOfLoc") (EVar "index"))) (EVar "applicability")) (EVar "edits")))
(DTypeSig true "diagnosticJsonOr" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "Json") (TyFun (TyCon "Diag") (TyCon "Json")))))
(DFunDef false "diagnosticJsonOr" ((PVar "index") (PVar "fallback") (PCon "Diag" (PVar "sev") (PVar "code") (PVar "msg") (PVar "loc") (PVar "help") (PVar "fix") PWild)) (EBlock (DoLet false false (PVar "range") (EMatch (EVar "loc") (arm (PCon "Some" (PVar "l")) () (EApp (EApp (EVar "optionOr") (EVar "fallback")) (EApp (EApp (EVar "locToLspRange") (EVar "index")) (EVar "l")))) (arm (PCon "None") () (EVar "fallback")))) (DoLet false false (PVar "d") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Diag") (EVar "sev")) (EVar "code")) (EVar "msg")) (EVar "loc")) (EVar "help")) (EVar "fix")) (EVar "Alone"))) (DoExpr (EApp (EVar "jObject") (EBinOp "++" (EApp (EApp (EVar "fields") (EVar "range")) (EVar "d")) (EApp (EApp (EVar "fixField") (EVar "index")) (EVar "fix")))))))
(DTypeSig true "snapshotJson" (TyFun (TyCon "SourceSnapshot") (TyCon "Json")))
(DFunDef false "snapshotJson" ((PVar "snapshot")) (EMatch (EApp (EVar "snapshotId") (EVar "snapshot")) (arm (PCon "SnapshotId" (PVar "uri") (PVar "generation")) () (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "uri")) (EApp (EVar "JString") (EVar "uri"))) (ETuple (ELit (LString "generation")) (EApp (EVar "JInt") (EVar "generation"))))))))
(DTypeSig true "parseDiagnosticJson" (TyFun (TyCon "SourceSnapshot") (TyFun (TyCon "Json") (TyFun (TyCon "Diag") (TyFun (TyCon "ParseDiagnostic") (TyCon "Json"))))))
(DFunDef false "parseDiagnosticJson" ((PVar "snapshot") (PVar "fallback") (PVar "d") (PVar "pd")) (EMatch (EVar "snapshot") (arm (PCon "SourceSnapshot" PWild PWild PWild PWild (PVar "index")) () (EMatch (EVar "d") (arm (PCon "Diag" PWild (PVar "code") PWild (PVar "loc") PWild PWild PWild) () (EBlock (DoLet false false (PVar "base") (EApp (EApp (EApp (EVar "diagnosticJsonOr") (EVar "index")) (EVar "fallback")) (EVar "d"))) (DoLet false false (PVar "matching") (EBinOp "&&" (EBinOp "==" (EVar "code") (EApp (EVar "Coded") (EApp (EVar "diagnosticCode") (EVar "pd")))) (EMatch (EVar "loc") (arm (PCon "Some" (PVar "l")) () (EBinOp "==" (EApp (EApp (EVar "locToLspRange") (EVar "index")) (EVar "l")) (EApp (EApp (EVar "locToLspRange") (EVar "index")) (EApp (EVar "diagnosticLoc") (EVar "pd"))))) (arm (PCon "None") () (EVar "False"))))) (DoExpr (EIf (EBinOp "&&" (EVar "matching") (EApp (EVar "not") (EApp (EVar "isEmpty") (EApp (EApp (EVar "parseDiagnosticActions") (EVar "snapshot")) (EListLit (EVar "pd")))))) (EMatch (EVar "base") (arm (PCon "JObject" (PVar "fields")) () (EApp (EVar "jObject") (EBinOp "++" (EApp (EVar "toList") (EVar "fields")) (EListLit (ETuple (ELit (LString "data")) (EApp (EVar "snapshotJson") (EVar "snapshot"))))))) (arm PWild () (EVar "base"))) (EVar "base")))))))))
(DTypeSig true "locSpan" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "Loc") (TyApp (TyCon "Option") (TyCon "SourceSpan")))))
(DFunDef false "locSpan" ((PVar "index") (PCon "Loc" PWild (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec"))) (EApp (EApp (EApp (EVar "map2") (EVar "SourceSpan")) (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EVar "index")) (EVar "sl")) (EVar "sc"))) (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EVar "index")) (EVar "el")) (EVar "ec"))))
(DTypeSig false "actionForEdit" (TyFun (TyCon "SourceSnapshot") (TyFun (TyCon "ParseEdit") (TyApp (TyCon "List") (TyCon "Json")))))
(DFunDef false "actionForEdit" ((PVar "snapshot") (PCon "ParseEdit" (PVar "loc") (PVar "expected") (PVar "replacement") (PVar "applicability"))) (EIf (EBinOp "==" (EVar "applicability") (EVar "MachineApplicable")) (EApp (EVar "toList") (EApp (EApp (EApp (EApp (EApp (EVar "editAction") (EVar "snapshot")) (EBinOp "++" (ELit (LString "Replace with ")) (EVar "replacement"))) (ELit (LString "quickfix"))) (EListLit (ETuple (EVar "loc") (EApp (EVar "Some") (EVar "expected")) (EVar "replacement")))) (EListLit))) (EIf (EVar "otherwise") (EListLit) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "editAction" (TyFun (TyCon "SourceSnapshot") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Loc") (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyApp (TyCon "Option") (TyCon "Json"))))))))
(DFunDef false "editAction" ((PAs "snapshot" (PCon "SourceSnapshot" (PVar "uri") (PVar "version") PWild PWild (PVar "index"))) (PVar "title") (PVar "kind") (PVar "edits") (PVar "more")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "traverse") (EApp (EVar "sourceEditOf") (EVar "snapshot"))) (EVar "edits"))) (ELam ((PVar "sources")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "okOf") (EApp (EApp (EVar "validateSourceEdits") (EVar "snapshot")) (EVar "sources")))) (ELam (PWild) (ELet false (PVar "textEdits") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "loc") PWild (PVar "replacement"))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "range")) (EApp (EApp (EVar "jRangeOfLoc") (EVar "index")) (EVar "loc"))) (ETuple (ELit (LString "newText")) (EApp (EVar "JString") (EVar "replacement"))))))) (EVar "edits")) (ELet false (PVar "document") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "uri")) (EApp (EVar "JString") (EVar "uri"))) (ETuple (ELit (LString "version")) (EApp (EApp (EVar "optionOr") (EVar "JNull")) (EApp (EApp (EVar "map") (EVar "JInt")) (EVar "version")))))) (ELet false (PVar "change") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "textDocument")) (EVar "document")) (ETuple (ELit (LString "edits")) (EApp (EVar "jArray") (EVar "textEdits"))))) (EApp (EVar "Some") (EApp (EVar "jObject") (EBinOp "++" (EListLit (ETuple (ELit (LString "title")) (EApp (EVar "JString") (EVar "title"))) (ETuple (ELit (LString "kind")) (EApp (EVar "JString") (EVar "kind"))) (ETuple (ELit (LString "edit")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "documentChanges")) (EApp (EVar "jArray") (EListLit (EVar "change")))))))) (EVar "more"))))))))))))
(DTypeSig false "okOf" (TyFun (TyApp (TyApp (TyCon "Result") (TyVar "e")) (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a"))))
(DFunDef false "okOf" ((PCon "Ok" (PVar "a"))) (EApp (EVar "Some") (EVar "a")))
(DFunDef false "okOf" ((PCon "Err" PWild)) (EVar "None"))
(DTypeSig false "sourceEditOf" (TyFun (TyCon "SourceSnapshot") (TyFun (TyTuple (TyCon "Loc") (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String")) (TyApp (TyCon "Option") (TyCon "SourceEdit")))))
(DFunDef false "sourceEditOf" ((PAs "snapshot" (PCon "SourceSnapshot" PWild PWild PWild (PVar "text") (PVar "index"))) (PTuple (PVar "loc") (PVar "expected") (PVar "replacement"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "locSpan") (EVar "index")) (EVar "loc"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PCon "SourceSpan" (PVar "start") (PVar "end")) () (ELet false (PVar "old") (EApp (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EApp (EApp (EVar "stringSlice") (EVar "start")) (EVar "end")) (EVar "text")))) (EVar "expected")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "SourceEdit") (EApp (EVar "snapshotId") (EVar "snapshot"))) (EApp (EApp (EVar "SourceSpan") (EVar "start")) (EVar "end"))) (EVar "old")) (EVar "replacement")))))))))
(DTypeSig true "parseDiagnosticActions" (TyFun (TyCon "SourceSnapshot") (TyFun (TyApp (TyCon "List") (TyCon "ParseDiagnostic")) (TyApp (TyCon "List") (TyCon "Json")))))
(DFunDef false "parseDiagnosticActions" ((PVar "snapshot") (PVar "diagnostics")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "d")) (EApp (EApp (EVar "flatMap") (EApp (EVar "actionForEdit") (EVar "snapshot"))) (EApp (EVar "diagnosticEdits") (EVar "d"))))) (EVar "diagnostics")))
(DTypeSig true "wholeDocRange" (TyFun (TyCon "String") (TyCon "Json")))
(DFunDef false "wholeDocRange" ((PVar "src")) (EMatch (EApp (EApp (EVar "offsetToUtf16Position") (EApp (EVar "indexSource") (EVar "src"))) (EApp (EVar "stringLength") (EVar "src"))) (arm (PCon "Some" (PTuple (PVar "line") PWild)) () (EApp (EApp (EApp (EApp (EVar "jRange") (ELit (LInt 0))) (ELit (LInt 0))) (EVar "line")) (ELit (LInt 0)))) (arm (PCon "None") () (EVar "JNull"))))
(DTypeSig true "diagsToJson" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyApp (TyCon "List") (TyCon "Json")))))
(DFunDef false "diagsToJson" ((PVar "src") (PVar "diags")) (EBlock (DoLet false false (PVar "index") (EApp (EVar "indexSource") (EVar "src"))) (DoExpr (EApp (EApp (EVar "map") (EApp (EApp (EVar "diagnosticJsonOr") (EVar "index")) (EApp (EVar "wholeDocRange") (EVar "src")))) (EApp (EApp (EVar "flatMap") (EVar "eachPlace")) (EVar "diags"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "diag_json") ((mem "fixEditsJson" false))))
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "Diag" true) (mem "Places" true) (mem "Fix" true) (mem "DiagId" true) (mem "diagIdText" false) (mem "Severity" true) (mem "shownDiag" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "SourceIndex" false) (mem "sourcePositionToOffset" false) (mem "indexSource" false) (mem "offsetToUtf16Position" false))))
(DUse false (UseGroup ("tools" "lsp_positions") ((mem "locToLspRange" false) (mem "jRangeOfLoc" false))))
(DUse false (UseGroup ("tools" "source_snapshot") ((mem "SourceSnapshot" true) (mem "SnapshotId" true) (mem "snapshotId" false))))
(DUse false (UseGroup ("tools" "source_edits") ((mem "SourceEdit" true) (mem "validateSourceEdits" false))))
(DUse false (UseGroup ("frontend" "syntax_source") ((mem "SourceSpan" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("frontend" "parse_diagnostic") ((mem "ParseDiagnostic" false) (mem "ParseEdit" true) (mem "EditApplicability" true) (mem "diagnosticCode" false) (mem "diagnosticLoc" false) (mem "diagnosticEdits" false))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jObject" false) (mem "jArray" false))))
(DUse false (UseGroup ("string") ((mem "contains" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Diag" false) (mem "eachPlace" false))))
(DUse false (UseGroup ("tools" "syntax_queries") ((mem "jRange" false))))
(DTypeSig false "severityCode" (TyFun (TyCon "Severity") (TyCon "Int")))
(DFunDef false "severityCode" ((PCon "SevError")) (ELit (LInt 1)))
(DFunDef false "severityCode" ((PCon "SevWarning")) (ELit (LInt 2)))
(DTypeSig false "lspMessage" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String"))))
(DFunDef false "lspMessage" ((PVar "msg") (PCon "Some" (PVar "h"))) (EIf (EApp (EApp (EVar "contains") (EVar "h")) (EVar "msg")) (EVar "msg") (EIf (EVar "otherwise") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString "\nhelp: "))) (EApp (EVar "$core.display") (EVar "h"))) (ELit (LString ""))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "lspMessage" ((PVar "msg") (PCon "None")) (EVar "msg"))
(DTypeSig false "fields" (TyFun (TyCon "Json") (TyFun (TyCon "Diag") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))))
(DFunDef false "fields" ((PVar "range") (PVar "diag")) (EMatch (EApp (EVar "shownDiag") (EVar "diag")) (arm (PCon "Diag" (PVar "sev") (PVar "code") (PVar "msg") PWild (PVar "help") PWild PWild) () (EBinOp "++" (EListLit (ETuple (ELit (LString "range")) (EVar "range")) (ETuple (ELit (LString "severity")) (EApp (EVar "JInt") (EApp (EVar "severityCode") (EVar "sev")))) (ETuple (ELit (LString "source")) (EApp (EVar "JString") (ELit (LString "medaka")))) (ETuple (ELit (LString "message")) (EApp (EVar "JString") (EApp (EApp (EVar "lspMessage") (EVar "msg")) (EVar "help")))) (ETuple (ELit (LString "code")) (EApp (EVar "JString") (EApp (EVar "diagIdText") (EVar "code"))))) (EMatch (EVar "help") (arm (PCon "Some" (PVar "h")) () (EListLit (ETuple (ELit (LString "help")) (EApp (EVar "JString") (EVar "h"))))) (arm (PCon "None") () (EListLit)))))))
(DTypeSig true "diagnosticWithRange" (TyFun (TyCon "Json") (TyFun (TyCon "Diag") (TyCon "Json"))))
(DFunDef false "diagnosticWithRange" ((PVar "range") (PVar "d")) (EApp (EVar "jObject") (EApp (EApp (EVar "fields") (EVar "range")) (EVar "d"))))
(DTypeSig false "fixLocs" (TyFun (TyCon "Fix") (TyApp (TyCon "List") (TyCon "Loc"))))
(DFunDef false "fixLocs" ((PCon "Fix" (PVar "loc") PWild)) (EListLit (EVar "loc")))
(DFunDef false "fixLocs" ((PCon "FixEdits" PWild (PVar "edits"))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "edits")))
(DTypeSig false "fixField" (TyFun (TyCon "SourceIndex") (TyFun (TyApp (TyCon "Option") (TyCon "Fix")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))))
(DFunDef false "fixField" ((PVar "index") (PCon "Some" (PVar "fix"))) (EIf (EApp (EApp (EDictApp "all") (ELam ((PVar "loc")) (EApp (EVar "isSome") (EApp (EApp (EVar "locToLspRange") (EMethodRef "index")) (EVar "loc"))))) (EApp (EVar "fixLocs") (EVar "fix"))) (EListLit (ETuple (ELit (LString "fix")) (EApp (EApp (EVar "fixJson") (EMethodRef "index")) (EVar "fix")))) (EListLit)))
(DFunDef false "fixField" (PWild (PCon "None")) (EListLit))
(DTypeSig false "fixJson" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "Fix") (TyCon "Json"))))
(DFunDef false "fixJson" ((PVar "index") (PCon "Fix" (PVar "loc") (PVar "replacement"))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "range")) (EApp (EApp (EVar "jRangeOfLoc") (EMethodRef "index")) (EVar "loc"))) (ETuple (ELit (LString "replacement")) (EApp (EVar "JString") (EVar "replacement"))))))
(DFunDef false "fixJson" ((PVar "index") (PCon "FixEdits" (PVar "applicability") (PVar "edits"))) (EApp (EApp (EApp (EVar "fixEditsJson") (EApp (EVar "jRangeOfLoc") (EMethodRef "index"))) (EVar "applicability")) (EVar "edits")))
(DTypeSig true "diagnosticJsonOr" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "Json") (TyFun (TyCon "Diag") (TyCon "Json")))))
(DFunDef false "diagnosticJsonOr" ((PVar "index") (PVar "fallback") (PCon "Diag" (PVar "sev") (PVar "code") (PVar "msg") (PVar "loc") (PVar "help") (PVar "fix") PWild)) (EBlock (DoLet false false (PVar "range") (EMatch (EVar "loc") (arm (PCon "Some" (PVar "l")) () (EApp (EApp (EVar "optionOr") (EVar "fallback")) (EApp (EApp (EVar "locToLspRange") (EMethodRef "index")) (EVar "l")))) (arm (PCon "None") () (EVar "fallback")))) (DoLet false false (PVar "d") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Diag") (EVar "sev")) (EVar "code")) (EVar "msg")) (EVar "loc")) (EVar "help")) (EVar "fix")) (EVar "Alone"))) (DoExpr (EApp (EVar "jObject") (EBinOp "++" (EApp (EApp (EVar "fields") (EVar "range")) (EVar "d")) (EApp (EApp (EVar "fixField") (EMethodRef "index")) (EVar "fix")))))))
(DTypeSig true "snapshotJson" (TyFun (TyCon "SourceSnapshot") (TyCon "Json")))
(DFunDef false "snapshotJson" ((PVar "snapshot")) (EMatch (EApp (EVar "snapshotId") (EVar "snapshot")) (arm (PCon "SnapshotId" (PVar "uri") (PVar "generation")) () (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "uri")) (EApp (EVar "JString") (EVar "uri"))) (ETuple (ELit (LString "generation")) (EApp (EVar "JInt") (EVar "generation"))))))))
(DTypeSig true "parseDiagnosticJson" (TyFun (TyCon "SourceSnapshot") (TyFun (TyCon "Json") (TyFun (TyCon "Diag") (TyFun (TyCon "ParseDiagnostic") (TyCon "Json"))))))
(DFunDef false "parseDiagnosticJson" ((PVar "snapshot") (PVar "fallback") (PVar "d") (PVar "pd")) (EMatch (EVar "snapshot") (arm (PCon "SourceSnapshot" PWild PWild PWild PWild (PVar "index")) () (EMatch (EVar "d") (arm (PCon "Diag" PWild (PVar "code") PWild (PVar "loc") PWild PWild PWild) () (EBlock (DoLet false false (PVar "base") (EApp (EApp (EApp (EVar "diagnosticJsonOr") (EMethodRef "index")) (EVar "fallback")) (EVar "d"))) (DoLet false false (PVar "matching") (EBinOp "&&" (EBinOp "==" (EVar "code") (EApp (EVar "Coded") (EApp (EVar "diagnosticCode") (EVar "pd")))) (EMatch (EVar "loc") (arm (PCon "Some" (PVar "l")) () (EBinOp "==" (EApp (EApp (EVar "locToLspRange") (EMethodRef "index")) (EVar "l")) (EApp (EApp (EVar "locToLspRange") (EMethodRef "index")) (EApp (EVar "diagnosticLoc") (EVar "pd"))))) (arm (PCon "None") () (EVar "False"))))) (DoExpr (EIf (EBinOp "&&" (EVar "matching") (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EApp (EApp (EVar "parseDiagnosticActions") (EVar "snapshot")) (EListLit (EVar "pd")))))) (EMatch (EVar "base") (arm (PCon "JObject" (PVar "fields")) () (EApp (EVar "jObject") (EBinOp "++" (EApp (EMethodRef "toList") (EVar "fields")) (EListLit (ETuple (ELit (LString "data")) (EApp (EVar "snapshotJson") (EVar "snapshot"))))))) (arm PWild () (EVar "base"))) (EVar "base")))))))))
(DTypeSig true "locSpan" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "Loc") (TyApp (TyCon "Option") (TyCon "SourceSpan")))))
(DFunDef false "locSpan" ((PVar "index") (PCon "Loc" PWild (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec"))) (EApp (EApp (EApp (EDictApp "map2") (EVar "SourceSpan")) (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EMethodRef "index")) (EVar "sl")) (EVar "sc"))) (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EMethodRef "index")) (EVar "el")) (EVar "ec"))))
(DTypeSig false "actionForEdit" (TyFun (TyCon "SourceSnapshot") (TyFun (TyCon "ParseEdit") (TyApp (TyCon "List") (TyCon "Json")))))
(DFunDef false "actionForEdit" ((PVar "snapshot") (PCon "ParseEdit" (PVar "loc") (PVar "expected") (PVar "replacement") (PVar "applicability"))) (EIf (EBinOp "==" (EVar "applicability") (EVar "MachineApplicable")) (EApp (EMethodRef "toList") (EApp (EApp (EApp (EApp (EApp (EVar "editAction") (EVar "snapshot")) (EBinOp "++" (ELit (LString "Replace with ")) (EVar "replacement"))) (ELit (LString "quickfix"))) (EListLit (ETuple (EVar "loc") (EApp (EVar "Some") (EVar "expected")) (EVar "replacement")))) (EListLit))) (EIf (EVar "otherwise") (EListLit) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "editAction" (TyFun (TyCon "SourceSnapshot") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Loc") (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyApp (TyCon "Option") (TyCon "Json"))))))))
(DFunDef false "editAction" ((PAs "snapshot" (PCon "SourceSnapshot" (PVar "uri") (PVar "version") PWild PWild (PVar "index"))) (PVar "title") (PVar "kind") (PVar "edits") (PVar "more")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EMethodRef "traverse") (EApp (EVar "sourceEditOf") (EVar "snapshot"))) (EVar "edits"))) (ELam ((PVar "sources")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "okOf") (EApp (EApp (EVar "validateSourceEdits") (EVar "snapshot")) (EVar "sources")))) (ELam (PWild) (ELet false (PVar "textEdits") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "loc") PWild (PVar "replacement"))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "range")) (EApp (EApp (EVar "jRangeOfLoc") (EMethodRef "index")) (EVar "loc"))) (ETuple (ELit (LString "newText")) (EApp (EVar "JString") (EVar "replacement"))))))) (EVar "edits")) (ELet false (PVar "document") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "uri")) (EApp (EVar "JString") (EVar "uri"))) (ETuple (ELit (LString "version")) (EApp (EApp (EVar "optionOr") (EVar "JNull")) (EApp (EApp (EMethodRef "map") (EVar "JInt")) (EVar "version")))))) (ELet false (PVar "change") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "textDocument")) (EVar "document")) (ETuple (ELit (LString "edits")) (EApp (EVar "jArray") (EVar "textEdits"))))) (EApp (EVar "Some") (EApp (EVar "jObject") (EBinOp "++" (EListLit (ETuple (ELit (LString "title")) (EApp (EVar "JString") (EVar "title"))) (ETuple (ELit (LString "kind")) (EApp (EVar "JString") (EVar "kind"))) (ETuple (ELit (LString "edit")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "documentChanges")) (EApp (EVar "jArray") (EListLit (EVar "change")))))))) (EVar "more"))))))))))))
(DTypeSig false "okOf" (TyFun (TyApp (TyApp (TyCon "Result") (TyVar "e")) (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a"))))
(DFunDef false "okOf" ((PCon "Ok" (PVar "a"))) (EApp (EVar "Some") (EVar "a")))
(DFunDef false "okOf" ((PCon "Err" PWild)) (EVar "None"))
(DTypeSig false "sourceEditOf" (TyFun (TyCon "SourceSnapshot") (TyFun (TyTuple (TyCon "Loc") (TyApp (TyCon "Option") (TyCon "String")) (TyCon "String")) (TyApp (TyCon "Option") (TyCon "SourceEdit")))))
(DFunDef false "sourceEditOf" ((PAs "snapshot" (PCon "SourceSnapshot" PWild PWild PWild (PVar "text") (PVar "index"))) (PTuple (PVar "loc") (PVar "expected") (PVar "replacement"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "locSpan") (EMethodRef "index")) (EVar "loc"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PCon "SourceSpan" (PVar "start") (PVar "end")) () (ELet false (PVar "old") (EApp (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EApp (EApp (EVar "stringSlice") (EVar "start")) (EVar "end")) (EVar "text")))) (EVar "expected")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "SourceEdit") (EApp (EVar "snapshotId") (EVar "snapshot"))) (EApp (EApp (EVar "SourceSpan") (EVar "start")) (EVar "end"))) (EVar "old")) (EVar "replacement")))))))))
(DTypeSig true "parseDiagnosticActions" (TyFun (TyCon "SourceSnapshot") (TyFun (TyApp (TyCon "List") (TyCon "ParseDiagnostic")) (TyApp (TyCon "List") (TyCon "Json")))))
(DFunDef false "parseDiagnosticActions" ((PVar "snapshot") (PVar "diagnostics")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "d")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "actionForEdit") (EVar "snapshot"))) (EApp (EVar "diagnosticEdits") (EVar "d"))))) (EVar "diagnostics")))
(DTypeSig true "wholeDocRange" (TyFun (TyCon "String") (TyCon "Json")))
(DFunDef false "wholeDocRange" ((PVar "src")) (EMatch (EApp (EApp (EVar "offsetToUtf16Position") (EApp (EVar "indexSource") (EVar "src"))) (EApp (EVar "stringLength") (EVar "src"))) (arm (PCon "Some" (PTuple (PVar "line") PWild)) () (EApp (EApp (EApp (EApp (EVar "jRange") (ELit (LInt 0))) (ELit (LInt 0))) (EVar "line")) (ELit (LInt 0)))) (arm (PCon "None") () (EVar "JNull"))))
(DTypeSig true "diagsToJson" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyApp (TyCon "List") (TyCon "Json")))))
(DFunDef false "diagsToJson" ((PVar "src") (PVar "diags")) (EBlock (DoLet false false (PVar "index") (EApp (EVar "indexSource") (EVar "src"))) (DoExpr (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "diagnosticJsonOr") (EMethodRef "index")) (EApp (EVar "wholeDocRange") (EVar "src")))) (EApp (EApp (EDictApp "flatMap") (EVar "eachPlace")) (EVar "diags"))))))
