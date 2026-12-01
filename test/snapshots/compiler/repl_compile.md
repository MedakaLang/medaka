# META
source_lines=65
stages=DESUGAR,MARK
# SOURCE
import tools.vm_run.{VmCompileInput(..)}
import frontend.resolve.{resolvedModules, resolvedRuntime}
import list.{init, lookup}
import tools.repl_session.{ReplInput, inputOwner, inputProgram, inputSteps}
import types.capability_manifest.{
  EntryKey(..), InvocationProtocol(..), ManifestSelector(..),
  ManifestRequirement(..)
}
import types.program_facts.{factsOfElabSources}
import types.publish.{CheckedProgram, PubScheme, TcReport}
import types.tc_types.{DriveInputs(..), DriveOutputs, ElabResult}
import types.typecheck.{
  elaborateModulesChainReport, checkedFfiExternTypeNamesModules
}

-- Earlier units supply the names under which this input was checked. Only
-- the current unit contributes code to the new VM object.
public export data TypedInput = TypedInput {
  code : VmCompileInput,
  checked : CheckedProgram,
  published : List (String, PubScheme),
  served : Int,
}

export
checkInput : DriveInputs -> ReplInput -> Result TcReport TypedInput
checkInput settings input =
  let owner = inputOwner input
  let graph = inputProgram input
  let key = EntryKey owner "main"
  let configured = { settings |
    diManifestRequests = [ExactEntry key HostInvocation],
  }
  let (elab, report, outputs) =
    elaborateModulesChainReport configured False "repl" (inputSteps input) graph
  match report.trChecked
    None => Err report
    Some proof =>
      let syntax = optionOr [] (init (resolvedModules graph))
      let current = optionOr [] (lookup owner (elab : ElabResult).erModules)
      let units =
        map
          ((mid, decls) => (mid, if mid == owner then current else decls))
          syntax
      Ok TypedInput {
        code = VmCompileInput {
          inputOwner = owner,
          inputRequirement = CheckedEntry key HostInvocation,
          inputRuntime = resolvedRuntime graph,
          inputCore = elab.erCore,
          inputModules = units,
          inputFacts =
            factsOfElabSources
              checkedFfiExternTypeNamesModules
              outputs
              elab
              proof.cpEvidence,
        },
        checked = proof,
        published =
          filter
            ((name, _) => name /= "main")
            (optionOr [] (lookup owner proof.cpSchemes)),
        served = (outputs : DriveOutputs).doServedModules,
      }
# DESUGAR
(DUse false (UseGroup ("tools" "vm_run") ((mem "VmCompileInput" true))))
(DUse false (UseGroup ("frontend" "resolve") ((mem "resolvedModules" false) (mem "resolvedRuntime" false))))
(DUse false (UseGroup ("list") ((mem "init" false) (mem "lookup" false))))
(DUse false (UseGroup ("tools" "repl_session") ((mem "ReplInput" false) (mem "inputOwner" false) (mem "inputProgram" false) (mem "inputSteps" false))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "EntryKey" true) (mem "InvocationProtocol" true) (mem "ManifestSelector" true) (mem "ManifestRequirement" true))))
(DUse false (UseGroup ("types" "program_facts") ((mem "factsOfElabSources" false))))
(DUse false (UseGroup ("types" "publish") ((mem "CheckedProgram" false) (mem "PubScheme" false) (mem "TcReport" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "DriveInputs" true) (mem "DriveOutputs" false) (mem "ElabResult" false))))
(DUse false (UseGroup ("types" "typecheck") ((mem "elaborateModulesChainReport" false) (mem "checkedFfiExternTypeNamesModules" false))))
(DData Public "TypedInput" () ((variant "TypedInput" (ConNamed (field "code" (TyCon "VmCompileInput")) (field "checked" (TyCon "CheckedProgram")) (field "published" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme")))) (field "served" (TyCon "Int"))))) ())
(DTypeSig true "checkInput" (TyFun (TyCon "DriveInputs") (TyFun (TyCon "ReplInput") (TyApp (TyApp (TyCon "Result") (TyCon "TcReport")) (TyCon "TypedInput")))))
(DFunDef false "checkInput" ((PVar "settings") (PVar "input")) (EBlock (DoLet false false (PVar "owner") (EApp (EVar "inputOwner") (EVar "input"))) (DoLet false false (PVar "graph") (EApp (EVar "inputProgram") (EVar "input"))) (DoLet false false (PVar "key") (EApp (EApp (EVar "EntryKey") (EVar "owner")) (ELit (LString "main")))) (DoLet false false (PVar "configured") (ERecordUpdate (EVar "settings") ((fa "diManifestRequests" (EListLit (EApp (EApp (EVar "ExactEntry") (EVar "key")) (EVar "HostInvocation"))))))) (DoLet false false (PTuple (PVar "elab") (PVar "report") (PVar "outputs")) (EApp (EApp (EApp (EApp (EApp (EVar "elaborateModulesChainReport") (EVar "configured")) (EVar "False")) (ELit (LString "repl"))) (EApp (EVar "inputSteps") (EVar "input"))) (EVar "graph"))) (DoExpr (EMatch (EFieldAccess (EVar "report") "trChecked") (arm (PCon "None") () (EApp (EVar "Err") (EVar "report"))) (arm (PCon "Some" (PVar "proof")) () (EBlock (DoLet false false (PVar "syntax") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EVar "init") (EApp (EVar "resolvedModules") (EVar "graph"))))) (DoLet false false (PVar "current") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "lookup") (EVar "owner")) (EFieldAccess (EAnnot (EVar "elab") (TyCon "ElabResult")) "erModules")))) (DoLet false false (PVar "units") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "mid") (PVar "decls"))) (ETuple (EVar "mid") (EIf (EBinOp "==" (EVar "mid") (EVar "owner")) (EVar "current") (EVar "decls"))))) (EVar "syntax"))) (DoExpr (EApp (EVar "Ok") (ERecordCreate "TypedInput" ((fa "code" (ERecordCreate "VmCompileInput" ((fa "inputOwner" (EVar "owner")) (fa "inputRequirement" (EApp (EApp (EVar "CheckedEntry") (EVar "key")) (EVar "HostInvocation"))) (fa "inputRuntime" (EApp (EVar "resolvedRuntime") (EVar "graph"))) (fa "inputCore" (EFieldAccess (EVar "elab") "erCore")) (fa "inputModules" (EVar "units")) (fa "inputFacts" (EApp (EApp (EApp (EApp (EVar "factsOfElabSources") (EVar "checkedFfiExternTypeNamesModules")) (EVar "outputs")) (EVar "elab")) (EFieldAccess (EVar "proof") "cpEvidence")))))) (fa "checked" (EVar "proof")) (fa "published" (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "name") PWild)) (EBinOp "/=" (EVar "name") (ELit (LString "main"))))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "lookup") (EVar "owner")) (EFieldAccess (EVar "proof") "cpSchemes"))))) (fa "served" (EFieldAccess (EAnnot (EVar "outputs") (TyCon "DriveOutputs")) "doServedModules"))))))))))))
# MARK
(DUse false (UseGroup ("tools" "vm_run") ((mem "VmCompileInput" true))))
(DUse false (UseGroup ("frontend" "resolve") ((mem "resolvedModules" false) (mem "resolvedRuntime" false))))
(DUse false (UseGroup ("list") ((mem "init" false) (mem "lookup" false))))
(DUse false (UseGroup ("tools" "repl_session") ((mem "ReplInput" false) (mem "inputOwner" false) (mem "inputProgram" false) (mem "inputSteps" false))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "EntryKey" true) (mem "InvocationProtocol" true) (mem "ManifestSelector" true) (mem "ManifestRequirement" true))))
(DUse false (UseGroup ("types" "program_facts") ((mem "factsOfElabSources" false))))
(DUse false (UseGroup ("types" "publish") ((mem "CheckedProgram" false) (mem "PubScheme" false) (mem "TcReport" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "DriveInputs" true) (mem "DriveOutputs" false) (mem "ElabResult" false))))
(DUse false (UseGroup ("types" "typecheck") ((mem "elaborateModulesChainReport" false) (mem "checkedFfiExternTypeNamesModules" false))))
(DData Public "TypedInput" () ((variant "TypedInput" (ConNamed (field "code" (TyCon "VmCompileInput")) (field "checked" (TyCon "CheckedProgram")) (field "published" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme")))) (field "served" (TyCon "Int"))))) ())
(DTypeSig true "checkInput" (TyFun (TyCon "DriveInputs") (TyFun (TyCon "ReplInput") (TyApp (TyApp (TyCon "Result") (TyCon "TcReport")) (TyCon "TypedInput")))))
(DFunDef false "checkInput" ((PVar "settings") (PVar "input")) (EBlock (DoLet false false (PVar "owner") (EApp (EVar "inputOwner") (EVar "input"))) (DoLet false false (PVar "graph") (EApp (EVar "inputProgram") (EVar "input"))) (DoLet false false (PVar "key") (EApp (EApp (EVar "EntryKey") (EVar "owner")) (ELit (LString "main")))) (DoLet false false (PVar "configured") (ERecordUpdate (EVar "settings") ((fa "diManifestRequests" (EListLit (EApp (EApp (EVar "ExactEntry") (EVar "key")) (EVar "HostInvocation"))))))) (DoLet false false (PTuple (PVar "elab") (PVar "report") (PVar "outputs")) (EApp (EApp (EApp (EApp (EApp (EVar "elaborateModulesChainReport") (EVar "configured")) (EVar "False")) (ELit (LString "repl"))) (EApp (EVar "inputSteps") (EVar "input"))) (EVar "graph"))) (DoExpr (EMatch (EFieldAccess (EVar "report") "trChecked") (arm (PCon "None") () (EApp (EVar "Err") (EVar "report"))) (arm (PCon "Some" (PVar "proof")) () (EBlock (DoLet false false (PVar "syntax") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EVar "init") (EApp (EVar "resolvedModules") (EVar "graph"))))) (DoLet false false (PVar "current") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "lookup") (EVar "owner")) (EFieldAccess (EAnnot (EVar "elab") (TyCon "ElabResult")) "erModules")))) (DoLet false false (PVar "units") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "mid") (PVar "decls"))) (ETuple (EVar "mid") (EIf (EBinOp "==" (EVar "mid") (EVar "owner")) (EVar "current") (EVar "decls"))))) (EVar "syntax"))) (DoExpr (EApp (EVar "Ok") (ERecordCreate "TypedInput" ((fa "code" (ERecordCreate "VmCompileInput" ((fa "inputOwner" (EVar "owner")) (fa "inputRequirement" (EApp (EApp (EVar "CheckedEntry") (EVar "key")) (EVar "HostInvocation"))) (fa "inputRuntime" (EApp (EVar "resolvedRuntime") (EVar "graph"))) (fa "inputCore" (EFieldAccess (EVar "elab") "erCore")) (fa "inputModules" (EVar "units")) (fa "inputFacts" (EApp (EApp (EApp (EApp (EVar "factsOfElabSources") (EVar "checkedFfiExternTypeNamesModules")) (EVar "outputs")) (EVar "elab")) (EFieldAccess (EVar "proof") "cpEvidence")))))) (fa "checked" (EVar "proof")) (fa "published" (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "name") PWild)) (EBinOp "/=" (EVar "name") (ELit (LString "main"))))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "lookup") (EVar "owner")) (EFieldAccess (EVar "proof") "cpSchemes"))))) (fa "served" (EFieldAccess (EAnnot (EVar "outputs") (TyCon "DriveOutputs")) "doServedModules"))))))))))))
