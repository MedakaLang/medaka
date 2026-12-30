# META
source_lines=120
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/rename_check.mdk — a rename the index plans (`tools/agent_rename.mdk`)
-- and the compiler checks, for `medaka mcp` and for the language server, so that an
-- agent and an editor are given the same edits and the same refusals.

import driver.diagnostic_value.{diagIsError}
import frontend.ast.{Loc}
import list.{lookup}
import tools.agent_rename.{
  DerivedNames, Refusal, Rename(..), planRename, readersOf
}
import tools.agent_symbols.{Site, Snapshot, Target}
import tools.change_check.{ChangeCheck(..), checkAfterFirst}
import driver.interface_files.{PreludeInputs(..)}
import tools.diagnostic_delta.{Delta(..), Finding(..), Unclear(..), mistakes}
import tools.field_uses.{FieldCheck(..)}
import tools.text_edits.{FileEdit(..), renamedLocs}

{- | The rename of [target] to [new] over the project of [snap], with what [prose] makes
   of the comments that name it, and the check of the project so renamed.  The checks
   load about [limit] files. -}
export
checkedRename : DerivedNames ->
  PreludeInputs ->
  Snapshot ->
  Int ->
  (Rename -> Rename) ->
  Target ->
  String ->
  <IO> Result Refusal (Rename, ChangeCheck)
checkedRename derived toolchain snap limit prose target new =
  let check = renameCheck toolchain snap limit (Ref None)
  do
    found <- planRename
      derived
      (fieldCheck << check)
      toolchain.pnStdlibDir
      snap
      target
      new
    let plan = prose found
    Ok (plan, check plan.rnEdits)

{- | The errors the renamed project would have and this one may not: with any, the rename
   is not to be made. -}
export
errorsAfter : ChangeCheck -> List Finding
errorsAfter check =
  errorsAmong
    (check.ccDelta.dlNew ++ flatMap (u => u.ucAfter) check.ccDelta.dlUnclear)

{- | The uses that read the field of [target], among those of its name that the index
   cannot tell from another record's, by the checks a rename of the field makes.
   `None` where they decide nothing: the project has errors, or a use is in a file no
   check reads. -}
export
fieldReaders : PreludeInputs ->
  Snapshot ->
  Int ->
  Target ->
  <IO> Option (List Site)
fieldReaders toolchain snap limit target =
  let check = renameCheck toolchain snap limit (Ref None)
  readersOf (fieldCheck << check) snap target

-- The check of a rename's edits.  A rename of a field asks for the check of several
-- sets of edits, and the answer needs that of the last, which [last] keeps.
renameCheck : PreludeInputs ->
  Snapshot ->
  Int ->
  Ref (Option (List (String, String), ChangeCheck)) ->
  List FileEdit ->
  <IO> ChangeCheck
renameCheck toolchain snap limit last edits =
  let texts = map (e => (e.fePath, e.feAfter)) edits
  match !last
    Some (held, check) if held == texts => check
    _ =>
      let check = checkAfterFirst toolchain snap limit (movesOf edits) edits
      last := Some (texts, check)
      check

-- Where a place of a file may be once [edits] rename in it.
movesOf : List FileEdit -> String -> Loc -> List Loc
movesOf edits =
  let moves = map (e => (e.fePath, renamedLocs e)) edits
  path loc => match lookup path moves
    Some move => move loc
    None => [loc]

errorsAmong : List Finding -> List Finding
errorsAmong = filter (f => diagIsError f.fdDiag)

-- What a check says to the question of which uses read a renamed field.  Its errors
-- tell only when they are all the rename's.  A file whose names do not resolve has no
-- types checked, which is one round's state while the check has errors, and a file
-- that went unread when it has none.
fieldCheck : ChangeCheck -> FieldCheck
fieldCheck check =
  let delta = check.ccDelta
  let before =
    errorsAmong
      (map fst delta.dlKept
        ++ delta.dlGone
        ++ check.ccUnknown
        ++ flatMap (u => u.ucBefore) delta.dlUnclear)
  let errors = errorsAfter check
  let untyped =
    if isEmpty errors then check.ccUntypedBefore ++ check.ccUntypedAfter else []
  let whyNot =
    if isEmpty before then
      None
    else
      let n = mistakes before
      Some
        "the project has \{intToString n} \{if n == 1 then "error" else "errors"} now, so the errors of a check would not tell: correct them and call again"
  FieldCheck {
    fcErrors = errors,
    fcWhyNot = whyNot,
    fcUnread = check.ccUnchecked ++ untyped,
  }
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "diagIsError" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" false))))
(DUse false (UseGroup ("list") ((mem "lookup" false))))
(DUse false (UseGroup ("tools" "agent_rename") ((mem "DerivedNames" false) (mem "Refusal" false) (mem "Rename" true) (mem "planRename" false) (mem "readersOf" false))))
(DUse false (UseGroup ("tools" "agent_symbols") ((mem "Site" false) (mem "Snapshot" false) (mem "Target" false))))
(DUse false (UseGroup ("tools" "change_check") ((mem "ChangeCheck" true) (mem "checkAfterFirst" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" true))))
(DUse false (UseGroup ("tools" "diagnostic_delta") ((mem "Delta" true) (mem "Finding" true) (mem "Unclear" true) (mem "mistakes" false))))
(DUse false (UseGroup ("tools" "field_uses") ((mem "FieldCheck" true))))
(DUse false (UseGroup ("tools" "text_edits") ((mem "FileEdit" true) (mem "renamedLocs" false))))
(DTypeSig true "checkedRename" (TyFun (TyCon "DerivedNames") (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Snapshot") (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "Rename") (TyCon "Rename")) (TyFun (TyCon "Target") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "Refusal")) (TyTuple (TyCon "Rename") (TyCon "ChangeCheck"))))))))))))
(DFunDef false "checkedRename" ((PVar "derived") (PVar "toolchain") (PVar "snap") (PVar "limit") (PVar "prose") (PVar "target") (PVar "new")) (EBlock (DoLet false false (PVar "check") (EApp (EApp (EApp (EApp (EVar "renameCheck") (EVar "toolchain")) (EVar "snap")) (EVar "limit")) (EApp (EVar "Ref") (EVar "None")))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "planRename") (EVar "derived")) (EBinOp "<<" (EVar "fieldCheck") (EVar "check"))) (EFieldAccess (EVar "toolchain") "pnStdlibDir")) (EVar "snap")) (EVar "target")) (EVar "new"))) (ELam ((PVar "found")) (ELet false (PVar "plan") (EApp (EVar "prose") (EVar "found")) (EApp (EVar "Ok") (ETuple (EVar "plan") (EApp (EVar "check") (EFieldAccess (EVar "plan") "rnEdits"))))))))))
(DTypeSig true "errorsAfter" (TyFun (TyCon "ChangeCheck") (TyApp (TyCon "List") (TyCon "Finding"))))
(DFunDef false "errorsAfter" ((PVar "check")) (EApp (EVar "errorsAmong") (EBinOp "++" (EFieldAccess (EFieldAccess (EVar "check") "ccDelta") "dlNew") (EApp (EApp (EVar "flatMap") (ELam ((PVar "u")) (EFieldAccess (EVar "u") "ucAfter"))) (EFieldAccess (EFieldAccess (EVar "check") "ccDelta") "dlUnclear")))))
(DTypeSig true "fieldReaders" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Snapshot") (TyFun (TyCon "Int") (TyFun (TyCon "Target") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Site")))))))))
(DFunDef false "fieldReaders" ((PVar "toolchain") (PVar "snap") (PVar "limit") (PVar "target")) (EBlock (DoLet false false (PVar "check") (EApp (EApp (EApp (EApp (EVar "renameCheck") (EVar "toolchain")) (EVar "snap")) (EVar "limit")) (EApp (EVar "Ref") (EVar "None")))) (DoExpr (EApp (EApp (EApp (EVar "readersOf") (EBinOp "<<" (EVar "fieldCheck") (EVar "check"))) (EVar "snap")) (EVar "target")))))
(DTypeSig false "renameCheck" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Snapshot") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "ChangeCheck")))) (TyFun (TyApp (TyCon "List") (TyCon "FileEdit")) (TyEffect ("IO") None (TyCon "ChangeCheck"))))))))
(DFunDef false "renameCheck" ((PVar "toolchain") (PVar "snap") (PVar "limit") (PVar "last") (PVar "edits")) (EBlock (DoLet false false (PVar "texts") (EApp (EApp (EVar "map") (ELam ((PVar "e")) (ETuple (EFieldAccess (EVar "e") "fePath") (EFieldAccess (EVar "e") "feAfter")))) (EVar "edits"))) (DoExpr (EMatch (EUnOp "!" (EVar "last")) (arm (PCon "Some" (PTuple (PVar "held") (PVar "check"))) ((GBool (EBinOp "==" (EVar "held") (EVar "texts")))) (EVar "check")) (arm PWild () (EBlock (DoLet false false (PVar "check") (EApp (EApp (EApp (EApp (EApp (EVar "checkAfterFirst") (EVar "toolchain")) (EVar "snap")) (EVar "limit")) (EApp (EVar "movesOf") (EVar "edits"))) (EVar "edits"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "last")) (EApp (EVar "Some") (ETuple (EVar "texts") (EVar "check"))))) (DoExpr (EVar "check"))))))))
(DTypeSig false "movesOf" (TyFun (TyApp (TyCon "List") (TyCon "FileEdit")) (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyApp (TyCon "List") (TyCon "Loc"))))))
(DFunDef false "movesOf" ((PVar "edits")) (EBlock (DoLet false false (PVar "moves") (EApp (EApp (EVar "map") (ELam ((PVar "e")) (ETuple (EFieldAccess (EVar "e") "fePath") (EApp (EVar "renamedLocs") (EVar "e"))))) (EVar "edits"))) (DoExpr (ELam ((PVar "path") (PVar "loc")) (EMatch (EApp (EApp (EVar "lookup") (EVar "path")) (EVar "moves")) (arm (PCon "Some" (PVar "move")) () (EApp (EVar "move") (EVar "loc"))) (arm (PCon "None") () (EListLit (EVar "loc"))))))))
(DTypeSig false "errorsAmong" (TyFun (TyApp (TyCon "List") (TyCon "Finding")) (TyApp (TyCon "List") (TyCon "Finding"))))
(DFunDef false "errorsAmong" () (EApp (EVar "filter") (ELam ((PVar "f")) (EApp (EVar "diagIsError") (EFieldAccess (EVar "f") "fdDiag")))))
(DTypeSig false "fieldCheck" (TyFun (TyCon "ChangeCheck") (TyCon "FieldCheck")))
(DFunDef false "fieldCheck" ((PVar "check")) (EBlock (DoLet false false (PVar "delta") (EFieldAccess (EVar "check") "ccDelta")) (DoLet false false (PVar "before") (EApp (EVar "errorsAmong") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "map") (EVar "fst")) (EFieldAccess (EVar "delta") "dlKept")) (EFieldAccess (EVar "delta") "dlGone")) (EFieldAccess (EVar "check") "ccUnknown")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "u")) (EFieldAccess (EVar "u") "ucBefore"))) (EFieldAccess (EVar "delta") "dlUnclear"))))) (DoLet false false (PVar "errors") (EApp (EVar "errorsAfter") (EVar "check"))) (DoLet false false (PVar "untyped") (EIf (EApp (EVar "isEmpty") (EVar "errors")) (EBinOp "++" (EFieldAccess (EVar "check") "ccUntypedBefore") (EFieldAccess (EVar "check") "ccUntypedAfter")) (EListLit))) (DoLet false false (PVar "whyNot") (EIf (EApp (EVar "isEmpty") (EVar "before")) (EVar "None") (EBlock (DoLet false false (PVar "n") (EApp (EVar "mistakes") (EVar "before"))) (DoExpr (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the project has ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EIf (EBinOp "==" (EVar "n") (ELit (LInt 1))) (ELit (LString "error")) (ELit (LString "errors"))))) (ELit (LString " now, so the errors of a check would not tell: correct them and call again")))))))) (DoExpr (ERecordCreate "FieldCheck" ((fa "fcErrors" (EVar "errors")) (fa "fcWhyNot" (EVar "whyNot")) (fa "fcUnread" (EBinOp "++" (EFieldAccess (EVar "check") "ccUnchecked") (EVar "untyped"))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "diagIsError" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" false))))
(DUse false (UseGroup ("list") ((mem "lookup" false))))
(DUse false (UseGroup ("tools" "agent_rename") ((mem "DerivedNames" false) (mem "Refusal" false) (mem "Rename" true) (mem "planRename" false) (mem "readersOf" false))))
(DUse false (UseGroup ("tools" "agent_symbols") ((mem "Site" false) (mem "Snapshot" false) (mem "Target" false))))
(DUse false (UseGroup ("tools" "change_check") ((mem "ChangeCheck" true) (mem "checkAfterFirst" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" true))))
(DUse false (UseGroup ("tools" "diagnostic_delta") ((mem "Delta" true) (mem "Finding" true) (mem "Unclear" true) (mem "mistakes" false))))
(DUse false (UseGroup ("tools" "field_uses") ((mem "FieldCheck" true))))
(DUse false (UseGroup ("tools" "text_edits") ((mem "FileEdit" true) (mem "renamedLocs" false))))
(DTypeSig true "checkedRename" (TyFun (TyCon "DerivedNames") (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Snapshot") (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "Rename") (TyCon "Rename")) (TyFun (TyCon "Target") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "Refusal")) (TyTuple (TyCon "Rename") (TyCon "ChangeCheck"))))))))))))
(DFunDef false "checkedRename" ((PVar "derived") (PVar "toolchain") (PVar "snap") (PVar "limit") (PVar "prose") (PVar "target") (PVar "new")) (EBlock (DoLet false false (PVar "check") (EApp (EApp (EApp (EApp (EVar "renameCheck") (EVar "toolchain")) (EVar "snap")) (EVar "limit")) (EApp (EVar "Ref") (EVar "None")))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "planRename") (EVar "derived")) (EBinOp "<<" (EVar "fieldCheck") (EVar "check"))) (EFieldAccess (EVar "toolchain") "pnStdlibDir")) (EVar "snap")) (EVar "target")) (EVar "new"))) (ELam ((PVar "found")) (ELet false (PVar "plan") (EApp (EVar "prose") (EVar "found")) (EApp (EVar "Ok") (ETuple (EVar "plan") (EApp (EVar "check") (EFieldAccess (EVar "plan") "rnEdits"))))))))))
(DTypeSig true "errorsAfter" (TyFun (TyCon "ChangeCheck") (TyApp (TyCon "List") (TyCon "Finding"))))
(DFunDef false "errorsAfter" ((PVar "check")) (EApp (EVar "errorsAmong") (EBinOp "++" (EFieldAccess (EFieldAccess (EVar "check") "ccDelta") "dlNew") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "u")) (EFieldAccess (EVar "u") "ucAfter"))) (EFieldAccess (EFieldAccess (EVar "check") "ccDelta") "dlUnclear")))))
(DTypeSig true "fieldReaders" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Snapshot") (TyFun (TyCon "Int") (TyFun (TyCon "Target") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Site")))))))))
(DFunDef false "fieldReaders" ((PVar "toolchain") (PVar "snap") (PVar "limit") (PVar "target")) (EBlock (DoLet false false (PVar "check") (EApp (EApp (EApp (EApp (EVar "renameCheck") (EVar "toolchain")) (EVar "snap")) (EVar "limit")) (EApp (EVar "Ref") (EVar "None")))) (DoExpr (EApp (EApp (EApp (EVar "readersOf") (EBinOp "<<" (EVar "fieldCheck") (EVar "check"))) (EVar "snap")) (EVar "target")))))
(DTypeSig false "renameCheck" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "Snapshot") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "ChangeCheck")))) (TyFun (TyApp (TyCon "List") (TyCon "FileEdit")) (TyEffect ("IO") None (TyCon "ChangeCheck"))))))))
(DFunDef false "renameCheck" ((PVar "toolchain") (PVar "snap") (PVar "limit") (PVar "last") (PVar "edits")) (EBlock (DoLet false false (PVar "texts") (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (ETuple (EFieldAccess (EVar "e") "fePath") (EFieldAccess (EVar "e") "feAfter")))) (EVar "edits"))) (DoExpr (EMatch (EUnOp "!" (EVar "last")) (arm (PCon "Some" (PTuple (PVar "held") (PVar "check"))) ((GBool (EBinOp "==" (EVar "held") (EVar "texts")))) (EVar "check")) (arm PWild () (EBlock (DoLet false false (PVar "check") (EApp (EApp (EApp (EApp (EApp (EVar "checkAfterFirst") (EVar "toolchain")) (EVar "snap")) (EVar "limit")) (EApp (EVar "movesOf") (EVar "edits"))) (EVar "edits"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "last")) (EApp (EVar "Some") (ETuple (EVar "texts") (EVar "check"))))) (DoExpr (EVar "check"))))))))
(DTypeSig false "movesOf" (TyFun (TyApp (TyCon "List") (TyCon "FileEdit")) (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyApp (TyCon "List") (TyCon "Loc"))))))
(DFunDef false "movesOf" ((PVar "edits")) (EBlock (DoLet false false (PVar "moves") (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (ETuple (EFieldAccess (EVar "e") "fePath") (EApp (EVar "renamedLocs") (EVar "e"))))) (EVar "edits"))) (DoExpr (ELam ((PVar "path") (PVar "loc")) (EMatch (EApp (EApp (EVar "lookup") (EVar "path")) (EVar "moves")) (arm (PCon "Some" (PVar "move")) () (EApp (EVar "move") (EVar "loc"))) (arm (PCon "None") () (EListLit (EVar "loc"))))))))
(DTypeSig false "errorsAmong" (TyFun (TyApp (TyCon "List") (TyCon "Finding")) (TyApp (TyCon "List") (TyCon "Finding"))))
(DFunDef false "errorsAmong" () (EApp (EMethodRef "filter") (ELam ((PVar "f")) (EApp (EVar "diagIsError") (EFieldAccess (EVar "f") "fdDiag")))))
(DTypeSig false "fieldCheck" (TyFun (TyCon "ChangeCheck") (TyCon "FieldCheck")))
(DFunDef false "fieldCheck" ((PVar "check")) (EBlock (DoLet false false (PVar "delta") (EFieldAccess (EVar "check") "ccDelta")) (DoLet false false (PVar "before") (EApp (EVar "errorsAmong") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "fst")) (EFieldAccess (EVar "delta") "dlKept")) (EFieldAccess (EVar "delta") "dlGone")) (EFieldAccess (EVar "check") "ccUnknown")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "u")) (EFieldAccess (EVar "u") "ucBefore"))) (EFieldAccess (EVar "delta") "dlUnclear"))))) (DoLet false false (PVar "errors") (EApp (EVar "errorsAfter") (EVar "check"))) (DoLet false false (PVar "untyped") (EIf (EApp (EMethodRef "isEmpty") (EVar "errors")) (EBinOp "++" (EFieldAccess (EVar "check") "ccUntypedBefore") (EFieldAccess (EVar "check") "ccUntypedAfter")) (EListLit))) (DoLet false false (PVar "whyNot") (EIf (EApp (EMethodRef "isEmpty") (EVar "before")) (EVar "None") (EBlock (DoLet false false (PVar "n") (EApp (EVar "mistakes") (EVar "before"))) (DoExpr (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the project has ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EIf (EBinOp "==" (EVar "n") (ELit (LInt 1))) (ELit (LString "error")) (ELit (LString "errors"))))) (ELit (LString " now, so the errors of a check would not tell: correct them and call again")))))))) (DoExpr (ERecordCreate "FieldCheck" ((fa "fcErrors" (EVar "errors")) (fa "fcWhyNot" (EVar "whyNot")) (fa "fcUnread" (EBinOp "++" (EFieldAccess (EVar "check") "ccUnchecked") (EVar "untyped"))))))))
