# META
source_lines=118
stages=DESUGAR,MARK
# SOURCE
-- What a build says it did: the report's one human line, and beside it, as data, everything
-- else the build learned on the way.

import support.util.{joinWith}
import driver.diagnostics.{Diag}
import driver.diag_text.{ppDiag}

-- What a build reports back.  `status` is the one line the CLI prints; every other field is
-- data beside it, so that a route which prints no status (`--json`) still carries it.
--
--   keptIr        = where the IR was kept, when it was
--   keptIrScope   = what that file leaves out, when it is not the whole program
--   emitterStderr = the emitter child's own stderr ("" = none)
--   notes         = the build's own diagnostics
--   diagEnvelope  = the `--json` route's (entry key, `check --json` envelope) the emitter child
--                   wrote, when it is the build's answer: a front-end refusal, or a build that
--                   went on to succeed
public export data BuildReport = BuildReport {
  status : String,
  keptIr : Option String,
  keptIrScope : Option String,
  emitterStderr : String,
  notes : List Diag,
  diagEnvelope : Option (String, String),
}

-- Both arms carry a report: what a build learned is worth showing whether it succeeded or not.
export
buildOk : String -> Result BuildReport BuildReport
buildOk status = Ok BuildReport {
  status = status,
  keptIr = None,
  keptIrScope = None,
  emitterStderr = "",
  notes = [],
  diagEnvelope = None,
}

export
buildErr : String -> Result BuildReport BuildReport
buildErr status = Err BuildReport {
  status = status,
  keptIr = None,
  keptIrScope = None,
  emitterStderr = "",
  notes = [],
  diagEnvelope = None,
}

-- Attach the build-stage findings to a report, whichever arm it is — a
-- --keep-ir note and the emitter's stderr are worth seeing whether the rest of
-- the build (clang / wasm-tools) went on to succeed or fail.
export
withBuildNotes : Option String ->
  String ->
  List Diag ->
  Result BuildReport BuildReport ->
  Result BuildReport BuildReport
withBuildNotes kept emitErr ns (Ok r) =
  Ok ({ r | keptIr = kept, emitterStderr = emitErr, notes = ns })
withBuildNotes kept emitErr ns (Err r) =
  Err ({ r | keptIr = kept, emitterStderr = emitErr, notes = ns })

export
withIrScope : Option String ->
  Result BuildReport BuildReport ->
  Result BuildReport BuildReport
withIrScope scope (Ok r) = Ok ({ r | keptIrScope = scope })
withIrScope scope (Err r) = Err ({ r | keptIrScope = scope })

-- Put [ns], the notes the link plan drew, before the notes of the report,
-- whichever arm it is: a build that fails later still reports them on the
-- `--json` route, which the plain route has printed already.
export
withPlanNotes : List Diag ->
  Result BuildReport BuildReport ->
  Result BuildReport BuildReport
withPlanNotes ns (Ok r) = Ok ({ r | notes = ns ++ r.notes })
withPlanNotes ns (Err r) = Err ({ r | notes = ns ++ r.notes })

-- The child's envelope rides on the report only when it is the build's
-- answer: a build that went on to succeed, or (`refusedWith`) the child's own
-- refusal.  A later failure (clang, wasm-tools) is reported as itself.
export
withEnvelopeOk : Option (String, String) ->
  Result BuildReport BuildReport ->
  Result BuildReport BuildReport
withEnvelopeOk env (Ok r) = Ok ({ r | diagEnvelope = env })
withEnvelopeOk _ err = err

export
refusedWith : Option (String, String) ->
  String ->
  Result BuildReport BuildReport
refusedWith env status = Err BuildReport {
  status = status,
  keptIr = None,
  keptIrScope = None,
  emitterStderr = "",
  notes = [],
  diagEnvelope = env,
}

-- The report as `medaka build` prints it.  A build note has no location, so it is not rendered
-- as a located diagnostic (`ppDiagCliLines` would say `<unknown location>`).
export
ppBuildReport : BuildReport -> String
ppBuildReport r =
  r.status
    ++ (match r.keptIr
      Some p =>
        "\nkept IR: \{p}\{optionOr "" (map (s => " (\{s})") r.keptIrScope)}"
      None => "")
    ++ joinWith "" (map (d => "\n" ++ ppDiag d) r.notes)
    ++ (if stringLength r.emitterStderr == 0 then
      ""
    else
      "\n" ++ r.emitterStderr)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Diag" false))))
(DUse false (UseGroup ("driver" "diag_text") ((mem "ppDiag" false))))
(DData Public "BuildReport" () ((variant "BuildReport" (ConNamed (field "status" (TyCon "String")) (field "keptIr" (TyApp (TyCon "Option") (TyCon "String"))) (field "keptIrScope" (TyApp (TyCon "Option") (TyCon "String"))) (field "emitterStderr" (TyCon "String")) (field "notes" (TyApp (TyCon "List") (TyCon "Diag"))) (field "diagEnvelope" (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))))))) ())
(DTypeSig true "buildOk" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport"))))
(DFunDef false "buildOk" ((PVar "status")) (EApp (EVar "Ok") (ERecordCreate "BuildReport" ((fa "status" (EVar "status")) (fa "keptIr" (EVar "None")) (fa "keptIrScope" (EVar "None")) (fa "emitterStderr" (ELit (LString ""))) (fa "notes" (EListLit)) (fa "diagEnvelope" (EVar "None"))))))
(DTypeSig true "buildErr" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport"))))
(DFunDef false "buildErr" ((PVar "status")) (EApp (EVar "Err") (ERecordCreate "BuildReport" ((fa "status" (EVar "status")) (fa "keptIr" (EVar "None")) (fa "keptIrScope" (EVar "None")) (fa "emitterStderr" (ELit (LString ""))) (fa "notes" (EListLit)) (fa "diagEnvelope" (EVar "None"))))))
(DTypeSig true "withBuildNotes" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")) (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))))
(DFunDef false "withBuildNotes" ((PVar "kept") (PVar "emitErr") (PVar "ns") (PCon "Ok" (PVar "r"))) (EApp (EVar "Ok") (ERecordUpdate (EVar "r") ((fa "keptIr" (EVar "kept")) (fa "emitterStderr" (EVar "emitErr")) (fa "notes" (EVar "ns"))))))
(DFunDef false "withBuildNotes" ((PVar "kept") (PVar "emitErr") (PVar "ns") (PCon "Err" (PVar "r"))) (EApp (EVar "Err") (ERecordUpdate (EVar "r") ((fa "keptIr" (EVar "kept")) (fa "emitterStderr" (EVar "emitErr")) (fa "notes" (EVar "ns"))))))
(DTypeSig true "withIrScope" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")) (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))
(DFunDef false "withIrScope" ((PVar "scope") (PCon "Ok" (PVar "r"))) (EApp (EVar "Ok") (ERecordUpdate (EVar "r") ((fa "keptIrScope" (EVar "scope"))))))
(DFunDef false "withIrScope" ((PVar "scope") (PCon "Err" (PVar "r"))) (EApp (EVar "Err") (ERecordUpdate (EVar "r") ((fa "keptIrScope" (EVar "scope"))))))
(DTypeSig true "withPlanNotes" (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")) (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))
(DFunDef false "withPlanNotes" ((PVar "ns") (PCon "Ok" (PVar "r"))) (EApp (EVar "Ok") (ERecordUpdate (EVar "r") ((fa "notes" (EBinOp "++" (EVar "ns") (EFieldAccess (EVar "r") "notes")))))))
(DFunDef false "withPlanNotes" ((PVar "ns") (PCon "Err" (PVar "r"))) (EApp (EVar "Err") (ERecordUpdate (EVar "r") ((fa "notes" (EBinOp "++" (EVar "ns") (EFieldAccess (EVar "r") "notes")))))))
(DTypeSig true "withEnvelopeOk" (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")) (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))
(DFunDef false "withEnvelopeOk" ((PVar "env") (PCon "Ok" (PVar "r"))) (EApp (EVar "Ok") (ERecordUpdate (EVar "r") ((fa "diagEnvelope" (EVar "env"))))))
(DFunDef false "withEnvelopeOk" (PWild (PVar "err")) (EVar "err"))
(DTypeSig true "refusedWith" (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))
(DFunDef false "refusedWith" ((PVar "env") (PVar "status")) (EApp (EVar "Err") (ERecordCreate "BuildReport" ((fa "status" (EVar "status")) (fa "keptIr" (EVar "None")) (fa "keptIrScope" (EVar "None")) (fa "emitterStderr" (ELit (LString ""))) (fa "notes" (EListLit)) (fa "diagEnvelope" (EVar "env"))))))
(DTypeSig true "ppBuildReport" (TyFun (TyCon "BuildReport") (TyCon "String")))
(DFunDef false "ppBuildReport" ((PVar "r")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EFieldAccess (EVar "r") "status") (EMatch (EFieldAccess (EVar "r") "keptIr") (arm (PCon "Some" (PVar "p")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "\nkept IR: ")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EBinOp "++" (EBinOp "++" (ELit (LString " (")) (EApp (EVar "$core.display") (EVar "s"))) (ELit (LString ")"))))) (EFieldAccess (EVar "r") "keptIrScope"))))) (ELit (LString "")))) (arm (PCon "None") () (ELit (LString ""))))) (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EVar "map") (ELam ((PVar "d")) (EBinOp "++" (ELit (LString "\n")) (EApp (EVar "ppDiag") (EVar "d"))))) (EFieldAccess (EVar "r") "notes")))) (EIf (EBinOp "==" (EApp (EVar "stringLength") (EFieldAccess (EVar "r") "emitterStderr")) (ELit (LInt 0))) (ELit (LString "")) (EBinOp "++" (ELit (LString "\n")) (EFieldAccess (EVar "r") "emitterStderr")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false))))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Diag" false))))
(DUse false (UseGroup ("driver" "diag_text") ((mem "ppDiag" false))))
(DData Public "BuildReport" () ((variant "BuildReport" (ConNamed (field "status" (TyCon "String")) (field "keptIr" (TyApp (TyCon "Option") (TyCon "String"))) (field "keptIrScope" (TyApp (TyCon "Option") (TyCon "String"))) (field "emitterStderr" (TyCon "String")) (field "notes" (TyApp (TyCon "List") (TyCon "Diag"))) (field "diagEnvelope" (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))))))) ())
(DTypeSig true "buildOk" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport"))))
(DFunDef false "buildOk" ((PVar "status")) (EApp (EVar "Ok") (ERecordCreate "BuildReport" ((fa "status" (EVar "status")) (fa "keptIr" (EVar "None")) (fa "keptIrScope" (EVar "None")) (fa "emitterStderr" (ELit (LString ""))) (fa "notes" (EListLit)) (fa "diagEnvelope" (EVar "None"))))))
(DTypeSig true "buildErr" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport"))))
(DFunDef false "buildErr" ((PVar "status")) (EApp (EVar "Err") (ERecordCreate "BuildReport" ((fa "status" (EVar "status")) (fa "keptIr" (EVar "None")) (fa "keptIrScope" (EVar "None")) (fa "emitterStderr" (ELit (LString ""))) (fa "notes" (EListLit)) (fa "diagEnvelope" (EVar "None"))))))
(DTypeSig true "withBuildNotes" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")) (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))))
(DFunDef false "withBuildNotes" ((PVar "kept") (PVar "emitErr") (PVar "ns") (PCon "Ok" (PVar "r"))) (EApp (EVar "Ok") (ERecordUpdate (EVar "r") ((fa "keptIr" (EVar "kept")) (fa "emitterStderr" (EVar "emitErr")) (fa "notes" (EVar "ns"))))))
(DFunDef false "withBuildNotes" ((PVar "kept") (PVar "emitErr") (PVar "ns") (PCon "Err" (PVar "r"))) (EApp (EVar "Err") (ERecordUpdate (EVar "r") ((fa "keptIr" (EVar "kept")) (fa "emitterStderr" (EVar "emitErr")) (fa "notes" (EVar "ns"))))))
(DTypeSig true "withIrScope" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")) (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))
(DFunDef false "withIrScope" ((PVar "scope") (PCon "Ok" (PVar "r"))) (EApp (EVar "Ok") (ERecordUpdate (EVar "r") ((fa "keptIrScope" (EVar "scope"))))))
(DFunDef false "withIrScope" ((PVar "scope") (PCon "Err" (PVar "r"))) (EApp (EVar "Err") (ERecordUpdate (EVar "r") ((fa "keptIrScope" (EVar "scope"))))))
(DTypeSig true "withPlanNotes" (TyFun (TyApp (TyCon "List") (TyCon "Diag")) (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")) (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))
(DFunDef false "withPlanNotes" ((PVar "ns") (PCon "Ok" (PVar "r"))) (EApp (EVar "Ok") (ERecordUpdate (EVar "r") ((fa "notes" (EBinOp "++" (EVar "ns") (EFieldAccess (EVar "r") "notes")))))))
(DFunDef false "withPlanNotes" ((PVar "ns") (PCon "Err" (PVar "r"))) (EApp (EVar "Err") (ERecordUpdate (EVar "r") ((fa "notes" (EBinOp "++" (EVar "ns") (EFieldAccess (EVar "r") "notes")))))))
(DTypeSig true "withEnvelopeOk" (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")) (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))
(DFunDef false "withEnvelopeOk" ((PVar "env") (PCon "Ok" (PVar "r"))) (EApp (EVar "Ok") (ERecordUpdate (EVar "r") ((fa "diagEnvelope" (EVar "env"))))))
(DFunDef false "withEnvelopeOk" (PWild (PVar "err")) (EVar "err"))
(DTypeSig true "refusedWith" (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "BuildReport")) (TyCon "BuildReport")))))
(DFunDef false "refusedWith" ((PVar "env") (PVar "status")) (EApp (EVar "Err") (ERecordCreate "BuildReport" ((fa "status" (EVar "status")) (fa "keptIr" (EVar "None")) (fa "keptIrScope" (EVar "None")) (fa "emitterStderr" (ELit (LString ""))) (fa "notes" (EListLit)) (fa "diagEnvelope" (EVar "env"))))))
(DTypeSig true "ppBuildReport" (TyFun (TyCon "BuildReport") (TyCon "String")))
(DFunDef false "ppBuildReport" ((PVar "r")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EFieldAccess (EVar "r") "status") (EMatch (EFieldAccess (EVar "r") "keptIr") (arm (PCon "Some" (PVar "p")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "\nkept IR: ")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EBinOp "++" (EBinOp "++" (ELit (LString " (")) (EApp (EVar "$core.display") (EVar "s"))) (ELit (LString ")"))))) (EFieldAccess (EVar "r") "keptIrScope"))))) (ELit (LString "")))) (arm (PCon "None") () (ELit (LString ""))))) (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "d")) (EBinOp "++" (ELit (LString "\n")) (EApp (EVar "ppDiag") (EVar "d"))))) (EFieldAccess (EVar "r") "notes")))) (EIf (EBinOp "==" (EApp (EVar "stringLength") (EFieldAccess (EVar "r") "emitterStderr")) (ELit (LInt 0))) (ELit (LString "")) (EBinOp "++" (ELit (LString "\n")) (EFieldAccess (EVar "r") "emitterStderr")))))
