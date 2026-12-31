# META
source_lines=182
stages=DESUGAR,MARK
# SOURCE
-- The rule for an occurrence of a name: a variable, a constructor, a reference by identity,
-- or a use that takes dictionaries.  Its scheme is instantiated and its obligations recorded.
--
-- Spec: DICT section 4 (the elaboration judgment).
--
-- Closure rule: this module may not import `types.typecheck`, nor `tc_infer` or any `tc_*`
-- module after it in the family list of `test/arch_boundaries_test.mdk`.

import types.tc_term_env.{lookupBinding, lookupMethodRow, lookupVar}
import types.tc_scheme.{instantiateValueTracked}
import types.tc_solve.{isLocalAbsName, pushLocalDictApp}
import types.tc_types.{refBindingId, TcEnv(..), ModuleCtx}
import types.tc_grants.{
  grantOnlyBindingId, recordGrantOcc, recordInstanceFileBound
}
import types.tc_shadow.{standaloneValueBinding}
import types.tc_recording.{captureScope}
import types.tc_occurrence.{
  bindingDeclaredAt, inferDeclaredDictAt, inferDictAtFound,
  instantiateVarTrackedDeclared, instantiateVarTrackedWithSubst, isGrantOnlyEv,
  maybeStandaloneValueMono, methodOmittedVars, recordMethodObligationGuarded,
  recordMethodObligationOwned, missedOccurrence, unboundVarFresh
}
import types.tc_bindings.{EnvBinding(..)}
import types.registry.{spLookup}
import frontend.ast.{
  stripLocE, EvId(..), Expr(..), Ident(..), NameRef(..), Ns(..)
}
import types.repr.{Mono(..), Scheme(..)}
import support.ordmap.{
  omInsert,
  omLookup,
}
import list.{somes}

-- An occurrence of a candidate local.  Once its binder has generalized with
-- predicates the occurrence instantiates them; before that (a recursive use) it is
-- recorded for `registerLocalAbs`.
inferLocalDictAt : TcEnv -> String -> EvId -> Mono
inferLocalDictAt env name ev =
  match (omLookup
    name
    env.teDyn.dcModule.mcGraph.graphRun.localAbs.lasBinders.value)
    Some (Some la) => match lookupVar env name
      Some s =>
        let inst = instantiateVarTrackedWithSubst env name 0 s
        pushLocalDictApp
          env.teDyn.dcModule
          name
          ev
          la
          inst.mtiSubstitution
          (captureScope env.teDyn.dcModule ())
          env.teDyn.dcModule.mcLoc
          inst.mtiBody
        inst.mtiBody
      None => unboundVarFresh env.teDyn.dcModule name
    Some None => inferVarId env name 0
    None =>
      recordLocalRecOcc env.teDyn.dcModule name ev
      inferVarId env name 0

recordLocalRecOcc : ModuleCtx -> String -> EvId -> Unit
recordLocalRecOcc mctx name ev =
  let st = mctx.mcGraph.graphRun.localAbs
  let occs =
    (ev, captureScope mctx (), mctx.mcLoc)
      :: optionOr [] (omLookup name st.lasRecOccs.value)
  st.lasRecOccs := omInsert name occs st.lasRecOccs.value

inferDictAt : TcEnv -> String -> EvId -> Mono
inferDictAt env name ev
  | isLocalAbsName name = inferLocalDictAt env name ev
  | otherwise = inferGlobalDictAt env name ev

inferGlobalDictAt : TcEnv -> String -> EvId -> Mono
inferGlobalDictAt env name ev = match lookupVar env name
  None => missedOccurrence env.teDyn.dcModule "unbound constrained fn" name
  Some scheme =>
    let inst = instantiateValueTracked env.teDyn.dcModule name scheme
    let occurrence = (inst.mtiBody, inst.mtiSubstitution.misTypeSubst)
    match bindingDeclaredAt env name inst
      Some dc => inferDeclaredDictAt env.teDyn.dcModule name ev dc occurrence
      None => inferDictAtFound env.teDyn.dcModule name ev inst

-- An `EDictAt` use: a dictionary application, a grant-only use, or both.  The
-- instantiation inference makes for it is recorded for its grants; a grant-only
-- use is inferred exactly as the stamped variable it stands for.
export
inferGrantedAt : TcEnv -> String -> EvId -> Mono
inferGrantedAt env name ev =
  let st = env.teDyn.dcModule.mcGraph.graphRun.grants
  st.gsLastInst := None
  let t =
    if isGrantOnlyEv env.teDyn.dcModule.mcGraph ev then
      inferVarId env name (grantOnlyBindingId env.teDyn.dcModule name)
    else
      inferDictAt env name ev
  match st.gsLastInst.value
    Some (scheme, subst, rows) =>
      recordGrantOcc env.teDyn.dcModule name ev scheme subst rows
    None => ()
  t

-- [e] is an occurrence of [x] at the type [ty].  A name that is both a method and a
-- value of the module has two schemes, and either may be the one it was typed by.
export
recordOccurrenceFileBound : TcEnv -> Expr -> String -> Mono -> Unit
recordOccurrenceFileBound env e x ty =
  each
    ((Forall _ _ _ _ _ body) =>
      recordInstanceFileBound env.teDyn.dcModule e body ty)
    (occurrenceSchemes env (stripLocE e) x)

occurrenceSchemes : TcEnv -> Expr -> String -> List Scheme
occurrenceSchemes env (ERef _ (Global (i@(Ident NsCtor _ _)))) x =
  somes [spLookup (Some i) x env.teCtors]
occurrenceSchemes env _ x =
  let own = map (v => v.vsScheme) (standaloneValueBinding env x)
  somes [own, lookupVar env x]

export
inferVar : TcEnv -> String -> Mono
inferVar env x = inferVarId env x 0

-- [id] is the binding id of the occurrence, 0 for one that carries no stamped reference.
inferVarId : TcEnv -> String -> Int -> Mono
inferVarId env x id = match maybeStandaloneValueMono env x
  -- S4: bare value-position definer shadow → the standalone scheme.
  Some m => m
  None => inferVarPlainId env x id

-- A stamped occurrence.  A reference to a constructor reads the constructor's
-- scheme, not the value `lookupVar` prefers: a capitalised extern of the
-- runtime catalog (`extern Ref`) holds the value row of the same spelling.
export
inferRef : TcEnv -> String -> NameRef -> Mono
inferRef env x (Global (i@(Ident NsCtor _ _))) =
  match spLookup (Some i) x env.teCtors
    Some s => inferVarSchemeId env x 0 s
    None => unboundVarFresh env.teDyn.dcModule x
inferRef env x r = inferVarId env x (refBindingId env.teDyn.dcModule x r)

inferVarPlainId : TcEnv -> String -> Int -> Mono
inferVarPlainId env x id = match lookupBinding env x
  Some b => inferVarBindingId env x id b
  None => match lookupVar env x
    Some s => inferVarSchemeId env x id s
    None => unboundVarFresh env.teDyn.dcModule x

-- The occurrence [x] of the binding [b]: its scheme, declared row and method row
-- are all fields of the one row the environment holds for the spelling.
inferVarBindingId : TcEnv -> String -> Int -> EnvBinding -> Mono
inferVarBindingId env x id b =
  let s = b.ebValue.vsScheme
  let inst = instantiateVarTrackedDeclared env x id s b.ebValue.vsDeclared
  match b.ebMethodRow
    Some _ =>
      recordMethodObligationOwned env x s inst.mtiBody inst.mtiSubstitution None
    None =>
      recordMethodObligationGuarded
        env
        x
        s
        inst.mtiBody
        inst.mtiSubstitution
        (methodOmittedVars env.teDyn.dcModule x)

inferVarSchemeId : TcEnv -> String -> Int -> Scheme -> Mono
inferVarSchemeId env x id s = match lookupMethodRow env x
  Some _ =>
    let inst = instantiateVarTrackedWithSubst env x id s
    recordMethodObligationOwned env x s inst.mtiBody inst.mtiSubstitution None
  None =>
    let inst = instantiateVarTrackedWithSubst env x id s
    recordMethodObligationGuarded
      env
      x
      s
      inst.mtiBody
      inst.mtiSubstitution
      (methodOmittedVars env.teDyn.dcModule x)
# DESUGAR
(DUse false (UseGroup ("types" "tc_term_env") ((mem "lookupBinding" false) (mem "lookupMethodRow" false) (mem "lookupVar" false))))
(DUse false (UseGroup ("types" "tc_scheme") ((mem "instantiateValueTracked" false))))
(DUse false (UseGroup ("types" "tc_solve") ((mem "isLocalAbsName" false) (mem "pushLocalDictApp" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "refBindingId" false) (mem "TcEnv" true) (mem "ModuleCtx" false))))
(DUse false (UseGroup ("types" "tc_grants") ((mem "grantOnlyBindingId" false) (mem "recordGrantOcc" false) (mem "recordInstanceFileBound" false))))
(DUse false (UseGroup ("types" "tc_shadow") ((mem "standaloneValueBinding" false))))
(DUse false (UseGroup ("types" "tc_recording") ((mem "captureScope" false))))
(DUse false (UseGroup ("types" "tc_occurrence") ((mem "bindingDeclaredAt" false) (mem "inferDeclaredDictAt" false) (mem "inferDictAtFound" false) (mem "instantiateVarTrackedDeclared" false) (mem "instantiateVarTrackedWithSubst" false) (mem "isGrantOnlyEv" false) (mem "maybeStandaloneValueMono" false) (mem "methodOmittedVars" false) (mem "recordMethodObligationGuarded" false) (mem "recordMethodObligationOwned" false) (mem "missedOccurrence" false) (mem "unboundVarFresh" false))))
(DUse false (UseGroup ("types" "tc_bindings") ((mem "EnvBinding" true))))
(DUse false (UseGroup ("types" "registry") ((mem "spLookup" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "stripLocE" false) (mem "EvId" true) (mem "Expr" true) (mem "Ident" true) (mem "NameRef" true) (mem "Ns" true))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" true) (mem "Scheme" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("list") ((mem "somes" false))))
(DTypeSig false "inferLocalDictAt" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "EvId") (TyCon "Mono")))))
(DFunDef false "inferLocalDictAt" ((PVar "env") (PVar "name") (PVar "ev")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph") "graphRun") "localAbs") "lasBinders") "value")) (arm (PCon "Some" (PCon "Some" (PVar "la"))) () (EMatch (EApp (EApp (EVar "lookupVar") (EVar "env")) (EVar "name")) (arm (PCon "Some" (PVar "s")) () (EBlock (DoLet false false (PVar "inst") (EApp (EApp (EApp (EApp (EVar "instantiateVarTrackedWithSubst") (EVar "env")) (EVar "name")) (ELit (LInt 0))) (EVar "s"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushLocalDictApp") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "name")) (EVar "ev")) (EVar "la")) (EFieldAccess (EVar "inst") "mtiSubstitution")) (EApp (EApp (EVar "captureScope") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcLoc")) (EFieldAccess (EVar "inst") "mtiBody"))) (DoExpr (EFieldAccess (EVar "inst") "mtiBody")))) (arm (PCon "None") () (EApp (EApp (EVar "unboundVarFresh") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "name"))))) (arm (PCon "Some" (PCon "None")) () (EApp (EApp (EApp (EVar "inferVarId") (EVar "env")) (EVar "name")) (ELit (LInt 0)))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EApp (EVar "recordLocalRecOcc") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "name")) (EVar "ev"))) (DoExpr (EApp (EApp (EApp (EVar "inferVarId") (EVar "env")) (EVar "name")) (ELit (LInt 0))))))))
(DTypeSig false "recordLocalRecOcc" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "EvId") (TyCon "Unit")))))
(DFunDef false "recordLocalRecOcc" ((PVar "mctx") (PVar "name") (PVar "ev")) (EBlock (DoLet false false (PVar "st") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun") "localAbs")) (DoLet false false (PVar "occs") (EBinOp "::" (ETuple (EVar "ev") (EApp (EApp (EVar "captureScope") (EVar "mctx")) (ELit LUnit)) (EFieldAccess (EVar "mctx") "mcLoc")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EFieldAccess (EVar "st") "lasRecOccs") "value"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "st") "lasRecOccs")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "occs")) (EFieldAccess (EFieldAccess (EVar "st") "lasRecOccs") "value"))))))
(DTypeSig false "inferDictAt" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "EvId") (TyCon "Mono")))))
(DFunDef false "inferDictAt" ((PVar "env") (PVar "name") (PVar "ev")) (EIf (EApp (EVar "isLocalAbsName") (EVar "name")) (EApp (EApp (EApp (EVar "inferLocalDictAt") (EVar "env")) (EVar "name")) (EVar "ev")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "inferGlobalDictAt") (EVar "env")) (EVar "name")) (EVar "ev")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "inferGlobalDictAt" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "EvId") (TyCon "Mono")))))
(DFunDef false "inferGlobalDictAt" ((PVar "env") (PVar "name") (PVar "ev")) (EMatch (EApp (EApp (EVar "lookupVar") (EVar "env")) (EVar "name")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "missedOccurrence") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit (LString "unbound constrained fn"))) (EVar "name"))) (arm (PCon "Some" (PVar "scheme")) () (EBlock (DoLet false false (PVar "inst") (EApp (EApp (EApp (EVar "instantiateValueTracked") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "name")) (EVar "scheme"))) (DoLet false false (PVar "occurrence") (ETuple (EFieldAccess (EVar "inst") "mtiBody") (EFieldAccess (EFieldAccess (EVar "inst") "mtiSubstitution") "misTypeSubst"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "bindingDeclaredAt") (EVar "env")) (EVar "name")) (EVar "inst")) (arm (PCon "Some" (PVar "dc")) () (EApp (EApp (EApp (EApp (EApp (EVar "inferDeclaredDictAt") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "name")) (EVar "ev")) (EVar "dc")) (EVar "occurrence"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "inferDictAtFound") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "name")) (EVar "ev")) (EVar "inst")))))))))
(DTypeSig true "inferGrantedAt" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "EvId") (TyCon "Mono")))))
(DFunDef false "inferGrantedAt" ((PVar "env") (PVar "name") (PVar "ev")) (EBlock (DoLet false false (PVar "st") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph") "graphRun") "grants")) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "st") "gsLastInst")) (EVar "None"))) (DoLet false false (PVar "t") (EIf (EApp (EApp (EVar "isGrantOnlyEv") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (EVar "ev")) (EApp (EApp (EApp (EVar "inferVarId") (EVar "env")) (EVar "name")) (EApp (EApp (EVar "grantOnlyBindingId") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "name"))) (EApp (EApp (EApp (EVar "inferDictAt") (EVar "env")) (EVar "name")) (EVar "ev")))) (DoExpr (EMatch (EFieldAccess (EFieldAccess (EVar "st") "gsLastInst") "value") (arm (PCon "Some" (PTuple (PVar "scheme") (PVar "subst") (PVar "rows"))) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recordGrantOcc") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "name")) (EVar "ev")) (EVar "scheme")) (EVar "subst")) (EVar "rows"))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (EVar "t"))))
(DTypeSig true "recordOccurrenceFileBound" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyCon "Unit"))))))
(DFunDef false "recordOccurrenceFileBound" ((PVar "env") (PVar "e") (PVar "x") (PVar "ty")) (EApp (EApp (EVar "each") (ELam ((PCon "Forall" PWild PWild PWild PWild PWild (PVar "body"))) (EApp (EApp (EApp (EApp (EVar "recordInstanceFileBound") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "e")) (EVar "body")) (EVar "ty")))) (EApp (EApp (EApp (EVar "occurrenceSchemes") (EVar "env")) (EApp (EVar "stripLocE") (EVar "e"))) (EVar "x"))))
(DTypeSig false "occurrenceSchemes" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Scheme"))))))
(DFunDef false "occurrenceSchemes" ((PVar "env") (PCon "ERef" PWild (PCon "Global" (PAs "i" (PCon "Ident" (PCon "NsCtor") PWild PWild)))) (PVar "x")) (EApp (EVar "somes") (EListLit (EApp (EApp (EApp (EVar "spLookup") (EApp (EVar "Some") (EVar "i"))) (EVar "x")) (EFieldAccess (EVar "env") "teCtors")))))
(DFunDef false "occurrenceSchemes" ((PVar "env") PWild (PVar "x")) (EBlock (DoLet false false (PVar "own") (EApp (EApp (EVar "map") (ELam ((PVar "v")) (EFieldAccess (EVar "v") "vsScheme"))) (EApp (EApp (EVar "standaloneValueBinding") (EVar "env")) (EVar "x")))) (DoExpr (EApp (EVar "somes") (EListLit (EVar "own") (EApp (EApp (EVar "lookupVar") (EVar "env")) (EVar "x")))))))
(DTypeSig true "inferVar" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyCon "Mono"))))
(DFunDef false "inferVar" ((PVar "env") (PVar "x")) (EApp (EApp (EApp (EVar "inferVarId") (EVar "env")) (EVar "x")) (ELit (LInt 0))))
(DTypeSig false "inferVarId" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Mono")))))
(DFunDef false "inferVarId" ((PVar "env") (PVar "x") (PVar "id")) (EMatch (EApp (EApp (EVar "maybeStandaloneValueMono") (EVar "env")) (EVar "x")) (arm (PCon "Some" (PVar "m")) () (EVar "m")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "inferVarPlainId") (EVar "env")) (EVar "x")) (EVar "id")))))
(DTypeSig true "inferRef" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "NameRef") (TyCon "Mono")))))
(DFunDef false "inferRef" ((PVar "env") (PVar "x") (PCon "Global" (PAs "i" (PCon "Ident" (PCon "NsCtor") PWild PWild)))) (EMatch (EApp (EApp (EApp (EVar "spLookup") (EApp (EVar "Some") (EVar "i"))) (EVar "x")) (EFieldAccess (EVar "env") "teCtors")) (arm (PCon "Some" (PVar "s")) () (EApp (EApp (EApp (EApp (EVar "inferVarSchemeId") (EVar "env")) (EVar "x")) (ELit (LInt 0))) (EVar "s"))) (arm (PCon "None") () (EApp (EApp (EVar "unboundVarFresh") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "x")))))
(DFunDef false "inferRef" ((PVar "env") (PVar "x") (PVar "r")) (EApp (EApp (EApp (EVar "inferVarId") (EVar "env")) (EVar "x")) (EApp (EApp (EApp (EVar "refBindingId") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "x")) (EVar "r"))))
(DTypeSig false "inferVarPlainId" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Mono")))))
(DFunDef false "inferVarPlainId" ((PVar "env") (PVar "x") (PVar "id")) (EMatch (EApp (EApp (EVar "lookupBinding") (EVar "env")) (EVar "x")) (arm (PCon "Some" (PVar "b")) () (EApp (EApp (EApp (EApp (EVar "inferVarBindingId") (EVar "env")) (EVar "x")) (EVar "id")) (EVar "b"))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "lookupVar") (EVar "env")) (EVar "x")) (arm (PCon "Some" (PVar "s")) () (EApp (EApp (EApp (EApp (EVar "inferVarSchemeId") (EVar "env")) (EVar "x")) (EVar "id")) (EVar "s"))) (arm (PCon "None") () (EApp (EApp (EVar "unboundVarFresh") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "x")))))))
(DTypeSig false "inferVarBindingId" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "EnvBinding") (TyCon "Mono"))))))
(DFunDef false "inferVarBindingId" ((PVar "env") (PVar "x") (PVar "id") (PVar "b")) (EBlock (DoLet false false (PVar "s") (EFieldAccess (EFieldAccess (EVar "b") "ebValue") "vsScheme")) (DoLet false false (PVar "inst") (EApp (EApp (EApp (EApp (EApp (EVar "instantiateVarTrackedDeclared") (EVar "env")) (EVar "x")) (EVar "id")) (EVar "s")) (EFieldAccess (EFieldAccess (EVar "b") "ebValue") "vsDeclared"))) (DoExpr (EMatch (EFieldAccess (EVar "b") "ebMethodRow") (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recordMethodObligationOwned") (EVar "env")) (EVar "x")) (EVar "s")) (EFieldAccess (EVar "inst") "mtiBody")) (EFieldAccess (EVar "inst") "mtiSubstitution")) (EVar "None"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recordMethodObligationGuarded") (EVar "env")) (EVar "x")) (EVar "s")) (EFieldAccess (EVar "inst") "mtiBody")) (EFieldAccess (EVar "inst") "mtiSubstitution")) (EApp (EApp (EVar "methodOmittedVars") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "x"))))))))
(DTypeSig false "inferVarSchemeId" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Scheme") (TyCon "Mono"))))))
(DFunDef false "inferVarSchemeId" ((PVar "env") (PVar "x") (PVar "id") (PVar "s")) (EMatch (EApp (EApp (EVar "lookupMethodRow") (EVar "env")) (EVar "x")) (arm (PCon "Some" PWild) () (EBlock (DoLet false false (PVar "inst") (EApp (EApp (EApp (EApp (EVar "instantiateVarTrackedWithSubst") (EVar "env")) (EVar "x")) (EVar "id")) (EVar "s"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recordMethodObligationOwned") (EVar "env")) (EVar "x")) (EVar "s")) (EFieldAccess (EVar "inst") "mtiBody")) (EFieldAccess (EVar "inst") "mtiSubstitution")) (EVar "None"))))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "inst") (EApp (EApp (EApp (EApp (EVar "instantiateVarTrackedWithSubst") (EVar "env")) (EVar "x")) (EVar "id")) (EVar "s"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recordMethodObligationGuarded") (EVar "env")) (EVar "x")) (EVar "s")) (EFieldAccess (EVar "inst") "mtiBody")) (EFieldAccess (EVar "inst") "mtiSubstitution")) (EApp (EApp (EVar "methodOmittedVars") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "x"))))))))
# MARK
(DUse false (UseGroup ("types" "tc_term_env") ((mem "lookupBinding" false) (mem "lookupMethodRow" false) (mem "lookupVar" false))))
(DUse false (UseGroup ("types" "tc_scheme") ((mem "instantiateValueTracked" false))))
(DUse false (UseGroup ("types" "tc_solve") ((mem "isLocalAbsName" false) (mem "pushLocalDictApp" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "refBindingId" false) (mem "TcEnv" true) (mem "ModuleCtx" false))))
(DUse false (UseGroup ("types" "tc_grants") ((mem "grantOnlyBindingId" false) (mem "recordGrantOcc" false) (mem "recordInstanceFileBound" false))))
(DUse false (UseGroup ("types" "tc_shadow") ((mem "standaloneValueBinding" false))))
(DUse false (UseGroup ("types" "tc_recording") ((mem "captureScope" false))))
(DUse false (UseGroup ("types" "tc_occurrence") ((mem "bindingDeclaredAt" false) (mem "inferDeclaredDictAt" false) (mem "inferDictAtFound" false) (mem "instantiateVarTrackedDeclared" false) (mem "instantiateVarTrackedWithSubst" false) (mem "isGrantOnlyEv" false) (mem "maybeStandaloneValueMono" false) (mem "methodOmittedVars" false) (mem "recordMethodObligationGuarded" false) (mem "recordMethodObligationOwned" false) (mem "missedOccurrence" false) (mem "unboundVarFresh" false))))
(DUse false (UseGroup ("types" "tc_bindings") ((mem "EnvBinding" true))))
(DUse false (UseGroup ("types" "registry") ((mem "spLookup" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "stripLocE" false) (mem "EvId" true) (mem "Expr" true) (mem "Ident" true) (mem "NameRef" true) (mem "Ns" true))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" true) (mem "Scheme" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("list") ((mem "somes" false))))
(DTypeSig false "inferLocalDictAt" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "EvId") (TyCon "Mono")))))
(DFunDef false "inferLocalDictAt" ((PVar "env") (PVar "name") (PVar "ev")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph") "graphRun") "localAbs") "lasBinders") "value")) (arm (PCon "Some" (PCon "Some" (PVar "la"))) () (EMatch (EApp (EApp (EVar "lookupVar") (EVar "env")) (EVar "name")) (arm (PCon "Some" (PVar "s")) () (EBlock (DoLet false false (PVar "inst") (EApp (EApp (EApp (EApp (EVar "instantiateVarTrackedWithSubst") (EVar "env")) (EVar "name")) (ELit (LInt 0))) (EVar "s"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "pushLocalDictApp") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "name")) (EVar "ev")) (EVar "la")) (EFieldAccess (EVar "inst") "mtiSubstitution")) (EApp (EApp (EVar "captureScope") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit LUnit))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcLoc")) (EFieldAccess (EVar "inst") "mtiBody"))) (DoExpr (EFieldAccess (EVar "inst") "mtiBody")))) (arm (PCon "None") () (EApp (EApp (EVar "unboundVarFresh") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "name"))))) (arm (PCon "Some" (PCon "None")) () (EApp (EApp (EApp (EVar "inferVarId") (EVar "env")) (EVar "name")) (ELit (LInt 0)))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EApp (EVar "recordLocalRecOcc") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "name")) (EVar "ev"))) (DoExpr (EApp (EApp (EApp (EVar "inferVarId") (EVar "env")) (EVar "name")) (ELit (LInt 0))))))))
(DTypeSig false "recordLocalRecOcc" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "EvId") (TyCon "Unit")))))
(DFunDef false "recordLocalRecOcc" ((PVar "mctx") (PVar "name") (PVar "ev")) (EBlock (DoLet false false (PVar "st") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun") "localAbs")) (DoLet false false (PVar "occs") (EBinOp "::" (ETuple (EVar "ev") (EApp (EApp (EVar "captureScope") (EVar "mctx")) (ELit LUnit)) (EFieldAccess (EVar "mctx") "mcLoc")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EFieldAccess (EVar "st") "lasRecOccs") "value"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "st") "lasRecOccs")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "occs")) (EFieldAccess (EFieldAccess (EVar "st") "lasRecOccs") "value"))))))
(DTypeSig false "inferDictAt" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "EvId") (TyCon "Mono")))))
(DFunDef false "inferDictAt" ((PVar "env") (PVar "name") (PVar "ev")) (EIf (EApp (EVar "isLocalAbsName") (EVar "name")) (EApp (EApp (EApp (EVar "inferLocalDictAt") (EVar "env")) (EVar "name")) (EVar "ev")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "inferGlobalDictAt") (EVar "env")) (EVar "name")) (EVar "ev")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "inferGlobalDictAt" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "EvId") (TyCon "Mono")))))
(DFunDef false "inferGlobalDictAt" ((PVar "env") (PVar "name") (PVar "ev")) (EMatch (EApp (EApp (EVar "lookupVar") (EVar "env")) (EVar "name")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "missedOccurrence") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (ELit (LString "unbound constrained fn"))) (EVar "name"))) (arm (PCon "Some" (PVar "scheme")) () (EBlock (DoLet false false (PVar "inst") (EApp (EApp (EApp (EVar "instantiateValueTracked") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "name")) (EVar "scheme"))) (DoLet false false (PVar "occurrence") (ETuple (EFieldAccess (EVar "inst") "mtiBody") (EFieldAccess (EFieldAccess (EVar "inst") "mtiSubstitution") "misTypeSubst"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "bindingDeclaredAt") (EVar "env")) (EVar "name")) (EVar "inst")) (arm (PCon "Some" (PVar "dc")) () (EApp (EApp (EApp (EApp (EApp (EVar "inferDeclaredDictAt") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "name")) (EVar "ev")) (EVar "dc")) (EVar "occurrence"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "inferDictAtFound") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "name")) (EVar "ev")) (EVar "inst")))))))))
(DTypeSig true "inferGrantedAt" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "EvId") (TyCon "Mono")))))
(DFunDef false "inferGrantedAt" ((PVar "env") (PVar "name") (PVar "ev")) (EBlock (DoLet false false (PVar "st") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph") "graphRun") "grants")) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "st") "gsLastInst")) (EVar "None"))) (DoLet false false (PVar "t") (EIf (EApp (EApp (EVar "isGrantOnlyEv") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule") "mcGraph")) (EVar "ev")) (EApp (EApp (EApp (EVar "inferVarId") (EVar "env")) (EVar "name")) (EApp (EApp (EVar "grantOnlyBindingId") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "name"))) (EApp (EApp (EApp (EVar "inferDictAt") (EVar "env")) (EVar "name")) (EVar "ev")))) (DoExpr (EMatch (EFieldAccess (EFieldAccess (EVar "st") "gsLastInst") "value") (arm (PCon "Some" (PTuple (PVar "scheme") (PVar "subst") (PVar "rows"))) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recordGrantOcc") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "name")) (EVar "ev")) (EVar "scheme")) (EVar "subst")) (EVar "rows"))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (EVar "t"))))
(DTypeSig true "recordOccurrenceFileBound" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyCon "Unit"))))))
(DFunDef false "recordOccurrenceFileBound" ((PVar "env") (PVar "e") (PVar "x") (PVar "ty")) (EApp (EApp (EDictApp "each") (ELam ((PCon "Forall" PWild PWild PWild PWild PWild (PVar "body"))) (EApp (EApp (EApp (EApp (EVar "recordInstanceFileBound") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "e")) (EVar "body")) (EVar "ty")))) (EApp (EApp (EApp (EVar "occurrenceSchemes") (EVar "env")) (EApp (EVar "stripLocE") (EVar "e"))) (EVar "x"))))
(DTypeSig false "occurrenceSchemes" (TyFun (TyCon "TcEnv") (TyFun (TyCon "Expr") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Scheme"))))))
(DFunDef false "occurrenceSchemes" ((PVar "env") (PCon "ERef" PWild (PCon "Global" (PAs "i" (PCon "Ident" (PCon "NsCtor") PWild PWild)))) (PVar "x")) (EApp (EVar "somes") (EListLit (EApp (EApp (EApp (EVar "spLookup") (EApp (EVar "Some") (EVar "i"))) (EVar "x")) (EFieldAccess (EVar "env") "teCtors")))))
(DFunDef false "occurrenceSchemes" ((PVar "env") PWild (PVar "x")) (EBlock (DoLet false false (PVar "own") (EApp (EApp (EMethodRef "map") (ELam ((PVar "v")) (EFieldAccess (EVar "v") "vsScheme"))) (EApp (EApp (EVar "standaloneValueBinding") (EVar "env")) (EVar "x")))) (DoExpr (EApp (EVar "somes") (EListLit (EVar "own") (EApp (EApp (EVar "lookupVar") (EVar "env")) (EVar "x")))))))
(DTypeSig true "inferVar" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyCon "Mono"))))
(DFunDef false "inferVar" ((PVar "env") (PVar "x")) (EApp (EApp (EApp (EVar "inferVarId") (EVar "env")) (EVar "x")) (ELit (LInt 0))))
(DTypeSig false "inferVarId" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Mono")))))
(DFunDef false "inferVarId" ((PVar "env") (PVar "x") (PVar "id")) (EMatch (EApp (EApp (EVar "maybeStandaloneValueMono") (EVar "env")) (EVar "x")) (arm (PCon "Some" (PVar "m")) () (EVar "m")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "inferVarPlainId") (EVar "env")) (EVar "x")) (EVar "id")))))
(DTypeSig true "inferRef" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "NameRef") (TyCon "Mono")))))
(DFunDef false "inferRef" ((PVar "env") (PVar "x") (PCon "Global" (PAs "i" (PCon "Ident" (PCon "NsCtor") PWild PWild)))) (EMatch (EApp (EApp (EApp (EVar "spLookup") (EApp (EVar "Some") (EVar "i"))) (EVar "x")) (EFieldAccess (EVar "env") "teCtors")) (arm (PCon "Some" (PVar "s")) () (EApp (EApp (EApp (EApp (EVar "inferVarSchemeId") (EVar "env")) (EVar "x")) (ELit (LInt 0))) (EVar "s"))) (arm (PCon "None") () (EApp (EApp (EVar "unboundVarFresh") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "x")))))
(DFunDef false "inferRef" ((PVar "env") (PVar "x") (PVar "r")) (EApp (EApp (EApp (EVar "inferVarId") (EVar "env")) (EVar "x")) (EApp (EApp (EApp (EVar "refBindingId") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "x")) (EVar "r"))))
(DTypeSig false "inferVarPlainId" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Mono")))))
(DFunDef false "inferVarPlainId" ((PVar "env") (PVar "x") (PVar "id")) (EMatch (EApp (EApp (EVar "lookupBinding") (EVar "env")) (EVar "x")) (arm (PCon "Some" (PVar "b")) () (EApp (EApp (EApp (EApp (EVar "inferVarBindingId") (EVar "env")) (EVar "x")) (EVar "id")) (EVar "b"))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "lookupVar") (EVar "env")) (EVar "x")) (arm (PCon "Some" (PVar "s")) () (EApp (EApp (EApp (EApp (EVar "inferVarSchemeId") (EVar "env")) (EVar "x")) (EVar "id")) (EVar "s"))) (arm (PCon "None") () (EApp (EApp (EVar "unboundVarFresh") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "x")))))))
(DTypeSig false "inferVarBindingId" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "EnvBinding") (TyCon "Mono"))))))
(DFunDef false "inferVarBindingId" ((PVar "env") (PVar "x") (PVar "id") (PVar "b")) (EBlock (DoLet false false (PVar "s") (EFieldAccess (EFieldAccess (EVar "b") "ebValue") "vsScheme")) (DoLet false false (PVar "inst") (EApp (EApp (EApp (EApp (EApp (EVar "instantiateVarTrackedDeclared") (EVar "env")) (EVar "x")) (EVar "id")) (EVar "s")) (EFieldAccess (EFieldAccess (EVar "b") "ebValue") "vsDeclared"))) (DoExpr (EMatch (EFieldAccess (EVar "b") "ebMethodRow") (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recordMethodObligationOwned") (EVar "env")) (EVar "x")) (EVar "s")) (EFieldAccess (EVar "inst") "mtiBody")) (EFieldAccess (EVar "inst") "mtiSubstitution")) (EVar "None"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recordMethodObligationGuarded") (EVar "env")) (EVar "x")) (EVar "s")) (EFieldAccess (EVar "inst") "mtiBody")) (EFieldAccess (EVar "inst") "mtiSubstitution")) (EApp (EApp (EVar "methodOmittedVars") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "x"))))))))
(DTypeSig false "inferVarSchemeId" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Scheme") (TyCon "Mono"))))))
(DFunDef false "inferVarSchemeId" ((PVar "env") (PVar "x") (PVar "id") (PVar "s")) (EMatch (EApp (EApp (EVar "lookupMethodRow") (EVar "env")) (EVar "x")) (arm (PCon "Some" PWild) () (EBlock (DoLet false false (PVar "inst") (EApp (EApp (EApp (EApp (EVar "instantiateVarTrackedWithSubst") (EVar "env")) (EVar "x")) (EVar "id")) (EVar "s"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recordMethodObligationOwned") (EVar "env")) (EVar "x")) (EVar "s")) (EFieldAccess (EVar "inst") "mtiBody")) (EFieldAccess (EVar "inst") "mtiSubstitution")) (EVar "None"))))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "inst") (EApp (EApp (EApp (EApp (EVar "instantiateVarTrackedWithSubst") (EVar "env")) (EVar "x")) (EVar "id")) (EVar "s"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recordMethodObligationGuarded") (EVar "env")) (EVar "x")) (EVar "s")) (EFieldAccess (EVar "inst") "mtiBody")) (EFieldAccess (EVar "inst") "mtiSubstitution")) (EApp (EApp (EVar "methodOmittedVars") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (EVar "x"))))))))
