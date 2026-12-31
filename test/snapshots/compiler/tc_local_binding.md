# META
source_lines=170
stages=DESUGAR,MARK
# SOURCE
-- A local binding's dictionary scope: opened before its right side is inferred, closed after,
-- with the scheme and the abstraction context the binding takes recorded.
--
-- Closure rule: this module may not import `types.typecheck`, nor `tc_infer` or any `tc_*`
-- module after it in the family list of `test/arch_boundaries_test.mdk`.

import types.tc_effects.{registerLocalAbsIf}
import types.tc_term_env.{lookupVar}
import types.tc_solve.{isLocalAbsName}
import types.tc_signatures.{declareRigidVars}
import types.tc_solve_check.{localAbsSlots}
import types.tc_types.{TcEnv(..), GraphCtx, ModuleCtx}
import types.tc_recording.{openScope, captureScope, closeScope}
import types.tc_groups.{
  GoalMarks(..), goalMarks, genLocalBinding, residualsOf, deferQuantified,
  recordSchemeContext, refuseOpenedContext, inferredContext
}
import types.tc_state.{currentScopeStore, wLive}
import types.tc_goal_preds.{liveCallObls}
import types.tc_mono.{schemeIds}
import types.tc_pat.{recordLocalBind}
import map.{Map}
import frontend.ast.{BinderId, LetBind(..), Loc}
import types.repr.{AuthResidual, Mono, Scheme(..), VecObl}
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
(DUse false (UseGroup ("types" "tc_effects") ((mem "registerLocalAbsIf" false))))
(DUse false (UseGroup ("types" "tc_term_env") ((mem "lookupVar" false))))
(DUse false (UseGroup ("types" "tc_solve") ((mem "isLocalAbsName" false))))
(DUse false (UseGroup ("types" "tc_signatures") ((mem "declareRigidVars" false))))
(DUse false (UseGroup ("types" "tc_solve_check") ((mem "localAbsSlots" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "TcEnv" true) (mem "GraphCtx" false) (mem "ModuleCtx" false))))
(DUse false (UseGroup ("types" "tc_recording") ((mem "openScope" false) (mem "captureScope" false) (mem "closeScope" false))))
(DUse false (UseGroup ("types" "tc_groups") ((mem "GoalMarks" true) (mem "goalMarks" false) (mem "genLocalBinding" false) (mem "residualsOf" false) (mem "deferQuantified" false) (mem "recordSchemeContext" false) (mem "refuseOpenedContext" false) (mem "inferredContext" false))))
(DUse false (UseGroup ("types" "tc_state") ((mem "currentScopeStore" false) (mem "wLive" false))))
(DUse false (UseGroup ("types" "tc_goal_preds") ((mem "liveCallObls" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "schemeIds" false))))
(DUse false (UseGroup ("types" "tc_pat") ((mem "recordLocalBind" false))))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "BinderId" false) (mem "LetBind" true) (mem "Loc" false))))
(DUse false (UseGroup ("types" "repr") ((mem "AuthResidual" false) (mem "Mono" false) (mem "Scheme" true) (mem "VecObl" false))))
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
(DTypeSig true "generalizeLocal" (TyFun (TyCon "TcEnv") (TyFun (TyCon "OpenLocal") (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "BinderId")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "AuthResidual"))) (TyFun (TyCon "Bool") (TyFun (TyCon "Mono") (TyCon "Scheme"))))))))
(DFunDef false "generalizeLocal" ((PVar "env") (PVar "local") (PTuple (PVar "x") (PVar "loc") (PVar "bid")) (PVar "residuals") (PVar "isValue") (PVar "t")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (DoLet false false (PVar "marks") (EFieldAccess (EVar "local") "olMarks")) (DoLet false false (PVar "sch") (EApp (EApp (EApp (EApp (EApp (EVar "genLocalBinding") (EFieldAccess (EVar "env") "teDyn")) (EVar "marks")) (EApp (EApp (EVar "residualsOf") (ELit (LInt 0))) (EVar "residuals"))) (EVar "isValue")) (EVar "t"))) (DoLet false false (PVar "context") (EApp (EApp (EApp (EApp (EVar "registerLocalScheme") (EVar "mctx")) (EVar "x")) (EVar "sch")) (EVar "marks"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recordLocalBind") (EVar "mctx")) (EVar "x")) (EVar "loc")) (EVar "bid")) (EVar "t")) (EVar "context"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "registerLocalAbsIf") (EVar "mctx")) (EVar "x")) (EFieldAccess (EVar "local") "olScope")) (EVar "sch")) (EApp (EApp (EApp (EVar "localAbsSlots") (EVar "mctx")) (EFieldAccess (EVar "marks") "gmObls")) (EFieldAccess (EVar "marks") "gmCalls")))) (DoExpr (EVar "sch"))))
(DTypeSig false "registerLocalScheme" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Scheme") (TyFun (TyCon "GoalMarks") (TyApp (TyCon "List") (TyCon "VecObl")))))))
(DFunDef false "registerLocalScheme" ((PVar "mctx") (PVar "x") (PVar "sch") (PVar "marks")) (EBlock (DoExpr (EApp (EApp (EVar "declareQuantified") (EVar "mctx")) (EVar "sch"))) (DoLet false false (PVar "addedObls") (EApp (EApp (EApp (EVar "wLive") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls")) (EFieldAccess (EVar "marks") "gmObls"))) (DoLet false false (PVar "callOblsDelta") (EApp (EApp (EVar "liveCallObls") (EVar "mctx")) (EFieldAccess (EVar "marks") "gmCalls"))) (DoLet false false (PVar "context") (EApp (EApp (EApp (EApp (EVar "registerLocalContext") (EVar "mctx")) (EVar "x")) (EVar "sch")) (EApp (EApp (EApp (EVar "inferredContext") (EVar "mctx")) (EVar "callOblsDelta")) (EVar "addedObls")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "refuseOpenedContext") (EVar "mctx")) (EVar "callOblsDelta")) (EVar "addedObls")) (EVar "context"))) (DoExpr (EVar "context"))))
(DTypeSig true "registerLocalContext" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Scheme") (TyFun (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "VecObl"))) (TyApp (TyCon "List") (TyCon "VecObl")))))))
(DFunDef false "registerLocalContext" ((PVar "mctx") (PVar "x") (PVar "sch") (PVar "contextOver")) (EBlock (DoExpr (EApp (EApp (EVar "deferQuantified") (EVar "mctx")) (EVar "sch"))) (DoLet false false (PVar "context") (EApp (EVar "contextOver") (EApp (EVar "schemeIds") (EVar "sch")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "recordSchemeContext") (EVar "mctx")) (EVar "omEmpty")) (EVar "x")) (EVar "context"))) (DoExpr (EVar "context"))))
(DTypeSig true "declareQuantified" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Scheme") (TyCon "Unit"))))
(DFunDef false "declareQuantified" ((PVar "mctx") (PVar "sch")) (EApp (EApp (EVar "declareRigidVars") (EVar "mctx")) (EApp (EApp (EVar "map") (EVar "intToString")) (EApp (EVar "schemeIds") (EVar "sch")))))
(DTypeSig true "groupSchemesOf" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))))))
(DFunDef false "groupSchemesOf" ((PVar "_env") (PList)) (EListLit))
(DFunDef false "groupSchemesOf" ((PVar "genv") (PCons (PCon "LetBind" (PVar "name") PWild PWild PWild) (PVar "rest"))) (EMatch (EApp (EApp (EVar "lookupVar") (EVar "genv")) (EVar "name")) (arm (PCon "Some" (PVar "sch")) () (EBinOp "::" (ETuple (EVar "name") (EVar "sch")) (EApp (EApp (EVar "groupSchemesOf") (EVar "genv")) (EVar "rest")))) (arm (PCon "None") () (EApp (EApp (EVar "groupSchemesOf") (EVar "genv")) (EVar "rest")))))
# MARK
(DUse false (UseGroup ("types" "tc_effects") ((mem "registerLocalAbsIf" false))))
(DUse false (UseGroup ("types" "tc_term_env") ((mem "lookupVar" false))))
(DUse false (UseGroup ("types" "tc_solve") ((mem "isLocalAbsName" false))))
(DUse false (UseGroup ("types" "tc_signatures") ((mem "declareRigidVars" false))))
(DUse false (UseGroup ("types" "tc_solve_check") ((mem "localAbsSlots" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "TcEnv" true) (mem "GraphCtx" false) (mem "ModuleCtx" false))))
(DUse false (UseGroup ("types" "tc_recording") ((mem "openScope" false) (mem "captureScope" false) (mem "closeScope" false))))
(DUse false (UseGroup ("types" "tc_groups") ((mem "GoalMarks" true) (mem "goalMarks" false) (mem "genLocalBinding" false) (mem "residualsOf" false) (mem "deferQuantified" false) (mem "recordSchemeContext" false) (mem "refuseOpenedContext" false) (mem "inferredContext" false))))
(DUse false (UseGroup ("types" "tc_state") ((mem "currentScopeStore" false) (mem "wLive" false))))
(DUse false (UseGroup ("types" "tc_goal_preds") ((mem "liveCallObls" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "schemeIds" false))))
(DUse false (UseGroup ("types" "tc_pat") ((mem "recordLocalBind" false))))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "BinderId" false) (mem "LetBind" true) (mem "Loc" false))))
(DUse false (UseGroup ("types" "repr") ((mem "AuthResidual" false) (mem "Mono" false) (mem "Scheme" true) (mem "VecObl" false))))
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
(DTypeSig true "generalizeLocal" (TyFun (TyCon "TcEnv") (TyFun (TyCon "OpenLocal") (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "BinderId")) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "AuthResidual"))) (TyFun (TyCon "Bool") (TyFun (TyCon "Mono") (TyCon "Scheme"))))))))
(DFunDef false "generalizeLocal" ((PVar "env") (PVar "local") (PTuple (PVar "x") (PVar "loc") (PVar "bid")) (PVar "residuals") (PVar "isValue") (PVar "t")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (DoLet false false (PVar "marks") (EFieldAccess (EVar "local") "olMarks")) (DoLet false false (PVar "sch") (EApp (EApp (EApp (EApp (EApp (EVar "genLocalBinding") (EFieldAccess (EVar "env") "teDyn")) (EVar "marks")) (EApp (EApp (EVar "residualsOf") (ELit (LInt 0))) (EVar "residuals"))) (EVar "isValue")) (EVar "t"))) (DoLet false false (PVar "context") (EApp (EApp (EApp (EApp (EVar "registerLocalScheme") (EVar "mctx")) (EVar "x")) (EVar "sch")) (EVar "marks"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recordLocalBind") (EVar "mctx")) (EVar "x")) (EVar "loc")) (EVar "bid")) (EVar "t")) (EVar "context"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "registerLocalAbsIf") (EVar "mctx")) (EVar "x")) (EFieldAccess (EVar "local") "olScope")) (EVar "sch")) (EApp (EApp (EApp (EVar "localAbsSlots") (EVar "mctx")) (EFieldAccess (EVar "marks") "gmObls")) (EFieldAccess (EVar "marks") "gmCalls")))) (DoExpr (EVar "sch"))))
(DTypeSig false "registerLocalScheme" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Scheme") (TyFun (TyCon "GoalMarks") (TyApp (TyCon "List") (TyCon "VecObl")))))))
(DFunDef false "registerLocalScheme" ((PVar "mctx") (PVar "x") (PVar "sch") (PVar "marks")) (EBlock (DoExpr (EApp (EApp (EVar "declareQuantified") (EVar "mctx")) (EVar "sch"))) (DoLet false false (PVar "addedObls") (EApp (EApp (EApp (EVar "wLive") (EVar "mctx")) (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls")) (EFieldAccess (EVar "marks") "gmObls"))) (DoLet false false (PVar "callOblsDelta") (EApp (EApp (EVar "liveCallObls") (EVar "mctx")) (EFieldAccess (EVar "marks") "gmCalls"))) (DoLet false false (PVar "context") (EApp (EApp (EApp (EApp (EVar "registerLocalContext") (EVar "mctx")) (EVar "x")) (EVar "sch")) (EApp (EApp (EApp (EVar "inferredContext") (EVar "mctx")) (EVar "callOblsDelta")) (EVar "addedObls")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "refuseOpenedContext") (EVar "mctx")) (EVar "callOblsDelta")) (EVar "addedObls")) (EVar "context"))) (DoExpr (EVar "context"))))
(DTypeSig true "registerLocalContext" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Scheme") (TyFun (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "VecObl"))) (TyApp (TyCon "List") (TyCon "VecObl")))))))
(DFunDef false "registerLocalContext" ((PVar "mctx") (PVar "x") (PVar "sch") (PVar "contextOver")) (EBlock (DoExpr (EApp (EApp (EVar "deferQuantified") (EVar "mctx")) (EVar "sch"))) (DoLet false false (PVar "context") (EApp (EVar "contextOver") (EApp (EVar "schemeIds") (EVar "sch")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "recordSchemeContext") (EVar "mctx")) (EVar "omEmpty")) (EVar "x")) (EVar "context"))) (DoExpr (EVar "context"))))
(DTypeSig true "declareQuantified" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Scheme") (TyCon "Unit"))))
(DFunDef false "declareQuantified" ((PVar "mctx") (PVar "sch")) (EApp (EApp (EVar "declareRigidVars") (EVar "mctx")) (EApp (EApp (EMethodRef "map") (EVar "intToString")) (EApp (EVar "schemeIds") (EVar "sch")))))
(DTypeSig true "groupSchemesOf" (TyFun (TyCon "TcEnv") (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Scheme"))))))
(DFunDef false "groupSchemesOf" ((PVar "_env") (PList)) (EListLit))
(DFunDef false "groupSchemesOf" ((PVar "genv") (PCons (PCon "LetBind" (PVar "name") PWild PWild PWild) (PVar "rest"))) (EMatch (EApp (EApp (EVar "lookupVar") (EVar "genv")) (EVar "name")) (arm (PCon "Some" (PVar "sch")) () (EBinOp "::" (ETuple (EVar "name") (EVar "sch")) (EApp (EApp (EVar "groupSchemesOf") (EVar "genv")) (EVar "rest")))) (arm (PCon "None") () (EApp (EApp (EVar "groupSchemesOf") (EVar "genv")) (EVar "rest")))))
