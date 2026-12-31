# META
source_lines=206
stages=DESUGAR,MARK
# SOURCE
-- Lowers the units of a run in several processes, each taking units the store does not
-- hold and leaving them there (`fillStore`).

import frontend.ast.{Decl(..)}
import list.{range, reverse}
import support.ordmap.{
  omEmpty,
  omHasKey,
  omKeys,
  omLookup,
}
import frontend.decl_heads.{hasHeadBody}

import tools.emit_again.{againWithBodies}
import tools.unit_emit.{lowerOne}
import tools.unit_keys.{
  weakKey, claimedKey, claimKeyPath, storedUnit, withStored, readFor
}
import tools.unit_run.{UnitRun(..), UnitState(..), refuse, visibleTo}
import tools.unit_store.{attempted}

-- The runtime's process primitives for the driver (`runtime/medaka_rt.c`): a
-- fork that keeps the collector sound; whether a process this one made has
-- failed or, in a made process, its maker is gone, asked without waiting and
-- after waiting for every made process; and an exit that runs no handler.
extern medakaUnitFork : Unit -> <FFI "c"> Int
extern medakaUnitFailed : Unit -> <FFI "c"> Int
extern medakaUnitJoin : Unit -> <FFI "c"> Int
extern medakaUnitExit : Int -> <FFI "c"> Unit

-- How many processes lower units at once: `MEDAKA_UNIT_JOBS`, one unless set.
export
unitJobs : Unit -> <IO> Int
unitJobs () = match getEnv "MEDAKA_UNIT_JOBS"
  Some text => max 1 (optionOr 1 (stringToInt text))
  None => 1

-- [state] once the store holds every unit of [pending] that can have a key,
-- each recorded as stored or lowered here.  The process forks [jobs] - 1
-- workers once, after the front end, and each of the [jobs] processes then
-- takes units the same way (`work`): a unit is ready when the process knows the
-- interface digest of every other unit it sees, and the process that makes its
-- claim directory under `<dir>/claims` lowers it into the store.  The others
-- find it there.  What a unit's files hold does not depend on the process that
-- wrote them, so the store ends as one process would have left it, and
-- `emitFrom` then finds every unit there.
export
fillStore : UnitRun ->
  Int ->
  List (String, List Decl) ->
  UnitState ->
  <IO, FFI "c"> UnitState
fillStore run jobs pending state =
  let claims = "\{run.runDir}/claims.\{processIdRaw ()}"
  match makeDir claims
    -- with nowhere to claim a unit, `emitFrom` lowers them all
    Err _ => state
    Ok _ =>
      attempted (removeFile (missedPath run.runDir))
      let started =
        map (_ => startWorker run claims pending state) (range 1 jobs)
      let worked = work run claims pending state
      let joined = medakaUnitJoin ()
      match readFile (missedPath run.runDir)
        Ok mid => againWithBodies mid
        Err _ => ()
      if any (< 0) started || joined /= 0 then
        refuse "units: a lowering process failed"
        worked
      else
        each
          (claim =>
            -- a claim is a directory, and the key beside it a file
            attempted (removeFile "\{claims}/\{claim}")
            attempted (removeDir "\{claims}/\{claim}"))
          (resultOr [] (listDir claims))
        attempted (removeDir claims)
        -- `emitFrom` lists every unit's file as it finds it in the store
        { worked | stFiles = [] }

-- Start a process that takes units of [pending] as `work` does and leaves;
-- answers its pid, or a negative number when none started.
startWorker : UnitRun ->
  String ->
  List (String, List Decl) ->
  UnitState ->
  <IO, FFI "c"> Int
startWorker run claims pending state =
  let pid = medakaUnitFork ()
  if pid == 0 then
    let _ = work run claims pending state
    medakaUnitExit 0
    0
  else
    pid

-- One pass over [pending], then again over what it left, until nothing is
-- left that this process or another can still store.  When a pass gets nowhere,
-- the process sleeps until the store holds a unit another process claimed.
work : UnitRun ->
  String ->
  List (String, List Decl) ->
  UnitState ->
  <IO, FFI "c"> UnitState
work run claims pending0 state0 = go pending0 state0
  where
    go [] state = state
    go pending state =
      let pass = fold (attempt run claims) (Pass state [] [] False) pending
      if pass.passMoved then
        go (reverse pass.passLeft) pass.passState
      else match pass.passWaiting
        [] => pass.passState
        waiting =>
          awaitStored run claims pass.passState waiting
          go (reverse pass.passLeft) pass.passState

-- What one pass over the pending units made of them.
data Pass = Pass {
  passState : UnitState,
  -- the units the pass could not settle, last first
  passLeft : List (String, List Decl),
  -- those of them another process claimed, with their weak keys
  passWaiting : List (String, String),
  -- whether the pass stored, lowered or dropped a unit
  passMoved : Bool,
}

attempt : UnitRun -> String -> Pass -> (String, List Decl) -> <IO> Pass
attempt run claims pass (mid, decls) =
  let state = pass.passState
  let others =
    filter (/= mid) (omKeys (optionOr omEmpty (omLookup mid run.runClosures)))
  if not (all (other => omHasKey other state.stIfaces) others) then
    { pass | passLeft = (mid, decls) :: pass.passLeft }
  else
    let weak = weakKey run state mid decls
    let key = claimedKey run claims state mid weak
    match (storedUnit run key, key, weak)
      (_, _, None) => { pass | passMoved = True }
      (Some (_, handed), Some k, _) => { pass |
        passMoved = True,
        passState = withStored mid k handed state,
      }
      -- A unit handed on without its bodies cannot be lowered here: the
      -- pass drops it and says so, and the run starts again (`fillStore`).
      (_, _, Some _) if any hasHeadBody decls =>
        attempted (writeFile (missedPath run.runDir) mid)
        { pass | passMoved = True }
      -- One process lowers a unit under a weak key: the claim is the weak key.
      (_, _, Some w) => match makeDir "\{claims}/\{w}"
        Err _ => { pass |
          passLeft = (mid, decls) :: pass.passLeft,
          passWaiting = (mid, w) :: pass.passWaiting,
        }
        Ok _ =>
          let visible = visibleTo run mid
          match readFor run mid visible state
            Err why =>
              refuse "unit \{mid}: \{why}"
              pass
            Ok ready =>
              let after = Ref ready
              lowerOne
                run
                None
                (mid, decls)
                visible
                weak
                (lowered => after := lowered)
                ready
              match omLookup mid after.value.stStored
                Some stored =>
                  attempted (writeFile (claimKeyPath claims w) stored)
                None => ()
              { pass | passMoved = True, passState = after.value }

-- Sleep until the store holds one of the [waiting] units, each claimed by
-- another process, under a key [state] makes for it.  A process leaves when
-- one it made has failed or the one that made it is gone, since the claim it
-- waits on may never be stored; the one that made the others is the one that
-- says so.
awaitStored : UnitRun ->
  String ->
  UnitState ->
  List (String, String) ->
  <IO, FFI "c"> Unit
awaitStored run claims state waiting = poll ()
  where
    poll () =
      if any
        ((mid, weak) =>
          isSome (storedUnit run (claimedKey run claims state mid (Some weak))))
        waiting then
        ()
      else match medakaUnitFailed ()
        0 =>
          sleepMs 5
          poll ()
        2 => medakaUnitExit 1
        _ => refuse "units: a lowering process failed"

-- Where a filling pass names a unit it was handed without its bodies and did
-- not find in the store.
missedPath : String -> String
missedPath dir = "\{dir}/heads.missed"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true))))
(DUse false (UseGroup ("list") ((mem "range" false) (mem "reverse" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omHasKey" false) (mem "omKeys" false) (mem "omLookup" false))))
(DUse false (UseGroup ("frontend" "decl_heads") ((mem "hasHeadBody" false))))
(DUse false (UseGroup ("tools" "emit_again") ((mem "againWithBodies" false))))
(DUse false (UseGroup ("tools" "unit_emit") ((mem "lowerOne" false))))
(DUse false (UseGroup ("tools" "unit_keys") ((mem "weakKey" false) (mem "claimedKey" false) (mem "claimKeyPath" false) (mem "storedUnit" false) (mem "withStored" false) (mem "readFor" false))))
(DUse false (UseGroup ("tools" "unit_run") ((mem "UnitRun" true) (mem "UnitState" true) (mem "refuse" false) (mem "visibleTo" false))))
(DUse false (UseGroup ("tools" "unit_store") ((mem "attempted" false))))
(DExtern false "medakaUnitFork" (TyFun (TyCon "Unit") (TyEffect ((atom "FFI" "c")) None (TyCon "Int"))))
(DExtern false "medakaUnitFailed" (TyFun (TyCon "Unit") (TyEffect ((atom "FFI" "c")) None (TyCon "Int"))))
(DExtern false "medakaUnitJoin" (TyFun (TyCon "Unit") (TyEffect ((atom "FFI" "c")) None (TyCon "Int"))))
(DExtern false "medakaUnitExit" (TyFun (TyCon "Int") (TyEffect ((atom "FFI" "c")) None (TyCon "Unit"))))
(DTypeSig true "unitJobs" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Int"))))
(DFunDef false "unitJobs" ((PLit LUnit)) (EMatch (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_JOBS"))) (arm (PCon "Some" (PVar "text")) () (EApp (EApp (EVar "max") (ELit (LInt 1))) (EApp (EApp (EVar "optionOr") (ELit (LInt 1))) (EApp (EVar "stringToInt") (EVar "text"))))) (arm (PCon "None") () (ELit (LInt 1)))))
(DTypeSig true "fillStore" (TyFun (TyCon "UnitRun") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "UnitState") (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "UnitState")))))))
(DFunDef false "fillStore" ((PVar "run") (PVar "jobs") (PVar "pending") (PVar "state")) (EBlock (DoLet false false (PVar "claims") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "run") "runDir"))) (ELit (LString "/claims."))) (EApp (EVar "$core.display") (EApp (EVar "processIdRaw") (ELit LUnit)))) (ELit (LString "")))) (DoExpr (EMatch (EApp (EVar "makeDir") (EVar "claims")) (arm (PCon "Err" PWild) () (EVar "state")) (arm (PCon "Ok" PWild) () (EBlock (DoExpr (EApp (EVar "attempted") (EApp (EVar "removeFile") (EApp (EVar "missedPath") (EFieldAccess (EVar "run") "runDir"))))) (DoLet false false (PVar "started") (EApp (EApp (EVar "map") (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "startWorker") (EVar "run")) (EVar "claims")) (EVar "pending")) (EVar "state")))) (EApp (EApp (EVar "range") (ELit (LInt 1))) (EVar "jobs")))) (DoLet false false (PVar "worked") (EApp (EApp (EApp (EApp (EVar "work") (EVar "run")) (EVar "claims")) (EVar "pending")) (EVar "state"))) (DoLet false false (PVar "joined") (EApp (EVar "medakaUnitJoin") (ELit LUnit))) (DoExpr (EMatch (EApp (EVar "readFile") (EApp (EVar "missedPath") (EFieldAccess (EVar "run") "runDir"))) (arm (PCon "Ok" (PVar "mid")) () (EApp (EVar "againWithBodies") (EVar "mid"))) (arm (PCon "Err" PWild) () (ELit LUnit)))) (DoExpr (EIf (EBinOp "||" (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 0))))) (EVar "started")) (EBinOp "/=" (EVar "joined") (ELit (LInt 0)))) (EBlock (DoExpr (EApp (EVar "refuse") (ELit (LString "units: a lowering process failed")))) (DoExpr (EVar "worked"))) (EBlock (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "claim")) (EBlock (DoExpr (EApp (EVar "attempted") (EApp (EVar "removeFile") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "claims"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "claim"))) (ELit (LString "")))))) (DoExpr (EApp (EVar "attempted") (EApp (EVar "removeDir") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "claims"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "claim"))) (ELit (LString ""))))))))) (EApp (EApp (EVar "resultOr") (EListLit)) (EApp (EVar "listDir") (EVar "claims"))))) (DoExpr (EApp (EVar "attempted") (EApp (EVar "removeDir") (EVar "claims")))) (DoExpr (ERecordUpdate (EVar "worked") ((fa "stFiles" (EListLit))))))))))))))
(DTypeSig false "startWorker" (TyFun (TyCon "UnitRun") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "UnitState") (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Int")))))))
(DFunDef false "startWorker" ((PVar "run") (PVar "claims") (PVar "pending") (PVar "state")) (EBlock (DoLet false false (PVar "pid") (EApp (EVar "medakaUnitFork") (ELit LUnit))) (DoExpr (EIf (EBinOp "==" (EVar "pid") (ELit (LInt 0))) (EBlock (DoLet false false PWild (EApp (EApp (EApp (EApp (EVar "work") (EVar "run")) (EVar "claims")) (EVar "pending")) (EVar "state"))) (DoExpr (EApp (EVar "medakaUnitExit") (ELit (LInt 0)))) (DoExpr (ELit (LInt 0)))) (EVar "pid")))))
(DTypeSig false "work" (TyFun (TyCon "UnitRun") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "UnitState") (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "UnitState")))))))
(DFunDef false "work" ((PVar "run") (PVar "claims") (PVar "pending0") (PVar "state0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "state")) (EVar "state")) (clause ((PVar "pending") (PVar "state")) (EBlock (DoLet false false (PVar "pass") (EApp (EApp (EApp (EVar "fold") (EApp (EApp (EVar "attempt") (EVar "run")) (EVar "claims"))) (EApp (EApp (EApp (EApp (EVar "Pass") (EVar "state")) (EListLit)) (EListLit)) (EVar "False"))) (EVar "pending"))) (DoExpr (EIf (EFieldAccess (EVar "pass") "passMoved") (EApp (EApp (EVar "go") (EApp (EVar "reverse") (EFieldAccess (EVar "pass") "passLeft"))) (EFieldAccess (EVar "pass") "passState")) (EMatch (EFieldAccess (EVar "pass") "passWaiting") (arm (PList) () (EFieldAccess (EVar "pass") "passState")) (arm (PVar "waiting") () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "awaitStored") (EVar "run")) (EVar "claims")) (EFieldAccess (EVar "pass") "passState")) (EVar "waiting"))) (DoExpr (EApp (EApp (EVar "go") (EApp (EVar "reverse") (EFieldAccess (EVar "pass") "passLeft"))) (EFieldAccess (EVar "pass") "passState")))))))))))) (EApp (EApp (EVar "go") (EVar "pending0")) (EVar "state0"))))
(DData Private "Pass" () ((variant "Pass" (ConNamed (field "passState" (TyCon "UnitState")) (field "passLeft" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (field "passWaiting" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "passMoved" (TyCon "Bool"))))) ())
(DTypeSig false "attempt" (TyFun (TyCon "UnitRun") (TyFun (TyCon "String") (TyFun (TyCon "Pass") (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))) (TyEffect ("IO") None (TyCon "Pass")))))))
(DFunDef false "attempt" ((PVar "run") (PVar "claims") (PVar "pass") (PTuple (PVar "mid") (PVar "decls"))) (EBlock (DoLet false false (PVar "state") (EFieldAccess (EVar "pass") "passState")) (DoLet false false (PVar "others") (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EVar "mid")))) (EApp (EVar "omKeys") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "run") "runClosures")))))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EVar "all") (ELam ((PVar "other")) (EApp (EApp (EVar "omHasKey") (EVar "other")) (EFieldAccess (EVar "state") "stIfaces")))) (EVar "others"))) (ERecordUpdate (EVar "pass") ((fa "passLeft" (EBinOp "::" (ETuple (EVar "mid") (EVar "decls")) (EFieldAccess (EVar "pass") "passLeft"))))) (EBlock (DoLet false false (PVar "weak") (EApp (EApp (EApp (EApp (EVar "weakKey") (EVar "run")) (EVar "state")) (EVar "mid")) (EVar "decls"))) (DoLet false false (PVar "key") (EApp (EApp (EApp (EApp (EApp (EVar "claimedKey") (EVar "run")) (EVar "claims")) (EVar "state")) (EVar "mid")) (EVar "weak"))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "storedUnit") (EVar "run")) (EVar "key")) (EVar "key") (EVar "weak")) (arm (PTuple PWild PWild (PCon "None")) () (ERecordUpdate (EVar "pass") ((fa "passMoved" (EVar "True"))))) (arm (PTuple (PCon "Some" (PTuple PWild (PVar "handed"))) (PCon "Some" (PVar "k")) PWild) () (ERecordUpdate (EVar "pass") ((fa "passMoved" (EVar "True")) (fa "passState" (EApp (EApp (EApp (EApp (EVar "withStored") (EVar "mid")) (EVar "k")) (EVar "handed")) (EVar "state")))))) (arm (PTuple PWild PWild (PCon "Some" PWild)) ((GBool (EApp (EApp (EVar "any") (EVar "hasHeadBody")) (EVar "decls")))) (EBlock (DoExpr (EApp (EVar "attempted") (EApp (EApp (EVar "writeFile") (EApp (EVar "missedPath") (EFieldAccess (EVar "run") "runDir"))) (EVar "mid")))) (DoExpr (ERecordUpdate (EVar "pass") ((fa "passMoved" (EVar "True"))))))) (arm (PTuple PWild PWild (PCon "Some" (PVar "w"))) () (EMatch (EApp (EVar "makeDir") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "claims"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "w"))) (ELit (LString "")))) (arm (PCon "Err" PWild) () (ERecordUpdate (EVar "pass") ((fa "passLeft" (EBinOp "::" (ETuple (EVar "mid") (EVar "decls")) (EFieldAccess (EVar "pass") "passLeft"))) (fa "passWaiting" (EBinOp "::" (ETuple (EVar "mid") (EVar "w")) (EFieldAccess (EVar "pass") "passWaiting")))))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "visible") (EApp (EApp (EVar "visibleTo") (EVar "run")) (EVar "mid"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "readFor") (EVar "run")) (EVar "mid")) (EVar "visible")) (EVar "state")) (arm (PCon "Err" (PVar "why")) () (EBlock (DoExpr (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unit ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (DoExpr (EVar "pass")))) (arm (PCon "Ok" (PVar "ready")) () (EBlock (DoLet false false (PVar "after") (EApp (EVar "Ref") (EVar "ready"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "lowerOne") (EVar "run")) (EVar "None")) (ETuple (EVar "mid") (EVar "decls"))) (EVar "visible")) (EVar "weak")) (ELam ((PVar "lowered")) (EApp (EApp (EVar "$setRef") (EVar "after")) (EVar "lowered")))) (EVar "ready"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EFieldAccess (EVar "after") "value") "stStored")) (arm (PCon "Some" (PVar "stored")) () (EApp (EVar "attempted") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "claimKeyPath") (EVar "claims")) (EVar "w"))) (EVar "stored")))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (ERecordUpdate (EVar "pass") ((fa "passMoved" (EVar "True")) (fa "passState" (EFieldAccess (EVar "after") "value"))))))))))))))))))))
(DTypeSig false "awaitStored" (TyFun (TyCon "UnitRun") (TyFun (TyCon "String") (TyFun (TyCon "UnitState") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Unit")))))))
(DFunDef false "awaitStored" ((PVar "run") (PVar "claims") (PVar "state") (PVar "waiting")) (ELetGroup ((lgb "poll" (clause ((PLit LUnit)) (EIf (EApp (EApp (EVar "any") (ELam ((PTuple (PVar "mid") (PVar "weak"))) (EApp (EVar "isSome") (EApp (EApp (EVar "storedUnit") (EVar "run")) (EApp (EApp (EApp (EApp (EApp (EVar "claimedKey") (EVar "run")) (EVar "claims")) (EVar "state")) (EVar "mid")) (EApp (EVar "Some") (EVar "weak"))))))) (EVar "waiting")) (ELit LUnit) (EMatch (EApp (EVar "medakaUnitFailed") (ELit LUnit)) (arm (PLit (LInt 0)) () (EBlock (DoExpr (EApp (EVar "sleepMs") (ELit (LInt 5)))) (DoExpr (EApp (EVar "poll") (ELit LUnit))))) (arm (PLit (LInt 2)) () (EApp (EVar "medakaUnitExit") (ELit (LInt 1)))) (arm PWild () (EApp (EVar "refuse") (ELit (LString "units: a lowering process failed"))))))))) (EApp (EVar "poll") (ELit LUnit))))
(DTypeSig false "missedPath" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "missedPath" ((PVar "dir")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/heads.missed"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true))))
(DUse false (UseGroup ("list") ((mem "range" false) (mem "reverse" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omHasKey" false) (mem "omKeys" false) (mem "omLookup" false))))
(DUse false (UseGroup ("frontend" "decl_heads") ((mem "hasHeadBody" false))))
(DUse false (UseGroup ("tools" "emit_again") ((mem "againWithBodies" false))))
(DUse false (UseGroup ("tools" "unit_emit") ((mem "lowerOne" false))))
(DUse false (UseGroup ("tools" "unit_keys") ((mem "weakKey" false) (mem "claimedKey" false) (mem "claimKeyPath" false) (mem "storedUnit" false) (mem "withStored" false) (mem "readFor" false))))
(DUse false (UseGroup ("tools" "unit_run") ((mem "UnitRun" true) (mem "UnitState" true) (mem "refuse" false) (mem "visibleTo" false))))
(DUse false (UseGroup ("tools" "unit_store") ((mem "attempted" false))))
(DExtern false "medakaUnitFork" (TyFun (TyCon "Unit") (TyEffect ((atom "FFI" "c")) None (TyCon "Int"))))
(DExtern false "medakaUnitFailed" (TyFun (TyCon "Unit") (TyEffect ((atom "FFI" "c")) None (TyCon "Int"))))
(DExtern false "medakaUnitJoin" (TyFun (TyCon "Unit") (TyEffect ((atom "FFI" "c")) None (TyCon "Int"))))
(DExtern false "medakaUnitExit" (TyFun (TyCon "Int") (TyEffect ((atom "FFI" "c")) None (TyCon "Unit"))))
(DTypeSig true "unitJobs" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Int"))))
(DFunDef false "unitJobs" ((PLit LUnit)) (EMatch (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_JOBS"))) (arm (PCon "Some" (PVar "text")) () (EApp (EApp (EMethodRef "max") (ELit (LInt 1))) (EApp (EApp (EVar "optionOr") (ELit (LInt 1))) (EApp (EVar "stringToInt") (EVar "text"))))) (arm (PCon "None") () (ELit (LInt 1)))))
(DTypeSig true "fillStore" (TyFun (TyCon "UnitRun") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "UnitState") (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "UnitState")))))))
(DFunDef false "fillStore" ((PVar "run") (PVar "jobs") (PVar "pending") (PVar "state")) (EBlock (DoLet false false (PVar "claims") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "run") "runDir"))) (ELit (LString "/claims."))) (EApp (EVar "$core.display") (EApp (EVar "processIdRaw") (ELit LUnit)))) (ELit (LString "")))) (DoExpr (EMatch (EApp (EVar "makeDir") (EVar "claims")) (arm (PCon "Err" PWild) () (EVar "state")) (arm (PCon "Ok" PWild) () (EBlock (DoExpr (EApp (EVar "attempted") (EApp (EVar "removeFile") (EApp (EVar "missedPath") (EFieldAccess (EVar "run") "runDir"))))) (DoLet false false (PVar "started") (EApp (EApp (EMethodRef "map") (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "startWorker") (EVar "run")) (EVar "claims")) (EVar "pending")) (EVar "state")))) (EApp (EApp (EVar "range") (ELit (LInt 1))) (EVar "jobs")))) (DoLet false false (PVar "worked") (EApp (EApp (EApp (EApp (EVar "work") (EVar "run")) (EVar "claims")) (EVar "pending")) (EVar "state"))) (DoLet false false (PVar "joined") (EApp (EVar "medakaUnitJoin") (ELit LUnit))) (DoExpr (EMatch (EApp (EVar "readFile") (EApp (EVar "missedPath") (EFieldAccess (EVar "run") "runDir"))) (arm (PCon "Ok" (PVar "mid")) () (EApp (EVar "againWithBodies") (EVar "mid"))) (arm (PCon "Err" PWild) () (ELit LUnit)))) (DoExpr (EIf (EBinOp "||" (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 0))))) (EVar "started")) (EBinOp "/=" (EVar "joined") (ELit (LInt 0)))) (EBlock (DoExpr (EApp (EVar "refuse") (ELit (LString "units: a lowering process failed")))) (DoExpr (EVar "worked"))) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "claim")) (EBlock (DoExpr (EApp (EVar "attempted") (EApp (EVar "removeFile") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "claims"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "claim"))) (ELit (LString "")))))) (DoExpr (EApp (EVar "attempted") (EApp (EVar "removeDir") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "claims"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "claim"))) (ELit (LString ""))))))))) (EApp (EApp (EVar "resultOr") (EListLit)) (EApp (EVar "listDir") (EVar "claims"))))) (DoExpr (EApp (EVar "attempted") (EApp (EVar "removeDir") (EVar "claims")))) (DoExpr (ERecordUpdate (EVar "worked") ((fa "stFiles" (EListLit))))))))))))))
(DTypeSig false "startWorker" (TyFun (TyCon "UnitRun") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "UnitState") (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Int")))))))
(DFunDef false "startWorker" ((PVar "run") (PVar "claims") (PVar "pending") (PVar "state")) (EBlock (DoLet false false (PVar "pid") (EApp (EVar "medakaUnitFork") (ELit LUnit))) (DoExpr (EIf (EBinOp "==" (EVar "pid") (ELit (LInt 0))) (EBlock (DoLet false false PWild (EApp (EApp (EApp (EApp (EVar "work") (EVar "run")) (EVar "claims")) (EVar "pending")) (EVar "state"))) (DoExpr (EApp (EVar "medakaUnitExit") (ELit (LInt 0)))) (DoExpr (ELit (LInt 0)))) (EVar "pid")))))
(DTypeSig false "work" (TyFun (TyCon "UnitRun") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "UnitState") (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "UnitState")))))))
(DFunDef false "work" ((PVar "run") (PVar "claims") (PVar "pending0") (PVar "state0")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "state")) (EVar "state")) (clause ((PVar "pending") (PVar "state")) (EBlock (DoLet false false (PVar "pass") (EApp (EApp (EApp (EMethodRef "fold") (EApp (EApp (EVar "attempt") (EVar "run")) (EVar "claims"))) (EApp (EApp (EApp (EApp (EVar "Pass") (EVar "state")) (EListLit)) (EListLit)) (EVar "False"))) (EVar "pending"))) (DoExpr (EIf (EFieldAccess (EVar "pass") "passMoved") (EApp (EApp (EVar "go") (EApp (EVar "reverse") (EFieldAccess (EVar "pass") "passLeft"))) (EFieldAccess (EVar "pass") "passState")) (EMatch (EFieldAccess (EVar "pass") "passWaiting") (arm (PList) () (EFieldAccess (EVar "pass") "passState")) (arm (PVar "waiting") () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "awaitStored") (EVar "run")) (EVar "claims")) (EFieldAccess (EVar "pass") "passState")) (EVar "waiting"))) (DoExpr (EApp (EApp (EVar "go") (EApp (EVar "reverse") (EFieldAccess (EVar "pass") "passLeft"))) (EFieldAccess (EVar "pass") "passState")))))))))))) (EApp (EApp (EVar "go") (EVar "pending0")) (EVar "state0"))))
(DData Private "Pass" () ((variant "Pass" (ConNamed (field "passState" (TyCon "UnitState")) (field "passLeft" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (field "passWaiting" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "passMoved" (TyCon "Bool"))))) ())
(DTypeSig false "attempt" (TyFun (TyCon "UnitRun") (TyFun (TyCon "String") (TyFun (TyCon "Pass") (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))) (TyEffect ("IO") None (TyCon "Pass")))))))
(DFunDef false "attempt" ((PVar "run") (PVar "claims") (PVar "pass") (PTuple (PVar "mid") (PVar "decls"))) (EBlock (DoLet false false (PVar "state") (EFieldAccess (EVar "pass") "passState")) (DoLet false false (PVar "others") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (EVar "mid")))) (EApp (EVar "omKeys") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "run") "runClosures")))))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EDictApp "all") (ELam ((PVar "other")) (EApp (EApp (EVar "omHasKey") (EVar "other")) (EFieldAccess (EVar "state") "stIfaces")))) (EVar "others"))) (ERecordUpdate (EVar "pass") ((fa "passLeft" (EBinOp "::" (ETuple (EVar "mid") (EVar "decls")) (EFieldAccess (EVar "pass") "passLeft"))))) (EBlock (DoLet false false (PVar "weak") (EApp (EApp (EApp (EApp (EVar "weakKey") (EVar "run")) (EVar "state")) (EVar "mid")) (EVar "decls"))) (DoLet false false (PVar "key") (EApp (EApp (EApp (EApp (EApp (EVar "claimedKey") (EVar "run")) (EVar "claims")) (EVar "state")) (EVar "mid")) (EVar "weak"))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "storedUnit") (EVar "run")) (EVar "key")) (EVar "key") (EVar "weak")) (arm (PTuple PWild PWild (PCon "None")) () (ERecordUpdate (EVar "pass") ((fa "passMoved" (EVar "True"))))) (arm (PTuple (PCon "Some" (PTuple PWild (PVar "handed"))) (PCon "Some" (PVar "k")) PWild) () (ERecordUpdate (EVar "pass") ((fa "passMoved" (EVar "True")) (fa "passState" (EApp (EApp (EApp (EApp (EVar "withStored") (EVar "mid")) (EVar "k")) (EVar "handed")) (EVar "state")))))) (arm (PTuple PWild PWild (PCon "Some" PWild)) ((GBool (EApp (EApp (EDictApp "any") (EVar "hasHeadBody")) (EVar "decls")))) (EBlock (DoExpr (EApp (EVar "attempted") (EApp (EApp (EVar "writeFile") (EApp (EVar "missedPath") (EFieldAccess (EVar "run") "runDir"))) (EVar "mid")))) (DoExpr (ERecordUpdate (EVar "pass") ((fa "passMoved" (EVar "True"))))))) (arm (PTuple PWild PWild (PCon "Some" (PVar "w"))) () (EMatch (EApp (EVar "makeDir") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "claims"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "w"))) (ELit (LString "")))) (arm (PCon "Err" PWild) () (ERecordUpdate (EVar "pass") ((fa "passLeft" (EBinOp "::" (ETuple (EVar "mid") (EVar "decls")) (EFieldAccess (EVar "pass") "passLeft"))) (fa "passWaiting" (EBinOp "::" (ETuple (EVar "mid") (EVar "w")) (EFieldAccess (EVar "pass") "passWaiting")))))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "visible") (EApp (EApp (EVar "visibleTo") (EVar "run")) (EVar "mid"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "readFor") (EVar "run")) (EVar "mid")) (EVar "visible")) (EVar "state")) (arm (PCon "Err" (PVar "why")) () (EBlock (DoExpr (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unit ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (DoExpr (EVar "pass")))) (arm (PCon "Ok" (PVar "ready")) () (EBlock (DoLet false false (PVar "after") (EApp (EVar "Ref") (EVar "ready"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "lowerOne") (EVar "run")) (EVar "None")) (ETuple (EVar "mid") (EVar "decls"))) (EVar "visible")) (EVar "weak")) (ELam ((PVar "lowered")) (EApp (EApp (EVar "$setRef") (EVar "after")) (EVar "lowered")))) (EVar "ready"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EFieldAccess (EVar "after") "value") "stStored")) (arm (PCon "Some" (PVar "stored")) () (EApp (EVar "attempted") (EApp (EApp (EVar "writeFile") (EApp (EApp (EVar "claimKeyPath") (EVar "claims")) (EVar "w"))) (EVar "stored")))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (ERecordUpdate (EVar "pass") ((fa "passMoved" (EVar "True")) (fa "passState" (EFieldAccess (EVar "after") "value"))))))))))))))))))))
(DTypeSig false "awaitStored" (TyFun (TyCon "UnitRun") (TyFun (TyCon "String") (TyFun (TyCon "UnitState") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Unit")))))))
(DFunDef false "awaitStored" ((PVar "run") (PVar "claims") (PVar "state") (PVar "waiting")) (ELetGroup ((lgb "poll" (clause ((PLit LUnit)) (EIf (EApp (EApp (EDictApp "any") (ELam ((PTuple (PVar "mid") (PVar "weak"))) (EApp (EVar "isSome") (EApp (EApp (EVar "storedUnit") (EVar "run")) (EApp (EApp (EApp (EApp (EApp (EVar "claimedKey") (EVar "run")) (EVar "claims")) (EVar "state")) (EVar "mid")) (EApp (EVar "Some") (EVar "weak"))))))) (EVar "waiting")) (ELit LUnit) (EMatch (EApp (EVar "medakaUnitFailed") (ELit LUnit)) (arm (PLit (LInt 0)) () (EBlock (DoExpr (EApp (EVar "sleepMs") (ELit (LInt 5)))) (DoExpr (EApp (EVar "poll") (ELit LUnit))))) (arm (PLit (LInt 2)) () (EApp (EVar "medakaUnitExit") (ELit (LInt 1)))) (arm PWild () (EApp (EVar "refuse") (ELit (LString "units: a lowering process failed"))))))))) (EApp (EVar "poll") (ELit LUnit))))
(DTypeSig false "missedPath" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "missedPath" ((PVar "dir")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/heads.missed"))))
