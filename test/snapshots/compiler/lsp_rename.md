# META
source_lines=128
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/lsp_rename.mdk — the language server's rename: the edits `medaka mcp`
-- would make (`tools/rename_check.mdk`), over the texts the editor has open, or a
-- sentence that says why there are none.

import driver.diagnostic_value.{Diag(..)}
import frontend.ast.{Loc(..), locLine}
import json.{Json(..), jArray, jObject}
import list.{head, take, unique}
import string.{join, stripPrefix}
import support.source_index.{indexSource}
import tools.agent_rename.{
  DerivedNames(..), Refusal(..), Rename(..), mayRename, nameOf, withProse
}
import tools.agent_symbols.{
  Session, Site(..), Snapshot, snapshotId, snapshotRoot
}
import driver.interface_files.{PreludeInputs}
import tools.diagnostic_delta.{Finding(..), mistakes}
import tools.lsp_names.{
  Asked, ProjectDocument, renameTarget, snapshotOfDocument
}
import tools.rename_check.{checkedRename, errorsAfter}
import tools.lsp_positions.{jRangeOfLoc}
import tools.text_edits.{FileEdit(..), TextEdit(..)}

-- An editor's user sees the output that a derived instance gives and may want it so.
derivedNames : DerivedNames
derivedNames = DerivedFollow

-- About how many files the checks of a rename load beyond those that a changed file
-- needs.  The index decides every edit whatever is loaded; what more checks could find
-- is an error in a file that only depends on a changed one.
checkedFiles : Int
checkedFiles = 1000

{- | The name under the cursor when it can be renamed; else why not, or `Err None` where
   no name of the program is. -}
export
renamable : Asked -> Result (Option String) String
renamable asked = do
  (snap, target) <- renameTarget asked
  _ <- mapErr (Some << refusalText snap) (mayRename derivedNames snap target)
  Ok (nameOf target)

{- | The edits of each file that rename what is under the cursor of [document] to [new],
   or why there are none.  Comments that write the name as code follow it. -}
export
renameEdits : PreludeInputs ->
  Session ->
  ProjectDocument ->
  Asked ->
  String ->
  <IO> Result String (List FileEdit)
renameEdits toolchain session document asked new = match renameTarget asked
  Err why => Err (optionOr "no name of the program is there" why)
  Ok (snap, target) =>
    let planned =
      checkedRename
        derivedNames
        toolchain
        snap
        checkedFiles
        (withProse False)
        target
        new
    match planned
      Err refusal => Err (refusalText snap refusal)
      Ok (plan, check) => match errorsAfter check
        [] =>
          if snapshotId (snapshotOfDocument session document)
            == snapshotId snap then
            Ok plan.rnEdits
          else
            Err "a file of the project changed in the meantime: try again"
        errors => Err (newErrorsText snap errors)

{- | The edits of a file as a `TextDocumentEdit` of the document [uri], which the editor
   makes only while it has the text at [version]; `None` is a file it does not have open. -}
export
documentEdit : String -> Option Int -> FileEdit -> Json
documentEdit uri version edit =
  let index = indexSource edit.feBefore
  jObject [
    (
      "textDocument",
      jObject [("uri", JString uri), ("version", option JNull JInt version)],
    ),
    (
      "edits",
      jArray
        (map
          (e => jObject [
            ("range", jRangeOfLoc index e.teAt),
            ("newText", JString e.teNew),
          ])
          edit.feEdits),
    ),
  ]

refusalText : Snapshot -> Refusal -> String
refusalText snap refusal =
  let places = unique (map (placeText snap) refusal.rfPlaces)
  match places
    [] => refusal.rfWhy
    _ =>
      let more = length places - mostPlaces
      let rest = if more > 0 then " and \{intToString more} more" else ""
      "\{refusal.rfWhy} (\{join ", " (take mostPlaces places)}\{rest})"

newErrorsText : Snapshot -> List Finding -> String
newErrorsText snap errors =
  let n = mistakes errors
  let counted = if n == 1 then "a new error" else "\{intToString n} new errors"
  let shown = match head errors
    Some (Finding { fdFile = path, fdDiag = (Diag _ _ message loc _ _ _) }) =>
      let at = placeText snap (Site path (optionOr (Loc "" 1 0 1 0) loc))
      ": \{message} (\{at})"
    None => ""
  "the renamed project would have \{counted}\{shown}"

mostPlaces : Int
mostPlaces = 3

-- A place as a reader of a message finds it: the file below the project, and the line.
placeText : Snapshot -> Site -> String
placeText snap (Site path loc) =
  let below = optionOr path (stripPrefix "\{snapshotRoot snap}/" path)
  "\{below}:\{intToString (locLine loc)}"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "Diag" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true) (mem "locLine" false))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jArray" false) (mem "jObject" false))))
(DUse false (UseGroup ("list") ((mem "head" false) (mem "take" false) (mem "unique" false))))
(DUse false (UseGroup ("string") ((mem "join" false) (mem "stripPrefix" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "indexSource" false))))
(DUse false (UseGroup ("tools" "agent_rename") ((mem "DerivedNames" true) (mem "Refusal" true) (mem "Rename" true) (mem "mayRename" false) (mem "nameOf" false) (mem "withProse" false))))
(DUse false (UseGroup ("tools" "agent_symbols") ((mem "Session" false) (mem "Site" true) (mem "Snapshot" false) (mem "snapshotId" false) (mem "snapshotRoot" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" false))))
(DUse false (UseGroup ("tools" "diagnostic_delta") ((mem "Finding" true) (mem "mistakes" false))))
(DUse false (UseGroup ("tools" "lsp_names") ((mem "Asked" false) (mem "ProjectDocument" false) (mem "renameTarget" false) (mem "snapshotOfDocument" false))))
(DUse false (UseGroup ("tools" "rename_check") ((mem "checkedRename" false) (mem "errorsAfter" false))))
(DUse false (UseGroup ("tools" "lsp_positions") ((mem "jRangeOfLoc" false))))
(DUse false (UseGroup ("tools" "text_edits") ((mem "FileEdit" true) (mem "TextEdit" true))))
(DTypeSig false "derivedNames" (TyCon "DerivedNames"))
(DFunDef false "derivedNames" () (EVar "DerivedFollow"))
(DTypeSig false "checkedFiles" (TyCon "Int"))
(DFunDef false "checkedFiles" () (ELit (LInt 1000)))
(DTypeSig true "renamable" (TyFun (TyCon "Asked") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "Option") (TyCon "String"))) (TyCon "String"))))
(DFunDef false "renamable" ((PVar "asked")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "renameTarget") (EVar "asked"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "snap") (PVar "target")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EBinOp "<<" (EVar "Some") (EApp (EVar "refusalText") (EVar "snap")))) (EApp (EApp (EApp (EVar "mayRename") (EVar "derivedNames")) (EVar "snap")) (EVar "target")))) (ELam (PWild) (EApp (EVar "Ok") (EApp (EVar "nameOf") (EVar "target"))))))))))
(DTypeSig true "renameEdits" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Session") (TyFun (TyCon "ProjectDocument") (TyFun (TyCon "Asked") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "FileEdit"))))))))))
(DFunDef false "renameEdits" ((PVar "toolchain") (PVar "session") (PVar "document") (PVar "asked") (PVar "new")) (EMatch (EApp (EVar "renameTarget") (EVar "asked")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EApp (EApp (EVar "optionOr") (ELit (LString "no name of the program is there"))) (EVar "why")))) (arm (PCon "Ok" (PTuple (PVar "snap") (PVar "target"))) () (EBlock (DoLet false false (PVar "planned") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkedRename") (EVar "derivedNames")) (EVar "toolchain")) (EVar "snap")) (EVar "checkedFiles")) (EApp (EVar "withProse") (EVar "False"))) (EVar "target")) (EVar "new"))) (DoExpr (EMatch (EVar "planned") (arm (PCon "Err" (PVar "refusal")) () (EApp (EVar "Err") (EApp (EApp (EVar "refusalText") (EVar "snap")) (EVar "refusal")))) (arm (PCon "Ok" (PTuple (PVar "plan") (PVar "check"))) () (EMatch (EApp (EVar "errorsAfter") (EVar "check")) (arm (PList) () (EIf (EBinOp "==" (EApp (EVar "snapshotId") (EApp (EApp (EVar "snapshotOfDocument") (EVar "session")) (EVar "document"))) (EApp (EVar "snapshotId") (EVar "snap"))) (EApp (EVar "Ok") (EFieldAccess (EVar "plan") "rnEdits")) (EApp (EVar "Err") (ELit (LString "a file of the project changed in the meantime: try again"))))) (arm (PVar "errors") () (EApp (EVar "Err") (EApp (EApp (EVar "newErrorsText") (EVar "snap")) (EVar "errors"))))))))))))
(DTypeSig true "documentEdit" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "FileEdit") (TyCon "Json")))))
(DFunDef false "documentEdit" ((PVar "uri") (PVar "version") (PVar "edit")) (EBlock (DoLet false false (PVar "index") (EApp (EVar "indexSource") (EFieldAccess (EVar "edit") "feBefore"))) (DoExpr (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "textDocument")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "uri")) (EApp (EVar "JString") (EVar "uri"))) (ETuple (ELit (LString "version")) (EApp (EApp (EApp (EVar "option") (EVar "JNull")) (EVar "JInt")) (EVar "version")))))) (ETuple (ELit (LString "edits")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (ELam ((PVar "e")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "range")) (EApp (EApp (EVar "jRangeOfLoc") (EVar "index")) (EFieldAccess (EVar "e") "teAt"))) (ETuple (ELit (LString "newText")) (EApp (EVar "JString") (EFieldAccess (EVar "e") "teNew"))))))) (EFieldAccess (EVar "edit") "feEdits")))))))))
(DTypeSig false "refusalText" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Refusal") (TyCon "String"))))
(DFunDef false "refusalText" ((PVar "snap") (PVar "refusal")) (EBlock (DoLet false false (PVar "places") (EApp (EVar "unique") (EApp (EApp (EVar "map") (EApp (EVar "placeText") (EVar "snap"))) (EFieldAccess (EVar "refusal") "rfPlaces")))) (DoExpr (EMatch (EVar "places") (arm (PList) () (EFieldAccess (EVar "refusal") "rfWhy")) (arm PWild () (EBlock (DoLet false false (PVar "more") (EBinOp "-" (EApp (EVar "length") (EVar "places")) (EVar "mostPlaces"))) (DoLet false false (PVar "rest") (EIf (EBinOp ">" (EVar "more") (ELit (LInt 0))) (EBinOp "++" (EBinOp "++" (ELit (LString " and ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "more")))) (ELit (LString " more"))) (ELit (LString "")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "refusal") "rfWhy"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EApp (EApp (EVar "take") (EVar "mostPlaces")) (EVar "places"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "rest"))) (ELit (LString ")"))))))))))
(DTypeSig false "newErrorsText" (TyFun (TyCon "Snapshot") (TyFun (TyApp (TyCon "List") (TyCon "Finding")) (TyCon "String"))))
(DFunDef false "newErrorsText" ((PVar "snap") (PVar "errors")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "mistakes") (EVar "errors"))) (DoLet false false (PVar "counted") (EIf (EBinOp "==" (EVar "n") (ELit (LInt 1))) (ELit (LString "a new error")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " new errors"))))) (DoLet false false (PVar "shown") (EMatch (EApp (EVar "head") (EVar "errors")) (arm (PCon "Some" (PRec "Finding" ((rf "fdFile" (PVar "path")) (rf "fdDiag" (PCon "Diag" PWild PWild (PVar "message") (PVar "loc") PWild PWild PWild))) false)) () (EBlock (DoLet false false (PVar "at") (EApp (EApp (EVar "placeText") (EVar "snap")) (EApp (EApp (EVar "Site") (EVar "path")) (EApp (EApp (EVar "optionOr") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 1))) (ELit (LInt 0)))) (EVar "loc"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString ": ")) (EApp (EVar "$core.display") (EVar "message"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString ")")))))) (arm (PCon "None") () (ELit (LString ""))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the renamed project would have ")) (EApp (EVar "$core.display") (EVar "counted"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "shown"))) (ELit (LString ""))))))
(DTypeSig false "mostPlaces" (TyCon "Int"))
(DFunDef false "mostPlaces" () (ELit (LInt 3)))
(DTypeSig false "placeText" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Site") (TyCon "String"))))
(DFunDef false "placeText" ((PVar "snap") (PCon "Site" (PVar "path") (PVar "loc"))) (EBlock (DoLet false false (PVar "below") (EApp (EApp (EVar "optionOr") (EVar "path")) (EApp (EApp (EVar "stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "snapshotRoot") (EVar "snap")))) (ELit (LString "/")))) (EVar "path")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "below"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "locLine") (EVar "loc"))))) (ELit (LString ""))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "Diag" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true) (mem "locLine" false))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jArray" false) (mem "jObject" false))))
(DUse false (UseGroup ("list") ((mem "head" false) (mem "take" false) (mem "unique" false))))
(DUse false (UseGroup ("string") ((mem "join" false) (mem "stripPrefix" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "indexSource" false))))
(DUse false (UseGroup ("tools" "agent_rename") ((mem "DerivedNames" true) (mem "Refusal" true) (mem "Rename" true) (mem "mayRename" false) (mem "nameOf" false) (mem "withProse" false))))
(DUse false (UseGroup ("tools" "agent_symbols") ((mem "Session" false) (mem "Site" true) (mem "Snapshot" false) (mem "snapshotId" false) (mem "snapshotRoot" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" false))))
(DUse false (UseGroup ("tools" "diagnostic_delta") ((mem "Finding" true) (mem "mistakes" false))))
(DUse false (UseGroup ("tools" "lsp_names") ((mem "Asked" false) (mem "ProjectDocument" false) (mem "renameTarget" false) (mem "snapshotOfDocument" false))))
(DUse false (UseGroup ("tools" "rename_check") ((mem "checkedRename" false) (mem "errorsAfter" false))))
(DUse false (UseGroup ("tools" "lsp_positions") ((mem "jRangeOfLoc" false))))
(DUse false (UseGroup ("tools" "text_edits") ((mem "FileEdit" true) (mem "TextEdit" true))))
(DTypeSig false "derivedNames" (TyCon "DerivedNames"))
(DFunDef false "derivedNames" () (EVar "DerivedFollow"))
(DTypeSig false "checkedFiles" (TyCon "Int"))
(DFunDef false "checkedFiles" () (ELit (LInt 1000)))
(DTypeSig true "renamable" (TyFun (TyCon "Asked") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "Option") (TyCon "String"))) (TyCon "String"))))
(DFunDef false "renamable" ((PVar "asked")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "renameTarget") (EVar "asked"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "snap") (PVar "target")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EBinOp "<<" (EVar "Some") (EApp (EVar "refusalText") (EVar "snap")))) (EApp (EApp (EApp (EVar "mayRename") (EVar "derivedNames")) (EVar "snap")) (EVar "target")))) (ELam (PWild) (EApp (EVar "Ok") (EApp (EVar "nameOf") (EVar "target"))))))))))
(DTypeSig true "renameEdits" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Session") (TyFun (TyCon "ProjectDocument") (TyFun (TyCon "Asked") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "FileEdit"))))))))))
(DFunDef false "renameEdits" ((PVar "toolchain") (PVar "session") (PVar "document") (PVar "asked") (PVar "new")) (EMatch (EApp (EVar "renameTarget") (EVar "asked")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EApp (EApp (EVar "optionOr") (ELit (LString "no name of the program is there"))) (EVar "why")))) (arm (PCon "Ok" (PTuple (PVar "snap") (PVar "target"))) () (EBlock (DoLet false false (PVar "planned") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkedRename") (EVar "derivedNames")) (EVar "toolchain")) (EVar "snap")) (EVar "checkedFiles")) (EApp (EVar "withProse") (EVar "False"))) (EVar "target")) (EVar "new"))) (DoExpr (EMatch (EVar "planned") (arm (PCon "Err" (PVar "refusal")) () (EApp (EVar "Err") (EApp (EApp (EVar "refusalText") (EVar "snap")) (EVar "refusal")))) (arm (PCon "Ok" (PTuple (PVar "plan") (PVar "check"))) () (EMatch (EApp (EVar "errorsAfter") (EVar "check")) (arm (PList) () (EIf (EBinOp "==" (EApp (EVar "snapshotId") (EApp (EApp (EVar "snapshotOfDocument") (EVar "session")) (EVar "document"))) (EApp (EVar "snapshotId") (EVar "snap"))) (EApp (EVar "Ok") (EFieldAccess (EVar "plan") "rnEdits")) (EApp (EVar "Err") (ELit (LString "a file of the project changed in the meantime: try again"))))) (arm (PVar "errors") () (EApp (EVar "Err") (EApp (EApp (EVar "newErrorsText") (EVar "snap")) (EVar "errors"))))))))))))
(DTypeSig true "documentEdit" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "FileEdit") (TyCon "Json")))))
(DFunDef false "documentEdit" ((PVar "uri") (PVar "version") (PVar "edit")) (EBlock (DoLet false false (PVar "index") (EApp (EVar "indexSource") (EFieldAccess (EVar "edit") "feBefore"))) (DoExpr (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "textDocument")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "uri")) (EApp (EVar "JString") (EVar "uri"))) (ETuple (ELit (LString "version")) (EApp (EApp (EApp (EVar "option") (EVar "JNull")) (EVar "JInt")) (EVar "version")))))) (ETuple (ELit (LString "edits")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "range")) (EApp (EApp (EVar "jRangeOfLoc") (EMethodRef "index")) (EFieldAccess (EVar "e") "teAt"))) (ETuple (ELit (LString "newText")) (EApp (EVar "JString") (EFieldAccess (EVar "e") "teNew"))))))) (EFieldAccess (EVar "edit") "feEdits")))))))))
(DTypeSig false "refusalText" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Refusal") (TyCon "String"))))
(DFunDef false "refusalText" ((PVar "snap") (PVar "refusal")) (EBlock (DoLet false false (PVar "places") (EApp (EVar "unique") (EApp (EApp (EMethodRef "map") (EApp (EVar "placeText") (EVar "snap"))) (EFieldAccess (EVar "refusal") "rfPlaces")))) (DoExpr (EMatch (EVar "places") (arm (PList) () (EFieldAccess (EVar "refusal") "rfWhy")) (arm PWild () (EBlock (DoLet false false (PVar "more") (EBinOp "-" (EApp (EMethodRef "length") (EVar "places")) (EVar "mostPlaces"))) (DoLet false false (PVar "rest") (EIf (EBinOp ">" (EVar "more") (ELit (LInt 0))) (EBinOp "++" (EBinOp "++" (ELit (LString " and ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "more")))) (ELit (LString " more"))) (ELit (LString "")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "refusal") "rfWhy"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EApp (EApp (EVar "take") (EVar "mostPlaces")) (EVar "places"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "rest"))) (ELit (LString ")"))))))))))
(DTypeSig false "newErrorsText" (TyFun (TyCon "Snapshot") (TyFun (TyApp (TyCon "List") (TyCon "Finding")) (TyCon "String"))))
(DFunDef false "newErrorsText" ((PVar "snap") (PVar "errors")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "mistakes") (EVar "errors"))) (DoLet false false (PVar "counted") (EIf (EBinOp "==" (EVar "n") (ELit (LInt 1))) (ELit (LString "a new error")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " new errors"))))) (DoLet false false (PVar "shown") (EMatch (EApp (EVar "head") (EVar "errors")) (arm (PCon "Some" (PRec "Finding" ((rf "fdFile" (PVar "path")) (rf "fdDiag" (PCon "Diag" PWild PWild (PVar "message") (PVar "loc") PWild PWild PWild))) false)) () (EBlock (DoLet false false (PVar "at") (EApp (EApp (EVar "placeText") (EVar "snap")) (EApp (EApp (EVar "Site") (EVar "path")) (EApp (EApp (EVar "optionOr") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 1))) (ELit (LInt 0)))) (EVar "loc"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString ": ")) (EApp (EVar "$core.display") (EVar "message"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString ")")))))) (arm (PCon "None") () (ELit (LString ""))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the renamed project would have ")) (EApp (EVar "$core.display") (EVar "counted"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "shown"))) (ELit (LString ""))))))
(DTypeSig false "mostPlaces" (TyCon "Int"))
(DFunDef false "mostPlaces" () (ELit (LInt 3)))
(DTypeSig false "placeText" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Site") (TyCon "String"))))
(DFunDef false "placeText" ((PVar "snap") (PCon "Site" (PVar "path") (PVar "loc"))) (EBlock (DoLet false false (PVar "below") (EApp (EApp (EVar "optionOr") (EVar "path")) (EApp (EApp (EVar "stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "snapshotRoot") (EVar "snap")))) (ELit (LString "/")))) (EVar "path")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "below"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "locLine") (EVar "loc"))))) (ELit (LString ""))))))
