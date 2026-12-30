# META
source_lines=155
stages=DESUGAR,MARK
# SOURCE
-- Runs the emitter child: the environment it is handed, and what its two streams hold.

import driver.build_request.{BuildOptions(..), BuildRun(..)}
import driver.interface_files.{preludeCompilerEnv}
import support.path.{dirOf, joinPath}
import types.target_profile.{selectedProfile, profileName, targetProfileEnv}
import driver.emitter_stamp.{hearingEmitter}
import driver.confine_profile.{confineEmitEnv}
import ir.core_region_sites.{regionFunctionsEnv}
import driver.front_gate.{
  GateAsk, gateAssignments, noGateAssignments, readDiagJson
}
import driver.emit_child.{siblingTargetEnv, siblingStandInsEnv}

-- The envelope the child wrote, when this build asked for one.
export
askedEnvelope : Option GateAsk -> String -> <IO> Option (String, String)
askedEnvelope (Some ask) path =
  if ask.askDiagJson then readDiagJson path else None
askedEnvelope None _ = None

-- The emitter's IR without the `()` an interpreter prints for its `main`'s Unit.
export
stripTrailingUnit : String -> String
stripTrailingUnit s =
  let n = stringLength s
  if n >= 3 && stringSlice (n - 3) n s == "()\n" then
    stringSlice 0 (n - 3) s
  else
    s

-- Run [build] with no target profile selected, then restore the selection.  The
-- callers are `medaka test`'s compiled engines: the project profile gates the
-- test verb's own typecheck, and the synthesized probe entries they build are
-- an engine detail that runs under no profile, so the child is handed none.
export
underNoProfile : (Unit -> <IO> a) -> <IO> a
underNoProfile build =
  let held = !selectedProfile
  selectedProfile := None
  let res = build ()
  selectedProfile := held
  res

-- [s] without the newline the child's stream ends in: the CLI's error path adds its own.
export
dropTrailingNewline : String -> String
dropTrailingNewline s =
  let n = stringLength s
  if n > 0 && stringSlice (n - 1) n s == "\n" then
    stringSlice 0 (n - 1) s
  else
    s

export
forwardEmitterStderr : Bool -> String -> <IO> Unit
forwardEmitterStderr quiet err =
  if quiet || stringLength err == 0 then () else ePutStr err

-- Run a command with MEDAKA_EMIT_HALF set, via `env` — Medaka has no setEnv extern
-- and runCommand takes no environment, and `env` is POSIX on both platforms.  argv[0]
-- stays the emitter's own absolute path, so its argv[0]-relative asset lookup is
-- unaffected.
export
withEmitHalf : String -> String -> List String -> (String, List String)
withEmitHalf half prog args =
  ("env", ["MEDAKA_EMIT_HALF=\{half}", prog] ++ args)

-- The same idiom for a unit build: the emitter writes every unit but the
-- entry's into [dir], which this makes, and the entry's to stdout.
export
withUnitEmit : String -> String -> List String -> <IO> (String, List String)
withUnitEmit dir prog args =
  bestEffort "a unit build with no directory fails in the emitter" (makeDir dir)
  (
    "env",
    [
        "MEDAKA_EMIT_UNITS=1",
        "MEDAKA_UNIT_DIR=\{dir}",
        prog,
      ]
      ++ args,
  )

-- The same idiom for a child that must refuse to run when its own binary is stale
-- (`boStrictEmit`).
export
withStrictEmit : String -> List String -> (String, List String)
withStrictEmit prog args = ("env", ["MEDAKA_STRICT=1", prog] ++ args)

-- The same idiom for the native emitter's compiler identity
-- (`preludeCompilerEnv`): the child takes the prelude's shipped trees only under
-- it.  A binary with no identity of its own hands none over.
export
withPreludeCompiler : String -> List String -> (String, List String)
withPreludeCompiler prog args = match buildFingerprint ()
  "" => (prog, args)
  id => ("env", ["\{preludeCompilerEnv}=\{id}", prog] ++ args)

-- Run the emitter child, handing it the selected target profile and the
-- front-end gate request by the same `env` idiom.  The child checks the program
-- against that profile before it lowers anything
-- (`entries/entry_support.runEmitWith`), so a program `check` would refuse
-- never reaches an emitter.  The profile is the one the options name
-- (`boHostProfile`), else the selected one; with neither the child checks
-- nothing.
export
runEmitterFor : BuildRun ->
  String ->
  String ->
  List String ->
  <IO> Result String (Int, String, String)
runEmitterFor run diagPath prog args =
  let options = run.brOptions
  let profileSet = match orElse options.boHostProfile !selectedProfile
    Some p => ["\{targetProfileEnv}=\{profileName p}"]
    None => []
  -- A build with no sibling pair must not inherit one: the child would drive an
  -- unrelated entry as a test sibling.
  let siblingSet = match options.boRealTarget
    Some real => ["\{siblingTargetEnv}=\{real}"]
    None => ["-u", siblingTargetEnv]
  -- Always an assignment, the empty one for none: `env` reads no option after
  -- its first assignment, and the sibling's may be one.
  let standInSet = ["\{siblingStandInsEnv}=\{optionOr "" options.boStandIns}"]
  -- An assignment either way, so that a build which does not ask for a binary
  -- that holds itself inherits no request for one.
  let confineSet =
    ["\{confineEmitEnv}=\{if options.boConfine then "1" else ""}"]
  let regionSet = match options.boRegionFunctions
    Some names => ["\{regionFunctionsEnv}=\{names}"]
    None => []
  let ackPath = joinPath (dirOf diagPath) "gate.ack"
  let gateSet = match run.brGate
    Some ask => gateAssignments ask diagPath ackPath
    None => noGateAssignments
  let res = hearingEmitter (dirOf diagPath) (stampSet =>
    runCommand
      "env"
      (siblingSet
        ++ standInSet
        ++ confineSet
        ++ regionSet
        ++ profileSet
        ++ gateSet
        ++ [stampSet, prog]
        ++ args))
  match (run.brGate, res)
    (Some _, Ok (0, _, _)) =>
      if fileExists ackPath then
        res
      else
        Err
          "emitter did not run the front-end gate; rebuild it with `make medaka`"
    _ => res
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "build_request") ((mem "BuildOptions" true) (mem "BuildRun" true))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "preludeCompilerEnv" false))))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false) (mem "joinPath" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "selectedProfile" false) (mem "profileName" false) (mem "targetProfileEnv" false))))
(DUse false (UseGroup ("driver" "emitter_stamp") ((mem "hearingEmitter" false))))
(DUse false (UseGroup ("driver" "confine_profile") ((mem "confineEmitEnv" false))))
(DUse false (UseGroup ("ir" "core_region_sites") ((mem "regionFunctionsEnv" false))))
(DUse false (UseGroup ("driver" "front_gate") ((mem "GateAsk" false) (mem "gateAssignments" false) (mem "noGateAssignments" false) (mem "readDiagJson" false))))
(DUse false (UseGroup ("driver" "emit_child") ((mem "siblingTargetEnv" false) (mem "siblingStandInsEnv" false))))
(DTypeSig true "askedEnvelope" (TyFun (TyApp (TyCon "Option") (TyCon "GateAsk")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "askedEnvelope" ((PCon "Some" (PVar "ask")) (PVar "path")) (EIf (EFieldAccess (EVar "ask") "askDiagJson") (EApp (EVar "readDiagJson") (EVar "path")) (EVar "None")))
(DFunDef false "askedEnvelope" ((PCon "None") PWild) (EVar "None"))
(DTypeSig true "stripTrailingUnit" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "stripTrailingUnit" ((PVar "s")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "stringLength") (EVar "s"))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 3))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EVar "n") (ELit (LInt 3)))) (EVar "n")) (EVar "s")) (ELit (LString "()\n")))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EVar "n") (ELit (LInt 3)))) (EVar "s")) (EVar "s")))))
(DTypeSig true "underNoProfile" (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyVar "a"))) (TyEffect ("IO") None (TyVar "a"))))
(DFunDef false "underNoProfile" ((PVar "build")) (EBlock (DoLet false false (PVar "held") (EUnOp "!" (EVar "selectedProfile"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "selectedProfile")) (EVar "None"))) (DoLet false false (PVar "res") (EApp (EVar "build") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "selectedProfile")) (EVar "held"))) (DoExpr (EVar "res"))))
(DTypeSig true "dropTrailingNewline" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "dropTrailingNewline" ((PVar "s")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "stringLength") (EVar "s"))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">" (EVar "n") (ELit (LInt 0))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "n")) (EVar "s")) (ELit (LString "\n")))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "s")) (EVar "s")))))
(DTypeSig true "forwardEmitterStderr" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "forwardEmitterStderr" ((PVar "quiet") (PVar "err")) (EIf (EBinOp "||" (EVar "quiet") (EBinOp "==" (EApp (EVar "stringLength") (EVar "err")) (ELit (LInt 0)))) (ELit LUnit) (EApp (EVar "ePutStr") (EVar "err"))))
(DTypeSig true "withEmitHalf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "withEmitHalf" ((PVar "half") (PVar "prog") (PVar "args")) (ETuple (ELit (LString "env")) (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "MEDAKA_EMIT_HALF=")) (EApp (EVar "$core.display") (EVar "half"))) (ELit (LString ""))) (EVar "prog")) (EVar "args"))))
(DTypeSig true "withUnitEmit" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "withUnitEmit" ((PVar "dir") (PVar "prog") (PVar "args")) (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "a unit build with no directory fails in the emitter"))) (EApp (EVar "makeDir") (EVar "dir")))) (DoExpr (ETuple (ELit (LString "env")) (EBinOp "++" (EListLit (ELit (LString "MEDAKA_EMIT_UNITS=1")) (EBinOp "++" (EBinOp "++" (ELit (LString "MEDAKA_UNIT_DIR=")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString ""))) (EVar "prog")) (EVar "args"))))))
(DTypeSig true "withStrictEmit" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "withStrictEmit" ((PVar "prog") (PVar "args")) (ETuple (ELit (LString "env")) (EBinOp "++" (EListLit (ELit (LString "MEDAKA_STRICT=1")) (EVar "prog")) (EVar "args"))))
(DTypeSig true "withPreludeCompiler" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "withPreludeCompiler" ((PVar "prog") (PVar "args")) (EMatch (EApp (EVar "buildFingerprint") (ELit LUnit)) (arm (PLit (LString "")) () (ETuple (EVar "prog") (EVar "args"))) (arm (PVar "id") () (ETuple (ELit (LString "env")) (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "preludeCompilerEnv"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EVar "id"))) (ELit (LString ""))) (EVar "prog")) (EVar "args"))))))
(DTypeSig true "runEmitterFor" (TyFun (TyCon "BuildRun") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String")))))))))
(DFunDef false "runEmitterFor" ((PVar "run") (PVar "diagPath") (PVar "prog") (PVar "args")) (EBlock (DoLet false false (PVar "options") (EFieldAccess (EVar "run") "brOptions")) (DoLet false false (PVar "profileSet") (EMatch (EApp (EApp (EVar "orElse") (EFieldAccess (EVar "options") "boHostProfile")) (EUnOp "!" (EVar "selectedProfile"))) (arm (PCon "Some" (PVar "p")) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "targetProfileEnv"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EApp (EVar "profileName") (EVar "p")))) (ELit (LString ""))))) (arm (PCon "None") () (EListLit)))) (DoLet false false (PVar "siblingSet") (EMatch (EFieldAccess (EVar "options") "boRealTarget") (arm (PCon "Some" (PVar "real")) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "siblingTargetEnv"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EVar "real"))) (ELit (LString ""))))) (arm (PCon "None") () (EListLit (ELit (LString "-u")) (EVar "siblingTargetEnv"))))) (DoLet false false (PVar "standInSet") (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "siblingStandInsEnv"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EFieldAccess (EVar "options") "boStandIns")))) (ELit (LString ""))))) (DoLet false false (PVar "confineSet") (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "confineEmitEnv"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EIf (EFieldAccess (EVar "options") "boConfine") (ELit (LString "1")) (ELit (LString ""))))) (ELit (LString ""))))) (DoLet false false (PVar "regionSet") (EMatch (EFieldAccess (EVar "options") "boRegionFunctions") (arm (PCon "Some" (PVar "names")) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "regionFunctionsEnv"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EVar "names"))) (ELit (LString ""))))) (arm (PCon "None") () (EListLit)))) (DoLet false false (PVar "ackPath") (EApp (EApp (EVar "joinPath") (EApp (EVar "dirOf") (EVar "diagPath"))) (ELit (LString "gate.ack")))) (DoLet false false (PVar "gateSet") (EMatch (EFieldAccess (EVar "run") "brGate") (arm (PCon "Some" (PVar "ask")) () (EApp (EApp (EApp (EVar "gateAssignments") (EVar "ask")) (EVar "diagPath")) (EVar "ackPath"))) (arm (PCon "None") () (EVar "noGateAssignments")))) (DoLet false false (PVar "res") (EApp (EApp (EVar "hearingEmitter") (EApp (EVar "dirOf") (EVar "diagPath"))) (ELam ((PVar "stampSet")) (EApp (EApp (EVar "runCommand") (ELit (LString "env"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "siblingSet") (EVar "standInSet")) (EVar "confineSet")) (EVar "regionSet")) (EVar "profileSet")) (EVar "gateSet")) (EListLit (EVar "stampSet") (EVar "prog"))) (EVar "args")))))) (DoExpr (EMatch (ETuple (EFieldAccess (EVar "run") "brGate") (EVar "res")) (arm (PTuple (PCon "Some" PWild) (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild))) () (EIf (EApp (EVar "fileExists") (EVar "ackPath")) (EVar "res") (EApp (EVar "Err") (ELit (LString "emitter did not run the front-end gate; rebuild it with `make medaka`"))))) (arm PWild () (EVar "res"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "build_request") ((mem "BuildOptions" true) (mem "BuildRun" true))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "preludeCompilerEnv" false))))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false) (mem "joinPath" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "selectedProfile" false) (mem "profileName" false) (mem "targetProfileEnv" false))))
(DUse false (UseGroup ("driver" "emitter_stamp") ((mem "hearingEmitter" false))))
(DUse false (UseGroup ("driver" "confine_profile") ((mem "confineEmitEnv" false))))
(DUse false (UseGroup ("ir" "core_region_sites") ((mem "regionFunctionsEnv" false))))
(DUse false (UseGroup ("driver" "front_gate") ((mem "GateAsk" false) (mem "gateAssignments" false) (mem "noGateAssignments" false) (mem "readDiagJson" false))))
(DUse false (UseGroup ("driver" "emit_child") ((mem "siblingTargetEnv" false) (mem "siblingStandInsEnv" false))))
(DTypeSig true "askedEnvelope" (TyFun (TyApp (TyCon "Option") (TyCon "GateAsk")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "askedEnvelope" ((PCon "Some" (PVar "ask")) (PVar "path")) (EIf (EFieldAccess (EVar "ask") "askDiagJson") (EApp (EVar "readDiagJson") (EVar "path")) (EVar "None")))
(DFunDef false "askedEnvelope" ((PCon "None") PWild) (EVar "None"))
(DTypeSig true "stripTrailingUnit" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "stripTrailingUnit" ((PVar "s")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "stringLength") (EVar "s"))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 3))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EVar "n") (ELit (LInt 3)))) (EVar "n")) (EVar "s")) (ELit (LString "()\n")))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EVar "n") (ELit (LInt 3)))) (EVar "s")) (EVar "s")))))
(DTypeSig true "underNoProfile" (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyVar "a"))) (TyEffect ("IO") None (TyVar "a"))))
(DFunDef false "underNoProfile" ((PVar "build")) (EBlock (DoLet false false (PVar "held") (EUnOp "!" (EVar "selectedProfile"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "selectedProfile")) (EVar "None"))) (DoLet false false (PVar "res") (EApp (EVar "build") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "selectedProfile")) (EVar "held"))) (DoExpr (EVar "res"))))
(DTypeSig true "dropTrailingNewline" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "dropTrailingNewline" ((PVar "s")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "stringLength") (EVar "s"))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">" (EVar "n") (ELit (LInt 0))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "n")) (EVar "s")) (ELit (LString "\n")))) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "s")) (EVar "s")))))
(DTypeSig true "forwardEmitterStderr" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "forwardEmitterStderr" ((PVar "quiet") (PVar "err")) (EIf (EBinOp "||" (EVar "quiet") (EBinOp "==" (EApp (EVar "stringLength") (EVar "err")) (ELit (LInt 0)))) (ELit LUnit) (EApp (EVar "ePutStr") (EVar "err"))))
(DTypeSig true "withEmitHalf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "withEmitHalf" ((PVar "half") (PVar "prog") (PVar "args")) (ETuple (ELit (LString "env")) (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "MEDAKA_EMIT_HALF=")) (EApp (EVar "$core.display") (EVar "half"))) (ELit (LString ""))) (EVar "prog")) (EVar "args"))))
(DTypeSig true "withUnitEmit" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "withUnitEmit" ((PVar "dir") (PVar "prog") (PVar "args")) (EBlock (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "a unit build with no directory fails in the emitter"))) (EApp (EVar "makeDir") (EVar "dir")))) (DoExpr (ETuple (ELit (LString "env")) (EBinOp "++" (EListLit (ELit (LString "MEDAKA_EMIT_UNITS=1")) (EBinOp "++" (EBinOp "++" (ELit (LString "MEDAKA_UNIT_DIR=")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString ""))) (EVar "prog")) (EVar "args"))))))
(DTypeSig true "withStrictEmit" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "withStrictEmit" ((PVar "prog") (PVar "args")) (ETuple (ELit (LString "env")) (EBinOp "++" (EListLit (ELit (LString "MEDAKA_STRICT=1")) (EVar "prog")) (EVar "args"))))
(DTypeSig true "withPreludeCompiler" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "withPreludeCompiler" ((PVar "prog") (PVar "args")) (EMatch (EApp (EVar "buildFingerprint") (ELit LUnit)) (arm (PLit (LString "")) () (ETuple (EVar "prog") (EVar "args"))) (arm (PVar "id") () (ETuple (ELit (LString "env")) (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "preludeCompilerEnv"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EVar "id"))) (ELit (LString ""))) (EVar "prog")) (EVar "args"))))))
(DTypeSig true "runEmitterFor" (TyFun (TyCon "BuildRun") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String")))))))))
(DFunDef false "runEmitterFor" ((PVar "run") (PVar "diagPath") (PVar "prog") (PVar "args")) (EBlock (DoLet false false (PVar "options") (EFieldAccess (EVar "run") "brOptions")) (DoLet false false (PVar "profileSet") (EMatch (EApp (EApp (EMethodRef "orElse") (EFieldAccess (EVar "options") "boHostProfile")) (EUnOp "!" (EVar "selectedProfile"))) (arm (PCon "Some" (PVar "p")) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "targetProfileEnv"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EApp (EVar "profileName") (EVar "p")))) (ELit (LString ""))))) (arm (PCon "None") () (EListLit)))) (DoLet false false (PVar "siblingSet") (EMatch (EFieldAccess (EVar "options") "boRealTarget") (arm (PCon "Some" (PVar "real")) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "siblingTargetEnv"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EVar "real"))) (ELit (LString ""))))) (arm (PCon "None") () (EListLit (ELit (LString "-u")) (EVar "siblingTargetEnv"))))) (DoLet false false (PVar "standInSet") (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "siblingStandInsEnv"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EFieldAccess (EVar "options") "boStandIns")))) (ELit (LString ""))))) (DoLet false false (PVar "confineSet") (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "confineEmitEnv"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EIf (EFieldAccess (EVar "options") "boConfine") (ELit (LString "1")) (ELit (LString ""))))) (ELit (LString ""))))) (DoLet false false (PVar "regionSet") (EMatch (EFieldAccess (EVar "options") "boRegionFunctions") (arm (PCon "Some" (PVar "names")) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "regionFunctionsEnv"))) (ELit (LString "="))) (EApp (EVar "$core.display") (EVar "names"))) (ELit (LString ""))))) (arm (PCon "None") () (EListLit)))) (DoLet false false (PVar "ackPath") (EApp (EApp (EVar "joinPath") (EApp (EVar "dirOf") (EVar "diagPath"))) (ELit (LString "gate.ack")))) (DoLet false false (PVar "gateSet") (EMatch (EFieldAccess (EVar "run") "brGate") (arm (PCon "Some" (PVar "ask")) () (EApp (EApp (EApp (EVar "gateAssignments") (EVar "ask")) (EVar "diagPath")) (EVar "ackPath"))) (arm (PCon "None") () (EVar "noGateAssignments")))) (DoLet false false (PVar "res") (EApp (EApp (EVar "hearingEmitter") (EApp (EVar "dirOf") (EVar "diagPath"))) (ELam ((PVar "stampSet")) (EApp (EApp (EVar "runCommand") (ELit (LString "env"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "siblingSet") (EVar "standInSet")) (EVar "confineSet")) (EVar "regionSet")) (EVar "profileSet")) (EVar "gateSet")) (EListLit (EVar "stampSet") (EVar "prog"))) (EVar "args")))))) (DoExpr (EMatch (ETuple (EFieldAccess (EVar "run") "brGate") (EVar "res")) (arm (PTuple (PCon "Some" PWild) (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild))) () (EIf (EApp (EVar "fileExists") (EVar "ackPath")) (EVar "res") (EApp (EVar "Err") (ELit (LString "emitter did not run the front-end gate; rebuild it with `make medaka`"))))) (arm PWild () (EVar "res"))))))
