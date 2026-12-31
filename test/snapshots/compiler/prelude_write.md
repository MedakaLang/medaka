# META
source_lines=39
stages=DESUGAR,MARK
# SOURCE
-- compiler/driver/prelude_write.mdk: what a writer of saved interfaces shares:
-- the one elaboration of the prelude.  `tools/interface_cmd.mdk` writes beside
-- sources, `driver/module_store.mdk` into a store.

import map.{entries}
import frontend.desugar_cache.{desugaredPrelude}
import frontend.resolve.{resolveGraph, openWalk}
import types.prelude_elab.{PreludeElab, preludeElabOf, binderSpan}
import types.publish.{CheckedProgram(..), TcReport(..)}
import types.tc_types.{Driven(..), DriveOutputs(..)}
import types.typecheck.{defaultDriveInputs, elaborateModulesWithReport}

-- The elaborated trees of [coreSrc] under [runtimeSrc], with no user module:
-- the value `types.prelude_elab` holds.  This must be the process's first
-- drive, because the evidence and local-name counters it records start from the
-- process's own, which is zero only before any drive.
export
elaborateCore : String -> String -> Result String PreludeElab
elaborateCore runtimeSrc coreSrc =
  let Driven { report, outputs, ... } =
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
# DESUGAR
(DUse false (UseGroup ("map") ((mem "entries" false))))
(DUse false (UseGroup ("frontend" "desugar_cache") ((mem "desugaredPrelude" false))))
(DUse false (UseGroup ("frontend" "resolve") ((mem "resolveGraph" false) (mem "openWalk" false))))
(DUse false (UseGroup ("types" "prelude_elab") ((mem "PreludeElab" false) (mem "preludeElabOf" false) (mem "binderSpan" false))))
(DUse false (UseGroup ("types" "publish") ((mem "CheckedProgram" true) (mem "TcReport" true))))
(DUse false (UseGroup ("types" "tc_types") ((mem "Driven" true) (mem "DriveOutputs" true))))
(DUse false (UseGroup ("types" "typecheck") ((mem "defaultDriveInputs" false) (mem "elaborateModulesWithReport" false))))
(DTypeSig true "elaborateCore" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "PreludeElab")))))
(DFunDef false "elaborateCore" ((PVar "runtimeSrc") (PVar "coreSrc")) (EBlock (DoLet false false (PRec "Driven" ((rf "report" None) (rf "outputs" None)) true) (EApp (EApp (EApp (EApp (EVar "elaborateModulesWithReport") (EVar "defaultDriveInputs")) (EVar "False")) (EVar "None")) (EApp (EApp (EVar "resolveGraph") (EApp (EApp (EVar "openWalk") (EApp (EVar "desugaredPrelude") (EVar "runtimeSrc"))) (EApp (EVar "desugaredPrelude") (EVar "coreSrc")))) (EListLit)))) (DoExpr (EMatch (EFieldAccess (EVar "report") "trChecked") (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "the elaboration left no checked program")))) (arm (PCon "Some" (PVar "c")) () (EMatch (EFieldAccess (EVar "c") "cpTrees") (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "the elaboration left no trees")))) (arm (PCon "Some" (PTuple (PVar "trees") PWild)) () (EIf (EFieldAccess (EVar "outputs") "doHadTypeErrors") (EApp (EVar "Err") (ELit (LString "the elaboration had type errors"))) (EMatch (EApp (EVar "binderSpan") (EVar "trees")) (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "the trees' binder ordinals are not one contiguous run")))) (arm (PCon "Some" PWild) () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "preludeElabOf") (EVar "trees")) (EFieldAccess (EVar "c") "cpEvidence")) (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EVar "entries") (EFieldAccess (EVar "c") "cpBinders")))))))))))))))
# MARK
(DUse false (UseGroup ("map") ((mem "entries" false))))
(DUse false (UseGroup ("frontend" "desugar_cache") ((mem "desugaredPrelude" false))))
(DUse false (UseGroup ("frontend" "resolve") ((mem "resolveGraph" false) (mem "openWalk" false))))
(DUse false (UseGroup ("types" "prelude_elab") ((mem "PreludeElab" false) (mem "preludeElabOf" false) (mem "binderSpan" false))))
(DUse false (UseGroup ("types" "publish") ((mem "CheckedProgram" true) (mem "TcReport" true))))
(DUse false (UseGroup ("types" "tc_types") ((mem "Driven" true) (mem "DriveOutputs" true))))
(DUse false (UseGroup ("types" "typecheck") ((mem "defaultDriveInputs" false) (mem "elaborateModulesWithReport" false))))
(DTypeSig true "elaborateCore" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "PreludeElab")))))
(DFunDef false "elaborateCore" ((PVar "runtimeSrc") (PVar "coreSrc")) (EBlock (DoLet false false (PRec "Driven" ((rf "report" None) (rf "outputs" None)) true) (EApp (EApp (EApp (EApp (EVar "elaborateModulesWithReport") (EVar "defaultDriveInputs")) (EVar "False")) (EVar "None")) (EApp (EApp (EVar "resolveGraph") (EApp (EApp (EVar "openWalk") (EApp (EVar "desugaredPrelude") (EVar "runtimeSrc"))) (EApp (EVar "desugaredPrelude") (EVar "coreSrc")))) (EListLit)))) (DoExpr (EMatch (EFieldAccess (EVar "report") "trChecked") (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "the elaboration left no checked program")))) (arm (PCon "Some" (PVar "c")) () (EMatch (EFieldAccess (EVar "c") "cpTrees") (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "the elaboration left no trees")))) (arm (PCon "Some" (PTuple (PVar "trees") PWild)) () (EIf (EFieldAccess (EVar "outputs") "doHadTypeErrors") (EApp (EVar "Err") (ELit (LString "the elaboration had type errors"))) (EMatch (EApp (EVar "binderSpan") (EVar "trees")) (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "the trees' binder ordinals are not one contiguous run")))) (arm (PCon "Some" PWild) () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "preludeElabOf") (EVar "trees")) (EFieldAccess (EVar "c") "cpEvidence")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EVar "entries") (EFieldAccess (EVar "c") "cpBinders")))))))))))))))
