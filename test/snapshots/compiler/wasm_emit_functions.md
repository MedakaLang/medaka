# META
source_lines=239
stages=DESUGAR,MARK
# SOURCE
-- Whole functions: a top-level binding or an instance's method, with its parameters, its
-- locals and the loop its tail calls run in.

import backend.wasm_symbol_names as WN
import backend.wasm_repr.{physicalType}
import backend.wasm_demand.{Env, envEmpty}
import backend.wasm_demand as WD
import backend.trmc_analysis.{
  DispGroup(..), SelfRef(..), clauseArityOf, dispEntriesOf, dispGroupOf,
  dispMembersOf, dispRootOf, isTrmcFn, isTrmcImpl, methodSelf
}
import frontend.ast.{Pat(..)}
import ir.core_ir.{CBind(..), CClause(..)}
import list.{range, replicate}
import support.util.{contains, dedup, filterList, joinWith, listLen}
import backend.wasm_symbols.{WasmShape(..)}
import backend.wasm_emit_lines.{indent, labelName, userFnW}
import backend.wasm_emit_impl_entries.{ImplG(..)}
import backend.wasm_emit_params.{
  WParam(..), allPlainParams, sourceParams, synthWParams, wParamDecl, wParamId
}
import backend.wasm_emit_state.{WasmEmit(..)}
import backend.wasm_emit_prog.{
  Prog(..), WDispCtx(..), WTrmcCtx(..), fnParamCountW, progEmit, progForBinding,
  progImplGroups, progInFn, progTrmcW, progWithDisp, progWithOrigin,
  progWithSelfLoop, progWithTrmc, rawProgramW
}
import backend.wasm_emit_gaps.{gapLP}
import backend.wasm_emit_registry.{defineFnW}
import backend.wasm_emit_calls.{selfLoopBodyW}
import backend.wasm_emit_lifted.{emitFnClosWrapper, needsClosWrapper}
import backend.wasm_emit_locals.{
  clauseLocals, clauseParamNames, installRawParamsW, localDeclRef, notIn,
  numericDeclsW, rawScratchW, scratchLocalDecls
}
import backend.wasm_emit_traps.{sitePackedW}
import backend.wasm_emit_tmc.{
  clauseToPair, wDispIsRoot, wDispLoopName, wDispResetWrapper, wTmcMarker,
  wTrmcBuildsBuiltinList, wTrmcCtorSet, wTrmcDctorL, wTrmcDestL, wTrmcFirstL,
  wTrmcHeadL, wTrmcTempL
}
import backend.wasm_emit_expr.{emitClausesW, emitRefTail, programReprW}

-- Every param/local/result is `(ref eq)`.  Three shapes:
-- a top-level function, and its closure's code where the program uses it as a value
export
emitRefFnBind : Prog -> CBind -> List String
emitRefFnBind outer (CBind name clauses bindLoc _) =
  let prog =
    progForBinding name bindLoc (sitePackedW (progEmit outer) bindLoc) outer
  let arity = clauseArityOf clauses
  let closureCode =
    () =>
      if needsClosWrapper prog name then
        emitFnClosWrapper prog name arity
      else
        []
  let fn =
    if rawProgramW prog then
      emitRawFnW prog name clauses
    else match dispGroupOf (progEmit prog).wDispGroups.value name
      -- A group comes before the function's own loop: a member emitted as a loop of its
      -- own would return the list it built instead of closing the group's destination.
      Some grp =>
        if wDispIsRoot grp name || contains name (dispEntriesOf grp) then
          emitWDispWrapped prog grp name arity clauses
        else
          wTmcMarker name ("group:" ++ dispRootOf grp)
            :: emitWDispMemberFn prog grp (userFnW name) arity clauses
      None =>
        if isTrmcFn (progTrmcW prog) name then
          emitTrmcFnW prog name (userFnW name) (SelfByVar name) arity clauses
        else
          emitLoopFnW
            prog
            (userFnW name)
            (clauseParamNames clauses arity)
            clauses
  fn ++ closureCode ()

-- a function of a program whose every value is an i64
emitRawFnW : Prog -> String -> List CClause -> List String
emitRawFnW prog name clauses =
  let body = match clauses
    [CClause pats body] if allPlainParams pats =>
      installRawParamsW prog 0 pats
      emitRefTail prog (paramEnv pats) body
    _ =>
      gapLP
        prog
        "scalar-mode top-level function '\{name}' is multi-clause or pattern-matching (decision-tree match needs ADT mode)"
  let arity = clauseArityOf clauses
  defineFnW prog (userFnW name) (FuncParams arity)
  let params = joinWith "" (replicate arity " (param i64)")
  [
      "  (func $\{userFnW name}\{params} (result \{physicalType (programReprW prog)})",
    ]
    ++ numericDeclsW prog
    ++ rawScratchW prog
    ++ indent body
    ++ ["  )"]

-- a function whose saturated tail calls of itself jump back to its start
emitLoopFnW : Prog -> String -> List WParam -> List CClause -> List String
emitLoopFnW outer sym params clauses =
  let prog = progWithSelfLoop sym params False outer
  let body = selfLoopBodyW prog (emitClausesW prog envEmpty params clauses)
  fnTextW prog sym params [] clauses body

-- The function [sym] whose body is [body], with the locals [own] ahead of those its
-- clauses bind.  The scratch locals are read last: emitting the body is what uses them.
fnTextW : Prog ->
  String ->
  List WParam ->
  List String ->
  List CClause ->
  List String ->
  List String
fnTextW prog sym params own clauses body =
  let bound =
    filterList (notIn (sourceParams params)) (dedup (clauseLocals clauses))
  defineFnW prog sym (FuncParams (listLen params))
  let paramDecls = joinWith "" (map wParamDecl params)
  ["  (func $\{sym}\{paramDecls} (result (ref eq))"]
    ++ map ("  " ++ _) (own ++ map localDeclRef bound ++ scratchLocalDecls prog)
    ++ indent body
    ++ ["  )"]

-- the functions of the program's impl methods
export
emitImplFns : Prog -> List String
emitImplFns prog = flatMap (emitImplGroup prog) (progImplGroups prog)

export
emitImplGroup : Prog -> ImplG -> List String
emitImplGroup outer (ImplG method _ key arity clauses sym) =
  -- an impl method has no first-clause site of its own
  let prog = progInFn outer |> progWithOrigin "impl \{method} for \{key}"
  if isTrmcImpl (progTrmcW prog) method key then
    let params = match clauses
      (CClause pats _) :: _ => pats
      [] => []
    let self = methodSelf method key params
    emitTrmcFnW prog sym sym self arity clauses
  else
    emitLoopFnW prog sym (synthWParams arity) clauses

-- the env of a function's plain parameters
paramEnv : List Pat -> Env
paramEnv = WD.paramEnv

-- A function as a loop that builds its result front to back, where the plan found that
-- its self-calls all lie under a constructor in tail position (`EmitPlan.trmc`).  A leaf
-- that conses links its cell into the last one, puts the self-call's arguments in the
-- parameters and jumps back; any other leaf fills the last cell's tail and leaves.
--
-- [label] names the function in the census, [sym] is its symbol, and [self] is how a
-- call of it looks.
emitTrmcFnW : Prog ->
  String ->
  String ->
  SelfRef ->
  Int ->
  List CClause ->
  List String
emitTrmcFnW outer label sym self arity clauses =
  let params = clauseParamNames clauses arity
  let ctorSet = wTrmcCtorSet outer self arity (map clauseToPair clauses)
  let again = labelName WN.WTmcLoop 0
  let exit = labelName WN.WTmcExit 0
  let isList = wTrmcBuildsBuiltinList outer self arity clauses
  let slots = map wParamId params
  let prog =
    progWithTrmc (WTrmcOn self arity slots ctorSet isList again exit) outer
  let body = emitClausesW prog envEmpty params clauses
  let loop =
    ["i32.const 1", "local.set " ++ wTrmcFirstL]
      ++ ["block " ++ exit, "loop " ++ again]
      ++ indent body
      ++ ["end", "end"]
      ++ ["local.get " ++ wTrmcHeadL, "ref.as_non_null"]
  let cellCtor = match ctorSet
    [_] => []
    _ => ["(local " ++ wTrmcDctorL ++ " i32)"]
  -- the new cell, then an argument each
  let temps =
    map
      (k => "(local " ++ wTrmcTempL k ++ " (ref null eq))")
      (range 0 (arity + 1))
  let own =
    [
        "(local " ++ wTrmcHeadL ++ " (ref null eq))",
        "(local " ++ wTrmcDestL ++ " (ref null eq))",
        "(local " ++ wTrmcFirstL ++ " i32)",
      ]
      ++ cellCtor
      ++ temps
  wTmcMarker label "trmc" :: fnTextW prog sym params own clauses loop

-- The root or an entry of a dispatch group: the wrapper the rest of the program calls,
-- which starts a list, and the function inside it, which goes on with one.
emitWDispWrapped : Prog ->
  DispGroup ->
  String ->
  Int ->
  List CClause ->
  List String
emitWDispWrapped prog grp name arity clauses =
  let root = dispRootOf grp
  let inner = wDispLoopName name
  defineFnW prog (userFnW name) (FuncParams arity)
  let wrapper =
    wDispResetWrapper prog root name inner (synthWParams arity) arity
  let mode = if name == root then "group-root" else "group:" ++ root
  wTmcMarker name mode
    :: wrapper ++ emitWDispMemberFn prog grp inner arity clauses

-- a member of a dispatch group as the function [sym]: its leaves cons onto the group's
-- destination or close it
emitWDispMemberFn : Prog ->
  DispGroup ->
  String ->
  Int ->
  List CClause ->
  List String
emitWDispMemberFn outer grp sym arity clauses =
  let root = dispRootOf grp
  let ctx =
    WDispOn
      root
      (wDispLoopName root)
      (fnParamCountW outer root)
      (dispMembersOf grp)
      (dispEntriesOf grp)
  let prog = progWithDisp ctx outer
  let params = synthWParams arity
  let body = emitClausesW prog envEmpty params clauses
  let newCell = "(local " ++ wTrmcTempL 0 ++ " (ref null eq))"
  fnTextW prog sym params [newCell] clauses body
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("backend" "wasm_symbol_names") "WN"))
(DUse false (UseGroup ("backend" "wasm_repr") ((mem "physicalType" false))))
(DUse false (UseGroup ("backend" "wasm_demand") ((mem "Env" false) (mem "envEmpty" false))))
(DUse false (UseAlias ("backend" "wasm_demand") "WD"))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "DispGroup" true) (mem "SelfRef" true) (mem "clauseArityOf" false) (mem "dispEntriesOf" false) (mem "dispGroupOf" false) (mem "dispMembersOf" false) (mem "dispRootOf" false) (mem "isTrmcFn" false) (mem "isTrmcImpl" false) (mem "methodSelf" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Pat" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CBind" true) (mem "CClause" true))))
(DUse false (UseGroup ("list") ((mem "range" false) (mem "replicate" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "dedup" false) (mem "filterList" false) (mem "joinWith" false) (mem "listLen" false))))
(DUse false (UseGroup ("backend" "wasm_symbols") ((mem "WasmShape" true))))
(DUse false (UseGroup ("backend" "wasm_emit_lines") ((mem "indent" false) (mem "labelName" false) (mem "userFnW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_impl_entries") ((mem "ImplG" true))))
(DUse false (UseGroup ("backend" "wasm_emit_params") ((mem "WParam" true) (mem "allPlainParams" false) (mem "sourceParams" false) (mem "synthWParams" false) (mem "wParamDecl" false) (mem "wParamId" false))))
(DUse false (UseGroup ("backend" "wasm_emit_state") ((mem "WasmEmit" true))))
(DUse false (UseGroup ("backend" "wasm_emit_prog") ((mem "Prog" true) (mem "WDispCtx" true) (mem "WTrmcCtx" true) (mem "fnParamCountW" false) (mem "progEmit" false) (mem "progForBinding" false) (mem "progImplGroups" false) (mem "progInFn" false) (mem "progTrmcW" false) (mem "progWithDisp" false) (mem "progWithOrigin" false) (mem "progWithSelfLoop" false) (mem "progWithTrmc" false) (mem "rawProgramW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_gaps") ((mem "gapLP" false))))
(DUse false (UseGroup ("backend" "wasm_emit_registry") ((mem "defineFnW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_calls") ((mem "selfLoopBodyW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_lifted") ((mem "emitFnClosWrapper" false) (mem "needsClosWrapper" false))))
(DUse false (UseGroup ("backend" "wasm_emit_locals") ((mem "clauseLocals" false) (mem "clauseParamNames" false) (mem "installRawParamsW" false) (mem "localDeclRef" false) (mem "notIn" false) (mem "numericDeclsW" false) (mem "rawScratchW" false) (mem "scratchLocalDecls" false))))
(DUse false (UseGroup ("backend" "wasm_emit_traps") ((mem "sitePackedW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_tmc") ((mem "clauseToPair" false) (mem "wDispIsRoot" false) (mem "wDispLoopName" false) (mem "wDispResetWrapper" false) (mem "wTmcMarker" false) (mem "wTrmcBuildsBuiltinList" false) (mem "wTrmcCtorSet" false) (mem "wTrmcDctorL" false) (mem "wTrmcDestL" false) (mem "wTrmcFirstL" false) (mem "wTrmcHeadL" false) (mem "wTrmcTempL" false))))
(DUse false (UseGroup ("backend" "wasm_emit_expr") ((mem "emitClausesW" false) (mem "emitRefTail" false) (mem "programReprW" false))))
(DTypeSig true "emitRefFnBind" (TyFun (TyCon "Prog") (TyFun (TyCon "CBind") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "emitRefFnBind" ((PVar "outer") (PCon "CBind" (PVar "name") (PVar "clauses") (PVar "bindLoc") PWild)) (EBlock (DoLet false false (PVar "prog") (EApp (EApp (EApp (EApp (EVar "progForBinding") (EVar "name")) (EVar "bindLoc")) (EApp (EApp (EVar "sitePackedW") (EApp (EVar "progEmit") (EVar "outer"))) (EVar "bindLoc"))) (EVar "outer"))) (DoLet false false (PVar "arity") (EApp (EVar "clauseArityOf") (EVar "clauses"))) (DoLet false false (PVar "closureCode") (ELam ((PLit LUnit)) (EIf (EApp (EApp (EVar "needsClosWrapper") (EVar "prog")) (EVar "name")) (EApp (EApp (EApp (EVar "emitFnClosWrapper") (EVar "prog")) (EVar "name")) (EVar "arity")) (EListLit)))) (DoLet false false (PVar "fn") (EIf (EApp (EVar "rawProgramW") (EVar "prog")) (EApp (EApp (EApp (EVar "emitRawFnW") (EVar "prog")) (EVar "name")) (EVar "clauses")) (EMatch (EApp (EApp (EVar "dispGroupOf") (EFieldAccess (EFieldAccess (EApp (EVar "progEmit") (EVar "prog")) "wDispGroups") "value")) (EVar "name")) (arm (PCon "Some" (PVar "grp")) () (EIf (EBinOp "||" (EApp (EApp (EVar "wDispIsRoot") (EVar "grp")) (EVar "name")) (EApp (EApp (EVar "contains") (EVar "name")) (EApp (EVar "dispEntriesOf") (EVar "grp")))) (EApp (EApp (EApp (EApp (EApp (EVar "emitWDispWrapped") (EVar "prog")) (EVar "grp")) (EVar "name")) (EVar "arity")) (EVar "clauses")) (EBinOp "::" (EApp (EApp (EVar "wTmcMarker") (EVar "name")) (EBinOp "++" (ELit (LString "group:")) (EApp (EVar "dispRootOf") (EVar "grp")))) (EApp (EApp (EApp (EApp (EApp (EVar "emitWDispMemberFn") (EVar "prog")) (EVar "grp")) (EApp (EVar "userFnW") (EVar "name"))) (EVar "arity")) (EVar "clauses"))))) (arm (PCon "None") () (EIf (EApp (EApp (EVar "isTrmcFn") (EApp (EVar "progTrmcW") (EVar "prog"))) (EVar "name")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitTrmcFnW") (EVar "prog")) (EVar "name")) (EApp (EVar "userFnW") (EVar "name"))) (EApp (EVar "SelfByVar") (EVar "name"))) (EVar "arity")) (EVar "clauses")) (EApp (EApp (EApp (EApp (EVar "emitLoopFnW") (EVar "prog")) (EApp (EVar "userFnW") (EVar "name"))) (EApp (EApp (EVar "clauseParamNames") (EVar "clauses")) (EVar "arity"))) (EVar "clauses"))))))) (DoExpr (EBinOp "++" (EVar "fn") (EApp (EVar "closureCode") (ELit LUnit))))))
(DTypeSig false "emitRawFnW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "emitRawFnW" ((PVar "prog") (PVar "name") (PVar "clauses")) (EBlock (DoLet false false (PVar "body") (EMatch (EVar "clauses") (arm (PList (PCon "CClause" (PVar "pats") (PVar "body"))) ((GBool (EApp (EVar "allPlainParams") (EVar "pats")))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "installRawParamsW") (EVar "prog")) (ELit (LInt 0))) (EVar "pats"))) (DoExpr (EApp (EApp (EApp (EVar "emitRefTail") (EVar "prog")) (EApp (EVar "paramEnv") (EVar "pats"))) (EVar "body"))))) (arm PWild () (EApp (EApp (EVar "gapLP") (EVar "prog")) (EBinOp "++" (EBinOp "++" (ELit (LString "scalar-mode top-level function '")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "' is multi-clause or pattern-matching (decision-tree match needs ADT mode)"))))))) (DoLet false false (PVar "arity") (EApp (EVar "clauseArityOf") (EVar "clauses"))) (DoExpr (EApp (EApp (EApp (EVar "defineFnW") (EVar "prog")) (EApp (EVar "userFnW") (EVar "name"))) (EApp (EVar "FuncParams") (EVar "arity")))) (DoLet false false (PVar "params") (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EVar "replicate") (EVar "arity")) (ELit (LString " (param i64)"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  (func $")) (EApp (EVar "$core.display") (EApp (EVar "userFnW") (EVar "name")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "params"))) (ELit (LString " (result "))) (EApp (EVar "$core.display") (EApp (EVar "physicalType") (EApp (EVar "programReprW") (EVar "prog"))))) (ELit (LString ")")))) (EApp (EVar "numericDeclsW") (EVar "prog"))) (EApp (EVar "rawScratchW") (EVar "prog"))) (EApp (EVar "indent") (EVar "body"))) (EListLit (ELit (LString "  )")))))))
(DTypeSig false "emitLoopFnW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "WParam")) (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "emitLoopFnW" ((PVar "outer") (PVar "sym") (PVar "params") (PVar "clauses")) (EBlock (DoLet false false (PVar "prog") (EApp (EApp (EApp (EApp (EVar "progWithSelfLoop") (EVar "sym")) (EVar "params")) (EVar "False")) (EVar "outer"))) (DoLet false false (PVar "body") (EApp (EApp (EVar "selfLoopBodyW") (EVar "prog")) (EApp (EApp (EApp (EApp (EVar "emitClausesW") (EVar "prog")) (EVar "envEmpty")) (EVar "params")) (EVar "clauses")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "fnTextW") (EVar "prog")) (EVar "sym")) (EVar "params")) (EListLit)) (EVar "clauses")) (EVar "body")))))
(DTypeSig false "fnTextW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "WParam")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "fnTextW" ((PVar "prog") (PVar "sym") (PVar "params") (PVar "own") (PVar "clauses") (PVar "body")) (EBlock (DoLet false false (PVar "bound") (EApp (EApp (EVar "filterList") (EApp (EVar "notIn") (EApp (EVar "sourceParams") (EVar "params")))) (EApp (EVar "dedup") (EApp (EVar "clauseLocals") (EVar "clauses"))))) (DoExpr (EApp (EApp (EApp (EVar "defineFnW") (EVar "prog")) (EVar "sym")) (EApp (EVar "FuncParams") (EApp (EVar "listLen") (EVar "params"))))) (DoLet false false (PVar "paramDecls") (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EVar "map") (EVar "wParamDecl")) (EVar "params")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  (func $")) (EApp (EVar "$core.display") (EVar "sym"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "paramDecls"))) (ELit (LString " (result (ref eq))")))) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (ELit (LString "  ")) (EVar "$sec$s")))) (EBinOp "++" (EBinOp "++" (EVar "own") (EApp (EApp (EVar "map") (EVar "localDeclRef")) (EVar "bound"))) (EApp (EVar "scratchLocalDecls") (EVar "prog"))))) (EApp (EVar "indent") (EVar "body"))) (EListLit (ELit (LString "  )")))))))
(DTypeSig true "emitImplFns" (TyFun (TyCon "Prog") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "emitImplFns" ((PVar "prog")) (EApp (EApp (EVar "flatMap") (EApp (EVar "emitImplGroup") (EVar "prog"))) (EApp (EVar "progImplGroups") (EVar "prog"))))
(DTypeSig true "emitImplGroup" (TyFun (TyCon "Prog") (TyFun (TyCon "ImplG") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "emitImplGroup" ((PVar "outer") (PCon "ImplG" (PVar "method") PWild (PVar "key") (PVar "arity") (PVar "clauses") (PVar "sym"))) (EBlock (DoLet false false (PVar "prog") (EBinOp "|>" (EApp (EVar "progInFn") (EVar "outer")) (EApp (EVar "progWithOrigin") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "impl ")) (EApp (EVar "$core.display") (EVar "method"))) (ELit (LString " for "))) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "")))))) (DoExpr (EIf (EApp (EApp (EApp (EVar "isTrmcImpl") (EApp (EVar "progTrmcW") (EVar "prog"))) (EVar "method")) (EVar "key")) (EBlock (DoLet false false (PVar "params") (EMatch (EVar "clauses") (arm (PCons (PCon "CClause" (PVar "pats") PWild) PWild) () (EVar "pats")) (arm (PList) () (EListLit)))) (DoLet false false (PVar "self") (EApp (EApp (EApp (EVar "methodSelf") (EVar "method")) (EVar "key")) (EVar "params"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitTrmcFnW") (EVar "prog")) (EVar "sym")) (EVar "sym")) (EVar "self")) (EVar "arity")) (EVar "clauses")))) (EApp (EApp (EApp (EApp (EVar "emitLoopFnW") (EVar "prog")) (EVar "sym")) (EApp (EVar "synthWParams") (EVar "arity"))) (EVar "clauses"))))))
(DTypeSig false "paramEnv" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Env")))
(DFunDef false "paramEnv" () (EVar "WD.paramEnv"))
(DTypeSig false "emitTrmcFnW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "SelfRef") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "emitTrmcFnW" ((PVar "outer") (PVar "label") (PVar "sym") (PVar "self") (PVar "arity") (PVar "clauses")) (EBlock (DoLet false false (PVar "params") (EApp (EApp (EVar "clauseParamNames") (EVar "clauses")) (EVar "arity"))) (DoLet false false (PVar "ctorSet") (EApp (EApp (EApp (EApp (EVar "wTrmcCtorSet") (EVar "outer")) (EVar "self")) (EVar "arity")) (EApp (EApp (EVar "map") (EVar "clauseToPair")) (EVar "clauses")))) (DoLet false false (PVar "again") (EApp (EApp (EVar "labelName") (EVar "WN.WTmcLoop")) (ELit (LInt 0)))) (DoLet false false (PVar "exit") (EApp (EApp (EVar "labelName") (EVar "WN.WTmcExit")) (ELit (LInt 0)))) (DoLet false false (PVar "isList") (EApp (EApp (EApp (EApp (EVar "wTrmcBuildsBuiltinList") (EVar "outer")) (EVar "self")) (EVar "arity")) (EVar "clauses"))) (DoLet false false (PVar "slots") (EApp (EApp (EVar "map") (EVar "wParamId")) (EVar "params"))) (DoLet false false (PVar "prog") (EApp (EApp (EVar "progWithTrmc") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "WTrmcOn") (EVar "self")) (EVar "arity")) (EVar "slots")) (EVar "ctorSet")) (EVar "isList")) (EVar "again")) (EVar "exit"))) (EVar "outer"))) (DoLet false false (PVar "body") (EApp (EApp (EApp (EApp (EVar "emitClausesW") (EVar "prog")) (EVar "envEmpty")) (EVar "params")) (EVar "clauses"))) (DoLet false false (PVar "loop") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "i32.const 1")) (EBinOp "++" (ELit (LString "local.set ")) (EVar "wTrmcFirstL"))) (EListLit (EBinOp "++" (ELit (LString "block ")) (EVar "exit")) (EBinOp "++" (ELit (LString "loop ")) (EVar "again")))) (EApp (EVar "indent") (EVar "body"))) (EListLit (ELit (LString "end")) (ELit (LString "end")))) (EListLit (EBinOp "++" (ELit (LString "local.get ")) (EVar "wTrmcHeadL")) (ELit (LString "ref.as_non_null"))))) (DoLet false false (PVar "cellCtor") (EMatch (EVar "ctorSet") (arm (PList PWild) () (EListLit)) (arm PWild () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "(local ")) (EVar "wTrmcDctorL")) (ELit (LString " i32)"))))))) (DoLet false false (PVar "temps") (EApp (EApp (EVar "map") (ELam ((PVar "k")) (EBinOp "++" (EBinOp "++" (ELit (LString "(local ")) (EApp (EVar "wTrmcTempL") (EVar "k"))) (ELit (LString " (ref null eq))"))))) (EApp (EApp (EVar "range") (ELit (LInt 0))) (EBinOp "+" (EVar "arity") (ELit (LInt 1)))))) (DoLet false false (PVar "own") (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "(local ")) (EVar "wTrmcHeadL")) (ELit (LString " (ref null eq))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "(local ")) (EVar "wTrmcDestL")) (ELit (LString " (ref null eq))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "(local ")) (EVar "wTrmcFirstL")) (ELit (LString " i32)")))) (EVar "cellCtor")) (EVar "temps"))) (DoExpr (EBinOp "::" (EApp (EApp (EVar "wTmcMarker") (EVar "label")) (ELit (LString "trmc"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "fnTextW") (EVar "prog")) (EVar "sym")) (EVar "params")) (EVar "own")) (EVar "clauses")) (EVar "loop"))))))
(DTypeSig false "emitWDispWrapped" (TyFun (TyCon "Prog") (TyFun (TyCon "DispGroup") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "emitWDispWrapped" ((PVar "prog") (PVar "grp") (PVar "name") (PVar "arity") (PVar "clauses")) (EBlock (DoLet false false (PVar "root") (EApp (EVar "dispRootOf") (EVar "grp"))) (DoLet false false (PVar "inner") (EApp (EVar "wDispLoopName") (EVar "name"))) (DoExpr (EApp (EApp (EApp (EVar "defineFnW") (EVar "prog")) (EApp (EVar "userFnW") (EVar "name"))) (EApp (EVar "FuncParams") (EVar "arity")))) (DoLet false false (PVar "wrapper") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "wDispResetWrapper") (EVar "prog")) (EVar "root")) (EVar "name")) (EVar "inner")) (EApp (EVar "synthWParams") (EVar "arity"))) (EVar "arity"))) (DoLet false false (PVar "mode") (EIf (EBinOp "==" (EVar "name") (EVar "root")) (ELit (LString "group-root")) (EBinOp "++" (ELit (LString "group:")) (EVar "root")))) (DoExpr (EBinOp "::" (EApp (EApp (EVar "wTmcMarker") (EVar "name")) (EVar "mode")) (EBinOp "++" (EVar "wrapper") (EApp (EApp (EApp (EApp (EApp (EVar "emitWDispMemberFn") (EVar "prog")) (EVar "grp")) (EVar "inner")) (EVar "arity")) (EVar "clauses")))))))
(DTypeSig false "emitWDispMemberFn" (TyFun (TyCon "Prog") (TyFun (TyCon "DispGroup") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "emitWDispMemberFn" ((PVar "outer") (PVar "grp") (PVar "sym") (PVar "arity") (PVar "clauses")) (EBlock (DoLet false false (PVar "root") (EApp (EVar "dispRootOf") (EVar "grp"))) (DoLet false false (PVar "ctx") (EApp (EApp (EApp (EApp (EApp (EVar "WDispOn") (EVar "root")) (EApp (EVar "wDispLoopName") (EVar "root"))) (EApp (EApp (EVar "fnParamCountW") (EVar "outer")) (EVar "root"))) (EApp (EVar "dispMembersOf") (EVar "grp"))) (EApp (EVar "dispEntriesOf") (EVar "grp")))) (DoLet false false (PVar "prog") (EApp (EApp (EVar "progWithDisp") (EVar "ctx")) (EVar "outer"))) (DoLet false false (PVar "params") (EApp (EVar "synthWParams") (EVar "arity"))) (DoLet false false (PVar "body") (EApp (EApp (EApp (EApp (EVar "emitClausesW") (EVar "prog")) (EVar "envEmpty")) (EVar "params")) (EVar "clauses"))) (DoLet false false (PVar "newCell") (EBinOp "++" (EBinOp "++" (ELit (LString "(local ")) (EApp (EVar "wTrmcTempL") (ELit (LInt 0)))) (ELit (LString " (ref null eq))")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "fnTextW") (EVar "prog")) (EVar "sym")) (EVar "params")) (EListLit (EVar "newCell"))) (EVar "clauses")) (EVar "body")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("backend" "wasm_symbol_names") "WN"))
(DUse false (UseGroup ("backend" "wasm_repr") ((mem "physicalType" false))))
(DUse false (UseGroup ("backend" "wasm_demand") ((mem "Env" false) (mem "envEmpty" false))))
(DUse false (UseAlias ("backend" "wasm_demand") "WD"))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "DispGroup" true) (mem "SelfRef" true) (mem "clauseArityOf" false) (mem "dispEntriesOf" false) (mem "dispGroupOf" false) (mem "dispMembersOf" false) (mem "dispRootOf" false) (mem "isTrmcFn" false) (mem "isTrmcImpl" false) (mem "methodSelf" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Pat" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CBind" true) (mem "CClause" true))))
(DUse false (UseGroup ("list") ((mem "range" false) (mem "replicate" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "dedup" false) (mem "filterList" false) (mem "joinWith" false) (mem "listLen" false))))
(DUse false (UseGroup ("backend" "wasm_symbols") ((mem "WasmShape" true))))
(DUse false (UseGroup ("backend" "wasm_emit_lines") ((mem "indent" false) (mem "labelName" false) (mem "userFnW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_impl_entries") ((mem "ImplG" true))))
(DUse false (UseGroup ("backend" "wasm_emit_params") ((mem "WParam" true) (mem "allPlainParams" false) (mem "sourceParams" false) (mem "synthWParams" false) (mem "wParamDecl" false) (mem "wParamId" false))))
(DUse false (UseGroup ("backend" "wasm_emit_state") ((mem "WasmEmit" true))))
(DUse false (UseGroup ("backend" "wasm_emit_prog") ((mem "Prog" true) (mem "WDispCtx" true) (mem "WTrmcCtx" true) (mem "fnParamCountW" false) (mem "progEmit" false) (mem "progForBinding" false) (mem "progImplGroups" false) (mem "progInFn" false) (mem "progTrmcW" false) (mem "progWithDisp" false) (mem "progWithOrigin" false) (mem "progWithSelfLoop" false) (mem "progWithTrmc" false) (mem "rawProgramW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_gaps") ((mem "gapLP" false))))
(DUse false (UseGroup ("backend" "wasm_emit_registry") ((mem "defineFnW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_calls") ((mem "selfLoopBodyW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_lifted") ((mem "emitFnClosWrapper" false) (mem "needsClosWrapper" false))))
(DUse false (UseGroup ("backend" "wasm_emit_locals") ((mem "clauseLocals" false) (mem "clauseParamNames" false) (mem "installRawParamsW" false) (mem "localDeclRef" false) (mem "notIn" false) (mem "numericDeclsW" false) (mem "rawScratchW" false) (mem "scratchLocalDecls" false))))
(DUse false (UseGroup ("backend" "wasm_emit_traps") ((mem "sitePackedW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_tmc") ((mem "clauseToPair" false) (mem "wDispIsRoot" false) (mem "wDispLoopName" false) (mem "wDispResetWrapper" false) (mem "wTmcMarker" false) (mem "wTrmcBuildsBuiltinList" false) (mem "wTrmcCtorSet" false) (mem "wTrmcDctorL" false) (mem "wTrmcDestL" false) (mem "wTrmcFirstL" false) (mem "wTrmcHeadL" false) (mem "wTrmcTempL" false))))
(DUse false (UseGroup ("backend" "wasm_emit_expr") ((mem "emitClausesW" false) (mem "emitRefTail" false) (mem "programReprW" false))))
(DTypeSig true "emitRefFnBind" (TyFun (TyCon "Prog") (TyFun (TyCon "CBind") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "emitRefFnBind" ((PVar "outer") (PCon "CBind" (PVar "name") (PVar "clauses") (PVar "bindLoc") PWild)) (EBlock (DoLet false false (PVar "prog") (EApp (EApp (EApp (EApp (EVar "progForBinding") (EVar "name")) (EVar "bindLoc")) (EApp (EApp (EVar "sitePackedW") (EApp (EVar "progEmit") (EVar "outer"))) (EVar "bindLoc"))) (EVar "outer"))) (DoLet false false (PVar "arity") (EApp (EVar "clauseArityOf") (EVar "clauses"))) (DoLet false false (PVar "closureCode") (ELam ((PLit LUnit)) (EIf (EApp (EApp (EVar "needsClosWrapper") (EVar "prog")) (EVar "name")) (EApp (EApp (EApp (EVar "emitFnClosWrapper") (EVar "prog")) (EVar "name")) (EVar "arity")) (EListLit)))) (DoLet false false (PVar "fn") (EIf (EApp (EVar "rawProgramW") (EVar "prog")) (EApp (EApp (EApp (EVar "emitRawFnW") (EVar "prog")) (EVar "name")) (EVar "clauses")) (EMatch (EApp (EApp (EVar "dispGroupOf") (EFieldAccess (EFieldAccess (EApp (EVar "progEmit") (EVar "prog")) "wDispGroups") "value")) (EVar "name")) (arm (PCon "Some" (PVar "grp")) () (EIf (EBinOp "||" (EApp (EApp (EVar "wDispIsRoot") (EVar "grp")) (EVar "name")) (EApp (EApp (EVar "contains") (EVar "name")) (EApp (EVar "dispEntriesOf") (EVar "grp")))) (EApp (EApp (EApp (EApp (EApp (EVar "emitWDispWrapped") (EVar "prog")) (EVar "grp")) (EVar "name")) (EVar "arity")) (EVar "clauses")) (EBinOp "::" (EApp (EApp (EVar "wTmcMarker") (EVar "name")) (EBinOp "++" (ELit (LString "group:")) (EApp (EVar "dispRootOf") (EVar "grp")))) (EApp (EApp (EApp (EApp (EApp (EVar "emitWDispMemberFn") (EVar "prog")) (EVar "grp")) (EApp (EVar "userFnW") (EVar "name"))) (EVar "arity")) (EVar "clauses"))))) (arm (PCon "None") () (EIf (EApp (EApp (EVar "isTrmcFn") (EApp (EVar "progTrmcW") (EVar "prog"))) (EVar "name")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitTrmcFnW") (EVar "prog")) (EVar "name")) (EApp (EVar "userFnW") (EVar "name"))) (EApp (EVar "SelfByVar") (EVar "name"))) (EVar "arity")) (EVar "clauses")) (EApp (EApp (EApp (EApp (EVar "emitLoopFnW") (EVar "prog")) (EApp (EVar "userFnW") (EVar "name"))) (EApp (EApp (EVar "clauseParamNames") (EVar "clauses")) (EVar "arity"))) (EVar "clauses"))))))) (DoExpr (EBinOp "++" (EVar "fn") (EApp (EVar "closureCode") (ELit LUnit))))))
(DTypeSig false "emitRawFnW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "emitRawFnW" ((PVar "prog") (PVar "name") (PVar "clauses")) (EBlock (DoLet false false (PVar "body") (EMatch (EVar "clauses") (arm (PList (PCon "CClause" (PVar "pats") (PVar "body"))) ((GBool (EApp (EVar "allPlainParams") (EVar "pats")))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "installRawParamsW") (EVar "prog")) (ELit (LInt 0))) (EVar "pats"))) (DoExpr (EApp (EApp (EApp (EVar "emitRefTail") (EVar "prog")) (EApp (EVar "paramEnv") (EVar "pats"))) (EVar "body"))))) (arm PWild () (EApp (EApp (EVar "gapLP") (EVar "prog")) (EBinOp "++" (EBinOp "++" (ELit (LString "scalar-mode top-level function '")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "' is multi-clause or pattern-matching (decision-tree match needs ADT mode)"))))))) (DoLet false false (PVar "arity") (EApp (EVar "clauseArityOf") (EVar "clauses"))) (DoExpr (EApp (EApp (EApp (EVar "defineFnW") (EVar "prog")) (EApp (EVar "userFnW") (EVar "name"))) (EApp (EVar "FuncParams") (EVar "arity")))) (DoLet false false (PVar "params") (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EVar "replicate") (EVar "arity")) (ELit (LString " (param i64)"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  (func $")) (EApp (EVar "$core.display") (EApp (EVar "userFnW") (EVar "name")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "params"))) (ELit (LString " (result "))) (EApp (EVar "$core.display") (EApp (EVar "physicalType") (EApp (EVar "programReprW") (EVar "prog"))))) (ELit (LString ")")))) (EApp (EVar "numericDeclsW") (EVar "prog"))) (EApp (EVar "rawScratchW") (EVar "prog"))) (EApp (EVar "indent") (EVar "body"))) (EListLit (ELit (LString "  )")))))))
(DTypeSig false "emitLoopFnW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "WParam")) (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "emitLoopFnW" ((PVar "outer") (PVar "sym") (PVar "params") (PVar "clauses")) (EBlock (DoLet false false (PVar "prog") (EApp (EApp (EApp (EApp (EVar "progWithSelfLoop") (EVar "sym")) (EVar "params")) (EVar "False")) (EVar "outer"))) (DoLet false false (PVar "body") (EApp (EApp (EVar "selfLoopBodyW") (EVar "prog")) (EApp (EApp (EApp (EApp (EVar "emitClausesW") (EVar "prog")) (EVar "envEmpty")) (EVar "params")) (EVar "clauses")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "fnTextW") (EVar "prog")) (EVar "sym")) (EVar "params")) (EListLit)) (EVar "clauses")) (EVar "body")))))
(DTypeSig false "fnTextW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "WParam")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "fnTextW" ((PVar "prog") (PVar "sym") (PVar "params") (PVar "own") (PVar "clauses") (PVar "body")) (EBlock (DoLet false false (PVar "bound") (EApp (EApp (EVar "filterList") (EApp (EVar "notIn") (EApp (EVar "sourceParams") (EVar "params")))) (EApp (EVar "dedup") (EApp (EVar "clauseLocals") (EVar "clauses"))))) (DoExpr (EApp (EApp (EApp (EVar "defineFnW") (EVar "prog")) (EVar "sym")) (EApp (EVar "FuncParams") (EApp (EVar "listLen") (EVar "params"))))) (DoLet false false (PVar "paramDecls") (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EMethodRef "map") (EVar "wParamDecl")) (EVar "params")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  (func $")) (EApp (EVar "$core.display") (EVar "sym"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "paramDecls"))) (ELit (LString " (result (ref eq))")))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (ELit (LString "  ")) (EVar "$sec$s")))) (EBinOp "++" (EBinOp "++" (EVar "own") (EApp (EApp (EMethodRef "map") (EVar "localDeclRef")) (EVar "bound"))) (EApp (EVar "scratchLocalDecls") (EVar "prog"))))) (EApp (EVar "indent") (EVar "body"))) (EListLit (ELit (LString "  )")))))))
(DTypeSig true "emitImplFns" (TyFun (TyCon "Prog") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "emitImplFns" ((PVar "prog")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "emitImplGroup") (EVar "prog"))) (EApp (EVar "progImplGroups") (EVar "prog"))))
(DTypeSig true "emitImplGroup" (TyFun (TyCon "Prog") (TyFun (TyCon "ImplG") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "emitImplGroup" ((PVar "outer") (PCon "ImplG" (PVar "method") PWild (PVar "key") (PVar "arity") (PVar "clauses") (PVar "sym"))) (EBlock (DoLet false false (PVar "prog") (EBinOp "|>" (EApp (EVar "progInFn") (EVar "outer")) (EApp (EVar "progWithOrigin") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "impl ")) (EApp (EVar "$core.display") (EVar "method"))) (ELit (LString " for "))) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "")))))) (DoExpr (EIf (EApp (EApp (EApp (EVar "isTrmcImpl") (EApp (EVar "progTrmcW") (EVar "prog"))) (EVar "method")) (EVar "key")) (EBlock (DoLet false false (PVar "params") (EMatch (EVar "clauses") (arm (PCons (PCon "CClause" (PVar "pats") PWild) PWild) () (EVar "pats")) (arm (PList) () (EListLit)))) (DoLet false false (PVar "self") (EApp (EApp (EApp (EVar "methodSelf") (EVar "method")) (EVar "key")) (EVar "params"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitTrmcFnW") (EVar "prog")) (EVar "sym")) (EVar "sym")) (EVar "self")) (EVar "arity")) (EVar "clauses")))) (EApp (EApp (EApp (EApp (EVar "emitLoopFnW") (EVar "prog")) (EVar "sym")) (EApp (EVar "synthWParams") (EVar "arity"))) (EVar "clauses"))))))
(DTypeSig false "paramEnv" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Env")))
(DFunDef false "paramEnv" () (EVar "WD.paramEnv"))
(DTypeSig false "emitTrmcFnW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "SelfRef") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "emitTrmcFnW" ((PVar "outer") (PVar "label") (PVar "sym") (PVar "self") (PVar "arity") (PVar "clauses")) (EBlock (DoLet false false (PVar "params") (EApp (EApp (EVar "clauseParamNames") (EVar "clauses")) (EVar "arity"))) (DoLet false false (PVar "ctorSet") (EApp (EApp (EApp (EApp (EVar "wTrmcCtorSet") (EVar "outer")) (EVar "self")) (EVar "arity")) (EApp (EApp (EMethodRef "map") (EVar "clauseToPair")) (EVar "clauses")))) (DoLet false false (PVar "again") (EApp (EApp (EVar "labelName") (EVar "WN.WTmcLoop")) (ELit (LInt 0)))) (DoLet false false (PVar "exit") (EApp (EApp (EVar "labelName") (EVar "WN.WTmcExit")) (ELit (LInt 0)))) (DoLet false false (PVar "isList") (EApp (EApp (EApp (EApp (EVar "wTrmcBuildsBuiltinList") (EVar "outer")) (EVar "self")) (EVar "arity")) (EVar "clauses"))) (DoLet false false (PVar "slots") (EApp (EApp (EMethodRef "map") (EVar "wParamId")) (EVar "params"))) (DoLet false false (PVar "prog") (EApp (EApp (EVar "progWithTrmc") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "WTrmcOn") (EVar "self")) (EVar "arity")) (EVar "slots")) (EVar "ctorSet")) (EVar "isList")) (EVar "again")) (EVar "exit"))) (EVar "outer"))) (DoLet false false (PVar "body") (EApp (EApp (EApp (EApp (EVar "emitClausesW") (EVar "prog")) (EVar "envEmpty")) (EVar "params")) (EVar "clauses"))) (DoLet false false (PVar "loop") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "i32.const 1")) (EBinOp "++" (ELit (LString "local.set ")) (EVar "wTrmcFirstL"))) (EListLit (EBinOp "++" (ELit (LString "block ")) (EVar "exit")) (EBinOp "++" (ELit (LString "loop ")) (EVar "again")))) (EApp (EVar "indent") (EVar "body"))) (EListLit (ELit (LString "end")) (ELit (LString "end")))) (EListLit (EBinOp "++" (ELit (LString "local.get ")) (EVar "wTrmcHeadL")) (ELit (LString "ref.as_non_null"))))) (DoLet false false (PVar "cellCtor") (EMatch (EVar "ctorSet") (arm (PList PWild) () (EListLit)) (arm PWild () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "(local ")) (EVar "wTrmcDctorL")) (ELit (LString " i32)"))))))) (DoLet false false (PVar "temps") (EApp (EApp (EMethodRef "map") (ELam ((PVar "k")) (EBinOp "++" (EBinOp "++" (ELit (LString "(local ")) (EApp (EVar "wTrmcTempL") (EVar "k"))) (ELit (LString " (ref null eq))"))))) (EApp (EApp (EVar "range") (ELit (LInt 0))) (EBinOp "+" (EVar "arity") (ELit (LInt 1)))))) (DoLet false false (PVar "own") (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "(local ")) (EVar "wTrmcHeadL")) (ELit (LString " (ref null eq))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "(local ")) (EVar "wTrmcDestL")) (ELit (LString " (ref null eq))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "(local ")) (EVar "wTrmcFirstL")) (ELit (LString " i32)")))) (EVar "cellCtor")) (EVar "temps"))) (DoExpr (EBinOp "::" (EApp (EApp (EVar "wTmcMarker") (EVar "label")) (ELit (LString "trmc"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "fnTextW") (EVar "prog")) (EVar "sym")) (EVar "params")) (EVar "own")) (EVar "clauses")) (EVar "loop"))))))
(DTypeSig false "emitWDispWrapped" (TyFun (TyCon "Prog") (TyFun (TyCon "DispGroup") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "emitWDispWrapped" ((PVar "prog") (PVar "grp") (PVar "name") (PVar "arity") (PVar "clauses")) (EBlock (DoLet false false (PVar "root") (EApp (EVar "dispRootOf") (EVar "grp"))) (DoLet false false (PVar "inner") (EApp (EVar "wDispLoopName") (EVar "name"))) (DoExpr (EApp (EApp (EApp (EVar "defineFnW") (EVar "prog")) (EApp (EVar "userFnW") (EVar "name"))) (EApp (EVar "FuncParams") (EVar "arity")))) (DoLet false false (PVar "wrapper") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "wDispResetWrapper") (EVar "prog")) (EVar "root")) (EVar "name")) (EVar "inner")) (EApp (EVar "synthWParams") (EVar "arity"))) (EVar "arity"))) (DoLet false false (PVar "mode") (EIf (EBinOp "==" (EVar "name") (EVar "root")) (ELit (LString "group-root")) (EBinOp "++" (ELit (LString "group:")) (EVar "root")))) (DoExpr (EBinOp "::" (EApp (EApp (EVar "wTmcMarker") (EVar "name")) (EVar "mode")) (EBinOp "++" (EVar "wrapper") (EApp (EApp (EApp (EApp (EApp (EVar "emitWDispMemberFn") (EVar "prog")) (EVar "grp")) (EVar "inner")) (EVar "arity")) (EVar "clauses")))))))
(DTypeSig false "emitWDispMemberFn" (TyFun (TyCon "Prog") (TyFun (TyCon "DispGroup") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "emitWDispMemberFn" ((PVar "outer") (PVar "grp") (PVar "sym") (PVar "arity") (PVar "clauses")) (EBlock (DoLet false false (PVar "root") (EApp (EVar "dispRootOf") (EVar "grp"))) (DoLet false false (PVar "ctx") (EApp (EApp (EApp (EApp (EApp (EVar "WDispOn") (EVar "root")) (EApp (EVar "wDispLoopName") (EVar "root"))) (EApp (EApp (EVar "fnParamCountW") (EVar "outer")) (EVar "root"))) (EApp (EVar "dispMembersOf") (EVar "grp"))) (EApp (EVar "dispEntriesOf") (EVar "grp")))) (DoLet false false (PVar "prog") (EApp (EApp (EVar "progWithDisp") (EVar "ctx")) (EVar "outer"))) (DoLet false false (PVar "params") (EApp (EVar "synthWParams") (EVar "arity"))) (DoLet false false (PVar "body") (EApp (EApp (EApp (EApp (EVar "emitClausesW") (EVar "prog")) (EVar "envEmpty")) (EVar "params")) (EVar "clauses"))) (DoLet false false (PVar "newCell") (EBinOp "++" (EBinOp "++" (ELit (LString "(local ")) (EApp (EVar "wTrmcTempL") (ELit (LInt 0)))) (ELit (LString " (ref null eq))")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "fnTextW") (EVar "prog")) (EVar "sym")) (EVar "params")) (EListLit (EVar "newCell"))) (EVar "clauses")) (EVar "body")))))
