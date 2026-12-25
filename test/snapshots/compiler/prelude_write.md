# META
source_lines=114
stages=DESUGAR,MARK
# SOURCE
-- compiler/driver/prelude_write.mdk: what a writer of saved files shares:
-- the one elaboration of the prelude, and the atomic replacement of a set of
-- files.  `tools/interface_cmd.mdk` writes beside sources,
-- `driver/module_store.mdk` into a store.

import support.path.{baseName, joinPath, hostTextAt}
import map.{entries}
import frontend.desugar_cache.{desugaredPrelude}
import frontend.resolve.{resolveGraph, openWalk}
import types.prelude_elab.{PreludeElab, preludeElabOf, binderSpan}
import types.publish.{CheckedProgram(..), TcReport(..)}
import types.tc_types.{DriveOutputs(..)}
import types.typecheck.{defaultDriveInputs, elaborateModulesWithReport}

-- The elaborated trees of [coreSrc] under [runtimeSrc], with no user module:
-- the value `types.prelude_elab` holds.  This must be the process's first
-- drive, because the evidence and local-name counters it records start from the
-- process's own, which is zero only before any drive.
export
elaborateCore : String -> String -> Result String PreludeElab
elaborateCore runtimeSrc coreSrc =
  let (_, report, outputs) =
    elaborateModulesWithReport
      defaultDriveInputs
      False
      None
      (resolveGraph
        (openWalk (desugaredPrelude runtimeSrc) (desugaredPrelude coreSrc))
        [])
  match report.trChecked
    None => Err "the elaboration left no checked program"
    Some c => match c.cpTrees
      None => Err "the elaboration left no trees"
      Some (trees, _) =>
        if outputs.doHadTypeErrors then
          Err "the elaboration had type errors"
        else match binderSpan trees
          None => Err "the trees' binder ordinals are not one contiguous run"
          Some _ =>
            Ok
              (preludeElabOf trees c.cpEvidence (map snd (entries c.cpBinders)))

-- Each text goes into a staging directory beside the first target and is then
-- renamed over its target, so a reader never sees a half-written file and a
-- write that fails before the renames leaves every target as it was.  The
-- directory is this writer's alone (`stagingDir`), so concurrent writers, even of
-- the same module, never share a staging file; it is removed on every path.  The
-- targets lie on one file system.
export
writeAllAtomically : List (String, String) -> <IO> Result String Unit
writeAllAtomically [] = Ok ()
writeAllAtomically (files@((first, _) :: _)) =
  match stagingDir first stagingTries
    Err e => Err "cannot make a staging directory beside `\{first}`: \{e}"
    Ok dir =>
      let staged =
        map
          (f => Staged {
            stStaging = joinPath dir (baseName (fst f)),
            stTarget = fst f,
            stText = snd f,
          })
          files
      let result = do
        _ <- traverse stageFile staged
        traverse moveFile staged
      let _ = map (st => removeFile st.stStaging) staged
      bestEffort
        "removing the staging dir after the moves; every staging file was removed above, so it is non-empty only when one of those removals failed"
        (removeDir dir)
      map (_ => ()) result

-- How many staging directories this process has named.
stageSerial : Ref Int
stageSerial = Ref 0

-- The names tried before a staging directory is given up: one is taken only by
-- what a writer of this process id left behind when it was killed.
stagingTries : Int
stagingTries = 16

-- A new directory beside [first], named by this process and a serial of its
-- own.  `makeDir` fails on a name that is there, so a directory it made belongs
-- to this call alone, whatever another process, or one of this id in another
-- process namespace, names its own.  No process is started for it: a compiler
-- writes hundreds of files a run, from a heap of gigabytes.
stagingDir : String -> Int -> <IO> Result String String
stagingDir first tries =
  let serial = !stageSerial
  stageSerial := serial + 1
  let dir =
    "\{first}.new.\{intToString (processIdRaw ())}.\{intToString serial}"
  match makeDir dir
    Ok _ => Ok dir
    Err e =>
      if tries <= 1 then
        Err (hostTextAt dir e)
      else
        stagingDir first (tries - 1)

-- One text on its way to its target through a staging file.
data Staged = Staged { stStaging : String, stTarget : String, stText : String }

stageFile : Staged -> <IO> Result String Unit
stageFile st = match writeFile st.stStaging st.stText
  Err e => Err "cannot write `\{st.stStaging}`: \{hostTextAt st.stStaging e}"
  Ok _ => Ok ()

moveFile : Staged -> <IO> Result String Unit
moveFile st = match rename st.stStaging st.stTarget
  Ok _ => Ok ()
  Err e =>
    Err
      "cannot move `\{st.stStaging}` to `\{st.stTarget}`: \{hostTextAt st.stStaging e}"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "baseName" false) (mem "joinPath" false) (mem "hostTextAt" false))))
(DUse false (UseGroup ("map") ((mem "entries" false))))
(DUse false (UseGroup ("frontend" "desugar_cache") ((mem "desugaredPrelude" false))))
(DUse false (UseGroup ("frontend" "resolve") ((mem "resolveGraph" false) (mem "openWalk" false))))
(DUse false (UseGroup ("types" "prelude_elab") ((mem "PreludeElab" false) (mem "preludeElabOf" false) (mem "binderSpan" false))))
(DUse false (UseGroup ("types" "publish") ((mem "CheckedProgram" true) (mem "TcReport" true))))
(DUse false (UseGroup ("types" "tc_types") ((mem "DriveOutputs" true))))
(DUse false (UseGroup ("types" "typecheck") ((mem "defaultDriveInputs" false) (mem "elaborateModulesWithReport" false))))
(DTypeSig true "elaborateCore" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "PreludeElab")))))
(DFunDef false "elaborateCore" ((PVar "runtimeSrc") (PVar "coreSrc")) (EBlock (DoLet false false (PTuple PWild (PVar "report") (PVar "outputs")) (EApp (EApp (EApp (EApp (EVar "elaborateModulesWithReport") (EVar "defaultDriveInputs")) (EVar "False")) (EVar "None")) (EApp (EApp (EVar "resolveGraph") (EApp (EApp (EVar "openWalk") (EApp (EVar "desugaredPrelude") (EVar "runtimeSrc"))) (EApp (EVar "desugaredPrelude") (EVar "coreSrc")))) (EListLit)))) (DoExpr (EMatch (EFieldAccess (EVar "report") "trChecked") (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "the elaboration left no checked program")))) (arm (PCon "Some" (PVar "c")) () (EMatch (EFieldAccess (EVar "c") "cpTrees") (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "the elaboration left no trees")))) (arm (PCon "Some" (PTuple (PVar "trees") PWild)) () (EIf (EFieldAccess (EVar "outputs") "doHadTypeErrors") (EApp (EVar "Err") (ELit (LString "the elaboration had type errors"))) (EMatch (EApp (EVar "binderSpan") (EVar "trees")) (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "the trees' binder ordinals are not one contiguous run")))) (arm (PCon "Some" PWild) () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "preludeElabOf") (EVar "trees")) (EFieldAccess (EVar "c") "cpEvidence")) (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EVar "entries") (EFieldAccess (EVar "c") "cpBinders")))))))))))))))
(DTypeSig true "writeAllAtomically" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "writeAllAtomically" ((PList)) (EApp (EVar "Ok") (ELit LUnit)))
(DFunDef false "writeAllAtomically" ((PAs "files" (PCons (PTuple (PVar "first") PWild) PWild))) (EMatch (EApp (EApp (EVar "stagingDir") (EVar "first")) (EVar "stagingTries")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "cannot make a staging directory beside `")) (EApp (EVar "$core.display") (EVar "first"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "dir")) () (EBlock (DoLet false false (PVar "staged") (EApp (EApp (EVar "map") (ELam ((PVar "f")) (ERecordCreate "Staged" ((fa "stStaging" (EApp (EApp (EVar "joinPath") (EVar "dir")) (EApp (EVar "baseName") (EApp (EVar "fst") (EVar "f"))))) (fa "stTarget" (EApp (EVar "fst") (EVar "f"))) (fa "stText" (EApp (EVar "snd") (EVar "f"))))))) (EVar "files"))) (DoLet false false (PVar "result") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "traverse") (EVar "stageFile")) (EVar "staged"))) (ELam (PWild) (EApp (EApp (EVar "traverse") (EVar "moveFile")) (EVar "staged"))))) (DoLet false false PWild (EApp (EApp (EVar "map") (ELam ((PVar "st")) (EApp (EVar "removeFile") (EFieldAccess (EVar "st") "stStaging")))) (EVar "staged"))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "removing the staging dir after the moves; every staging file was removed above, so it is non-empty only when one of those removals failed"))) (EApp (EVar "removeDir") (EVar "dir")))) (DoExpr (EApp (EApp (EVar "map") (ELam (PWild) (ELit LUnit))) (EVar "result")))))))
(DTypeSig false "stageSerial" (TyApp (TyCon "Ref") (TyCon "Int")))
(DFunDef false "stageSerial" () (EApp (EVar "Ref") (ELit (LInt 0))))
(DTypeSig false "stagingTries" (TyCon "Int"))
(DFunDef false "stagingTries" () (ELit (LInt 16)))
(DTypeSig false "stagingDir" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "stagingDir" ((PVar "first") (PVar "tries")) (EBlock (DoLet false false (PVar "serial") (EUnOp "!" (EVar "stageSerial"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "stageSerial")) (EBinOp "+" (EVar "serial") (ELit (LInt 1))))) (DoLet false false (PVar "dir") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "first"))) (ELit (LString ".new."))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "processIdRaw") (ELit LUnit))))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "serial")))) (ELit (LString "")))) (DoExpr (EMatch (EApp (EVar "makeDir") (EVar "dir")) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (EVar "dir"))) (arm (PCon "Err" (PVar "e")) () (EIf (EBinOp "<=" (EVar "tries") (ELit (LInt 1))) (EApp (EVar "Err") (EApp (EApp (EVar "hostTextAt") (EVar "dir")) (EVar "e"))) (EApp (EApp (EVar "stagingDir") (EVar "first")) (EBinOp "-" (EVar "tries") (ELit (LInt 1))))))))))
(DData Private "Staged" () ((variant "Staged" (ConNamed (field "stStaging" (TyCon "String")) (field "stTarget" (TyCon "String")) (field "stText" (TyCon "String"))))) ())
(DTypeSig false "stageFile" (TyFun (TyCon "Staged") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "stageFile" ((PVar "st")) (EMatch (EApp (EApp (EVar "writeFile") (EFieldAccess (EVar "st") "stStaging")) (EFieldAccess (EVar "st") "stText")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "cannot write `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "st") "stStaging"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EFieldAccess (EVar "st") "stStaging")) (EVar "e")))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (ELit LUnit)))))
(DTypeSig false "moveFile" (TyFun (TyCon "Staged") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "moveFile" ((PVar "st")) (EMatch (EApp (EApp (EVar "rename") (EFieldAccess (EVar "st") "stStaging")) (EFieldAccess (EVar "st") "stTarget")) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "cannot move `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "st") "stStaging"))) (ELit (LString "` to `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "st") "stTarget"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EFieldAccess (EVar "st") "stStaging")) (EVar "e")))) (ELit (LString "")))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "baseName" false) (mem "joinPath" false) (mem "hostTextAt" false))))
(DUse false (UseGroup ("map") ((mem "entries" false))))
(DUse false (UseGroup ("frontend" "desugar_cache") ((mem "desugaredPrelude" false))))
(DUse false (UseGroup ("frontend" "resolve") ((mem "resolveGraph" false) (mem "openWalk" false))))
(DUse false (UseGroup ("types" "prelude_elab") ((mem "PreludeElab" false) (mem "preludeElabOf" false) (mem "binderSpan" false))))
(DUse false (UseGroup ("types" "publish") ((mem "CheckedProgram" true) (mem "TcReport" true))))
(DUse false (UseGroup ("types" "tc_types") ((mem "DriveOutputs" true))))
(DUse false (UseGroup ("types" "typecheck") ((mem "defaultDriveInputs" false) (mem "elaborateModulesWithReport" false))))
(DTypeSig true "elaborateCore" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "PreludeElab")))))
(DFunDef false "elaborateCore" ((PVar "runtimeSrc") (PVar "coreSrc")) (EBlock (DoLet false false (PTuple PWild (PVar "report") (PVar "outputs")) (EApp (EApp (EApp (EApp (EVar "elaborateModulesWithReport") (EVar "defaultDriveInputs")) (EVar "False")) (EVar "None")) (EApp (EApp (EVar "resolveGraph") (EApp (EApp (EVar "openWalk") (EApp (EVar "desugaredPrelude") (EVar "runtimeSrc"))) (EApp (EVar "desugaredPrelude") (EVar "coreSrc")))) (EListLit)))) (DoExpr (EMatch (EFieldAccess (EVar "report") "trChecked") (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "the elaboration left no checked program")))) (arm (PCon "Some" (PVar "c")) () (EMatch (EFieldAccess (EVar "c") "cpTrees") (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "the elaboration left no trees")))) (arm (PCon "Some" (PTuple (PVar "trees") PWild)) () (EIf (EFieldAccess (EVar "outputs") "doHadTypeErrors") (EApp (EVar "Err") (ELit (LString "the elaboration had type errors"))) (EMatch (EApp (EVar "binderSpan") (EVar "trees")) (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "the trees' binder ordinals are not one contiguous run")))) (arm (PCon "Some" PWild) () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "preludeElabOf") (EVar "trees")) (EFieldAccess (EVar "c") "cpEvidence")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EVar "entries") (EFieldAccess (EVar "c") "cpBinders")))))))))))))))
(DTypeSig true "writeAllAtomically" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "writeAllAtomically" ((PList)) (EApp (EVar "Ok") (ELit LUnit)))
(DFunDef false "writeAllAtomically" ((PAs "files" (PCons (PTuple (PVar "first") PWild) PWild))) (EMatch (EApp (EApp (EVar "stagingDir") (EVar "first")) (EVar "stagingTries")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "cannot make a staging directory beside `")) (EApp (EVar "$core.display") (EVar "first"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EVar "e"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "dir")) () (EBlock (DoLet false false (PVar "staged") (EApp (EApp (EMethodRef "map") (ELam ((PVar "f")) (ERecordCreate "Staged" ((fa "stStaging" (EApp (EApp (EVar "joinPath") (EVar "dir")) (EApp (EVar "baseName") (EApp (EVar "fst") (EVar "f"))))) (fa "stTarget" (EApp (EVar "fst") (EVar "f"))) (fa "stText" (EApp (EVar "snd") (EVar "f"))))))) (EVar "files"))) (DoLet false false (PVar "result") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EMethodRef "traverse") (EVar "stageFile")) (EVar "staged"))) (ELam (PWild) (EApp (EApp (EMethodRef "traverse") (EVar "moveFile")) (EVar "staged"))))) (DoLet false false PWild (EApp (EApp (EMethodRef "map") (ELam ((PVar "st")) (EApp (EVar "removeFile") (EFieldAccess (EVar "st") "stStaging")))) (EVar "staged"))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "removing the staging dir after the moves; every staging file was removed above, so it is non-empty only when one of those removals failed"))) (EApp (EVar "removeDir") (EVar "dir")))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam (PWild) (ELit LUnit))) (EVar "result")))))))
(DTypeSig false "stageSerial" (TyApp (TyCon "Ref") (TyCon "Int")))
(DFunDef false "stageSerial" () (EApp (EVar "Ref") (ELit (LInt 0))))
(DTypeSig false "stagingTries" (TyCon "Int"))
(DFunDef false "stagingTries" () (ELit (LInt 16)))
(DTypeSig false "stagingDir" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "stagingDir" ((PVar "first") (PVar "tries")) (EBlock (DoLet false false (PVar "serial") (EUnOp "!" (EVar "stageSerial"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "stageSerial")) (EBinOp "+" (EVar "serial") (ELit (LInt 1))))) (DoLet false false (PVar "dir") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "first"))) (ELit (LString ".new."))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "processIdRaw") (ELit LUnit))))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "serial")))) (ELit (LString "")))) (DoExpr (EMatch (EApp (EVar "makeDir") (EVar "dir")) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (EVar "dir"))) (arm (PCon "Err" (PVar "e")) () (EIf (EBinOp "<=" (EVar "tries") (ELit (LInt 1))) (EApp (EVar "Err") (EApp (EApp (EVar "hostTextAt") (EVar "dir")) (EVar "e"))) (EApp (EApp (EVar "stagingDir") (EVar "first")) (EBinOp "-" (EVar "tries") (ELit (LInt 1))))))))))
(DData Private "Staged" () ((variant "Staged" (ConNamed (field "stStaging" (TyCon "String")) (field "stTarget" (TyCon "String")) (field "stText" (TyCon "String"))))) ())
(DTypeSig false "stageFile" (TyFun (TyCon "Staged") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "stageFile" ((PVar "st")) (EMatch (EApp (EApp (EVar "writeFile") (EFieldAccess (EVar "st") "stStaging")) (EFieldAccess (EVar "st") "stText")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "cannot write `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "st") "stStaging"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EFieldAccess (EVar "st") "stStaging")) (EVar "e")))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (ELit LUnit)))))
(DTypeSig false "moveFile" (TyFun (TyCon "Staged") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "moveFile" ((PVar "st")) (EMatch (EApp (EApp (EVar "rename") (EFieldAccess (EVar "st") "stStaging")) (EFieldAccess (EVar "st") "stTarget")) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "cannot move `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "st") "stStaging"))) (ELit (LString "` to `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "st") "stTarget"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "hostTextAt") (EFieldAccess (EVar "st") "stStaging")) (EVar "e")))) (ELit (LString "")))))))
