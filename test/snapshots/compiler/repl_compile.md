# META
source_lines=74
stages=DESUGAR,MARK
# SOURCE
import tools.vm_run.{VmCompileInput(..)}
import frontend.ast.{Decl, EvTable}
import frontend.resolve.{resolvedRuntime}
import list.{lookup}
import tools.repl_session.{
  ReplInput, inputOwner, inputCodeUnits, inputProgram, inputSteps,
  inputLibraries, inputIncrements, inputCompiled, inputEvidence
}
import support.ordmap.{omEmpty, omFromNames}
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
  -- The input's module as the check elaborated it.
  current : List Decl,
  -- What the check decided at each dispatch of `current`.
  evidence : EvTable,
}

export
checkInput : DriveInputs -> ReplInput -> Result TcReport TypedInput
checkInput settings input =
  let owner = inputOwner input
  let graph = inputProgram input
  let key = EntryKey owner "main"
  let configured = { settings |
    diManifestRequests = [ExactEntry key HostInvocation],
    diStdlibOwned = omFromNames (inputLibraries input) settings.diStdlibOwned,
    diIncrements = omFromNames (inputIncrements input) omEmpty,
    diCompiled = omFromNames (inputCompiled input) omEmpty,
  }
  let (elab, report, outputs) =
    elaborateModulesChainReport configured False "repl" (inputSteps input) graph
  match report.trChecked
    None => Err report
    Some proof =>
      let current = optionOr [] (lookup owner (elab : ElabResult).erModules)
      Ok TypedInput {
        code = VmCompileInput {
          inputOwner = owner,
          inputRequirement = CheckedEntry key HostInvocation,
          inputRuntime = resolvedRuntime graph,
          inputCore = elab.erCore,
          inputModules = inputCodeUnits input current,
          inputFacts =
            factsOfElabSources
              checkedFfiExternTypeNamesModules
              outputs
              elab
              (inputEvidence input proof.cpEvidence),
        },
        checked = proof,
        published =
          filter
            ((name, _) => name /= "main")
            (optionOr [] (lookup owner proof.cpSchemes)),
        served = length (outputs : DriveOutputs).doServed,
        current = current,
        evidence = proof.cpEvidence,
      }
# DESUGAR
(DUse false (UseGroup ("tools" "vm_run") ((mem "VmCompileInput" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false) (mem "EvTable" false))))
(DUse false (UseGroup ("frontend" "resolve") ((mem "resolvedRuntime" false))))
(DUse false (UseGroup ("list") ((mem "lookup" false))))
(DUse false (UseGroup ("tools" "repl_session") ((mem "ReplInput" false) (mem "inputOwner" false) (mem "inputCodeUnits" false) (mem "inputProgram" false) (mem "inputSteps" false) (mem "inputLibraries" false) (mem "inputIncrements" false) (mem "inputCompiled" false) (mem "inputEvidence" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omFromNames" false))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "EntryKey" true) (mem "InvocationProtocol" true) (mem "ManifestSelector" true) (mem "ManifestRequirement" true))))
(DUse false (UseGroup ("types" "program_facts") ((mem "factsOfElabSources" false))))
(DUse false (UseGroup ("types" "publish") ((mem "CheckedProgram" false) (mem "PubScheme" false) (mem "TcReport" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "DriveInputs" true) (mem "DriveOutputs" false) (mem "ElabResult" false))))
(DUse false (UseGroup ("types" "typecheck") ((mem "elaborateModulesChainReport" false) (mem "checkedFfiExternTypeNamesModules" false))))
(DData Public "TypedInput" () ((variant "TypedInput" (ConNamed (field "code" (TyCon "VmCompileInput")) (field "checked" (TyCon "CheckedProgram")) (field "published" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme")))) (field "served" (TyCon "Int")) (field "current" (TyApp (TyCon "List") (TyCon "Decl"))) (field "evidence" (TyCon "EvTable"))))) ())
(DTypeSig true "checkInput" (TyFun (TyCon "DriveInputs") (TyFun (TyCon "ReplInput") (TyApp (TyApp (TyCon "Result") (TyCon "TcReport")) (TyCon "TypedInput")))))
(DFunDef false "checkInput" ((PVar "settings") (PVar "input")) (EBlock (DoLet false false (PVar "owner") (EApp (EVar "inputOwner") (EVar "input"))) (DoLet false false (PVar "graph") (EApp (EVar "inputProgram") (EVar "input"))) (DoLet false false (PVar "key") (EApp (EApp (EVar "EntryKey") (EVar "owner")) (ELit (LString "main")))) (DoLet false false (PVar "configured") (ERecordUpdate (EVar "settings") ((fa "diManifestRequests" (EListLit (EApp (EApp (EVar "ExactEntry") (EVar "key")) (EVar "HostInvocation")))) (fa "diStdlibOwned" (EApp (EApp (EVar "omFromNames") (EApp (EVar "inputLibraries") (EVar "input"))) (EFieldAccess (EVar "settings") "diStdlibOwned"))) (fa "diIncrements" (EApp (EApp (EVar "omFromNames") (EApp (EVar "inputIncrements") (EVar "input"))) (EVar "omEmpty"))) (fa "diCompiled" (EApp (EApp (EVar "omFromNames") (EApp (EVar "inputCompiled") (EVar "input"))) (EVar "omEmpty")))))) (DoLet false false (PTuple (PVar "elab") (PVar "report") (PVar "outputs")) (EApp (EApp (EApp (EApp (EApp (EVar "elaborateModulesChainReport") (EVar "configured")) (EVar "False")) (ELit (LString "repl"))) (EApp (EVar "inputSteps") (EVar "input"))) (EVar "graph"))) (DoExpr (EMatch (EFieldAccess (EVar "report") "trChecked") (arm (PCon "None") () (EApp (EVar "Err") (EVar "report"))) (arm (PCon "Some" (PVar "proof")) () (EBlock (DoLet false false (PVar "current") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "lookup") (EVar "owner")) (EFieldAccess (EAnnot (EVar "elab") (TyCon "ElabResult")) "erModules")))) (DoExpr (EApp (EVar "Ok") (ERecordCreate "TypedInput" ((fa "code" (ERecordCreate "VmCompileInput" ((fa "inputOwner" (EVar "owner")) (fa "inputRequirement" (EApp (EApp (EVar "CheckedEntry") (EVar "key")) (EVar "HostInvocation"))) (fa "inputRuntime" (EApp (EVar "resolvedRuntime") (EVar "graph"))) (fa "inputCore" (EFieldAccess (EVar "elab") "erCore")) (fa "inputModules" (EApp (EApp (EVar "inputCodeUnits") (EVar "input")) (EVar "current"))) (fa "inputFacts" (EApp (EApp (EApp (EApp (EVar "factsOfElabSources") (EVar "checkedFfiExternTypeNamesModules")) (EVar "outputs")) (EVar "elab")) (EApp (EApp (EVar "inputEvidence") (EVar "input")) (EFieldAccess (EVar "proof") "cpEvidence"))))))) (fa "checked" (EVar "proof")) (fa "published" (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "name") PWild)) (EBinOp "/=" (EVar "name") (ELit (LString "main"))))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "lookup") (EVar "owner")) (EFieldAccess (EVar "proof") "cpSchemes"))))) (fa "served" (EApp (EVar "length") (EFieldAccess (EAnnot (EVar "outputs") (TyCon "DriveOutputs")) "doServed"))) (fa "current" (EVar "current")) (fa "evidence" (EFieldAccess (EVar "proof") "cpEvidence"))))))))))))
# MARK
(DUse false (UseGroup ("tools" "vm_run") ((mem "VmCompileInput" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false) (mem "EvTable" false))))
(DUse false (UseGroup ("frontend" "resolve") ((mem "resolvedRuntime" false))))
(DUse false (UseGroup ("list") ((mem "lookup" false))))
(DUse false (UseGroup ("tools" "repl_session") ((mem "ReplInput" false) (mem "inputOwner" false) (mem "inputCodeUnits" false) (mem "inputProgram" false) (mem "inputSteps" false) (mem "inputLibraries" false) (mem "inputIncrements" false) (mem "inputCompiled" false) (mem "inputEvidence" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omFromNames" false))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "EntryKey" true) (mem "InvocationProtocol" true) (mem "ManifestSelector" true) (mem "ManifestRequirement" true))))
(DUse false (UseGroup ("types" "program_facts") ((mem "factsOfElabSources" false))))
(DUse false (UseGroup ("types" "publish") ((mem "CheckedProgram" false) (mem "PubScheme" false) (mem "TcReport" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "DriveInputs" true) (mem "DriveOutputs" false) (mem "ElabResult" false))))
(DUse false (UseGroup ("types" "typecheck") ((mem "elaborateModulesChainReport" false) (mem "checkedFfiExternTypeNamesModules" false))))
(DData Public "TypedInput" () ((variant "TypedInput" (ConNamed (field "code" (TyCon "VmCompileInput")) (field "checked" (TyCon "CheckedProgram")) (field "published" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "PubScheme")))) (field "served" (TyCon "Int")) (field "current" (TyApp (TyCon "List") (TyCon "Decl"))) (field "evidence" (TyCon "EvTable"))))) ())
(DTypeSig true "checkInput" (TyFun (TyCon "DriveInputs") (TyFun (TyCon "ReplInput") (TyApp (TyApp (TyCon "Result") (TyCon "TcReport")) (TyCon "TypedInput")))))
(DFunDef false "checkInput" ((PVar "settings") (PVar "input")) (EBlock (DoLet false false (PVar "owner") (EApp (EVar "inputOwner") (EVar "input"))) (DoLet false false (PVar "graph") (EApp (EVar "inputProgram") (EVar "input"))) (DoLet false false (PVar "key") (EApp (EApp (EVar "EntryKey") (EVar "owner")) (ELit (LString "main")))) (DoLet false false (PVar "configured") (ERecordUpdate (EVar "settings") ((fa "diManifestRequests" (EListLit (EApp (EApp (EVar "ExactEntry") (EVar "key")) (EVar "HostInvocation")))) (fa "diStdlibOwned" (EApp (EApp (EVar "omFromNames") (EApp (EVar "inputLibraries") (EVar "input"))) (EFieldAccess (EVar "settings") "diStdlibOwned"))) (fa "diIncrements" (EApp (EApp (EVar "omFromNames") (EApp (EVar "inputIncrements") (EVar "input"))) (EVar "omEmpty"))) (fa "diCompiled" (EApp (EApp (EVar "omFromNames") (EApp (EVar "inputCompiled") (EVar "input"))) (EVar "omEmpty")))))) (DoLet false false (PTuple (PVar "elab") (PVar "report") (PVar "outputs")) (EApp (EApp (EApp (EApp (EApp (EVar "elaborateModulesChainReport") (EVar "configured")) (EVar "False")) (ELit (LString "repl"))) (EApp (EVar "inputSteps") (EVar "input"))) (EVar "graph"))) (DoExpr (EMatch (EFieldAccess (EVar "report") "trChecked") (arm (PCon "None") () (EApp (EVar "Err") (EVar "report"))) (arm (PCon "Some" (PVar "proof")) () (EBlock (DoLet false false (PVar "current") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "lookup") (EVar "owner")) (EFieldAccess (EAnnot (EVar "elab") (TyCon "ElabResult")) "erModules")))) (DoExpr (EApp (EVar "Ok") (ERecordCreate "TypedInput" ((fa "code" (ERecordCreate "VmCompileInput" ((fa "inputOwner" (EVar "owner")) (fa "inputRequirement" (EApp (EApp (EVar "CheckedEntry") (EVar "key")) (EVar "HostInvocation"))) (fa "inputRuntime" (EApp (EVar "resolvedRuntime") (EVar "graph"))) (fa "inputCore" (EFieldAccess (EVar "elab") "erCore")) (fa "inputModules" (EApp (EApp (EVar "inputCodeUnits") (EVar "input")) (EVar "current"))) (fa "inputFacts" (EApp (EApp (EApp (EApp (EVar "factsOfElabSources") (EVar "checkedFfiExternTypeNamesModules")) (EVar "outputs")) (EVar "elab")) (EApp (EApp (EVar "inputEvidence") (EVar "input")) (EFieldAccess (EVar "proof") "cpEvidence"))))))) (fa "checked" (EVar "proof")) (fa "published" (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "name") PWild)) (EBinOp "/=" (EVar "name") (ELit (LString "main"))))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "lookup") (EVar "owner")) (EFieldAccess (EVar "proof") "cpSchemes"))))) (fa "served" (EApp (EMethodRef "length") (EFieldAccess (EAnnot (EVar "outputs") (TyCon "DriveOutputs")) "doServed"))) (fa "current" (EVar "current")) (fa "evidence" (EFieldAccess (EVar "proof") "cpEvidence"))))))))))))
