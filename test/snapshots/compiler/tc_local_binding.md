# META
source_lines=352
stages=DESUGAR,MARK
# SOURCE
-- A local binding's dictionary scope: opened before its right side is inferred, closed after,
-- with the scheme and the abstraction context the binding takes recorded.
--
-- Closure rule: this module may not import `types.typecheck`, nor `tc_infer` or any `tc_*`
-- module after it in the family list of `test/arch_boundaries_test.mdk`.

import types.tc_effects.{
  declaredEffects, declaredEffectsOpen, declaredEffectTail, registerLocalAbsIf
}
import types.tc_authority_report.{reportAuthorityPast}
import types.tc_decls_alias.{signatureSpine}
import types.tc_diag.{pushTypeErrorAt}
import types.tc_diag_text.{effectInclusionMsg, renderDeclaredRow}
import frontend.desugar.{exprSpanLoc}
import support.util.{anyList, filterList, isEmptyL, isNonEmptyL, joinWith}
import types.tc_unify_rows.{atomsEscape}
import types.effect_authority.{
  Authority(..), authIsTop, authTop, authVars, authvarDomain, authvarId,
  authvarName, plainBinder
}
import types.tc_vars.{freshAuthvarRanged}
import types.tc_grants.{isLambda}
import types.effect_rows.{
  Atom, EffRow(..), atomAuth, atomKey, findAtom, rowFlat
}
import support.diag_codes.{DiagCode(..)}
import types.tc_term_env.{lookupVar}
import types.tc_solve.{isLocalAbsName}
import types.tc_signatures.{declareRigidVars}
import types.tc_solve_check.{localAbsSlots, refuseUnanswerable}
import types.tc_types.{TcEnv(..), GraphCtx, ModuleCtx}
import types.tc_recording.{openScope, captureScope, closeScope}
import types.tc_groups.{
  GoalMarks(..), goalMarks, genLocalBinding, residualsOf, deferQuantified,
  recordSchemeContext, refuseOpenedContext, inferredContext, liveGoalsSince
}
import types.tc_state.{currentScopeStore, wLive}
import types.tc_goal_preds.{liveCallObls}
import types.tc_mono.{qualifierAuthIds, schemeIds}
import types.tc_pat.{recordLocalBind}
import map.{Map}
import map as IdMap
import types.tc_decls_types.{atomsOfWritten, namedAtomBinder}
import list.{findMap}
import frontend.ast.{
  BinderId, EffAtomTy, Expr(..), LetBind(..), Loc, Ty(..), orElseLoc
}
import types.repr.{AuthResidual, Mono(..), Scheme(..), VecObl, normalize}
import types.scopes.{ScopeOwner(..)}
import support.ordmap.{
  omEmpty,
}
import types.evidence.{ScopeId(..)}
import types.module_interface.{forgetLocalRows}
import types.scopes as Scopes

-- Forget what a previous inference of the same binder left, before any member of
-- its group is inferred (a group member's body records its siblings' uses): an
-- earlier inference in this drive, or a check of the module id in an earlier one.
export
forgetLocalAbs : GraphCtx -> String -> Unit
forgetLocalAbs gctx name =
  forgetLocalRows gctx.graphRun.localAbs gctx.graphRun.grants name

-- Enter a candidate local binder's own scope before its right-hand side is
-- inferred.
export
openLocalScope : ModuleCtx -> String -> ScopeId
openLocalScope mctx name =
  let parent = captureScope mctx ()
  let sid =
    Scopes.freshScope
      (currentScopeStore mctx.mcGraph ())
      (Some parent)
      mctx.mcCells.currentLevel.value
      (Scopes.scopeFrame (currentScopeStore mctx.mcGraph ()) parent).sfModuleId
      (LocalBindingOwner name)
  openScope mctx sid
  sid

-- The candidate local's scope, opened when the binder is a candidate.
openLocalScopeIf : ModuleCtx -> String -> Option ScopeId
openLocalScopeIf mctx name
  | isLocalAbsName name =
    forgetLocalAbs mctx.mcGraph name
    Some (openLocalScope mctx name)
  | otherwise = None

export
closeLocalScope : ModuleCtx -> Option ScopeId -> Unit
closeLocalScope mctx (Some _) = closeScope mctx ()
closeLocalScope _mctx None = ()

-- A local binding while its right-hand side is inferred: the windows as they stood when it
-- opened, and its scope, when the binder is a candidate for dictionary abstraction.
public export data OpenLocal = OpenLocal {
  olMarks : GoalMarks,
  olScope : Option ScopeId,
}

-- The caller has entered the binding's level.
export
openLocalBinding : ModuleCtx -> String -> OpenLocal
openLocalBinding mctx name =
  let marks = goalMarks mctx
  OpenLocal { olMarks = marks, olScope = openLocalScopeIf mctx name }

-- [residuals], the relations a local function keeps over the authorities it
-- generalizes, less those its written type denies, which are reported.  A residual
-- bounds an authority the caller chooses from below where the body reaches what is
-- outside it: an unsigned function may keep one, and a written type says there is
-- none (EFFECTS-SEMANTICS §5.1).  One that bounds the authority from above is held
-- at each use.  An authority the body made the whole label's is past the written one
-- as well, and leaves no residual.
--
-- A label the body performs inside a row variable of the written type is reported
-- too, as a signature's is.  A variable that meets one of the enclosing binder's is
-- that binder's, and holds no label.
heldToWritten : TcEnv ->
  String ->
  Expr ->
  Mono ->
  List AuthResidual ->
  List AuthResidual
heldToWritten env name rhs mono residuals = match writtenFunction rhs
  None => residuals
  Some ty =>
    let mctx = env.teDyn.dcModule
    let spine = signatureSpine mctx ty
    let at = orElseLoc (exprSpanLoc rhs) mctx.mcLoc
    let chosen = qualifierAuthIds mono Map.empty
    let isChosen cell =
      isSome (authvarName cell) && IdMap.has (authvarId cell) chosen
    let denied residual =
      not residual.arExact && anyList isChosen (authVars residual.arUpper)
    let past =
      map
        (residual => (residual.arLower, residual.arUpper))
        (filterList denied residuals)
    each
      ((lower, upper) =>
        reportAuthorityPast mctx at name None None lower upper None)
      (past ++ widenedAuthorities mctx spine mono)
    refusePastWrittenRow mctx at name spine mono
    filterList (residual => not (denied residual)) residuals

-- [residuals] with those of the member [index] of a local group, its name, its
-- right-hand side and its type, held to the type it is written under.
export
heldMember : TcEnv ->
  Map Int (List AuthResidual) ->
  Int ->
  (String, Expr, Mono) ->
  Map Int (List AuthResidual)
heldMember env residuals index (name, rhs, mono) =
  IdMap.insert
    index
    (heldToWritten env name rhs mono (residualsOf index residuals))
    residuals

-- The type a local function is written under, `let f : T = x => …`.
writtenFunction : Expr -> Option Ty
writtenFunction (ELoc _ e) = writtenFunction e
writtenFunction (EAnnot e ty) = if isLambda e then Some ty else None
writtenFunction _ = None

-- The authorities the written type [spine] names and the type [mono] inferred for it
-- has as the whole label's: each with the authority written.  One that is the index of
-- an argument, `H p`, is read where the result's row names it.
widenedAuthorities : ModuleCtx -> Ty -> Mono -> List (Authority, Authority)
widenedAuthorities mctx spine mono = match (
  widenedArguments mctx spine mono,
  resultRow spine mono,
)
  ([], Some row) =>
    toList (widenedAtom mctx (writtenRow spine) (fst (rowFlat row)))
  (arguments, _) => arguments

-- The atoms the result of a written type leads with.
writtenRow : Ty -> List EffAtomTy
writtenRow (TyFun _ ret) = writtenRow ret
writtenRow (TyConstrained _ t) = writtenRow t
writtenRow (TyEffect atoms _ _) = atoms
writtenRow _ = []

-- The first label that [written] holds only under a name and the row [actual] whole.
widenedAtom : ModuleCtx ->
  List EffAtomTy ->
  List Atom ->
  Option (Authority, Authority)
widenedAtom mctx written actual =
  let gctx = mctx.mcGraph
  let isNamed atom = isNonEmptyL (namedAtomBinder gctx atom)
  let unnamed = atomsOfWritten gctx (filterList (isNamed >> not) written)
  let holdsWhole key atoms = match findAtom key atoms
    Some atom => authIsTop (atomAuth atom)
    None => False
  let widened atom = match (
    atomsOfWritten gctx [atom],
    namedAtomBinder gctx atom,
  )
    ([own], (name, domain) :: _) if holdsWhole (atomKey own) actual
      && not (holdsWhole (atomKey own) unnamed) =>
      let binder = Some (plainBinder name)
      Some (authTop domain, AVar (freshAuthvarRanged mctx domain False binder))
    _ => None
  findMap widened written

-- The named arguments of the written type [spine] whose authority the type [mono]
-- inferred for it has as the whole label's: each with the authority written.
widenedArguments : ModuleCtx -> Ty -> Mono -> List (Authority, Authority)
widenedArguments mctx (TyConstrained _ t) mono = widenedArguments mctx t mono
widenedArguments mctx (TyEffect _ _ t) mono = widenedArguments mctx t mono
widenedArguments mctx (TyFun arg ret) mono = match normalize mono
  TFun taken _ result =>
    let rest = widenedArguments mctx ret result
    match (arg, normalize taken)
      (TyNamed name _ _, TQual _ (whole@(AVar cell))) if authIsTop whole =>
        let ranged =
          IdMap.has
            (authvarId cell)
            mctx.mcGraph.graphRun.patternAuthIdsRef.value
        let written =
          freshAuthvarRanged
            mctx
            (authvarDomain cell)
            ranged
            (Some (plainBinder name))
        (whole, AVar written) :: rest
      _ => rest
  _ => []
widenedArguments _mctx _ _ = []

-- The labels the body of [name] performs inside the row variables its written type
-- [spine] leads its result with, where the caller chooses them.
refusePastWrittenRow : ModuleCtx -> Option Loc -> String -> Ty -> Mono -> Unit
refusePastWrittenRow mctx at name spine mono
  | declaredEffectsOpen mctx spine = ()
  | otherwise = match (declaredEffectTail spine, resultRow spine mono)
    ([], _) | (_, None) => ()
    (tails, Some row) =>
      let declared = declaredEffects mctx.mcGraph spine
      let past = atomsEscape mctx.mcGraph (fst (rowFlat row)) declared
      let written =
        if isEmptyL declared then
          joinWith " | " tails
        else
          renderDeclaredRow declared tails
      if isNonEmptyL past then
        pushTypeErrorAt
          mctx
          TEffectLaunder
          at
          (effectInclusionMsg name past [written, written])

-- The row of the arrow whose result [spine] leads with its first written row.
resultRow : Ty -> Mono -> Option EffRow
resultRow (TyConstrained _ t) mono = resultRow t mono
resultRow (TyFun _ ret) mono = match (ret, normalize mono)
  (TyEffect _ _ _, TFun _ row _) => Some row
  (_, TFun _ _ result) => resultRow ret result
  _ => None
resultRow _ _ = None

-- The scheme of the local [x], whose right-hand side has the type [t], once its scope and
-- its level are closed.  Records the context it generalized under, its hover type and its
-- dictionary abstraction.
export
generalizeLocal : TcEnv ->
  OpenLocal ->
  (String, Option Loc, BinderId) ->
  Map Int (List AuthResidual) ->
  Bool ->
  Mono ->
  Scheme
generalizeLocal env local (x, loc, bid) residuals isValue t =
  let mctx = env.teDyn.dcModule
  let marks = local.olMarks
  let sch = genLocalBinding env.teDyn marks (residualsOf 0 residuals) isValue t
  let context = registerLocalScheme mctx x sch marks
  recordLocalBind mctx x loc bid t context
  registerLocalAbsIf
    mctx
    x
    local.olScope
    sch
    (localAbsSlots mctx marks.gmObls marks.gmCalls)
  sch

-- Register the obligations of a local binding's scheme as `processSCC` does a top-level
-- member's, so that a use poses them at its own instantiation (DICT-SEMANTICS section 4.1).
-- Without them `let f = hh`, for `hh : Num x => x -> x`, leaves the obligation on a variable
-- generalization has orphaned: defaulting satisfies it, and `f x` is accepted with no
-- instance.  Obligations are keyed by the scheme's own quantified ids, so two bodies may
-- use one name.
--
-- A local binding whose scheme keeps class predicates is dictionary-abstracted
-- (`registerLocalAbs`): each use applies it to dictionaries solved at the use, so its
-- constrained vars generalize and defer exactly as described above.
-- Returns the context the binder generalized under.
registerLocalScheme : ModuleCtx -> String -> Scheme -> GoalMarks -> List VecObl
registerLocalScheme mctx x sch marks =
  refuseUnanswerable mctx [sch] (liveGoalsSince mctx marks)
  declareQuantified mctx sch
  -- Obligations registered universally; do not gate to IMPL/DEFAULT
  -- bodies only. See docs/spec/DICT-SEMANTICS.md § "4.1 `gen` at a local binder".
  let addedObls = wLive mctx mctx.mcCells.implObls marks.gmObls
  let callOblsDelta = liveCallObls mctx marks.gmCalls
  -- The dict-slot's forwarded obligation is ALREADY in callOblsDelta as the
  -- mirroring PCallSlot obligation recorded at inferDictAtFound (recordCallObligations,
  -- beside pushDictApp), reaching `inferredContext` with the other call obligations;
  -- re-deriving it would be a redundant second source.
  let context =
    registerLocalContext
      mctx
      x
      sch
      (inferredContext mctx callOblsDelta addedObls)
  refuseOpenedContext mctx callOblsDelta addedObls context
  context

-- Defer a local binding's quantified variables, and keep and return the context
-- its scheme generalized under, which [contextOver] gives for its variables.
export
registerLocalContext : ModuleCtx ->
  String ->
  Scheme ->
  (List Int -> List VecObl) ->
  List VecObl
registerLocalContext mctx x sch contextOver =
  deferQuantified mctx sch
  let context = contextOver (schemeIds sch)
  recordSchemeContext mctx omEmpty x context
  context

-- A generalized local's quantified variables are its uses' to choose, as a
-- signature's are its callers' (DICT-SEMANTICS §3), so they are declared before
-- its context is read off its goals: an instance that answers a goal only by
-- binding one does not discharge it, the goal stays in the scheme, and each use
-- poses it at its own instantiation to the binder enclosing that use.
export
declareQuantified : ModuleCtx -> Scheme -> Unit
declareQuantified mctx sch =
  declareRigidVars mctx (map intToString (schemeIds sch))

-- the generalized (name, scheme) pairs of a just-closed local group
export
groupSchemesOf : TcEnv -> List LetBind -> List (String, Scheme)
groupSchemesOf _env [] = []
groupSchemesOf genv ((LetBind name _ _ _) :: rest) = match lookupVar genv name
  Some sch => (name, sch) :: groupSchemesOf genv rest
  None => groupSchemesOf genv rest
# DESUGAR
(DUse false (UseGroup ("types" "tc_effects") ((mem "declaredEffects" false) (mem "declaredEffectsOpen" false) (mem "declaredEffectTail" false) (mem "registerLocalAbsIf" false))))
(DUse false (UseGroup ("types" "tc_authority_report") ((mem "reportAuthorityPast" false))))
(DUse false (UseGroup ("types" "tc_decls_alias") ((mem "signatureSpine" false))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "pushTypeErrorAt" false))))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "effectInclusionMsg" false) (mem "renderDeclaredRow" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "exprSpanLoc" false))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "filterList" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false) (mem "joinWith" false))))
(DUse false (UseGroup ("types" "tc_unify_rows") ((mem "atomsEscape" false))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "Authority" true) (mem "authIsTop" false) (mem "authTop" false) (mem "authVars" false) (mem "authvarDomain" false) (mem "authvarId" false) (mem "authvarName" false) (mem "plainBinder" false))))
(DUse false (UseGroup ("types" "tc_vars") ((mem "freshAuthvarRanged" false))))
(DUse false (UseGroup ("types" "tc_grants") ((mem "isLambda" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "Atom" false) (mem "EffRow" true) (mem "atomAuth" false) (mem "atomKey" false) (mem "findAtom" false) (mem "rowFlat" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("types" "tc_term_env") ((mem "lookupVar" false))))
(DUse false (UseGroup ("types" "tc_solve") ((mem "isLocalAbsName" false))))
(DUse false (UseGroup ("types" "tc_signatures") ((mem "declareRigidVars" false))))
(DUse false (UseGroup ("types" "tc_solve_check") ((mem "localAbsSlots" false) (mem "refuseUnanswerable" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "TcEnv" true) (mem "GraphCtx" false) (mem "ModuleCtx" false))))
(DUse false (UseGroup ("types" "tc_recording") ((mem "openScope" false) (mem "captureScope" false) (mem "closeScope" false))))
(DUse false (UseGroup ("types" "tc_groups") ((mem "GoalMarks" true) (mem "goalMarks" false) (mem "genLocalBinding" false) (mem "residualsOf" false) (mem "deferQuantified" false) (mem "recordSchemeContext" false) (mem "refuseOpenedContext" false) (mem "inferredContext" false) (mem "liveGoalsSince" false))))
(DUse false (UseGroup ("types" "tc_state") ((mem "currentScopeStore" false) (mem "wLive" false))))
(DUse false (UseGroup ("types" "tc_goal_preds") ((mem "liveCallObls" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "qualifierAuthIds" false) (mem "schemeIds" false))))
(DUse false (UseGroup ("types" "tc_pat") ((mem "recordLocalBind" false))))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseAlias ("map") "Map"))
(DUse false (UseAlias ("map") "IdMap"))
(DUse false (UseGroup ("types" "tc_decls_types") ((mem "atomsOfWritten" false) (mem "namedAtomBinder" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "BinderId" false) (mem "EffAtomTy" false) (mem "Expr" true) (mem "LetBind" true) (mem "Loc" false) (mem "Ty" true) (mem "orElseLoc" false))))
(DUse false (UseGroup ("types" "repr") ((mem "AuthResidual" false) (mem "Mono" true) (mem "Scheme" true) (mem "VecObl" false) (mem "normalize" false))))
(DUse false (UseGroup ("types" "scopes") ((mem "ScopeOwner" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false))))
(DUse false (UseGroup ("types" "evidence") ((mem "ScopeId" true))))
(DUse false (UseGroup ("types" "module_interface") ((mem "forgetLocalRows" false))))
(DUse false (UseAlias ("types" "scopes") "Scopes"))
(DTypeSig true "forgetLocalAbs" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "forgetLocalAbs" ((PVar "gctx") (PVar "name")) (EApp (EApp (EApp (EVar "forgetLocalRows") (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "localAbs")) (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "grants")) (EVar "name")))
(DTypeSig true "openLocalScope" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyCon "ScopeId"))))
(DFunDef false "openLocalScope" ((PVar "mctx") (PVar "name")) (EBlock (DoLet false false (PVar "parent") (EApp (EApp (EVar "captureScope") (EVar "mctx")) (ELit LUnit))) (DoLet false false (PVar "sid") (EApp (EApp (EApp (EApp (EApp (EVar "Scopes.freshScope") (EApp (EApp (EVar "currentScopeStore") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit))) (EApp (EVar "Some") (EVar "parent"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (EFieldAccess (EApp (EApp (EVar "Scopes.scopeFrame") (EApp (EApp (EVar "currentScopeStore") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit))) (EVar "parent")) "sfModuleId")) (EApp (EVar "LocalBindingOwner") (EVar "name")))) (DoExpr (EApp (EApp (EVar "openScope") (EVar "mctx")) (EVar "sid"))) (DoExpr (EVar "sid"))))
(DTypeSig false "openLocalScopeIf" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "ScopeId")))))
(DFunDef false "openLocalScopeIf" ((PVar "mctx") (PVar "name")) (EIf (EApp (EVar "isLocalAbsName") (EVar "name")) (EBlock (DoExpr (EApp (EApp (EVar "forgetLocalAbs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "name"))) (DoExpr (EApp (EVar "Some") (EApp (EApp (EVar "openLocalScope") (EVar "mctx")) (EVar "name"))))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "closeLocalScope" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "ScopeId")) (TyCon "Unit"))))
(DFunDef false "closeLocalScope" ((PVar "mctx") (PCon "Some" PWild)) (EApp (EApp (EVar "closeScope") (EVar "mctx")) (ELit LUnit)))
(DFunDef false "closeLocalScope" ((PVar "_mctx") (PCon "None")) (ELit LUnit))
(DData Public "OpenLocal" () ((variant "OpenLocal" (ConNamed (field "olMarks" (TyCon "GoalMarks")) (field "olScope" (TyApp (TyCon "Option") (TyCon "ScopeId")))))) ())
(DTypeSig true "openLocalBinding" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyCon "OpenLocal"))))
(DFunDef false "openLocalBinding" ((PVar "mctx") (PVar "name")) (EBlock (DoLet false false (PVar "marks") (EApp (EVar "goalMarks") (EVar "mctx"))) (DoExpr (ERecordCreate "OpenLocal" ((fa "olMarks" (EVar "marks")) (fa "olScope" (EApp (EApp (EVar "openLocalScopeIf") (EVar "mctx")) (EVar "name"))))))))
(DTypeSig false "heldToWritten" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "AuthResidual")) (TyApp (TyCon "List") (TyCon "AuthResidual"))))))))
(DFunDef false "heldToWritten" ((PVar "env") (PVar "name") (PVar "rhs") (PVar "mono") (PVar "residuals")) (EMatch (EApp (EVar "writtenFunction") (EVar "rhs")) (arm (PCon "None") () (EVar "residuals")) (arm (PCon "Some" (PVar "ty")) () (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (DoLet false false (PVar "spine") (EApp (EApp (EVar "signatureSpine") (EVar "mctx")) (EVar "ty"))) (DoLet false false (PVar "at") (EApp (EApp (EVar "orElseLoc") (EApp (EVar "exprSpanLoc") (EVar "rhs"))) (EFieldAccess (EVar "mctx") "mcLoc"))) (DoLet false false (PVar "chosen") (EApp (EApp (EVar "qualifierAuthIds") (EVar "mono")) (EVar "Map.empty"))) (DoLet false true (PVar "isChosen") (ELam ((PVar "cell")) (EBinOp "&&" (EApp (EVar "isSome") (EApp (EVar "authvarName") (EVar "cell"))) (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarId") (EVar "cell"))) (EVar "chosen"))))) (DoLet false true (PVar "denied") (ELam ((PVar "residual")) (EBinOp "&&" (EApp (EVar "not") (EFieldAccess (EVar "residual") "arExact")) (EApp (EApp (EVar "anyList") (EVar "isChosen")) (EApp (EVar "authVars") (EFieldAccess (EVar "residual") "arUpper")))))) (DoLet false false (PVar "past") (EApp (EApp (EVar "map") (ELam ((PVar "residual")) (ETuple (EFieldAccess (EVar "residual") "arLower") (EFieldAccess (EVar "residual") "arUpper")))) (EApp (EApp (EVar "filterList") (EVar "denied")) (EVar "residuals")))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "lower") (PVar "upper"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "reportAuthorityPast") (EVar "mctx")) (EVar "at")) (EVar "name")) (EVar "None")) (EVar "None")) (EVar "lower")) (EVar "upper")) (EVar "None")))) (EBinOp "++" (EVar "past") (EApp (EApp (EApp (EVar "widenedAuthorities") (EVar "mctx")) (EVar "spine")) (EVar "mono"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "refusePastWrittenRow") (EVar "mctx")) (EVar "at")) (EVar "name")) (EVar "spine")) (EVar "mono"))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "residual")) (EApp (EVar "not") (EApp (EVar "denied") (EVar "residual"))))) (EVar "residuals")))))))
(DTypeSig true "heldMember" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "AuthResidual"))) (TyFun (TyCon "Int") (TyFun (TyTuple (TyCon "String") (TyCon "Expr") (TyCon "Mono")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "AuthResidual"))))))))
(DFunDef false "heldMember" ((PVar "env") (PVar "residuals") (PVar "index") (PTuple (PVar "name") (PVar "rhs") (PVar "mono"))) (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "index")) (EApp (EApp (EApp (EApp (EApp (EVar "heldToWritten") (EVar "env")) (EVar "name")) (EVar "rhs")) (EVar "mono")) (EApp (EApp (EVar "residualsOf") (EVar "index")) (EVar "residuals")))) (EVar "residuals")))
(DTypeSig false "writtenFunction" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Ty"))))
(DFunDef false "writtenFunction" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "writtenFunction") (EVar "e")))
(DFunDef false "writtenFunction" ((PCon "EAnnot" (PVar "e") (PVar "ty"))) (EIf (EApp (EVar "isLambda") (EVar "e")) (EApp (EVar "Some") (EVar "ty")) (EVar "None")))
(DFunDef false "writtenFunction" (PWild) (EVar "None"))
(DTypeSig false "widenedAuthorities" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyFun (TyCon "Mono") (TyApp (TyCon "List") (TyTuple (TyCon "Authority") (TyCon "Authority")))))))
(DFunDef false "widenedAuthorities" ((PVar "mctx") (PVar "spine") (PVar "mono")) (EMatch (ETuple (EApp (EApp (EApp (EVar "widenedArguments") (EVar "mctx")) (EVar "spine")) (EVar "mono")) (EApp (EApp (EVar "resultRow") (EVar "spine")) (EVar "mono"))) (arm (PTuple (PList) (PCon "Some" (PVar "row"))) () (EApp (EVar "toList") (EApp (EApp (EApp (EVar "widenedAtom") (EVar "mctx")) (EApp (EVar "writtenRow") (EVar "spine"))) (EApp (EVar "fst") (EApp (EVar "rowFlat") (EVar "row")))))) (arm (PTuple (PVar "arguments") PWild) () (EVar "arguments"))))
(DTypeSig false "writtenRow" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "EffAtomTy"))))
(DFunDef false "writtenRow" ((PCon "TyFun" PWild (PVar "ret"))) (EApp (EVar "writtenRow") (EVar "ret")))
(DFunDef false "writtenRow" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "writtenRow") (EVar "t")))
(DFunDef false "writtenRow" ((PCon "TyEffect" (PVar "atoms") PWild PWild)) (EVar "atoms"))
(DFunDef false "writtenRow" (PWild) (EListLit))
(DTypeSig false "widenedAtom" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "Option") (TyTuple (TyCon "Authority") (TyCon "Authority")))))))
(DFunDef false "widenedAtom" ((PVar "mctx") (PVar "written") (PVar "actual")) (EBlock (DoLet false false (PVar "gctx") (EFieldAccess (EVar "mctx") "mcGraph")) (DoLet false true (PVar "isNamed") (ELam ((PVar "atom")) (EApp (EVar "isNonEmptyL") (EApp (EApp (EVar "namedAtomBinder") (EVar "gctx")) (EVar "atom"))))) (DoLet false false (PVar "unnamed") (EApp (EApp (EVar "atomsOfWritten") (EVar "gctx")) (EApp (EApp (EVar "filterList") (EBinOp ">>" (EVar "isNamed") (EVar "not"))) (EVar "written")))) (DoLet false true (PVar "holdsWhole") (ELam ((PVar "key")) (ELam ((PVar "atoms")) (EMatch (EApp (EApp (EVar "findAtom") (EVar "key")) (EVar "atoms")) (arm (PCon "Some" (PVar "atom")) () (EApp (EVar "authIsTop") (EApp (EVar "atomAuth") (EVar "atom")))) (arm (PCon "None") () (EVar "False")))))) (DoLet false true (PVar "widened") (ELam ((PVar "atom")) (EMatch (ETuple (EApp (EApp (EVar "atomsOfWritten") (EVar "gctx")) (EListLit (EVar "atom"))) (EApp (EApp (EVar "namedAtomBinder") (EVar "gctx")) (EVar "atom"))) (arm (PTuple (PList (PVar "own")) (PCons (PTuple (PVar "name") (PVar "domain")) PWild)) ((GBool (EBinOp "&&" (EApp (EApp (EVar "holdsWhole") (EApp (EVar "atomKey") (EVar "own"))) (EVar "actual")) (EApp (EVar "not") (EApp (EApp (EVar "holdsWhole") (EApp (EVar "atomKey") (EVar "own"))) (EVar "unnamed")))))) (EBlock (DoLet false false (PVar "binder") (EApp (EVar "Some") (EApp (EVar "plainBinder") (EVar "name")))) (DoExpr (EApp (EVar "Some") (ETuple (EApp (EVar "authTop") (EVar "domain")) (EApp (EVar "AVar") (EApp (EApp (EApp (EApp (EVar "freshAuthvarRanged") (EVar "mctx")) (EVar "domain")) (EVar "False")) (EVar "binder")))))))) (arm PWild () (EVar "None"))))) (DoExpr (EApp (EApp (EVar "findMap") (EVar "widened")) (EVar "written")))))
(DTypeSig false "widenedArguments" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyFun (TyCon "Mono") (TyApp (TyCon "List") (TyTuple (TyCon "Authority") (TyCon "Authority")))))))
(DFunDef false "widenedArguments" ((PVar "mctx") (PCon "TyConstrained" PWild (PVar "t")) (PVar "mono")) (EApp (EApp (EApp (EVar "widenedArguments") (EVar "mctx")) (EVar "t")) (EVar "mono")))
(DFunDef false "widenedArguments" ((PVar "mctx") (PCon "TyEffect" PWild PWild (PVar "t")) (PVar "mono")) (EApp (EApp (EApp (EVar "widenedArguments") (EVar "mctx")) (EVar "t")) (EVar "mono")))
(DFunDef false "widenedArguments" ((PVar "mctx") (PCon "TyFun" (PVar "arg") (PVar "ret")) (PVar "mono")) (EMatch (EApp (EVar "normalize") (EVar "mono")) (arm (PCon "TFun" (PVar "taken") PWild (PVar "result")) () (EBlock (DoLet false false (PVar "rest") (EApp (EApp (EApp (EVar "widenedArguments") (EVar "mctx")) (EVar "ret")) (EVar "result"))) (DoExpr (EMatch (ETuple (EVar "arg") (EApp (EVar "normalize") (EVar "taken"))) (arm (PTuple (PCon "TyNamed" (PVar "name") PWild PWild) (PCon "TQual" PWild (PAs "whole" (PCon "AVar" (PVar "cell"))))) ((GBool (EApp (EVar "authIsTop") (EVar "whole")))) (EBlock (DoLet false false (PVar "ranged") (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarId") (EVar "cell"))) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun") "patternAuthIdsRef") "value"))) (DoLet false false (PVar "written") (EApp (EApp (EApp (EApp (EVar "freshAuthvarRanged") (EVar "mctx")) (EApp (EVar "authvarDomain") (EVar "cell"))) (EVar "ranged")) (EApp (EVar "Some") (EApp (EVar "plainBinder") (EVar "name"))))) (DoExpr (EBinOp "::" (ETuple (EVar "whole") (EApp (EVar "AVar") (EVar "written"))) (EVar "rest"))))) (arm PWild () (EVar "rest")))))) (arm PWild () (EListLit))))
(DFunDef false "widenedArguments" ((PVar "_mctx") PWild PWild) (EListLit))
(DTypeSig false "refusePastWrittenRow" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyFun (TyCon "Mono") (TyCon "Unit")))))))
(DFunDef false "refusePastWrittenRow" ((PVar "mctx") (PVar "at") (PVar "name") (PVar "spine") (PVar "mono")) (EIf (EApp (EApp (EVar "declaredEffectsOpen") (EVar "mctx")) (EVar "spine")) (ELit LUnit) (EIf (EVar "otherwise") (EMatch (ETuple (EApp (EVar "declaredEffectTail") (EVar "spine")) (EApp (EApp (EVar "resultRow") (EVar "spine")) (EVar "mono"))) (arm (POr (PTuple (PList) PWild) (PTuple PWild (PCon "None"))) () (ELit LUnit)) (arm (PTuple (PVar "tails") (PCon "Some" (PVar "row"))) () (EBlock (DoLet false false (PVar "declared") (EApp (EApp (EVar "declaredEffects") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "spine"))) (DoLet false false (PVar "past") (EApp (EApp (EApp (EVar "atomsEscape") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EVar "fst") (EApp (EVar "rowFlat") (EVar "row")))) (EVar "declared"))) (DoLet false false (PVar "written") (EIf (EApp (EVar "isEmptyL") (EVar "declared")) (EApp (EApp (EVar "joinWith") (ELit (LString " | "))) (EVar "tails")) (EApp (EApp (EVar "renderDeclaredRow") (EVar "declared")) (EVar "tails")))) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EVar "past")) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EVar "mctx")) (EVar "TEffectLaunder")) (EVar "at")) (EApp (EApp (EApp (EVar "effectInclusionMsg") (EVar "name")) (EVar "past")) (EListLit (EVar "written") (EVar "written")))) (ELit LUnit)))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "resultRow" (TyFun (TyCon "Ty") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "EffRow")))))
(DFunDef false "resultRow" ((PCon "TyConstrained" PWild (PVar "t")) (PVar "mono")) (EApp (EApp (EVar "resultRow") (EVar "t")) (EVar "mono")))
(DFunDef false "resultRow" ((PCon "TyFun" PWild (PVar "ret")) (PVar "mono")) (EMatch (ETuple (EVar "ret") (EApp (EVar "normalize") (EVar "mono"))) (arm (PTuple (PCon "TyEffect" PWild PWild PWild) (PCon "TFun" PWild (PVar "row") PWild)) () (EApp (EVar "Some") (EVar "row"))) (arm (PTuple PWild (PCon "TFun" PWild PWild (PVar "result"))) () (EApp (EApp (EVar "resultRow") (EVar "ret")) (EVar "result"))) (arm PWild () (EVar "None"))))
(DFunDef false "resultRow" (PWild PWild) (EVar "None"))
(DTypeSig true "generalizeLocal" (TyFun (TyCon "TcEnv") (TyFun (TyCon "OpenLocal") (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "BinderId")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "AuthResidual"))) (TyFun (TyCon "Bool") (TyFun (TyCon "Mono") (TyCon "Scheme"))))))))
(DFunDef false "generalizeLocal" ((PVar "env") (PVar "local") (PTuple (PVar "x") (PVar "loc") (PVar "bid")) (PVar "residuals") (PVar "isValue") (PVar "t")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (DoLet false false (PVar "marks") (EFieldAccess (EVar "local") "olMarks")) (DoLet false false (PVar "sch") (EApp (EApp (EApp (EApp (EApp (EVar "genLocalBinding") (EFieldAccess (EVar "env") "teDyn")) (EVar "marks")) (EApp (EApp (EVar "residualsOf") (ELit (LInt 0))) (EVar "residuals"))) (EVar "isValue")) (EVar "t"))) (DoLet false false (PVar "context") (EApp (EApp (EApp (EApp (EVar "registerLocalScheme") (EVar "mctx")) (EVar "x")) (EVar "sch")) (EVar "marks"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recordLocalBind") (EVar "mctx")) (EVar "x")) (EVar "loc")) (EVar "bid")) (EVar "t")) (EVar "context"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "registerLocalAbsIf") (EVar "mctx")) (EVar "x")) (EFieldAccess (EVar "local") "olScope")) (EVar "sch")) (EApp (EApp (EApp (EVar "localAbsSlots") (EVar "mctx")) (EFieldAccess (EVar "marks") "gmObls")) (EFieldAccess (EVar "marks") "gmCalls")))) (DoExpr (EVar "sch"))))
(DTypeSig false "registerLocalScheme" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Scheme") (TyFun (TyCon "GoalMarks") (TyApp (TyCon "List") (TyCon "VecObl")))))))
(DFunDef false "registerLocalScheme" ((PVar "mctx") (PVar "x") (PVar "sch") (PVar "marks")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "refuseUnanswerable") (EVar "mctx")) (EListLit (EVar "sch"))) (EApp (EApp (EVar "liveGoalsSince") (EVar "mctx")) (EVar "marks")))) (DoExpr (EApp (EApp (EVar "declareQuantified") (EVar "mctx")) (EVar "sch"))) (DoLet false false (PVar "addedObls") (EApp (EApp (EApp (EVar "wLive") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls")) (EFieldAccess (EVar "marks") "gmObls"))) (DoLet false false (PVar "callOblsDelta") (EApp (EApp (EVar "liveCallObls") (EVar "mctx")) (EFieldAccess (EVar "marks") "gmCalls"))) (DoLet false false (PVar "context") (EApp (EApp (EApp (EApp (EVar "registerLocalContext") (EVar "mctx")) (EVar "x")) (EVar "sch")) (EApp (EApp (EApp (EVar "inferredContext") (EVar "mctx")) (EVar "callOblsDelta")) (EVar "addedObls")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "refuseOpenedContext") (EVar "mctx")) (EVar "callOblsDelta")) (EVar "addedObls")) (EVar "context"))) (DoExpr (EVar "context"))))
(DTypeSig true "registerLocalContext" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Scheme") (TyFun (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "VecObl"))) (TyApp (TyCon "List") (TyCon "VecObl")))))))
(DFunDef false "registerLocalContext" ((PVar "mctx") (PVar "x") (PVar "sch") (PVar "contextOver")) (EBlock (DoExpr (EApp (EApp (EVar "deferQuantified") (EVar "mctx")) (EVar "sch"))) (DoLet false false (PVar "context") (EApp (EVar "contextOver") (EApp (EVar "schemeIds") (EVar "sch")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "recordSchemeContext") (EVar "mctx")) (EVar "omEmpty")) (EVar "x")) (EVar "context"))) (DoExpr (EVar "context"))))
(DTypeSig true "declareQuantified" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Scheme") (TyCon "Unit"))))
(DFunDef false "declareQuantified" ((PVar "mctx") (PVar "sch")) (EApp (EApp (EVar "declareRigidVars") (EVar "mctx")) (EApp (EApp (EVar "map") (EVar "intToString")) (EApp (EVar "schemeIds") (EVar "sch")))))
(DTypeSig true "groupSchemesOf" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))))))
(DFunDef false "groupSchemesOf" ((PVar "_env") (PList)) (EListLit))
(DFunDef false "groupSchemesOf" ((PVar "genv") (PCons (PCon "LetBind" (PVar "name") PWild PWild PWild) (PVar "rest"))) (EMatch (EApp (EApp (EVar "lookupVar") (EVar "genv")) (EVar "name")) (arm (PCon "Some" (PVar "sch")) () (EBinOp "::" (ETuple (EVar "name") (EVar "sch")) (EApp (EApp (EVar "groupSchemesOf") (EVar "genv")) (EVar "rest")))) (arm (PCon "None") () (EApp (EApp (EVar "groupSchemesOf") (EVar "genv")) (EVar "rest")))))
# MARK
(DUse false (UseGroup ("types" "tc_effects") ((mem "declaredEffects" false) (mem "declaredEffectsOpen" false) (mem "declaredEffectTail" false) (mem "registerLocalAbsIf" false))))
(DUse false (UseGroup ("types" "tc_authority_report") ((mem "reportAuthorityPast" false))))
(DUse false (UseGroup ("types" "tc_decls_alias") ((mem "signatureSpine" false))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "pushTypeErrorAt" false))))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "effectInclusionMsg" false) (mem "renderDeclaredRow" false))))
(DUse false (UseGroup ("frontend" "desugar") ((mem "exprSpanLoc" false))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "filterList" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false) (mem "joinWith" false))))
(DUse false (UseGroup ("types" "tc_unify_rows") ((mem "atomsEscape" false))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "Authority" true) (mem "authIsTop" false) (mem "authTop" false) (mem "authVars" false) (mem "authvarDomain" false) (mem "authvarId" false) (mem "authvarName" false) (mem "plainBinder" false))))
(DUse false (UseGroup ("types" "tc_vars") ((mem "freshAuthvarRanged" false))))
(DUse false (UseGroup ("types" "tc_grants") ((mem "isLambda" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "Atom" false) (mem "EffRow" true) (mem "atomAuth" false) (mem "atomKey" false) (mem "findAtom" false) (mem "rowFlat" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("types" "tc_term_env") ((mem "lookupVar" false))))
(DUse false (UseGroup ("types" "tc_solve") ((mem "isLocalAbsName" false))))
(DUse false (UseGroup ("types" "tc_signatures") ((mem "declareRigidVars" false))))
(DUse false (UseGroup ("types" "tc_solve_check") ((mem "localAbsSlots" false) (mem "refuseUnanswerable" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "TcEnv" true) (mem "GraphCtx" false) (mem "ModuleCtx" false))))
(DUse false (UseGroup ("types" "tc_recording") ((mem "openScope" false) (mem "captureScope" false) (mem "closeScope" false))))
(DUse false (UseGroup ("types" "tc_groups") ((mem "GoalMarks" true) (mem "goalMarks" false) (mem "genLocalBinding" false) (mem "residualsOf" false) (mem "deferQuantified" false) (mem "recordSchemeContext" false) (mem "refuseOpenedContext" false) (mem "inferredContext" false) (mem "liveGoalsSince" false))))
(DUse false (UseGroup ("types" "tc_state") ((mem "currentScopeStore" false) (mem "wLive" false))))
(DUse false (UseGroup ("types" "tc_goal_preds") ((mem "liveCallObls" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "qualifierAuthIds" false) (mem "schemeIds" false))))
(DUse false (UseGroup ("types" "tc_pat") ((mem "recordLocalBind" false))))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseAlias ("map") "Map"))
(DUse false (UseAlias ("map") "IdMap"))
(DUse false (UseGroup ("types" "tc_decls_types") ((mem "atomsOfWritten" false) (mem "namedAtomBinder" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "BinderId" false) (mem "EffAtomTy" false) (mem "Expr" true) (mem "LetBind" true) (mem "Loc" false) (mem "Ty" true) (mem "orElseLoc" false))))
(DUse false (UseGroup ("types" "repr") ((mem "AuthResidual" false) (mem "Mono" true) (mem "Scheme" true) (mem "VecObl" false) (mem "normalize" false))))
(DUse false (UseGroup ("types" "scopes") ((mem "ScopeOwner" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false))))
(DUse false (UseGroup ("types" "evidence") ((mem "ScopeId" true))))
(DUse false (UseGroup ("types" "module_interface") ((mem "forgetLocalRows" false))))
(DUse false (UseAlias ("types" "scopes") "Scopes"))
(DTypeSig true "forgetLocalAbs" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "forgetLocalAbs" ((PVar "gctx") (PVar "name")) (EApp (EApp (EApp (EVar "forgetLocalRows") (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "localAbs")) (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "grants")) (EVar "name")))
(DTypeSig true "openLocalScope" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyCon "ScopeId"))))
(DFunDef false "openLocalScope" ((PVar "mctx") (PVar "name")) (EBlock (DoLet false false (PVar "parent") (EApp (EApp (EVar "captureScope") (EVar "mctx")) (ELit LUnit))) (DoLet false false (PVar "sid") (EApp (EApp (EApp (EApp (EApp (EVar "Scopes.freshScope") (EApp (EApp (EVar "currentScopeStore") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit))) (EApp (EVar "Some") (EVar "parent"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (EFieldAccess (EApp (EApp (EVar "Scopes.scopeFrame") (EApp (EApp (EVar "currentScopeStore") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit))) (EVar "parent")) "sfModuleId")) (EApp (EVar "LocalBindingOwner") (EVar "name")))) (DoExpr (EApp (EApp (EVar "openScope") (EVar "mctx")) (EVar "sid"))) (DoExpr (EVar "sid"))))
(DTypeSig false "openLocalScopeIf" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "ScopeId")))))
(DFunDef false "openLocalScopeIf" ((PVar "mctx") (PVar "name")) (EIf (EApp (EVar "isLocalAbsName") (EVar "name")) (EBlock (DoExpr (EApp (EApp (EVar "forgetLocalAbs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "name"))) (DoExpr (EApp (EVar "Some") (EApp (EApp (EVar "openLocalScope") (EVar "mctx")) (EVar "name"))))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "closeLocalScope" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "ScopeId")) (TyCon "Unit"))))
(DFunDef false "closeLocalScope" ((PVar "mctx") (PCon "Some" PWild)) (EApp (EApp (EVar "closeScope") (EVar "mctx")) (ELit LUnit)))
(DFunDef false "closeLocalScope" ((PVar "_mctx") (PCon "None")) (ELit LUnit))
(DData Public "OpenLocal" () ((variant "OpenLocal" (ConNamed (field "olMarks" (TyCon "GoalMarks")) (field "olScope" (TyApp (TyCon "Option") (TyCon "ScopeId")))))) ())
(DTypeSig true "openLocalBinding" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyCon "OpenLocal"))))
(DFunDef false "openLocalBinding" ((PVar "mctx") (PVar "name")) (EBlock (DoLet false false (PVar "marks") (EApp (EVar "goalMarks") (EVar "mctx"))) (DoExpr (ERecordCreate "OpenLocal" ((fa "olMarks" (EVar "marks")) (fa "olScope" (EApp (EApp (EVar "openLocalScopeIf") (EVar "mctx")) (EVar "name"))))))))
(DTypeSig false "heldToWritten" (TyFun (TyCon "TcEnv") (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "AuthResidual")) (TyApp (TyCon "List") (TyCon "AuthResidual"))))))))
(DFunDef false "heldToWritten" ((PVar "env") (PVar "name") (PVar "rhs") (PVar "mono") (PVar "residuals")) (EMatch (EApp (EVar "writtenFunction") (EVar "rhs")) (arm (PCon "None") () (EVar "residuals")) (arm (PCon "Some" (PVar "ty")) () (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (DoLet false false (PVar "spine") (EApp (EApp (EVar "signatureSpine") (EVar "mctx")) (EVar "ty"))) (DoLet false false (PVar "at") (EApp (EApp (EVar "orElseLoc") (EApp (EVar "exprSpanLoc") (EVar "rhs"))) (EFieldAccess (EVar "mctx") "mcLoc"))) (DoLet false false (PVar "chosen") (EApp (EApp (EVar "qualifierAuthIds") (EVar "mono")) (EVar "Map.empty"))) (DoLet false true (PVar "isChosen") (ELam ((PVar "cell")) (EBinOp "&&" (EApp (EVar "isSome") (EApp (EVar "authvarName") (EVar "cell"))) (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarId") (EVar "cell"))) (EVar "chosen"))))) (DoLet false true (PVar "denied") (ELam ((PVar "residual")) (EBinOp "&&" (EApp (EVar "not") (EFieldAccess (EVar "residual") "arExact")) (EApp (EApp (EVar "anyList") (EVar "isChosen")) (EApp (EVar "authVars") (EFieldAccess (EVar "residual") "arUpper")))))) (DoLet false false (PVar "past") (EApp (EApp (EMethodRef "map") (ELam ((PVar "residual")) (ETuple (EFieldAccess (EVar "residual") "arLower") (EFieldAccess (EVar "residual") "arUpper")))) (EApp (EApp (EVar "filterList") (EVar "denied")) (EVar "residuals")))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "lower") (PVar "upper"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "reportAuthorityPast") (EVar "mctx")) (EVar "at")) (EVar "name")) (EVar "None")) (EVar "None")) (EVar "lower")) (EVar "upper")) (EVar "None")))) (EBinOp "++" (EVar "past") (EApp (EApp (EApp (EVar "widenedAuthorities") (EVar "mctx")) (EVar "spine")) (EVar "mono"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "refusePastWrittenRow") (EVar "mctx")) (EVar "at")) (EVar "name")) (EVar "spine")) (EVar "mono"))) (DoExpr (EApp (EApp (EVar "filterList") (ELam ((PVar "residual")) (EApp (EVar "not") (EApp (EVar "denied") (EVar "residual"))))) (EVar "residuals")))))))
(DTypeSig true "heldMember" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "AuthResidual"))) (TyFun (TyCon "Int") (TyFun (TyTuple (TyCon "String") (TyCon "Expr") (TyCon "Mono")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "AuthResidual"))))))))
(DFunDef false "heldMember" ((PVar "env") (PVar "residuals") (PVar "index") (PTuple (PVar "name") (PVar "rhs") (PVar "mono"))) (EApp (EApp (EApp (EVar "IdMap.insert") (EMethodRef "index")) (EApp (EApp (EApp (EApp (EApp (EVar "heldToWritten") (EVar "env")) (EVar "name")) (EVar "rhs")) (EVar "mono")) (EApp (EApp (EVar "residualsOf") (EMethodRef "index")) (EVar "residuals")))) (EVar "residuals")))
(DTypeSig false "writtenFunction" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyCon "Ty"))))
(DFunDef false "writtenFunction" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "writtenFunction") (EVar "e")))
(DFunDef false "writtenFunction" ((PCon "EAnnot" (PVar "e") (PVar "ty"))) (EIf (EApp (EVar "isLambda") (EVar "e")) (EApp (EVar "Some") (EVar "ty")) (EVar "None")))
(DFunDef false "writtenFunction" (PWild) (EVar "None"))
(DTypeSig false "widenedAuthorities" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyFun (TyCon "Mono") (TyApp (TyCon "List") (TyTuple (TyCon "Authority") (TyCon "Authority")))))))
(DFunDef false "widenedAuthorities" ((PVar "mctx") (PVar "spine") (PVar "mono")) (EMatch (ETuple (EApp (EApp (EApp (EVar "widenedArguments") (EVar "mctx")) (EVar "spine")) (EVar "mono")) (EApp (EApp (EVar "resultRow") (EVar "spine")) (EVar "mono"))) (arm (PTuple (PList) (PCon "Some" (PVar "row"))) () (EApp (EMethodRef "toList") (EApp (EApp (EApp (EVar "widenedAtom") (EVar "mctx")) (EApp (EVar "writtenRow") (EVar "spine"))) (EApp (EVar "fst") (EApp (EVar "rowFlat") (EVar "row")))))) (arm (PTuple (PVar "arguments") PWild) () (EVar "arguments"))))
(DTypeSig false "writtenRow" (TyFun (TyCon "Ty") (TyApp (TyCon "List") (TyCon "EffAtomTy"))))
(DFunDef false "writtenRow" ((PCon "TyFun" PWild (PVar "ret"))) (EApp (EVar "writtenRow") (EVar "ret")))
(DFunDef false "writtenRow" ((PCon "TyConstrained" PWild (PVar "t"))) (EApp (EVar "writtenRow") (EVar "t")))
(DFunDef false "writtenRow" ((PCon "TyEffect" (PVar "atoms") PWild PWild)) (EVar "atoms"))
(DFunDef false "writtenRow" (PWild) (EListLit))
(DTypeSig false "widenedAtom" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "EffAtomTy")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "Option") (TyTuple (TyCon "Authority") (TyCon "Authority")))))))
(DFunDef false "widenedAtom" ((PVar "mctx") (PVar "written") (PVar "actual")) (EBlock (DoLet false false (PVar "gctx") (EFieldAccess (EVar "mctx") "mcGraph")) (DoLet false true (PVar "isNamed") (ELam ((PVar "atom")) (EApp (EVar "isNonEmptyL") (EApp (EApp (EVar "namedAtomBinder") (EVar "gctx")) (EVar "atom"))))) (DoLet false false (PVar "unnamed") (EApp (EApp (EVar "atomsOfWritten") (EVar "gctx")) (EApp (EApp (EVar "filterList") (EBinOp ">>" (EVar "isNamed") (EVar "not"))) (EVar "written")))) (DoLet false true (PVar "holdsWhole") (ELam ((PVar "key")) (ELam ((PVar "atoms")) (EMatch (EApp (EApp (EVar "findAtom") (EVar "key")) (EVar "atoms")) (arm (PCon "Some" (PVar "atom")) () (EApp (EVar "authIsTop") (EApp (EVar "atomAuth") (EVar "atom")))) (arm (PCon "None") () (EVar "False")))))) (DoLet false true (PVar "widened") (ELam ((PVar "atom")) (EMatch (ETuple (EApp (EApp (EVar "atomsOfWritten") (EVar "gctx")) (EListLit (EVar "atom"))) (EApp (EApp (EVar "namedAtomBinder") (EVar "gctx")) (EVar "atom"))) (arm (PTuple (PList (PVar "own")) (PCons (PTuple (PVar "name") (PVar "domain")) PWild)) ((GBool (EBinOp "&&" (EApp (EApp (EVar "holdsWhole") (EApp (EVar "atomKey") (EVar "own"))) (EVar "actual")) (EApp (EVar "not") (EApp (EApp (EVar "holdsWhole") (EApp (EVar "atomKey") (EVar "own"))) (EVar "unnamed")))))) (EBlock (DoLet false false (PVar "binder") (EApp (EVar "Some") (EApp (EVar "plainBinder") (EVar "name")))) (DoExpr (EApp (EVar "Some") (ETuple (EApp (EVar "authTop") (EVar "domain")) (EApp (EVar "AVar") (EApp (EApp (EApp (EApp (EVar "freshAuthvarRanged") (EVar "mctx")) (EVar "domain")) (EVar "False")) (EVar "binder")))))))) (arm PWild () (EVar "None"))))) (DoExpr (EApp (EApp (EVar "findMap") (EVar "widened")) (EVar "written")))))
(DTypeSig false "widenedArguments" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyFun (TyCon "Mono") (TyApp (TyCon "List") (TyTuple (TyCon "Authority") (TyCon "Authority")))))))
(DFunDef false "widenedArguments" ((PVar "mctx") (PCon "TyConstrained" PWild (PVar "t")) (PVar "mono")) (EApp (EApp (EApp (EVar "widenedArguments") (EVar "mctx")) (EVar "t")) (EVar "mono")))
(DFunDef false "widenedArguments" ((PVar "mctx") (PCon "TyEffect" PWild PWild (PVar "t")) (PVar "mono")) (EApp (EApp (EApp (EVar "widenedArguments") (EVar "mctx")) (EVar "t")) (EVar "mono")))
(DFunDef false "widenedArguments" ((PVar "mctx") (PCon "TyFun" (PVar "arg") (PVar "ret")) (PVar "mono")) (EMatch (EApp (EVar "normalize") (EVar "mono")) (arm (PCon "TFun" (PVar "taken") PWild (PVar "result")) () (EBlock (DoLet false false (PVar "rest") (EApp (EApp (EApp (EVar "widenedArguments") (EVar "mctx")) (EVar "ret")) (EVar "result"))) (DoExpr (EMatch (ETuple (EVar "arg") (EApp (EVar "normalize") (EVar "taken"))) (arm (PTuple (PCon "TyNamed" (PVar "name") PWild PWild) (PCon "TQual" PWild (PAs "whole" (PCon "AVar" (PVar "cell"))))) ((GBool (EApp (EVar "authIsTop") (EVar "whole")))) (EBlock (DoLet false false (PVar "ranged") (EApp (EApp (EVar "IdMap.has") (EApp (EVar "authvarId") (EVar "cell"))) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun") "patternAuthIdsRef") "value"))) (DoLet false false (PVar "written") (EApp (EApp (EApp (EApp (EVar "freshAuthvarRanged") (EVar "mctx")) (EApp (EVar "authvarDomain") (EVar "cell"))) (EVar "ranged")) (EApp (EVar "Some") (EApp (EVar "plainBinder") (EVar "name"))))) (DoExpr (EBinOp "::" (ETuple (EVar "whole") (EApp (EVar "AVar") (EVar "written"))) (EVar "rest"))))) (arm PWild () (EVar "rest")))))) (arm PWild () (EListLit))))
(DFunDef false "widenedArguments" ((PVar "_mctx") PWild PWild) (EListLit))
(DTypeSig false "refusePastWrittenRow" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "String") (TyFun (TyCon "Ty") (TyFun (TyCon "Mono") (TyCon "Unit")))))))
(DFunDef false "refusePastWrittenRow" ((PVar "mctx") (PVar "at") (PVar "name") (PVar "spine") (PVar "mono")) (EIf (EApp (EApp (EVar "declaredEffectsOpen") (EVar "mctx")) (EVar "spine")) (ELit LUnit) (EIf (EVar "otherwise") (EMatch (ETuple (EApp (EVar "declaredEffectTail") (EVar "spine")) (EApp (EApp (EVar "resultRow") (EVar "spine")) (EVar "mono"))) (arm (POr (PTuple (PList) PWild) (PTuple PWild (PCon "None"))) () (ELit LUnit)) (arm (PTuple (PVar "tails") (PCon "Some" (PVar "row"))) () (EBlock (DoLet false false (PVar "declared") (EApp (EApp (EVar "declaredEffects") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "spine"))) (DoLet false false (PVar "past") (EApp (EApp (EApp (EVar "atomsEscape") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EVar "fst") (EApp (EVar "rowFlat") (EVar "row")))) (EVar "declared"))) (DoLet false false (PVar "written") (EIf (EApp (EVar "isEmptyL") (EVar "declared")) (EApp (EApp (EVar "joinWith") (ELit (LString " | "))) (EVar "tails")) (EApp (EApp (EVar "renderDeclaredRow") (EVar "declared")) (EVar "tails")))) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EVar "past")) (EApp (EApp (EApp (EApp (EVar "pushTypeErrorAt") (EVar "mctx")) (EVar "TEffectLaunder")) (EVar "at")) (EApp (EApp (EApp (EVar "effectInclusionMsg") (EVar "name")) (EVar "past")) (EListLit (EVar "written") (EVar "written")))) (ELit LUnit)))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "resultRow" (TyFun (TyCon "Ty") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "EffRow")))))
(DFunDef false "resultRow" ((PCon "TyConstrained" PWild (PVar "t")) (PVar "mono")) (EApp (EApp (EVar "resultRow") (EVar "t")) (EVar "mono")))
(DFunDef false "resultRow" ((PCon "TyFun" PWild (PVar "ret")) (PVar "mono")) (EMatch (ETuple (EVar "ret") (EApp (EVar "normalize") (EVar "mono"))) (arm (PTuple (PCon "TyEffect" PWild PWild PWild) (PCon "TFun" PWild (PVar "row") PWild)) () (EApp (EVar "Some") (EVar "row"))) (arm (PTuple PWild (PCon "TFun" PWild PWild (PVar "result"))) () (EApp (EApp (EVar "resultRow") (EVar "ret")) (EVar "result"))) (arm PWild () (EVar "None"))))
(DFunDef false "resultRow" (PWild PWild) (EVar "None"))
(DTypeSig true "generalizeLocal" (TyFun (TyCon "TcEnv") (TyFun (TyCon "OpenLocal") (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "BinderId")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "AuthResidual"))) (TyFun (TyCon "Bool") (TyFun (TyCon "Mono") (TyCon "Scheme"))))))))
(DFunDef false "generalizeLocal" ((PVar "env") (PVar "local") (PTuple (PVar "x") (PVar "loc") (PVar "bid")) (PVar "residuals") (PVar "isValue") (PVar "t")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (DoLet false false (PVar "marks") (EFieldAccess (EVar "local") "olMarks")) (DoLet false false (PVar "sch") (EApp (EApp (EApp (EApp (EApp (EVar "genLocalBinding") (EFieldAccess (EVar "env") "teDyn")) (EVar "marks")) (EApp (EApp (EVar "residualsOf") (ELit (LInt 0))) (EVar "residuals"))) (EVar "isValue")) (EVar "t"))) (DoLet false false (PVar "context") (EApp (EApp (EApp (EApp (EVar "registerLocalScheme") (EVar "mctx")) (EVar "x")) (EVar "sch")) (EVar "marks"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recordLocalBind") (EVar "mctx")) (EVar "x")) (EVar "loc")) (EVar "bid")) (EVar "t")) (EVar "context"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "registerLocalAbsIf") (EVar "mctx")) (EVar "x")) (EFieldAccess (EVar "local") "olScope")) (EVar "sch")) (EApp (EApp (EApp (EVar "localAbsSlots") (EVar "mctx")) (EFieldAccess (EVar "marks") "gmObls")) (EFieldAccess (EVar "marks") "gmCalls")))) (DoExpr (EVar "sch"))))
(DTypeSig false "registerLocalScheme" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Scheme") (TyFun (TyCon "GoalMarks") (TyApp (TyCon "List") (TyCon "VecObl")))))))
(DFunDef false "registerLocalScheme" ((PVar "mctx") (PVar "x") (PVar "sch") (PVar "marks")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "refuseUnanswerable") (EVar "mctx")) (EListLit (EVar "sch"))) (EApp (EApp (EVar "liveGoalsSince") (EVar "mctx")) (EVar "marks")))) (DoExpr (EApp (EApp (EVar "declareQuantified") (EVar "mctx")) (EVar "sch"))) (DoLet false false (PVar "addedObls") (EApp (EApp (EApp (EVar "wLive") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls")) (EFieldAccess (EVar "marks") "gmObls"))) (DoLet false false (PVar "callOblsDelta") (EApp (EApp (EVar "liveCallObls") (EVar "mctx")) (EFieldAccess (EVar "marks") "gmCalls"))) (DoLet false false (PVar "context") (EApp (EApp (EApp (EApp (EVar "registerLocalContext") (EVar "mctx")) (EVar "x")) (EVar "sch")) (EApp (EApp (EApp (EVar "inferredContext") (EVar "mctx")) (EVar "callOblsDelta")) (EVar "addedObls")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "refuseOpenedContext") (EVar "mctx")) (EVar "callOblsDelta")) (EVar "addedObls")) (EVar "context"))) (DoExpr (EVar "context"))))
(DTypeSig true "registerLocalContext" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Scheme") (TyFun (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "VecObl"))) (TyApp (TyCon "List") (TyCon "VecObl")))))))
(DFunDef false "registerLocalContext" ((PVar "mctx") (PVar "x") (PVar "sch") (PVar "contextOver")) (EBlock (DoExpr (EApp (EApp (EVar "deferQuantified") (EVar "mctx")) (EVar "sch"))) (DoLet false false (PVar "context") (EApp (EVar "contextOver") (EApp (EVar "schemeIds") (EVar "sch")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "recordSchemeContext") (EVar "mctx")) (EVar "omEmpty")) (EVar "x")) (EVar "context"))) (DoExpr (EVar "context"))))
(DTypeSig true "declareQuantified" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Scheme") (TyCon "Unit"))))
(DFunDef false "declareQuantified" ((PVar "mctx") (PVar "sch")) (EApp (EApp (EVar "declareRigidVars") (EVar "mctx")) (EApp (EApp (EMethodRef "map") (EVar "intToString")) (EApp (EVar "schemeIds") (EVar "sch")))))
(DTypeSig true "groupSchemesOf" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))))))
(DFunDef false "groupSchemesOf" ((PVar "_env") (PList)) (EListLit))
(DFunDef false "groupSchemesOf" ((PVar "genv") (PCons (PCon "LetBind" (PVar "name") PWild PWild PWild) (PVar "rest"))) (EMatch (EApp (EApp (EVar "lookupVar") (EVar "genv")) (EVar "name")) (arm (PCon "Some" (PVar "sch")) () (EBinOp "::" (ETuple (EVar "name") (EVar "sch")) (EApp (EApp (EVar "groupSchemesOf") (EVar "genv")) (EVar "rest")))) (arm (PCon "None") () (EApp (EApp (EVar "groupSchemesOf") (EVar "genv")) (EVar "rest")))))
