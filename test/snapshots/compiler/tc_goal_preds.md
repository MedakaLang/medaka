# META
source_lines=210
stages=DESUGAR,MARK
# SOURCE
-- tc_goal_preds: the goals of a boundary read as predicates: an interface with its argument
-- types and the place that posed it (`PredAt`), the ones posed at a call, and those that
-- mention a set of variables.
--
-- Spec: DICT section 3, section 4 (the goals a use poses).
--
-- Closure rule: this module may not import `tc_solve_check` or a module above it.

import types.tc_solve.{methodReturnArgs, occurrenceDispatchMonos, uOblArgs}
import types.tc_goals.{OblProjection(..), UObligation(..)}
import types.tc_types.{GraphCtx, ModuleCtx}
import types.tc_class_env.{superLookup}
import types.tc_state.{wLive, wWindow}
import types.tc_mono.{monoUnboundIds, tyvarId}
import types.tc_env.{oblIfaceKey}
import frontend.ast.{tabKeyEq, Loc(..), Ty(..)}
import types.repr.{IfaceRef(..), Mono(..), normalize}
import map.{Map}
import support.util.{anyList, filterList, isEmptyL, listLen}
import list.{indexed}
import map as IdMap

-- A predicate a goal poses: the interface at its whole argument vector, and where the
-- goal was recorded.
public export data PredAt = PredAt {
  iface : IfaceRef,
  args : List Mono,
  loc : Option Loc,
}

-- Project a `UObligation` to the predicate that the many
-- downstream consumers (registerLocalScheme/registerSchemeObligations/
-- checkWrittenContext/numCallObls/…) read (#838 §5.2).
-- The interface keeps its identity: every consumer feeds `schemeObligationsRef` or the
-- slot table, which are identity-keyed, and `inferredContext` — an UNSIGNED
-- constrained forwarder's whole scheme context — reaches `schemeObligationsRef`
-- through exactly this projection, so a bare projection would mint bare goals inside a
-- channel the rest of which carries identity.  Consumers that ask a SPELLING question
-- (`numCallObls`'s `"Num"` test, the survivor-obligation diagnostics) read `.irName`
-- at their own site.
export
oblPredAt : GraphCtx -> UObligation -> PredAt
oblPredAt gctx o = PredAt {
  iface = o.pred.iface,
  args = uOblArgs gctx o,
  loc = o.loc,
}

-- the call channel's window, each goal by `oblPredAt`, less its projections: the
-- receiver position of a method occurrence's goal, or a slot recorded without its
-- vector.  The whole goal is recorded beside each one, and a context that listed the
-- projection too would ask every use for a dictionary no goal needs, one that several
-- instances can answer.
export
callOblsWindow : ModuleCtx -> Int -> List PredAt
callOblsWindow mctx mark = wholeGoals mctx (wWindow mctx.mcCells.obls mark)

-- `callOblsWindow` less the goals that rest (`goalRestsOn`).
export
liveCallObls : ModuleCtx -> Int -> List PredAt
liveCallObls mctx mark = wholeGoals mctx (wLive mctx mctx.mcCells.obls mark)

wholeGoals : ModuleCtx -> List UObligation -> List PredAt
wholeGoals mctx goals =
  goals
    |> map (oblPredAt mctx.mcGraph)
    |> filterList (p => isWholeVector mctx.mcGraph p.iface p.args)

isWholeVector : GraphCtx -> IfaceRef -> List Mono -> Bool
isWholeVector gctx iface args = match superLookup gctx iface
  Some (typarams, _) => listLen args >= listLen typarams
  None => True

-- the dispatch (interface-param) monos at one occurrence: parallel-walk the
-- declared method type against the normalized occurrence mono; wherever the
-- declared type is a bare interface-param tyvar, read the corresponding sub-mono.
-- Returns one entry per interface param, in typaram order (deduplicated by name).
-- An empty result means the walk found no iface-param position (shadowed method /
-- shape mismatch) — the caller then skips, so a shadow never produces a false
-- reject.
export
dispatchMonosOf : List String -> Ty -> Mono -> List Mono
dispatchMonosOf typarams mty occ = occurrenceDispatchMonos typarams mty occ []

-- the (interface, argument-vector) predicate a constrained-callee call-delta entry
-- carries.  An entry whose interface name is unrecoverable contributes nothing: the
-- name is what a VecObl is keyed and displayed by.
export
callPredOf : PredAt -> List PredAt
callPredOf p
  | p.iface.irName == "" = []
  | otherwise = [p]

-- The predicates a group poses, for each list of variables asked about: every one, or
-- the ones that mention any of those and the ones over no argument, in the order posed.
-- A predicate over none of a binder's variables is no part of its context
-- (`residualBoundPreds`), so the two answers give one context.  Filing the predicates by
-- variable costs more than reading them for a few askers, so it waits for many.
export
goalPredsOver : ModuleCtx ->
  List PredAt ->
  List UObligation ->
  List Int ->
  List PredAt
goalPredsOver mctx callObls addedObls =
  let preds =
    flatMap (oblPredOf mctx.mcGraph) addedObls ++ flatMap callPredOf callObls
  let asked = Ref 0
  let filed = Ref None
  ids =>
    asked := asked.value + 1
    if asked.value <= wholeReads then
      preds
    else
      let byVar = match filed.value
        Some known => known
        None =>
          let new = predsByVar (distinctVarPreds preds)
          filed := Some new
          new
      predsAbout byVar ids

-- How many askers `goalPredsOver` answers before it files the predicates.
wholeReads : Int
wholeReads = 8

predsAbout : Map Int (Map Int PredAt) -> List Int -> List PredAt
predsAbout byVar ids =
  IdMap.values
    (fold
      (acc id => match IdMap.get id byVar
        Some mentioning =>
          IdMap.foldWithKey (m place p => IdMap.insert place p m) acc mentioning
        None => acc)
      IdMap.empty
      (noVarKey :: ids))

-- [preds] less each predicate over variables alone that an earlier one repeats.  Such a
-- predicate is its own residual, so its place reports nothing, and a context keeps the
-- first of two alike (`cslotVecKey`, `dedupVecObls`).
-- PERF: every member of a recursive group is asked for the predicates on a variable they
-- all share, on which each of them can pose the same one.
distinctVarPreds : List PredAt -> List PredAt
distinctVarPreds preds = go IdMap.empty preds
  where
    go _ [] = []
    go seen (p :: rest) = match bareVarIds p.args
      None => p :: go seen rest
      Some [] => p :: go seen rest
      Some (ids@(lead :: _)) =>
        let key = oblIfaceKey p.iface
        let known = optionOr IdMap.empty (IdMap.get lead seen)
        let same = optionOr [] (Map.get ids known)
        if anyList (tabKeyEq key) same then
          go seen rest
        else
          p
            :: go
              (IdMap.insert lead (Map.insert ids (key :: same) known) seen)
              rest

-- The ids of [args] where each is a free variable by itself.
bareVarIds : List Mono -> Option (List Int)
bareVarIds [] = Some []
bareVarIds (arg :: rest) = match normalize arg
  TVar cell => map (tyvarId cell :: _) (bareVarIds rest)
  _ => None

-- The key `predsByVar` files a predicate over no argument under; no variable has it.
noVarKey : Int
noVarKey = -1

-- Each variable's predicates, by the place each is posed at.
predsByVar : List PredAt -> Map Int (Map Int PredAt)
predsByVar preds = fold filed IdMap.empty (indexed preds)
  where
    filed byVar (place, p) =
      let ids =
        if isEmptyL p.args then [noVarKey] else flatMap monoUnboundIds p.args
      fold
        (m id =>
          let known = optionOr IdMap.empty (IdMap.get id m)
          IdMap.insert id (IdMap.insert place p known) m)
        byVar
        ids

-- #991: the impl-channel arm only — a call-channel obligation is re-instantiated from
-- `schemeObligationsRef` by its own path and contributes nothing here.
-- U1b (#1482): forwards the whole `IfaceRef`, not `.irName` — the obligation already
-- carries its occurrence identity and this is the channel that hands it to every later
-- re-instantiation.  An EMPTY dispatch vector contributes nothing.
-- The obligation's own `loc` travels WITH the predicate — see `residualVecObls`, whose
-- reduction poses a goal to the min⊑ selector and must attribute it to the recording
-- site rather than to the construct around the group's close.
export
oblPredOf : GraphCtx -> UObligation -> List PredAt
oblPredOf gctx o = match o.oblProj
  OpMethodOcc typarams mty occ omitted =>
    match occurrenceDispatchMonos typarams mty occ omitted
      [] => []
      ds => [PredAt o.pred.iface ds o.loc]
  OpExactReturn request => match methodReturnArgs gctx request
    Some ds => match ds
      [] => []
      _ => [PredAt request.mrrIface ds request.mrrLoc]
    None => []
  OpProjected => []
  OpNumLit _ => match o.pred.args
    [] => []
    ds => [PredAt o.pred.iface ds o.loc]
# DESUGAR
(DUse false (UseGroup ("types" "tc_solve") ((mem "methodReturnArgs" false) (mem "occurrenceDispatchMonos" false) (mem "uOblArgs" false))))
(DUse false (UseGroup ("types" "tc_goals") ((mem "OblProjection" true) (mem "UObligation" true))))
(DUse false (UseGroup ("types" "tc_types") ((mem "GraphCtx" false) (mem "ModuleCtx" false))))
(DUse false (UseGroup ("types" "tc_class_env") ((mem "superLookup" false))))
(DUse false (UseGroup ("types" "tc_state") ((mem "wLive" false) (mem "wWindow" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "monoUnboundIds" false) (mem "tyvarId" false))))
(DUse false (UseGroup ("types" "tc_env") ((mem "oblIfaceKey" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "tabKeyEq" false) (mem "Loc" true) (mem "Ty" true))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" true) (mem "Mono" true) (mem "normalize" false))))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseAlias ("map") "Map"))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "filterList" false) (mem "isEmptyL" false) (mem "listLen" false))))
(DUse false (UseGroup ("list") ((mem "indexed" false))))
(DUse false (UseAlias ("map") "IdMap"))
(DData Public "PredAt" () ((variant "PredAt" (ConNamed (field "iface" (TyCon "IfaceRef")) (field "args" (TyApp (TyCon "List") (TyCon "Mono"))) (field "loc" (TyApp (TyCon "Option") (TyCon "Loc")))))) ())
(DTypeSig true "oblPredAt" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "UObligation") (TyCon "PredAt"))))
(DFunDef false "oblPredAt" ((PVar "gctx") (PVar "o")) (ERecordCreate "PredAt" ((fa "iface" (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (fa "args" (EApp (EApp (EVar "uOblArgs") (EVar "gctx")) (EVar "o"))) (fa "loc" (EFieldAccess (EVar "o") "loc")))))
(DTypeSig true "callOblsWindow" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "PredAt")))))
(DFunDef false "callOblsWindow" ((PVar "mctx") (PVar "mark")) (EApp (EApp (EVar "wholeGoals") (EVar "mctx")) (EApp (EApp (EVar "wWindow") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "obls")) (EVar "mark"))))
(DTypeSig true "liveCallObls" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "PredAt")))))
(DFunDef false "liveCallObls" ((PVar "mctx") (PVar "mark")) (EApp (EApp (EVar "wholeGoals") (EVar "mctx")) (EApp (EApp (EApp (EVar "wLive") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "obls")) (EVar "mark"))))
(DTypeSig false "wholeGoals" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "List") (TyCon "PredAt")))))
(DFunDef false "wholeGoals" ((PVar "mctx") (PVar "goals")) (EBinOp "|>" (EBinOp "|>" (EVar "goals") (EApp (EVar "map") (EApp (EVar "oblPredAt") (EFieldAccess (EVar "mctx") "mcGraph")))) (EApp (EVar "filterList") (ELam ((PVar "p")) (EApp (EApp (EApp (EVar "isWholeVector") (EFieldAccess (EVar "mctx") "mcGraph")) (EFieldAccess (EVar "p") "iface")) (EFieldAccess (EVar "p") "args"))))))
(DTypeSig false "isWholeVector" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool")))))
(DFunDef false "isWholeVector" ((PVar "gctx") (PVar "iface") (PVar "args")) (EMatch (EApp (EApp (EVar "superLookup") (EVar "gctx")) (EVar "iface")) (arm (PCon "Some" (PTuple (PVar "typarams") PWild)) () (EBinOp ">=" (EApp (EVar "listLen") (EVar "args")) (EApp (EVar "listLen") (EVar "typarams")))) (arm (PCon "None") () (EVar "True"))))
(DTypeSig true "dispatchMonosOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Ty") (TyFun (TyCon "Mono") (TyApp (TyCon "List") (TyCon "Mono"))))))
(DFunDef false "dispatchMonosOf" ((PVar "typarams") (PVar "mty") (PVar "occ")) (EApp (EApp (EApp (EApp (EVar "occurrenceDispatchMonos") (EVar "typarams")) (EVar "mty")) (EVar "occ")) (EListLit)))
(DTypeSig true "callPredOf" (TyFun (TyCon "PredAt") (TyApp (TyCon "List") (TyCon "PredAt"))))
(DFunDef false "callPredOf" ((PVar "p")) (EIf (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "p") "iface") "irName") (ELit (LString ""))) (EListLit) (EIf (EVar "otherwise") (EListLit (EVar "p")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "goalPredsOver" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "PredAt")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "PredAt")))))))
(DFunDef false "goalPredsOver" ((PVar "mctx") (PVar "callObls") (PVar "addedObls")) (EBlock (DoLet false false (PVar "preds") (EBinOp "++" (EApp (EApp (EVar "flatMap") (EApp (EVar "oblPredOf") (EFieldAccess (EVar "mctx") "mcGraph"))) (EVar "addedObls")) (EApp (EApp (EVar "flatMap") (EVar "callPredOf")) (EVar "callObls")))) (DoLet false false (PVar "asked") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "filed") (EApp (EVar "Ref") (EVar "None"))) (DoExpr (ELam ((PVar "ids")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "asked")) (EBinOp "+" (EFieldAccess (EVar "asked") "value") (ELit (LInt 1))))) (DoExpr (EIf (EBinOp "<=" (EFieldAccess (EVar "asked") "value") (EVar "wholeReads")) (EVar "preds") (EBlock (DoLet false false (PVar "byVar") (EMatch (EFieldAccess (EVar "filed") "value") (arm (PCon "Some" (PVar "known")) () (EVar "known")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "new") (EApp (EVar "predsByVar") (EApp (EVar "distinctVarPreds") (EVar "preds")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "filed")) (EApp (EVar "Some") (EVar "new")))) (DoExpr (EVar "new")))))) (DoExpr (EApp (EApp (EVar "predsAbout") (EVar "byVar")) (EVar "ids")))))))))))
(DTypeSig false "wholeReads" (TyCon "Int"))
(DFunDef false "wholeReads" () (ELit (LInt 8)))
(DTypeSig false "predsAbout" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "PredAt"))) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "PredAt")))))
(DFunDef false "predsAbout" ((PVar "byVar") (PVar "ids")) (EApp (EVar "IdMap.values") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "id")) (EMatch (EApp (EApp (EVar "IdMap.get") (EVar "id")) (EVar "byVar")) (arm (PCon "Some" (PVar "mentioning")) () (EApp (EApp (EApp (EVar "IdMap.foldWithKey") (ELam ((PVar "m") (PVar "place") (PVar "p")) (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "place")) (EVar "p")) (EVar "m")))) (EVar "acc")) (EVar "mentioning"))) (arm (PCon "None") () (EVar "acc"))))) (EVar "IdMap.empty")) (EBinOp "::" (EVar "noVarKey") (EVar "ids")))))
(DTypeSig false "distinctVarPreds" (TyFun (TyApp (TyCon "List") (TyCon "PredAt")) (TyApp (TyCon "List") (TyCon "PredAt"))))
(DFunDef false "distinctVarPreds" ((PVar "preds")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "seen") (PCons (PVar "p") (PVar "rest"))) (EMatch (EApp (EVar "bareVarIds") (EFieldAccess (EVar "p") "args")) (arm (PCon "None") () (EBinOp "::" (EVar "p") (EApp (EApp (EVar "go") (EVar "seen")) (EVar "rest")))) (arm (PCon "Some" (PList)) () (EBinOp "::" (EVar "p") (EApp (EApp (EVar "go") (EVar "seen")) (EVar "rest")))) (arm (PCon "Some" (PAs "ids" (PCons (PVar "lead") PWild))) () (EBlock (DoLet false false (PVar "key") (EApp (EVar "oblIfaceKey") (EFieldAccess (EVar "p") "iface"))) (DoLet false false (PVar "known") (EApp (EApp (EVar "optionOr") (EVar "IdMap.empty")) (EApp (EApp (EVar "IdMap.get") (EVar "lead")) (EVar "seen")))) (DoLet false false (PVar "same") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "Map.get") (EVar "ids")) (EVar "known")))) (DoExpr (EIf (EApp (EApp (EVar "anyList") (EApp (EVar "tabKeyEq") (EVar "key"))) (EVar "same")) (EApp (EApp (EVar "go") (EVar "seen")) (EVar "rest")) (EBinOp "::" (EVar "p") (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "lead")) (EApp (EApp (EApp (EVar "Map.insert") (EVar "ids")) (EBinOp "::" (EVar "key") (EVar "same"))) (EVar "known"))) (EVar "seen"))) (EVar "rest"))))))))))) (EApp (EApp (EVar "go") (EVar "IdMap.empty")) (EVar "preds"))))
(DTypeSig false "bareVarIds" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "bareVarIds" ((PList)) (EApp (EVar "Some") (EListLit)))
(DFunDef false "bareVarIds" ((PCons (PVar "arg") (PVar "rest"))) (EMatch (EApp (EVar "normalize") (EVar "arg")) (arm (PCon "TVar" (PVar "cell")) () (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EApp (EVar "tyvarId") (EVar "cell")) (EVar "$sec$s")))) (EApp (EVar "bareVarIds") (EVar "rest")))) (arm PWild () (EVar "None"))))
(DTypeSig false "noVarKey" (TyCon "Int"))
(DFunDef false "noVarKey" () (EUnOp "-" (ELit (LInt 1))))
(DTypeSig false "predsByVar" (TyFun (TyApp (TyCon "List") (TyCon "PredAt")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "PredAt")))))
(DFunDef false "predsByVar" ((PVar "preds")) (ELetGroup ((lgb "filed" (clause ((PVar "byVar") (PTuple (PVar "place") (PVar "p"))) (EBlock (DoLet false false (PVar "ids") (EIf (EApp (EVar "isEmptyL") (EFieldAccess (EVar "p") "args")) (EListLit (EVar "noVarKey")) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EFieldAccess (EVar "p") "args")))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "m") (PVar "id")) (EBlock (DoLet false false (PVar "known") (EApp (EApp (EVar "optionOr") (EVar "IdMap.empty")) (EApp (EApp (EVar "IdMap.get") (EVar "id")) (EVar "m")))) (DoExpr (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "id")) (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "place")) (EVar "p")) (EVar "known"))) (EVar "m")))))) (EVar "byVar")) (EVar "ids"))))))) (EApp (EApp (EApp (EVar "fold") (EVar "filed")) (EVar "IdMap.empty")) (EApp (EVar "indexed") (EVar "preds")))))
(DTypeSig true "oblPredOf" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "UObligation") (TyApp (TyCon "List") (TyCon "PredAt")))))
(DFunDef false "oblPredOf" ((PVar "gctx") (PVar "o")) (EMatch (EFieldAccess (EVar "o") "oblProj") (arm (PCon "OpMethodOcc" (PVar "typarams") (PVar "mty") (PVar "occ") (PVar "omitted")) () (EMatch (EApp (EApp (EApp (EApp (EVar "occurrenceDispatchMonos") (EVar "typarams")) (EVar "mty")) (EVar "occ")) (EVar "omitted")) (arm (PList) () (EListLit)) (arm (PVar "ds") () (EListLit (EApp (EApp (EApp (EVar "PredAt") (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EVar "ds")) (EFieldAccess (EVar "o") "loc")))))) (arm (PCon "OpExactReturn" (PVar "request")) () (EMatch (EApp (EApp (EVar "methodReturnArgs") (EVar "gctx")) (EVar "request")) (arm (PCon "Some" (PVar "ds")) () (EMatch (EVar "ds") (arm (PList) () (EListLit)) (arm PWild () (EListLit (EApp (EApp (EApp (EVar "PredAt") (EFieldAccess (EVar "request") "mrrIface")) (EVar "ds")) (EFieldAccess (EVar "request") "mrrLoc")))))) (arm (PCon "None") () (EListLit)))) (arm (PCon "OpProjected") () (EListLit)) (arm (PCon "OpNumLit" PWild) () (EMatch (EFieldAccess (EFieldAccess (EVar "o") "pred") "args") (arm (PList) () (EListLit)) (arm (PVar "ds") () (EListLit (EApp (EApp (EApp (EVar "PredAt") (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EVar "ds")) (EFieldAccess (EVar "o") "loc"))))))))
# MARK
(DUse false (UseGroup ("types" "tc_solve") ((mem "methodReturnArgs" false) (mem "occurrenceDispatchMonos" false) (mem "uOblArgs" false))))
(DUse false (UseGroup ("types" "tc_goals") ((mem "OblProjection" true) (mem "UObligation" true))))
(DUse false (UseGroup ("types" "tc_types") ((mem "GraphCtx" false) (mem "ModuleCtx" false))))
(DUse false (UseGroup ("types" "tc_class_env") ((mem "superLookup" false))))
(DUse false (UseGroup ("types" "tc_state") ((mem "wLive" false) (mem "wWindow" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "monoUnboundIds" false) (mem "tyvarId" false))))
(DUse false (UseGroup ("types" "tc_env") ((mem "oblIfaceKey" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "tabKeyEq" false) (mem "Loc" true) (mem "Ty" true))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" true) (mem "Mono" true) (mem "normalize" false))))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseAlias ("map") "Map"))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "filterList" false) (mem "isEmptyL" false) (mem "listLen" false))))
(DUse false (UseGroup ("list") ((mem "indexed" false))))
(DUse false (UseAlias ("map") "IdMap"))
(DData Public "PredAt" () ((variant "PredAt" (ConNamed (field "iface" (TyCon "IfaceRef")) (field "args" (TyApp (TyCon "List") (TyCon "Mono"))) (field "loc" (TyApp (TyCon "Option") (TyCon "Loc")))))) ())
(DTypeSig true "oblPredAt" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "UObligation") (TyCon "PredAt"))))
(DFunDef false "oblPredAt" ((PVar "gctx") (PVar "o")) (ERecordCreate "PredAt" ((fa "iface" (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (fa "args" (EApp (EApp (EVar "uOblArgs") (EVar "gctx")) (EVar "o"))) (fa "loc" (EFieldAccess (EVar "o") "loc")))))
(DTypeSig true "callOblsWindow" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "PredAt")))))
(DFunDef false "callOblsWindow" ((PVar "mctx") (PVar "mark")) (EApp (EApp (EVar "wholeGoals") (EVar "mctx")) (EApp (EApp (EVar "wWindow") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "obls")) (EVar "mark"))))
(DTypeSig true "liveCallObls" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "PredAt")))))
(DFunDef false "liveCallObls" ((PVar "mctx") (PVar "mark")) (EApp (EApp (EVar "wholeGoals") (EVar "mctx")) (EApp (EApp (EApp (EVar "wLive") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "obls")) (EVar "mark"))))
(DTypeSig false "wholeGoals" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyApp (TyCon "List") (TyCon "PredAt")))))
(DFunDef false "wholeGoals" ((PVar "mctx") (PVar "goals")) (EBinOp "|>" (EBinOp "|>" (EVar "goals") (EApp (EMethodRef "map") (EApp (EVar "oblPredAt") (EFieldAccess (EVar "mctx") "mcGraph")))) (EApp (EVar "filterList") (ELam ((PVar "p")) (EApp (EApp (EApp (EVar "isWholeVector") (EFieldAccess (EVar "mctx") "mcGraph")) (EFieldAccess (EVar "p") "iface")) (EFieldAccess (EVar "p") "args"))))))
(DTypeSig false "isWholeVector" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool")))))
(DFunDef false "isWholeVector" ((PVar "gctx") (PVar "iface") (PVar "args")) (EMatch (EApp (EApp (EVar "superLookup") (EVar "gctx")) (EVar "iface")) (arm (PCon "Some" (PTuple (PVar "typarams") PWild)) () (EBinOp ">=" (EApp (EVar "listLen") (EVar "args")) (EApp (EVar "listLen") (EVar "typarams")))) (arm (PCon "None") () (EVar "True"))))
(DTypeSig true "dispatchMonosOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Ty") (TyFun (TyCon "Mono") (TyApp (TyCon "List") (TyCon "Mono"))))))
(DFunDef false "dispatchMonosOf" ((PVar "typarams") (PVar "mty") (PVar "occ")) (EApp (EApp (EApp (EApp (EVar "occurrenceDispatchMonos") (EVar "typarams")) (EVar "mty")) (EVar "occ")) (EListLit)))
(DTypeSig true "callPredOf" (TyFun (TyCon "PredAt") (TyApp (TyCon "List") (TyCon "PredAt"))))
(DFunDef false "callPredOf" ((PVar "p")) (EIf (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "p") "iface") "irName") (ELit (LString ""))) (EListLit) (EIf (EVar "otherwise") (EListLit (EVar "p")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "goalPredsOver" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "PredAt")) (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "PredAt")))))))
(DFunDef false "goalPredsOver" ((PVar "mctx") (PVar "callObls") (PVar "addedObls")) (EBlock (DoLet false false (PVar "preds") (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EApp (EVar "oblPredOf") (EFieldAccess (EVar "mctx") "mcGraph"))) (EVar "addedObls")) (EApp (EApp (EDictApp "flatMap") (EVar "callPredOf")) (EVar "callObls")))) (DoLet false false (PVar "asked") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "filed") (EApp (EVar "Ref") (EVar "None"))) (DoExpr (ELam ((PVar "ids")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "asked")) (EBinOp "+" (EFieldAccess (EVar "asked") "value") (ELit (LInt 1))))) (DoExpr (EIf (EBinOp "<=" (EFieldAccess (EVar "asked") "value") (EVar "wholeReads")) (EVar "preds") (EBlock (DoLet false false (PVar "byVar") (EMatch (EFieldAccess (EVar "filed") "value") (arm (PCon "Some" (PVar "known")) () (EVar "known")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "new") (EApp (EVar "predsByVar") (EApp (EVar "distinctVarPreds") (EVar "preds")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "filed")) (EApp (EVar "Some") (EVar "new")))) (DoExpr (EVar "new")))))) (DoExpr (EApp (EApp (EVar "predsAbout") (EVar "byVar")) (EVar "ids")))))))))))
(DTypeSig false "wholeReads" (TyCon "Int"))
(DFunDef false "wholeReads" () (ELit (LInt 8)))
(DTypeSig false "predsAbout" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "PredAt"))) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "PredAt")))))
(DFunDef false "predsAbout" ((PVar "byVar") (PVar "ids")) (EApp (EVar "IdMap.values") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "id")) (EMatch (EApp (EApp (EVar "IdMap.get") (EVar "id")) (EVar "byVar")) (arm (PCon "Some" (PVar "mentioning")) () (EApp (EApp (EApp (EVar "IdMap.foldWithKey") (ELam ((PVar "m") (PVar "place") (PVar "p")) (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "place")) (EVar "p")) (EVar "m")))) (EVar "acc")) (EVar "mentioning"))) (arm (PCon "None") () (EVar "acc"))))) (EVar "IdMap.empty")) (EBinOp "::" (EVar "noVarKey") (EVar "ids")))))
(DTypeSig false "distinctVarPreds" (TyFun (TyApp (TyCon "List") (TyCon "PredAt")) (TyApp (TyCon "List") (TyCon "PredAt"))))
(DFunDef false "distinctVarPreds" ((PVar "preds")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "seen") (PCons (PVar "p") (PVar "rest"))) (EMatch (EApp (EVar "bareVarIds") (EFieldAccess (EVar "p") "args")) (arm (PCon "None") () (EBinOp "::" (EVar "p") (EApp (EApp (EVar "go") (EVar "seen")) (EVar "rest")))) (arm (PCon "Some" (PList)) () (EBinOp "::" (EVar "p") (EApp (EApp (EVar "go") (EVar "seen")) (EVar "rest")))) (arm (PCon "Some" (PAs "ids" (PCons (PVar "lead") PWild))) () (EBlock (DoLet false false (PVar "key") (EApp (EVar "oblIfaceKey") (EFieldAccess (EVar "p") "iface"))) (DoLet false false (PVar "known") (EApp (EApp (EVar "optionOr") (EVar "IdMap.empty")) (EApp (EApp (EVar "IdMap.get") (EVar "lead")) (EVar "seen")))) (DoLet false false (PVar "same") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "Map.get") (EVar "ids")) (EVar "known")))) (DoExpr (EIf (EApp (EApp (EVar "anyList") (EApp (EVar "tabKeyEq") (EVar "key"))) (EVar "same")) (EApp (EApp (EVar "go") (EVar "seen")) (EVar "rest")) (EBinOp "::" (EVar "p") (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "lead")) (EApp (EApp (EApp (EVar "Map.insert") (EVar "ids")) (EBinOp "::" (EVar "key") (EVar "same"))) (EVar "known"))) (EVar "seen"))) (EVar "rest"))))))))))) (EApp (EApp (EVar "go") (EVar "IdMap.empty")) (EVar "preds"))))
(DTypeSig false "bareVarIds" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "bareVarIds" ((PList)) (EApp (EVar "Some") (EListLit)))
(DFunDef false "bareVarIds" ((PCons (PVar "arg") (PVar "rest"))) (EMatch (EApp (EVar "normalize") (EVar "arg")) (arm (PCon "TVar" (PVar "cell")) () (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EApp (EVar "tyvarId") (EVar "cell")) (EVar "$sec$s")))) (EApp (EVar "bareVarIds") (EVar "rest")))) (arm PWild () (EVar "None"))))
(DTypeSig false "noVarKey" (TyCon "Int"))
(DFunDef false "noVarKey" () (EUnOp "-" (ELit (LInt 1))))
(DTypeSig false "predsByVar" (TyFun (TyApp (TyCon "List") (TyCon "PredAt")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "PredAt")))))
(DFunDef false "predsByVar" ((PVar "preds")) (ELetGroup ((lgb "filed" (clause ((PVar "byVar") (PTuple (PVar "place") (PVar "p"))) (EBlock (DoLet false false (PVar "ids") (EIf (EApp (EVar "isEmptyL") (EFieldAccess (EVar "p") "args")) (EListLit (EVar "noVarKey")) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EFieldAccess (EVar "p") "args")))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "m") (PVar "id")) (EBlock (DoLet false false (PVar "known") (EApp (EApp (EVar "optionOr") (EVar "IdMap.empty")) (EApp (EApp (EVar "IdMap.get") (EVar "id")) (EVar "m")))) (DoExpr (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "id")) (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "place")) (EVar "p")) (EVar "known"))) (EVar "m")))))) (EVar "byVar")) (EVar "ids"))))))) (EApp (EApp (EApp (EMethodRef "fold") (EVar "filed")) (EVar "IdMap.empty")) (EApp (EVar "indexed") (EVar "preds")))))
(DTypeSig true "oblPredOf" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "UObligation") (TyApp (TyCon "List") (TyCon "PredAt")))))
(DFunDef false "oblPredOf" ((PVar "gctx") (PVar "o")) (EMatch (EFieldAccess (EVar "o") "oblProj") (arm (PCon "OpMethodOcc" (PVar "typarams") (PVar "mty") (PVar "occ") (PVar "omitted")) () (EMatch (EApp (EApp (EApp (EApp (EVar "occurrenceDispatchMonos") (EVar "typarams")) (EVar "mty")) (EVar "occ")) (EVar "omitted")) (arm (PList) () (EListLit)) (arm (PVar "ds") () (EListLit (EApp (EApp (EApp (EVar "PredAt") (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EVar "ds")) (EFieldAccess (EVar "o") "loc")))))) (arm (PCon "OpExactReturn" (PVar "request")) () (EMatch (EApp (EApp (EVar "methodReturnArgs") (EVar "gctx")) (EVar "request")) (arm (PCon "Some" (PVar "ds")) () (EMatch (EVar "ds") (arm (PList) () (EListLit)) (arm PWild () (EListLit (EApp (EApp (EApp (EVar "PredAt") (EFieldAccess (EVar "request") "mrrIface")) (EVar "ds")) (EFieldAccess (EVar "request") "mrrLoc")))))) (arm (PCon "None") () (EListLit)))) (arm (PCon "OpProjected") () (EListLit)) (arm (PCon "OpNumLit" PWild) () (EMatch (EFieldAccess (EFieldAccess (EVar "o") "pred") "args") (arm (PList) () (EListLit)) (arm (PVar "ds") () (EListLit (EApp (EApp (EApp (EVar "PredAt") (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface")) (EVar "ds")) (EFieldAccess (EVar "o") "loc"))))))))
