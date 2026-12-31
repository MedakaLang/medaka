# META
source_lines=64
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/lsp_imports.mdk — the quick fixes that import a name the document uses
-- and nothing binds: one for each module that has it (`tools/import_hints.mdk`).

import driver.diagnostic_value.{Diag(..), eachPlace}
import frontend.ast.{Loc(..)}
import json.{Json(..), jArray}
import support.source_index.{offsetToSourcePosition}
import tools.import_edit.{Import, importEdit, importText}
import tools.import_hints.{importsFor, isMissingName}
import tools.lsp_actions.{quickFixKind, requestSpan, touches}
import tools.source_edits.{Replacement(..)}
import tools.lsp_diagnostics.{diagnosticJsonOr, editAction}
import tools.lsp_names.{ProjectDocument, documentIn}
import tools.agent_symbols.{Session}
import tools.source_snapshot.{SourceSnapshot(..)}

{- | The actions for those of [diags] at [range] of the document [snapshot] is of.  The
   project of [document] is asked for only when one of them says that a name is missing. -}
export
importActions : Session ->
  (Unit -> <IO> ProjectDocument) ->
  SourceSnapshot ->
  List Diag ->
  Json ->
  <IO> List Json
importActions session document snapshot diags range =
  let (SourceSnapshot _ _ _ _ index) = snapshot
  let missing = match requestSpan snapshot range
    None => []
    Some span =>
      flatMap eachPlace diags
        |> filter ((d@(Diag _ _ _ loc _ _ _)) =>
          isMissingName d && any (touches index span) loc)
  if isEmpty missing then
    []
  else match documentIn session (document ())
    None => []
    Some (project, path) =>
      flatMap
        (d =>
          let actions =
            map (importAction snapshot d) (importsFor project path d)
          let made = flatMap toList actions
          map (action => action (length made == 1)) made)
        missing

-- The action that adds [wanted] for the diagnostic [d], told whether it is the only one.
importAction : SourceSnapshot -> Diag -> Import -> Option (Bool -> Json)
importAction (snapshot@(SourceSnapshot _ _ _ text index)) d wanted = do
  (Replacement from to new) <- importEdit text wanted
  (line, col) <- offsetToSourcePosition index from
  (endLine, endCol) <- offsetToSourcePosition index to
  let made only =
    editAction
      snapshot
      "Add `\{importText wanted}`"
      quickFixKind
      [(Loc "" line col endLine endCol, None, new)]
      [
        ("isPreferred", JBool only),
        ("diagnostics", jArray [diagnosticJsonOr index JNull d]),
      ]
  _ <- made False
  Some (only => optionOr JNull (made only))
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "Diag" true) (mem "eachPlace" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jArray" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "offsetToSourcePosition" false))))
(DUse false (UseGroup ("tools" "import_edit") ((mem "Import" false) (mem "importEdit" false) (mem "importText" false))))
(DUse false (UseGroup ("tools" "import_hints") ((mem "importsFor" false) (mem "isMissingName" false))))
(DUse false (UseGroup ("tools" "lsp_actions") ((mem "quickFixKind" false) (mem "requestSpan" false) (mem "touches" false))))
(DUse false (UseGroup ("tools" "source_edits") ((mem "Replacement" true))))
(DUse false (UseGroup ("tools" "lsp_diagnostics") ((mem "diagnosticJsonOr" false) (mem "editAction" false))))
(DUse false (UseGroup ("tools" "lsp_names") ((mem "ProjectDocument" false) (mem "documentIn" false))))
(DUse false (UseGroup ("tools" "agent_symbols") ((mem "Session" false))))
(DUse false (UseGroup ("tools" "source_snapshot") ((mem "SourceSnapshot" true))))
(DTypeSig true "importActions" (TyFun (TyCon "Session") (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "ProjectDocument"))) (TyFun (TyCon "SourceSnapshot") (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyFun (TyCon "Json") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Json")))))))))
(DFunDef false "importActions" ((PVar "session") (PVar "document") (PVar "snapshot") (PVar "diags") (PVar "range")) (EBlock (DoLet false false (PCon "SourceSnapshot" PWild PWild PWild PWild (PVar "index")) (EVar "snapshot")) (DoLet false false (PVar "missing") (EMatch (EApp (EApp (EVar "requestSpan") (EVar "snapshot")) (EVar "range")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "span")) () (EBinOp "|>" (EApp (EApp (EVar "flatMap") (EVar "eachPlace")) (EVar "diags")) (EApp (EVar "filter") (ELam ((PAs "d" (PCon "Diag" PWild PWild PWild (PVar "loc") PWild PWild PWild))) (EBinOp "&&" (EApp (EVar "isMissingName") (EVar "d")) (EApp (EApp (EVar "any") (EApp (EApp (EVar "touches") (EVar "index")) (EVar "span"))) (EVar "loc"))))))))) (DoExpr (EIf (EApp (EVar "isEmpty") (EVar "missing")) (EListLit) (EMatch (EApp (EApp (EVar "documentIn") (EVar "session")) (EApp (EVar "document") (ELit LUnit))) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PTuple (PVar "project") (PVar "path"))) () (EApp (EApp (EVar "flatMap") (ELam ((PVar "d")) (EBlock (DoLet false false (PVar "actions") (EApp (EApp (EVar "map") (EApp (EApp (EVar "importAction") (EVar "snapshot")) (EVar "d"))) (EApp (EApp (EApp (EVar "importsFor") (EVar "project")) (EVar "path")) (EVar "d")))) (DoLet false false (PVar "made") (EApp (EApp (EVar "flatMap") (EVar "toList")) (EVar "actions"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "action")) (EApp (EVar "action") (EBinOp "==" (EApp (EVar "length") (EVar "made")) (ELit (LInt 1)))))) (EVar "made")))))) (EVar "missing"))))))))
(DTypeSig false "importAction" (TyFun (TyCon "SourceSnapshot") (TyFun (TyCon "Diag") (TyFun (TyCon "Import") (TyApp (TyCon "Option") (TyFun (TyCon "Bool") (TyCon "Json")))))))
(DFunDef false "importAction" ((PAs "snapshot" (PCon "SourceSnapshot" PWild PWild PWild (PVar "text") (PVar "index"))) (PVar "d") (PVar "wanted")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "importEdit") (EVar "text")) (EVar "wanted"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PCon "Replacement" (PVar "from") (PVar "to") (PVar "new")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "offsetToSourcePosition") (EVar "index")) (EVar "from"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "line") (PVar "col")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "offsetToSourcePosition") (EVar "index")) (EVar "to"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "endLine") (PVar "endCol")) () (ELet false (PVar "made") (ELam ((PVar "only")) (EApp (EApp (EApp (EApp (EApp (EVar "editAction") (EVar "snapshot")) (EBinOp "++" (EBinOp "++" (ELit (LString "Add `")) (EApp (EVar "$core.display") (EApp (EVar "importText") (EVar "wanted")))) (ELit (LString "`")))) (EVar "quickFixKind")) (EListLit (ETuple (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (EVar "line")) (EVar "col")) (EVar "endLine")) (EVar "endCol")) (EVar "None") (EVar "new")))) (EListLit (ETuple (ELit (LString "isPreferred")) (EApp (EVar "JBool") (EVar "only"))) (ETuple (ELit (LString "diagnostics")) (EApp (EVar "jArray") (EListLit (EApp (EApp (EApp (EVar "diagnosticJsonOr") (EVar "index")) (EVar "JNull")) (EVar "d")))))))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "made") (EVar "False"))) (ELam (PWild) (EApp (EVar "Some") (ELam ((PVar "only")) (EApp (EApp (EVar "optionOr") (EVar "JNull")) (EApp (EVar "made") (EVar "only")))))))))))))))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "Diag" true) (mem "eachPlace" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jArray" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "offsetToSourcePosition" false))))
(DUse false (UseGroup ("tools" "import_edit") ((mem "Import" false) (mem "importEdit" false) (mem "importText" false))))
(DUse false (UseGroup ("tools" "import_hints") ((mem "importsFor" false) (mem "isMissingName" false))))
(DUse false (UseGroup ("tools" "lsp_actions") ((mem "quickFixKind" false) (mem "requestSpan" false) (mem "touches" false))))
(DUse false (UseGroup ("tools" "source_edits") ((mem "Replacement" true))))
(DUse false (UseGroup ("tools" "lsp_diagnostics") ((mem "diagnosticJsonOr" false) (mem "editAction" false))))
(DUse false (UseGroup ("tools" "lsp_names") ((mem "ProjectDocument" false) (mem "documentIn" false))))
(DUse false (UseGroup ("tools" "agent_symbols") ((mem "Session" false))))
(DUse false (UseGroup ("tools" "source_snapshot") ((mem "SourceSnapshot" true))))
(DTypeSig true "importActions" (TyFun (TyCon "Session") (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "ProjectDocument"))) (TyFun (TyCon "SourceSnapshot") (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyFun (TyCon "Json") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Json")))))))))
(DFunDef false "importActions" ((PVar "session") (PVar "document") (PVar "snapshot") (PVar "diags") (PVar "range")) (EBlock (DoLet false false (PCon "SourceSnapshot" PWild PWild PWild PWild (PVar "index")) (EVar "snapshot")) (DoLet false false (PVar "missing") (EMatch (EApp (EApp (EVar "requestSpan") (EVar "snapshot")) (EVar "range")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "span")) () (EBinOp "|>" (EApp (EApp (EDictApp "flatMap") (EVar "eachPlace")) (EVar "diags")) (EApp (EMethodRef "filter") (ELam ((PAs "d" (PCon "Diag" PWild PWild PWild (PVar "loc") PWild PWild PWild))) (EBinOp "&&" (EApp (EVar "isMissingName") (EVar "d")) (EApp (EApp (EDictApp "any") (EApp (EApp (EVar "touches") (EMethodRef "index")) (EVar "span"))) (EVar "loc"))))))))) (DoExpr (EIf (EApp (EMethodRef "isEmpty") (EVar "missing")) (EListLit) (EMatch (EApp (EApp (EVar "documentIn") (EVar "session")) (EApp (EVar "document") (ELit LUnit))) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PTuple (PVar "project") (PVar "path"))) () (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "d")) (EBlock (DoLet false false (PVar "actions") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "importAction") (EVar "snapshot")) (EVar "d"))) (EApp (EApp (EApp (EVar "importsFor") (EVar "project")) (EVar "path")) (EVar "d")))) (DoLet false false (PVar "made") (EApp (EApp (EDictApp "flatMap") (EMethodRef "toList")) (EVar "actions"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "action")) (EApp (EVar "action") (EBinOp "==" (EApp (EMethodRef "length") (EVar "made")) (ELit (LInt 1)))))) (EVar "made")))))) (EVar "missing"))))))))
(DTypeSig false "importAction" (TyFun (TyCon "SourceSnapshot") (TyFun (TyCon "Diag") (TyFun (TyCon "Import") (TyApp (TyCon "Option") (TyFun (TyCon "Bool") (TyCon "Json")))))))
(DFunDef false "importAction" ((PAs "snapshot" (PCon "SourceSnapshot" PWild PWild PWild (PVar "text") (PVar "index"))) (PVar "d") (PVar "wanted")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "importEdit") (EVar "text")) (EVar "wanted"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PCon "Replacement" (PVar "from") (PVar "to") (PVar "new")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "offsetToSourcePosition") (EMethodRef "index")) (EVar "from"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "line") (PVar "col")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "offsetToSourcePosition") (EMethodRef "index")) (EVar "to"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "endLine") (PVar "endCol")) () (ELet false (PVar "made") (ELam ((PVar "only")) (EApp (EApp (EApp (EApp (EApp (EVar "editAction") (EVar "snapshot")) (EBinOp "++" (EBinOp "++" (ELit (LString "Add `")) (EApp (EVar "$core.display") (EApp (EVar "importText") (EVar "wanted")))) (ELit (LString "`")))) (EVar "quickFixKind")) (EListLit (ETuple (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (EVar "line")) (EVar "col")) (EVar "endLine")) (EVar "endCol")) (EVar "None") (EVar "new")))) (EListLit (ETuple (ELit (LString "isPreferred")) (EApp (EVar "JBool") (EVar "only"))) (ETuple (ELit (LString "diagnostics")) (EApp (EVar "jArray") (EListLit (EApp (EApp (EApp (EVar "diagnosticJsonOr") (EMethodRef "index")) (EVar "JNull")) (EVar "d")))))))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "made") (EVar "False"))) (ELam (PWild) (EApp (EVar "Some") (ELam ((PVar "only")) (EApp (EApp (EVar "optionOr") (EVar "JNull")) (EApp (EVar "made") (EVar "only")))))))))))))))))))))
