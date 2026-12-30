# META
source_lines=222
stages=DESUGAR,MARK
# SOURCE
-- compiler/driver/diag_json.mdk — diagnostics as JSON: one diagnostic, one file's, and the
-- `{"files":[…]}` envelope that `check --json`, `run --json`, the MCP server and the
-- playground answer with.

import json.{Json(..), jObject, render}
import driver.diagnostic_value.{
  Severity(..), Fix(..), Diag(..), diagIdText, diagKind, eachPlace, repeatOf,
  shownDiag
}
import support.source_index.{
  SourceIndex, indexSource, sourcePositionToOffset, offsetToUtf16Position
}
import frontend.ast.{Decl(..), Loc(..)}
import backend.llvm_symbols as LlvmSymbols

-- ── the JSON of a check ─────────────────────────────────────────────────────
-- `medaka check --json`, `medaka mcp` and the playground print it.  Keys are in
-- alphabetical order:
--   file entry:   file, diagnostics
--   diagnostic:   message, range, severity, source
--   range:        end, start
--   position:     character, line

-- Build a 0-based LSP Position JSON: { "character": ch, "line": line }
-- (alphabetical: character < line)
export
cjPosition : Int -> Int -> Json
cjPosition line ch = jObject [("character", JInt ch), ("line", JInt line)]

-- Build an LSP Range JSON: { "end": ..., "start": ... }
-- (alphabetical: end < start)
export
cjRange : Int -> Int -> Int -> Int -> Json
cjRange sl sc el ec =
  jObject [("end", cjPosition el ec), ("start", cjPosition sl sc)]

-- Map an Option Loc to a range JSON (mirror of rangeOfLoc in lsp.mdk).
-- A `None` loc (a genuinely unlocated diagnostic — e.g. R-MODULE-LOAD, or any
-- span-less resolve / build-phase error) renders `null`, NOT a fabricated {0,0}
-- range: {0,0} is a real position on source line 1 that a reader/editor would
-- trust, so consumers must be able to tell "unlocated" from a diagnostic that
-- genuinely sits at 0,0. This mirrors the human path's `<unknown location>`.
-- The key is present with a null value (not omitted) so consumers distinguish
-- "unlocated" from "field missing". See the Diag JSON contract in
-- compiler/DIAGNOSTIC-CODES-DESIGN.md.
export
cjRangeOfLoc : String -> Option Loc -> Json
cjRangeOfLoc src loc = cjRangeOfLocIn (sourceIndexOf src) loc

-- The line index of [src], `None` for the empty source a caller passes when it
-- has none.  A file's diagnostics share one index: building it is a scan of the
-- whole source.
sourceIndexOf : String -> Option SourceIndex
sourceIndexOf "" = None
sourceIndexOf src = Some (indexSource src)

cjRangeOfLocIn : Option SourceIndex -> Option Loc -> Json
cjRangeOfLocIn None (Some (Loc _ sl sc el ec)) = cjRange (sl - 1) sc (el - 1) ec
cjRangeOfLocIn (Some index) (Some (Loc _ sl sc el ec)) =
  let positions = do
    start <- sourcePositionToOffset index sl sc
    end <- sourcePositionToOffset index el ec
    (a, b) <- offsetToUtf16Position index start
    (c, d) <- offsetToUtf16Position index end
    Some (cjRange a b c d)
  optionOr JNull positions
cjRangeOfLocIn _ None = JNull

-- Severity code: Error=1, Warning=2.
cjSevCode : Severity -> Int
cjSevCode SevError = 1
cjSevCode _ = 2

-- Build one diagnostic JSON object with alphabetical field order:
-- { "code": ..., "kind": ..., "message": ..., "range": ..., "severity": ...,
--   "source": "medaka" }.  Stage 1 (DIAGNOSTIC-CODES-DESIGN): every diagnostic
-- (error OR warning) now carries its stable `code` + derived `kind`, a bare
-- `message`, and its REAL loc-derived range.  Warnings are rendered exactly like
-- errors — the old oracle-compat special arm (which baked "path:L:C: Warning:"
-- into the message and emitted a {0,0} dummy range) is gone, so a non-exhaustive
-- match warning now reports a real span.  `path` is unused (kept for the caller's
-- uniform call shape).
-- Stage 2: a single optional JSON field — `[]` when absent so the key is omitted
-- entirely (keeps every non-suggestion diagnostic's JSON byte-identical to Stage 1).
export
optField : String -> Option Json -> List (String, Json)
optField k (Some v) = [(k, v)]
optField _ None = []

-- Render a machine-applicable Fix as { "range": {...}, "replacement": "..." },
-- the range covering exactly the span to overwrite (mirrors the LSP text edit).
export
cjFixJson : Fix -> Json
cjFixJson = cjFixJsonWithSource ""

cjFixJsonWithSource : String -> Fix -> Json
cjFixJsonWithSource src = cjFixJsonIn (sourceIndexOf src)

cjFixJsonIn : Option SourceIndex -> Fix -> Json
cjFixJsonIn index (Fix loc repl) = jObject [
  ("range", cjRangeOfLocIn index (Some loc)),
  ("replacement", JString repl),
]
cjFixJsonIn index (FixEdits applicability edits) =
  fixEditsJson (loc => cjRangeOfLocIn index (Some loc)) applicability edits

-- The `{applicability, edits}` object of a span-edit fix, each edit's range
-- rendered by `rangeOf`: the CLI and the language server differ only there.
export
fixEditsJson : (Loc -> Json) -> String -> List (Loc, String) -> Json
fixEditsJson rangeOf applicability edits = jObject [
  ("applicability", JString applicability),
  (
    "edits",
    JArray
      (arrayFromList
        (map
          ((loc, repl) => jObject [
            ("range", rangeOf loc),
            ("replacement", JString repl),
          ])
          edits)),
  ),
]

export
cjDiagnostic : String -> String -> Diag -> Json
cjDiagnostic _ src diag = cjDiagnosticIn (indexFor src [diag]) diag

-- The index [src] needs for [diags]: only a located range or a fix is
-- rendered through it, so a diagnostic with neither costs no scan.
indexFor : String -> List Diag -> Option SourceIndex
indexFor src diags =
  if any needsSourceIndex diags then sourceIndexOf src else None

needsSourceIndex : Diag -> Bool
needsSourceIndex (Diag _ _ _ loc _ fix _) = isSome loc || isSome fix

-- Every place of the mistake [diag] reports.
cjDiagnosticsIn : Option SourceIndex -> Diag -> List Json
cjDiagnosticsIn index diag = map (cjDiagnosticIn index) (eachPlace diag)

cjDiagnosticIn : Option SourceIndex -> Diag -> Json
cjDiagnosticIn index diag = match shownDiag diag
  d@(Diag sev code msg loc help fix _) =>
    jObject
      ([("code", JString (diagIdText code))]
        ++ optField "fix" (map (cjFixJsonIn index) fix)
        ++ optField "help" (map JString help)
        ++ [
          ("kind", JString (diagKind sev code)),
          ("message", JString msg),
          ("range", cjRangeOfLocIn index loc),
        ]
        ++ optField "repeatOf" (map (cjRangeOfLocIn index << Some) (repeatOf d))
        ++ [
          ("severity", JInt (cjSevCode sev)),
          ("source", JString "medaka"),
        ])

-- Build the per-file entry: { "file": path, "diagnostics": [...] }.
-- `diags` is the List Diag from analyzeProject.  A mistake that shows at several places
-- has an entry for each, so that a reader can mark or edit them all; every entry but the
-- first has a `repeatOf`, the range of the first, and is no further mistake.
export
cjFileEntry : String -> String -> List Diag -> Json
cjFileEntry path src diags =
  let index = indexFor src diags
  jObject [
    ("file", JString path),
    (
      "diagnostics",
      JArray (arrayFromList (flatMap (cjDiagnosticsIn index) diags)),
    ),
  ]

export
cjTriple : (String, String, List Diag) -> Json
cjTriple (path, src, diags) = cjFileEntry path src diags

-- Serialize the analyzeProject result as the top-level JSON object:
-- { "files": [ { "file": ..., "diagnostics": [...] }, ... ] }
export
cjAllToJson : List (String, String, List Diag) -> String
cjAllToJson triples = cjAllToJsonWith [] triples

-- `cjAllToJson` plus caller-supplied top-level fields, appended AFTER "files"
-- so the schema every existing consumer reads is unchanged and the extras are
-- purely additive.  C4 (docs/ops/CLI-CONFORMANCE.md §4): `medaka run --json`'s
-- machine channel is STDERR (its stdout belongs to the user program), which it
-- shares with two human-readable writers — `MEDAKA_PERF=1`'s `[perf]` lines and
-- the `[B-STDERR]` staleness warning.  Those writers are ROUTED INTO this
-- envelope, never silenced: suppressing the staleness warning under `--json`
-- would make a stale binary invisible to every machine consumer, which is a
-- severity INCREASE ([W-QUIETER]), not a fix.  Same shape as `noticedResult`
-- (compiler/tools/mcp.mdk), which already splices a "staleBinary" field onto an
-- MCP tool result rather than inventing a second channel.
export
cjAllToJsonWith : List (String, Json) ->
  List (String, String, List Diag) ->
  String
cjAllToJsonWith extra triples =
  render
    (jObject
      ([("files", JArray (arrayFromList (map cjTriple triples)))] ++ extra))

-- Adds [extra] to the diagnostics of the file [path], which has a bucket even when
-- it is clean (`seedAll`), so that no file has two entries.  A path with no bucket
-- leaves the list as it is.  `driver/front_gate.envelopeWithNotes` does the same to
-- the envelope an emitter child wrote.
export
cjFoldIntoFile : String ->
  List Diag ->
  List (String, String, List Diag) ->
  List (String, String, List Diag)
cjFoldIntoFile _ [] triples0 = triples0
cjFoldIntoFile path extra triples0 = go triples0
  where
    go [] = []
    go ((p, s, ds) :: rest)
      | p == path = (p, s, ds ++ extra) :: rest
      | otherwise = (p, s, ds) :: go rest
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jObject" false) (mem "render" false))))
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "Severity" true) (mem "Fix" true) (mem "Diag" true) (mem "diagIdText" false) (mem "diagKind" false) (mem "eachPlace" false) (mem "repeatOf" false) (mem "shownDiag" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "SourceIndex" false) (mem "indexSource" false) (mem "sourcePositionToOffset" false) (mem "offsetToUtf16Position" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Loc" true))))
(DUse false (UseAlias ("backend" "llvm_symbols") "LlvmSymbols"))
(DTypeSig true "cjPosition" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Json"))))
(DFunDef false "cjPosition" ((PVar "line") (PVar "ch")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "character")) (EApp (EVar "JInt") (EVar "ch"))) (ETuple (ELit (LString "line")) (EApp (EVar "JInt") (EVar "line"))))))
(DTypeSig true "cjRange" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Json"))))))
(DFunDef false "cjRange" ((PVar "sl") (PVar "sc") (PVar "el") (PVar "ec")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "end")) (EApp (EApp (EVar "cjPosition") (EVar "el")) (EVar "ec"))) (ETuple (ELit (LString "start")) (EApp (EApp (EVar "cjPosition") (EVar "sl")) (EVar "sc"))))))
(DTypeSig true "cjRangeOfLoc" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Json"))))
(DFunDef false "cjRangeOfLoc" ((PVar "src") (PVar "loc")) (EApp (EApp (EVar "cjRangeOfLocIn") (EApp (EVar "sourceIndexOf") (EVar "src"))) (EVar "loc")))
(DTypeSig false "sourceIndexOf" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "SourceIndex"))))
(DFunDef false "sourceIndexOf" ((PLit (LString ""))) (EVar "None"))
(DFunDef false "sourceIndexOf" ((PVar "src")) (EApp (EVar "Some") (EApp (EVar "indexSource") (EVar "src"))))
(DTypeSig false "cjRangeOfLocIn" (TyFun (TyApp (TyCon "Option") (TyCon "SourceIndex")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Json"))))
(DFunDef false "cjRangeOfLocIn" ((PCon "None") (PCon "Some" (PCon "Loc" PWild (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec")))) (EApp (EApp (EApp (EApp (EVar "cjRange") (EBinOp "-" (EVar "sl") (ELit (LInt 1)))) (EVar "sc")) (EBinOp "-" (EVar "el") (ELit (LInt 1)))) (EVar "ec")))
(DFunDef false "cjRangeOfLocIn" ((PCon "Some" (PVar "index")) (PCon "Some" (PCon "Loc" PWild (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec")))) (EBlock (DoLet false false (PVar "positions") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EVar "index")) (EVar "sl")) (EVar "sc"))) (ELam ((PVar "start")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EVar "index")) (EVar "el")) (EVar "ec"))) (ELam ((PVar "end")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "offsetToUtf16Position") (EVar "index")) (EVar "start"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "a") (PVar "b")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "offsetToUtf16Position") (EVar "index")) (EVar "end"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "c") (PVar "d")) () (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "cjRange") (EVar "a")) (EVar "b")) (EVar "c")) (EVar "d")))))))))))))))) (DoExpr (EApp (EApp (EVar "optionOr") (EVar "JNull")) (EVar "positions")))))
(DFunDef false "cjRangeOfLocIn" (PWild (PCon "None")) (EVar "JNull"))
(DTypeSig false "cjSevCode" (TyFun (TyCon "Severity") (TyCon "Int")))
(DFunDef false "cjSevCode" ((PCon "SevError")) (ELit (LInt 1)))
(DFunDef false "cjSevCode" (PWild) (ELit (LInt 2)))
(DTypeSig true "optField" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Json")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))))
(DFunDef false "optField" ((PVar "k") (PCon "Some" (PVar "v"))) (EListLit (ETuple (EVar "k") (EVar "v"))))
(DFunDef false "optField" (PWild (PCon "None")) (EListLit))
(DTypeSig true "cjFixJson" (TyFun (TyCon "Fix") (TyCon "Json")))
(DFunDef false "cjFixJson" () (EApp (EVar "cjFixJsonWithSource") (ELit (LString ""))))
(DTypeSig false "cjFixJsonWithSource" (TyFun (TyCon "String") (TyFun (TyCon "Fix") (TyCon "Json"))))
(DFunDef false "cjFixJsonWithSource" ((PVar "src")) (EApp (EVar "cjFixJsonIn") (EApp (EVar "sourceIndexOf") (EVar "src"))))
(DTypeSig false "cjFixJsonIn" (TyFun (TyApp (TyCon "Option") (TyCon "SourceIndex")) (TyFun (TyCon "Fix") (TyCon "Json"))))
(DFunDef false "cjFixJsonIn" ((PVar "index") (PCon "Fix" (PVar "loc") (PVar "repl"))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "range")) (EApp (EApp (EVar "cjRangeOfLocIn") (EVar "index")) (EApp (EVar "Some") (EVar "loc")))) (ETuple (ELit (LString "replacement")) (EApp (EVar "JString") (EVar "repl"))))))
(DFunDef false "cjFixJsonIn" ((PVar "index") (PCon "FixEdits" (PVar "applicability") (PVar "edits"))) (EApp (EApp (EApp (EVar "fixEditsJson") (ELam ((PVar "loc")) (EApp (EApp (EVar "cjRangeOfLocIn") (EVar "index")) (EApp (EVar "Some") (EVar "loc"))))) (EVar "applicability")) (EVar "edits")))
(DTypeSig true "fixEditsJson" (TyFun (TyFun (TyCon "Loc") (TyCon "Json")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Loc") (TyCon "String"))) (TyCon "Json")))))
(DFunDef false "fixEditsJson" ((PVar "rangeOf") (PVar "applicability") (PVar "edits")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "applicability")) (EApp (EVar "JString") (EVar "applicability"))) (ETuple (ELit (LString "edits")) (EApp (EVar "JArray") (EApp (EVar "arrayFromList") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "loc") (PVar "repl"))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "range")) (EApp (EVar "rangeOf") (EVar "loc"))) (ETuple (ELit (LString "replacement")) (EApp (EVar "JString") (EVar "repl"))))))) (EVar "edits"))))))))
(DTypeSig true "cjDiagnostic" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Diag") (TyCon "Json")))))
(DFunDef false "cjDiagnostic" (PWild (PVar "src") (PVar "diag")) (EApp (EApp (EVar "cjDiagnosticIn") (EApp (EApp (EVar "indexFor") (EVar "src")) (EListLit (EVar "diag")))) (EVar "diag")))
(DTypeSig false "indexFor" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyApp (TyCon "Option") (TyCon "SourceIndex")))))
(DFunDef false "indexFor" ((PVar "src") (PVar "diags")) (EIf (EApp (EApp (EVar "any") (EVar "needsSourceIndex")) (EVar "diags")) (EApp (EVar "sourceIndexOf") (EVar "src")) (EVar "None")))
(DTypeSig false "needsSourceIndex" (TyFun (TyCon "Diag") (TyCon "Bool")))
(DFunDef false "needsSourceIndex" ((PCon "Diag" PWild PWild PWild (PVar "loc") PWild (PVar "fix") PWild)) (EBinOp "||" (EApp (EVar "isSome") (EVar "loc")) (EApp (EVar "isSome") (EVar "fix"))))
(DTypeSig false "cjDiagnosticsIn" (TyFun (TyApp (TyCon "Option") (TyCon "SourceIndex")) (TyFun (TyCon "Diag") (TyApp (TyCon "List") (TyCon "Json")))))
(DFunDef false "cjDiagnosticsIn" ((PVar "index") (PVar "diag")) (EApp (EApp (EVar "map") (EApp (EVar "cjDiagnosticIn") (EVar "index"))) (EApp (EVar "eachPlace") (EVar "diag"))))
(DTypeSig false "cjDiagnosticIn" (TyFun (TyApp (TyCon "Option") (TyCon "SourceIndex")) (TyFun (TyCon "Diag") (TyCon "Json"))))
(DFunDef false "cjDiagnosticIn" ((PVar "index") (PVar "diag")) (EMatch (EApp (EVar "shownDiag") (EVar "diag")) (arm (PAs "d" (PCon "Diag" (PVar "sev") (PVar "code") (PVar "msg") (PVar "loc") (PVar "help") (PVar "fix") PWild)) () (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ETuple (ELit (LString "code")) (EApp (EVar "JString") (EApp (EVar "diagIdText") (EVar "code"))))) (EApp (EApp (EVar "optField") (ELit (LString "fix"))) (EApp (EApp (EVar "map") (EApp (EVar "cjFixJsonIn") (EVar "index"))) (EVar "fix")))) (EApp (EApp (EVar "optField") (ELit (LString "help"))) (EApp (EApp (EVar "map") (EVar "JString")) (EVar "help")))) (EListLit (ETuple (ELit (LString "kind")) (EApp (EVar "JString") (EApp (EApp (EVar "diagKind") (EVar "sev")) (EVar "code")))) (ETuple (ELit (LString "message")) (EApp (EVar "JString") (EVar "msg"))) (ETuple (ELit (LString "range")) (EApp (EApp (EVar "cjRangeOfLocIn") (EVar "index")) (EVar "loc"))))) (EApp (EApp (EVar "optField") (ELit (LString "repeatOf"))) (EApp (EApp (EVar "map") (EBinOp "<<" (EApp (EVar "cjRangeOfLocIn") (EVar "index")) (EVar "Some"))) (EApp (EVar "repeatOf") (EVar "d"))))) (EListLit (ETuple (ELit (LString "severity")) (EApp (EVar "JInt") (EApp (EVar "cjSevCode") (EVar "sev")))) (ETuple (ELit (LString "source")) (EApp (EVar "JString") (ELit (LString "medaka"))))))))))
(DTypeSig true "cjFileEntry" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyCon "Json")))))
(DFunDef false "cjFileEntry" ((PVar "path") (PVar "src") (PVar "diags")) (EBlock (DoLet false false (PVar "index") (EApp (EApp (EVar "indexFor") (EVar "src")) (EVar "diags"))) (DoExpr (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "file")) (EApp (EVar "JString") (EVar "path"))) (ETuple (ELit (LString "diagnostics")) (EApp (EVar "JArray") (EApp (EVar "arrayFromList") (EApp (EApp (EVar "flatMap") (EApp (EVar "cjDiagnosticsIn") (EVar "index"))) (EVar "diags"))))))))))
(DTypeSig true "cjTriple" (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))) (TyCon "Json")))
(DFunDef false "cjTriple" ((PTuple (PVar "path") (PVar "src") (PVar "diags"))) (EApp (EApp (EApp (EVar "cjFileEntry") (EVar "path")) (EVar "src")) (EVar "diags")))
(DTypeSig true "cjAllToJson" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyCon "String")))
(DFunDef false "cjAllToJson" ((PVar "triples")) (EApp (EApp (EVar "cjAllToJsonWith") (EListLit)) (EVar "triples")))
(DTypeSig true "cjAllToJsonWith" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyCon "String"))))
(DFunDef false "cjAllToJsonWith" ((PVar "extra") (PVar "triples")) (EApp (EVar "render") (EApp (EVar "jObject") (EBinOp "++" (EListLit (ETuple (ELit (LString "files")) (EApp (EVar "JArray") (EApp (EVar "arrayFromList") (EApp (EApp (EVar "map") (EVar "cjTriple")) (EVar "triples")))))) (EVar "extra")))))
(DTypeSig true "cjFoldIntoFile" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))))))
(DFunDef false "cjFoldIntoFile" (PWild (PList) (PVar "triples0")) (EVar "triples0"))
(DFunDef false "cjFoldIntoFile" ((PVar "path") (PVar "extra") (PVar "triples0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PTuple (PVar "p") (PVar "s") (PVar "ds")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "p") (EVar "path")) (EBinOp "::" (ETuple (EVar "p") (EVar "s") (EBinOp "++" (EVar "ds") (EVar "extra"))) (EVar "rest")) (EIf (EVar "otherwise") (EBinOp "::" (ETuple (EVar "p") (EVar "s") (EVar "ds")) (EApp (EVar "go") (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "triples0"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jObject" false) (mem "render" false))))
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "Severity" true) (mem "Fix" true) (mem "Diag" true) (mem "diagIdText" false) (mem "diagKind" false) (mem "eachPlace" false) (mem "repeatOf" false) (mem "shownDiag" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "SourceIndex" false) (mem "indexSource" false) (mem "sourcePositionToOffset" false) (mem "offsetToUtf16Position" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Loc" true))))
(DUse false (UseAlias ("backend" "llvm_symbols") "LlvmSymbols"))
(DTypeSig true "cjPosition" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Json"))))
(DFunDef false "cjPosition" ((PVar "line") (PVar "ch")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "character")) (EApp (EVar "JInt") (EVar "ch"))) (ETuple (ELit (LString "line")) (EApp (EVar "JInt") (EVar "line"))))))
(DTypeSig true "cjRange" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Json"))))))
(DFunDef false "cjRange" ((PVar "sl") (PVar "sc") (PVar "el") (PVar "ec")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "end")) (EApp (EApp (EVar "cjPosition") (EVar "el")) (EVar "ec"))) (ETuple (ELit (LString "start")) (EApp (EApp (EVar "cjPosition") (EVar "sl")) (EVar "sc"))))))
(DTypeSig true "cjRangeOfLoc" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Json"))))
(DFunDef false "cjRangeOfLoc" ((PVar "src") (PVar "loc")) (EApp (EApp (EVar "cjRangeOfLocIn") (EApp (EVar "sourceIndexOf") (EVar "src"))) (EVar "loc")))
(DTypeSig false "sourceIndexOf" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "SourceIndex"))))
(DFunDef false "sourceIndexOf" ((PLit (LString ""))) (EVar "None"))
(DFunDef false "sourceIndexOf" ((PVar "src")) (EApp (EVar "Some") (EApp (EVar "indexSource") (EVar "src"))))
(DTypeSig false "cjRangeOfLocIn" (TyFun (TyApp (TyCon "Option") (TyCon "SourceIndex")) (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Json"))))
(DFunDef false "cjRangeOfLocIn" ((PCon "None") (PCon "Some" (PCon "Loc" PWild (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec")))) (EApp (EApp (EApp (EApp (EVar "cjRange") (EBinOp "-" (EVar "sl") (ELit (LInt 1)))) (EVar "sc")) (EBinOp "-" (EVar "el") (ELit (LInt 1)))) (EVar "ec")))
(DFunDef false "cjRangeOfLocIn" ((PCon "Some" (PVar "index")) (PCon "Some" (PCon "Loc" PWild (PVar "sl") (PVar "sc") (PVar "el") (PVar "ec")))) (EBlock (DoLet false false (PVar "positions") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EMethodRef "index")) (EVar "sl")) (EVar "sc"))) (ELam ((PVar "start")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EMethodRef "index")) (EVar "el")) (EVar "ec"))) (ELam ((PVar "end")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "offsetToUtf16Position") (EMethodRef "index")) (EVar "start"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "a") (PVar "b")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "offsetToUtf16Position") (EMethodRef "index")) (EVar "end"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "c") (PVar "d")) () (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "cjRange") (EVar "a")) (EVar "b")) (EVar "c")) (EVar "d")))))))))))))))) (DoExpr (EApp (EApp (EVar "optionOr") (EVar "JNull")) (EVar "positions")))))
(DFunDef false "cjRangeOfLocIn" (PWild (PCon "None")) (EVar "JNull"))
(DTypeSig false "cjSevCode" (TyFun (TyCon "Severity") (TyCon "Int")))
(DFunDef false "cjSevCode" ((PCon "SevError")) (ELit (LInt 1)))
(DFunDef false "cjSevCode" (PWild) (ELit (LInt 2)))
(DTypeSig true "optField" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Json")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))))))
(DFunDef false "optField" ((PVar "k") (PCon "Some" (PVar "v"))) (EListLit (ETuple (EVar "k") (EVar "v"))))
(DFunDef false "optField" (PWild (PCon "None")) (EListLit))
(DTypeSig true "cjFixJson" (TyFun (TyCon "Fix") (TyCon "Json")))
(DFunDef false "cjFixJson" () (EApp (EVar "cjFixJsonWithSource") (ELit (LString ""))))
(DTypeSig false "cjFixJsonWithSource" (TyFun (TyCon "String") (TyFun (TyCon "Fix") (TyCon "Json"))))
(DFunDef false "cjFixJsonWithSource" ((PVar "src")) (EApp (EVar "cjFixJsonIn") (EApp (EVar "sourceIndexOf") (EVar "src"))))
(DTypeSig false "cjFixJsonIn" (TyFun (TyApp (TyCon "Option") (TyCon "SourceIndex")) (TyFun (TyCon "Fix") (TyCon "Json"))))
(DFunDef false "cjFixJsonIn" ((PVar "index") (PCon "Fix" (PVar "loc") (PVar "repl"))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "range")) (EApp (EApp (EVar "cjRangeOfLocIn") (EMethodRef "index")) (EApp (EVar "Some") (EVar "loc")))) (ETuple (ELit (LString "replacement")) (EApp (EVar "JString") (EVar "repl"))))))
(DFunDef false "cjFixJsonIn" ((PVar "index") (PCon "FixEdits" (PVar "applicability") (PVar "edits"))) (EApp (EApp (EApp (EVar "fixEditsJson") (ELam ((PVar "loc")) (EApp (EApp (EVar "cjRangeOfLocIn") (EMethodRef "index")) (EApp (EVar "Some") (EVar "loc"))))) (EVar "applicability")) (EVar "edits")))
(DTypeSig true "fixEditsJson" (TyFun (TyFun (TyCon "Loc") (TyCon "Json")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Loc") (TyCon "String"))) (TyCon "Json")))))
(DFunDef false "fixEditsJson" ((PVar "rangeOf") (PVar "applicability") (PVar "edits")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "applicability")) (EApp (EVar "JString") (EVar "applicability"))) (ETuple (ELit (LString "edits")) (EApp (EVar "JArray") (EApp (EVar "arrayFromList") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "loc") (PVar "repl"))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "range")) (EApp (EVar "rangeOf") (EVar "loc"))) (ETuple (ELit (LString "replacement")) (EApp (EVar "JString") (EVar "repl"))))))) (EVar "edits"))))))))
(DTypeSig true "cjDiagnostic" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Diag") (TyCon "Json")))))
(DFunDef false "cjDiagnostic" (PWild (PVar "src") (PVar "diag")) (EApp (EApp (EVar "cjDiagnosticIn") (EApp (EApp (EVar "indexFor") (EVar "src")) (EListLit (EVar "diag")))) (EVar "diag")))
(DTypeSig false "indexFor" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyApp (TyCon "Option") (TyCon "SourceIndex")))))
(DFunDef false "indexFor" ((PVar "src") (PVar "diags")) (EIf (EApp (EApp (EDictApp "any") (EVar "needsSourceIndex")) (EVar "diags")) (EApp (EVar "sourceIndexOf") (EVar "src")) (EVar "None")))
(DTypeSig false "needsSourceIndex" (TyFun (TyCon "Diag") (TyCon "Bool")))
(DFunDef false "needsSourceIndex" ((PCon "Diag" PWild PWild PWild (PVar "loc") PWild (PVar "fix") PWild)) (EBinOp "||" (EApp (EVar "isSome") (EVar "loc")) (EApp (EVar "isSome") (EVar "fix"))))
(DTypeSig false "cjDiagnosticsIn" (TyFun (TyApp (TyCon "Option") (TyCon "SourceIndex")) (TyFun (TyCon "Diag") (TyApp (TyCon "List") (TyCon "Json")))))
(DFunDef false "cjDiagnosticsIn" ((PVar "index") (PVar "diag")) (EApp (EApp (EMethodRef "map") (EApp (EVar "cjDiagnosticIn") (EMethodRef "index"))) (EApp (EVar "eachPlace") (EVar "diag"))))
(DTypeSig false "cjDiagnosticIn" (TyFun (TyApp (TyCon "Option") (TyCon "SourceIndex")) (TyFun (TyCon "Diag") (TyCon "Json"))))
(DFunDef false "cjDiagnosticIn" ((PVar "index") (PVar "diag")) (EMatch (EApp (EVar "shownDiag") (EVar "diag")) (arm (PAs "d" (PCon "Diag" (PVar "sev") (PVar "code") (PVar "msg") (PVar "loc") (PVar "help") (PVar "fix") PWild)) () (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ETuple (ELit (LString "code")) (EApp (EVar "JString") (EApp (EVar "diagIdText") (EVar "code"))))) (EApp (EApp (EVar "optField") (ELit (LString "fix"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "cjFixJsonIn") (EMethodRef "index"))) (EVar "fix")))) (EApp (EApp (EVar "optField") (ELit (LString "help"))) (EApp (EApp (EMethodRef "map") (EVar "JString")) (EVar "help")))) (EListLit (ETuple (ELit (LString "kind")) (EApp (EVar "JString") (EApp (EApp (EVar "diagKind") (EVar "sev")) (EVar "code")))) (ETuple (ELit (LString "message")) (EApp (EVar "JString") (EVar "msg"))) (ETuple (ELit (LString "range")) (EApp (EApp (EVar "cjRangeOfLocIn") (EMethodRef "index")) (EVar "loc"))))) (EApp (EApp (EVar "optField") (ELit (LString "repeatOf"))) (EApp (EApp (EMethodRef "map") (EBinOp "<<" (EApp (EVar "cjRangeOfLocIn") (EMethodRef "index")) (EVar "Some"))) (EApp (EVar "repeatOf") (EVar "d"))))) (EListLit (ETuple (ELit (LString "severity")) (EApp (EVar "JInt") (EApp (EVar "cjSevCode") (EVar "sev")))) (ETuple (ELit (LString "source")) (EApp (EVar "JString") (ELit (LString "medaka"))))))))))
(DTypeSig true "cjFileEntry" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyCon "Json")))))
(DFunDef false "cjFileEntry" ((PVar "path") (PVar "src") (PVar "diags")) (EBlock (DoLet false false (PVar "index") (EApp (EApp (EVar "indexFor") (EVar "src")) (EVar "diags"))) (DoExpr (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "file")) (EApp (EVar "JString") (EVar "path"))) (ETuple (ELit (LString "diagnostics")) (EApp (EVar "JArray") (EApp (EVar "arrayFromList") (EApp (EApp (EDictApp "flatMap") (EApp (EVar "cjDiagnosticsIn") (EMethodRef "index"))) (EVar "diags"))))))))))
(DTypeSig true "cjTriple" (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))) (TyCon "Json")))
(DFunDef false "cjTriple" ((PTuple (PVar "path") (PVar "src") (PVar "diags"))) (EApp (EApp (EApp (EVar "cjFileEntry") (EVar "path")) (EVar "src")) (EVar "diags")))
(DTypeSig true "cjAllToJson" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyCon "String")))
(DFunDef false "cjAllToJson" ((PVar "triples")) (EApp (EApp (EVar "cjAllToJsonWith") (EListLit)) (EVar "triples")))
(DTypeSig true "cjAllToJsonWith" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyCon "String"))))
(DFunDef false "cjAllToJsonWith" ((PVar "extra") (PVar "triples")) (EApp (EVar "render") (EApp (EVar "jObject") (EBinOp "++" (EListLit (ETuple (ELit (LString "files")) (EApp (EVar "JArray") (EApp (EVar "arrayFromList") (EApp (EApp (EMethodRef "map") (EVar "cjTriple")) (EVar "triples")))))) (EVar "extra")))))
(DTypeSig true "cjFoldIntoFile" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))))))
(DFunDef false "cjFoldIntoFile" (PWild (PList) (PVar "triples0")) (EVar "triples0"))
(DFunDef false "cjFoldIntoFile" ((PVar "path") (PVar "extra") (PVar "triples0")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PTuple (PVar "p") (PVar "s") (PVar "ds")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "p") (EVar "path")) (EBinOp "::" (ETuple (EVar "p") (EVar "s") (EBinOp "++" (EVar "ds") (EVar "extra"))) (EVar "rest")) (EIf (EVar "otherwise") (EBinOp "::" (ETuple (EVar "p") (EVar "s") (EVar "ds")) (EApp (EVar "go") (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "triples0"))))
