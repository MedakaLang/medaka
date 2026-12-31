# META
source_lines=53
stages=DESUGAR,MARK
# SOURCE
-- Runs an emission again with every module's bodies, when a module it was handed
-- without them turns out to need lowering or checking.

import driver.emit_child.{emitWarnedEnv}
import support.stage_count.{stageExit}
import support.timer.{perfEnabled}

import tools.unit_run.{refuse}
import tools.unit_store.{standsIn}

-- The run was handed the module [mid] without its bodies (`bodiesWanted`), and
-- the store does not hold its unit: the record that said it would is of another
-- state of the store or of the program's types.  Nothing is on standard output
-- yet, since the entry's unit is the last, so the emission is run again in a
-- process that holds every body, and this one ends as that one did.  This
-- one's front end has written the program's warnings, so that one is told to
-- write none (`emitWarnedEnv`).
export
againWithBodies : String -> <IO> Unit
againWithBodies mid =
  againWith
    ["\{headsEnv}=0", "\{emitWarnedEnv}=1"]
    "units: the store does not hold the unit of \{mid}, which was handed on without its bodies; the program is emitted again with every body"

-- `againWithBodies` before the front end ran: the module store will not serve
-- the module [mid], which was handed on as its heads
-- (`entries.entry_support.stubbedOf`), so the drive would have to check a
-- module it holds no body of.  No warning is written yet.
export
againUnserved : String -> <IO> Unit
againUnserved mid =
  againWith
    ["\{headsEnv}=0"]
    "units: the module store does not serve \{mid}, which was handed on as its heads; the program is emitted again with every body"

-- Run this emission again under the settings [env], after saying [why], and
-- end as that run ended.  The emission of a test's probe says why only under
-- `MEDAKA_PERF`: a test run prints nothing else of its probe's build.
againWith : List String -> String -> <IO> Unit
againWith env why =
  if not (standsIn ()) || perfEnabled () then ePutStrLn why
  let again = runCommand "/usr/bin/env" (env ++ (executablePath () :: args ()))
  match again
    Ok (code, out, err) =>
      ePutStr err
      putStr out
      stageExit code
    Err why => refuse "units: the emission could not be run again: \{why}"

-- `MEDAKA_UNIT_HEADS=0` hands every module on with its bodies.
export
headsEnv : String
headsEnv = "MEDAKA_UNIT_HEADS"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "emit_child") ((mem "emitWarnedEnv" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageExit" false))))
(DUse false (UseGroup ("support" "timer") ((mem "perfEnabled" false))))
(DUse false (UseGroup ("tools" "unit_run") ((mem "refuse" false))))
(DUse false (UseGroup ("tools" "unit_store") ((mem "standsIn" false))))
(DTypeSig true "againWithBodies" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "againWithBodies" ((PVar "mid")) (EApp (EApp (EVar "againWith") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "headsEnv"))) (ELit (LString "=0"))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "emitWarnedEnv"))) (ELit (LString "=1"))))) (EBinOp "++" (EBinOp "++" (ELit (LString "units: the store does not hold the unit of ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ", which was handed on without its bodies; the program is emitted again with every body")))))
(DTypeSig true "againUnserved" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "againUnserved" ((PVar "mid")) (EApp (EApp (EVar "againWith") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "headsEnv"))) (ELit (LString "=0"))))) (EBinOp "++" (EBinOp "++" (ELit (LString "units: the module store does not serve ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ", which was handed on as its heads; the program is emitted again with every body")))))
(DTypeSig false "againWith" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "againWith" ((PVar "env") (PVar "why")) (EBlock (DoExpr (EIf (EBinOp "||" (EApp (EVar "not") (EApp (EVar "standsIn") (ELit LUnit))) (EApp (EVar "perfEnabled") (ELit LUnit))) (EApp (EVar "ePutStrLn") (EVar "why")) (ELit LUnit))) (DoLet false false (PVar "again") (EApp (EApp (EVar "runCommand") (ELit (LString "/usr/bin/env"))) (EBinOp "++" (EVar "env") (EBinOp "::" (EApp (EVar "executablePath") (ELit LUnit)) (EApp (EVar "args") (ELit LUnit)))))) (DoExpr (EMatch (EVar "again") (arm (PCon "Ok" (PTuple (PVar "code") (PVar "out") (PVar "err"))) () (EBlock (DoExpr (EApp (EVar "ePutStr") (EVar "err"))) (DoExpr (EApp (EVar "putStr") (EVar "out"))) (DoExpr (EApp (EVar "stageExit") (EVar "code"))))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (ELit (LString "units: the emission could not be run again: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "")))))))))
(DTypeSig true "headsEnv" (TyCon "String"))
(DFunDef false "headsEnv" () (ELit (LString "MEDAKA_UNIT_HEADS")))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "emit_child") ((mem "emitWarnedEnv" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageExit" false))))
(DUse false (UseGroup ("support" "timer") ((mem "perfEnabled" false))))
(DUse false (UseGroup ("tools" "unit_run") ((mem "refuse" false))))
(DUse false (UseGroup ("tools" "unit_store") ((mem "standsIn" false))))
(DTypeSig true "againWithBodies" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "againWithBodies" ((PVar "mid")) (EApp (EApp (EVar "againWith") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "headsEnv"))) (ELit (LString "=0"))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "emitWarnedEnv"))) (ELit (LString "=1"))))) (EBinOp "++" (EBinOp "++" (ELit (LString "units: the store does not hold the unit of ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ", which was handed on without its bodies; the program is emitted again with every body")))))
(DTypeSig true "againUnserved" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "againUnserved" ((PVar "mid")) (EApp (EApp (EVar "againWith") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "headsEnv"))) (ELit (LString "=0"))))) (EBinOp "++" (EBinOp "++" (ELit (LString "units: the module store does not serve ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ", which was handed on as its heads; the program is emitted again with every body")))))
(DTypeSig false "againWith" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "againWith" ((PVar "env") (PVar "why")) (EBlock (DoExpr (EIf (EBinOp "||" (EApp (EVar "not") (EApp (EVar "standsIn") (ELit LUnit))) (EApp (EVar "perfEnabled") (ELit LUnit))) (EApp (EVar "ePutStrLn") (EVar "why")) (ELit LUnit))) (DoLet false false (PVar "again") (EApp (EApp (EVar "runCommand") (ELit (LString "/usr/bin/env"))) (EBinOp "++" (EVar "env") (EBinOp "::" (EApp (EVar "executablePath") (ELit LUnit)) (EApp (EVar "args") (ELit LUnit)))))) (DoExpr (EMatch (EVar "again") (arm (PCon "Ok" (PTuple (PVar "code") (PVar "out") (PVar "err"))) () (EBlock (DoExpr (EApp (EVar "ePutStr") (EVar "err"))) (DoExpr (EApp (EVar "putStr") (EVar "out"))) (DoExpr (EApp (EVar "stageExit") (EVar "code"))))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (ELit (LString "units: the emission could not be run again: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "")))))))))
(DTypeSig true "headsEnv" (TyCon "String"))
(DFunDef false "headsEnv" () (ELit (LString "MEDAKA_UNIT_HEADS")))
