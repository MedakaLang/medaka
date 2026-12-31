# META
source_lines=247
stages=DESUGAR,MARK
# SOURCE
-- What a written type declares: the rigid variables of a signature or an annotation, the
-- goals its predicates may answer, and the contract a signed binding is checked against.
--
-- Closure rule: this module may not import `types.typecheck`, nor `tc_infer` or any `tc_*`
-- module after it in the family list of `test/arch_boundaries_test.mdk`.

import types.tc_effects.{
  DeclaredBy(..), DeclaredContract(..), declareContract, instantiatedIndices
}
import types.tc_scheme.{predicateSlotCSlots, predicateSlotArgs}
import types.tc_solve.{equateGoalIndices, improveAnnotatedGoals, uOblArgs}
import types.tc_diag_text.{annotationRowMsg}
import types.tc_solve_check.{declaredPredicateSlots, withKnownSupers}
import types.tc_unify.{bindFrom, unify}
import types.tc_types.{TcEnv(..), dynFor, ModuleCtx}
import types.tc_diag.{pushTypeError}
import types.tc_slots.{CDeclared(..), CDeclaredPrefix(..), PredicateSlot}
import types.tc_recording.{openScope, captureScope}
import types.tc_decl_envs.{SigVars}
import types.tc_groups.{
  constraintVarArgMonos, constraintVarIfaceMonos, sccProtectedSignatureIds,
  sigConstraintArgTys, sigConstraints
}
import types.tc_boundary_goals.{DeclaringBinder(..), WrittenContext(..)}
import types.tc_decls_alias.{signatureSpine}
import types.tc_state.{callUOblsWindow, currentScopeStore, wWindow}
import types.tc_mono.{monoUnboundIds}
import types.tc_bodies.{ConstraintReg(..), ScopedMember}
import types.tc_occurrence.{noteDeclaration}
import types.tc_decls.{
  declaredVarMonos, sigVarsIn, instantiateSigTracked, sigToSchemeTvs,
  SigScheme(..)
}
import types.tc_bindings.{EnvBinding(..), ValueScheme(..)}
import types.tc_vars.{monoUnboundVarLevels}
import types.tc_written_context.{checkWrittenContext, gateRefutesSigned}
import support.diag_codes.{DiagCode(..)}
import frontend.ast.{Ty(..)}
import types.effect_rows.{EffRow(..), pureRow}
import types.repr.{Mono(..), Scheme(..)}
import types.scopes.{ScopeOwner(..)}
import support.ordmap.{
  omFromNames,
  omHasKey,
  omLookup,
  omSize,
}
import types.evidence.{ScopeId(..)}
import support.util.{
  allList,
  anyList,
  listLen,
  filterList,
}
import types.scopes as Scopes

-- The scope of the goals of an expression annotated with [annot] in the context [given]:
-- one of its own when there is a context.
export
openAnnotationScope : ModuleCtx -> Mono -> List PredicateSlot -> ScopeId
openAnnotationScope mctx _ [] = captureScope mctx ()
openAnnotationScope mctx annot given =
  let parent = captureScope mctx ()
  let store = currentScopeStore mctx.mcGraph ()
  let scope =
    Scopes.freshScope
      store
      (Some parent)
      mctx.mcCells.currentLevel.value
      (Scopes.scopeFrame store parent).sfModuleId
      AnnotationOwner
  let _ = declareContract mctx DeclaredContract {
    dclBy = ByAnnotation,
    dclScope = scope,
    dclHeads = [],
    dclType = annot,
    dclForce = pureRow,
    dclContext = given,
  }
  openScope mctx scope
  scope

-- Holds the goals recorded since the marks to an annotation: its type, its own variables
-- and the predicates its context states, in [scope].
export
checkAnnotatedGoals : TcEnv ->
  (Ty, List (String, Mono), List PredicateSlot) ->
  ScopeId ->
  Int ->
  Int ->
  Unit
checkAnnotatedGoals env (ty, own, given) scope oblN0 callN0 =
  let mctx = env.teDyn.dcModule
  let annotation = [("", ty, own)]
  let declared = sccProtectedSignatureIds annotation
  if omSize declared == 0 then
    ()
  else
    let goals =
      wWindow mctx.mcCells.implObls oblN0 ++ callUOblsWindow mctx callN0
    let givens = withKnownSupers mctx given
    improveAnnotatedGoals env.teDyn declared goals
    let mentionsOwn args =
      anyList
        (id => omHasKey (intToString id) declared)
        (flatMap monoUnboundIds args)
    equateGoalIndices
      env.teDyn
      declared
      (filterList (uOblArgs mctx.mcGraph >> mentionsOwn) goals)
    checkWrittenContext
      mctx
      WrittenContext {
        wcBinder = DeclaredByAnnotation scope,
        wcVarMaps = annotation,
        wcVars = declared,
        wcRigid = declared,
        wcGivens = givens,
        wcReported = gateRefutesSigned mctx,
      }
      goals

-- The predicates the context of [ty] states.
export
writtenPredicates : ModuleCtx ->
  Ty ->
  List (String, Mono) ->
  SigVars ->
  List PredicateSlot
writtenPredicates mctx ty tvs sigVars =
  declaredPredicateSlots
    (constraintVarIfaceMonos (sigConstraints ty) tvs)
    (constraintVarArgMonos mctx (sigConstraintArgTys ty) sigVars tvs)

export
standsAtLevel : Int -> Mono -> Bool
standsAtLevel level t = allList (snd >> (>= level)) (monoUnboundVarLevels t)

-- An annotated expression is evaluated where it stands, by no call, so a row its
-- type leads with would be a bound that holds nothing.
export
checkAnnotationRow : ModuleCtx -> Ty -> Unit
checkAnnotationRow mctx ty = match signatureSpine mctx ty
  TyEffect _ _ _ | TyConstrained _ (TyEffect _ _ _) =>
    pushTypeError mctx TEffectKindMismatch (annotationRowMsg ty)
  _ => ()

-- A binder's declared variables join the set every instance-head matcher holds
-- rigid (`declaredSigVarIds`), from the binder's close on.
export
declareRigidVars : ModuleCtx -> List String -> Unit
declareRigidVars _mctx [] = ()
declareRigidVars mctx keys =
  mctx.mcCells.declaredSigVarIds :=
    omFromNames keys mctx.mcCells.declaredSigVarIds.value

-- Pass A: unifies each signed member's signature into its placeholder and returns the
-- constraint registrations with the tyvar maps (for the signature-too-general check after body inference).  Returns a pair:
-- (constraintRegs, sigTvMaps) where sigTvMaps is [(name, sig_ast, tvs)] for
-- each signed member.
-- #1161: each reg is a TRIPLE — (name, slot-parallel (iface, mono) pairs,
-- slot-parallel predicate argument VECTORS).  The third is carried alongside the first
-- two, never instead of them, so nothing downstream that sizes or orders dict slots can
-- move.
export
preunifySigsEx : ModuleCtx ->
  List ScopedMember ->
  (List ConstraintReg, List (String, Ty, List (String, Mono)))
preunifySigsEx mctx xs0 = go xs0
  where
    go [] = ([], [])
    go (member :: rest) =
      let m = member.smName
      let v = member.smMono
      let (restRegs, restTvs) = go rest
      match omLookup m mctx.mcCells.sigTyMapRef.value
        Some ty =>
          member.smSigned := True
          let (signedMono, tvs, sigVars, forceBound) =
            instantiateSigTracked mctx ty
          noteDeclaration mctx member.smScope tvs None
          let contextArgs =
            constraintVarArgMonos mctx (sigConstraintArgTys ty) sigVars tvs
          let ifaceMonos = constraintVarIfaceMonos (sigConstraints ty) tvs
          let contract = DeclaredContract {
            dclBy = ByDeclaration,
            dclScope = member.smScope,
            dclHeads = [],
            dclType = signedMono,
            dclForce = optionOr pureRow forceBound,
            dclContext = declaredPredicateSlots ifaceMonos contextArgs,
          }
          let named = instantiatedIndices contract
          member.smDeclaredVars :=
            declaredVarMonos tvs (sigVarsIn named.dxRows named.dxAuths sigVars)
          member.smDeclared := declareContract mctx contract
          member.smForceBound := forceBound
          member.smRecursive :=
            Some
              (contractBinding mctx ty (if isSome forceBound then
                None
              else
                member.smForce))
          bindFrom (dynFor mctx) v signedMono
          let reg = ConstraintReg {
            crName = m,
            crScope = member.smScope,
            crSigVars = sigVars,
            crIfaceMonos = ifaceMonos,
            crArgVecs = contextArgs,
          }
          (reg :: restRegs, (m, ty, tvs) :: restTvs)
        None =>
          unify mctx v member.smOwned.bsValue
          (restRegs, restTvs)

-- The environment entry a signature [ty] alone determines, before its binding's
-- body is inferred: the scheme it declares and the predicates of its context.
-- Forcing the binding performs the row the signature leads with, or
-- [inferredForce] where it writes none.
export
contractBinding : ModuleCtx -> Ty -> Option EffRow -> EnvBinding
contractBinding mctx ty inferredForce =
  let SigScheme { ssScheme = declared, ssVars = tvs, ssSigVars = sigVars } =
    sigToSchemeTvs mctx ty
  let slots = writtenPredicates mctx ty tvs sigVars
  let (Forall ids eids aids sources declaredForce declaredValue) = declared
  EnvBinding {
    ebValue = ValueScheme {
      vsScheme =
        Forall
          ids
          eids
          aids
          sources
          (optionOr declaredForce inferredForce)
          declaredValue,
      vsDeclared = Some CDeclared {
        cdSlots = predicateSlotCSlots slots,
        cdPrefix = CDPLen (listLen slots),
        cdArgs = predicateSlotArgs slots,
      },
    },
    ebMethodRow = None,
    ebStandalone = None,
    ebBuiltBy = None,
  }
# DESUGAR
(DUse false (UseGroup ("types" "tc_effects") ((mem "DeclaredBy" true) (mem "DeclaredContract" true) (mem "declareContract" false) (mem "instantiatedIndices" false))))
(DUse false (UseGroup ("types" "tc_scheme") ((mem "predicateSlotCSlots" false) (mem "predicateSlotArgs" false))))
(DUse false (UseGroup ("types" "tc_solve") ((mem "equateGoalIndices" false) (mem "improveAnnotatedGoals" false) (mem "uOblArgs" false))))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "annotationRowMsg" false))))
(DUse false (UseGroup ("types" "tc_solve_check") ((mem "declaredPredicateSlots" false) (mem "withKnownSupers" false))))
(DUse false (UseGroup ("types" "tc_unify") ((mem "bindFrom" false) (mem "unify" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "TcEnv" true) (mem "dynFor" false) (mem "ModuleCtx" false))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "pushTypeError" false))))
(DUse false (UseGroup ("types" "tc_slots") ((mem "CDeclared" true) (mem "CDeclaredPrefix" true) (mem "PredicateSlot" false))))
(DUse false (UseGroup ("types" "tc_recording") ((mem "openScope" false) (mem "captureScope" false))))
(DUse false (UseGroup ("types" "tc_decl_envs") ((mem "SigVars" false))))
(DUse false (UseGroup ("types" "tc_groups") ((mem "constraintVarArgMonos" false) (mem "constraintVarIfaceMonos" false) (mem "sccProtectedSignatureIds" false) (mem "sigConstraintArgTys" false) (mem "sigConstraints" false))))
(DUse false (UseGroup ("types" "tc_boundary_goals") ((mem "DeclaringBinder" true) (mem "WrittenContext" true))))
(DUse false (UseGroup ("types" "tc_decls_alias") ((mem "signatureSpine" false))))
(DUse false (UseGroup ("types" "tc_state") ((mem "callUOblsWindow" false) (mem "currentScopeStore" false) (mem "wWindow" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "monoUnboundIds" false))))
(DUse false (UseGroup ("types" "tc_bodies") ((mem "ConstraintReg" true) (mem "ScopedMember" false))))
(DUse false (UseGroup ("types" "tc_occurrence") ((mem "noteDeclaration" false))))
(DUse false (UseGroup ("types" "tc_decls") ((mem "declaredVarMonos" false) (mem "sigVarsIn" false) (mem "instantiateSigTracked" false) (mem "sigToSchemeTvs" false) (mem "SigScheme" true))))
(DUse false (UseGroup ("types" "tc_bindings") ((mem "EnvBinding" true) (mem "ValueScheme" true))))
(DUse false (UseGroup ("types" "tc_vars") ((mem "monoUnboundVarLevels" false))))
(DUse false (UseGroup ("types" "tc_written_context") ((mem "checkWrittenContext" false) (mem "gateRefutesSigned" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Ty" true))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "EffRow" true) (mem "pureRow" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" true) (mem "Scheme" true))))
(DUse false (UseGroup ("types" "scopes") ((mem "ScopeOwner" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omFromNames" false) (mem "omHasKey" false) (mem "omLookup" false) (mem "omSize" false))))
(DUse false (UseGroup ("types" "evidence") ((mem "ScopeId" true))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "anyList" false) (mem "listLen" false) (mem "filterList" false))))
(DUse false (UseAlias ("types" "scopes") "Scopes"))
(DTypeSig true "openAnnotationScope" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "PredicateSlot")) (TyCon "ScopeId")))))
(DFunDef false "openAnnotationScope" ((PVar "mctx") PWild (PList)) (EApp (EApp (EVar "captureScope") (EVar "mctx")) (ELit LUnit)))
(DFunDef false "openAnnotationScope" ((PVar "mctx") (PVar "annot") (PVar "given")) (EBlock (DoLet false false (PVar "parent") (EApp (EApp (EVar "captureScope") (EVar "mctx")) (ELit LUnit))) (DoLet false false (PVar "store") (EApp (EApp (EVar "currentScopeStore") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit))) (DoLet false false (PVar "scope") (EApp (EApp (EApp (EApp (EApp (EVar "Scopes.freshScope") (EVar "store")) (EApp (EVar "Some") (EVar "parent"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (EFieldAccess (EApp (EApp (EVar "Scopes.scopeFrame") (EVar "store")) (EVar "parent")) "sfModuleId")) (EVar "AnnotationOwner"))) (DoLet false false PWild (EApp (EApp (EVar "declareContract") (EVar "mctx")) (ERecordCreate "DeclaredContract" ((fa "dclBy" (EVar "ByAnnotation")) (fa "dclScope" (EVar "scope")) (fa "dclHeads" (EListLit)) (fa "dclType" (EVar "annot")) (fa "dclForce" (EVar "pureRow")) (fa "dclContext" (EVar "given")))))) (DoExpr (EApp (EApp (EVar "openScope") (EVar "mctx")) (EVar "scope"))) (DoExpr (EVar "scope"))))
(DTypeSig true "checkAnnotatedGoals" (TyFun (TyCon "TcEnv") (TyFun (TyTuple (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "List") (TyCon "PredicateSlot"))) (TyFun (TyCon "ScopeId") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit")))))))
(DFunDef false "checkAnnotatedGoals" ((PVar "env") (PTuple (PVar "ty") (PVar "own") (PVar "given")) (PVar "scope") (PVar "oblN0") (PVar "callN0")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (DoLet false false (PVar "annotation") (EListLit (ETuple (ELit (LString "")) (EVar "ty") (EVar "own")))) (DoLet false false (PVar "declared") (EApp (EVar "sccProtectedSignatureIds") (EVar "annotation"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "omSize") (EVar "declared")) (ELit (LInt 0))) (ELit LUnit) (EBlock (DoLet false false (PVar "goals") (EBinOp "++" (EApp (EApp (EVar "wWindow") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls")) (EVar "oblN0")) (EApp (EApp (EVar "callUOblsWindow") (EVar "mctx")) (EVar "callN0")))) (DoLet false false (PVar "givens") (EApp (EApp (EVar "withKnownSupers") (EVar "mctx")) (EVar "given"))) (DoExpr (EApp (EApp (EApp (EVar "improveAnnotatedGoals") (EFieldAccess (EVar "env") "teDyn")) (EVar "declared")) (EVar "goals"))) (DoLet false true (PVar "mentionsOwn") (ELam ((PVar "args")) (EApp (EApp (EVar "anyList") (ELam ((PVar "id")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "id"))) (EVar "declared")))) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "args"))))) (DoExpr (EApp (EApp (EApp (EVar "equateGoalIndices") (EFieldAccess (EVar "env") "teDyn")) (EVar "declared")) (EApp (EApp (EVar "filterList") (EBinOp ">>" (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "mentionsOwn"))) (EVar "goals")))) (DoExpr (EApp (EApp (EApp (EVar "checkWrittenContext") (EVar "mctx")) (ERecordCreate "WrittenContext" ((fa "wcBinder" (EApp (EVar "DeclaredByAnnotation") (EVar "scope"))) (fa "wcVarMaps" (EVar "annotation")) (fa "wcVars" (EVar "declared")) (fa "wcRigid" (EVar "declared")) (fa "wcGivens" (EVar "givens")) (fa "wcReported" (EApp (EVar "gateRefutesSigned") (EVar "mctx")))))) (EVar "goals"))))))))
(DTypeSig true "writtenPredicates" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "SigVars") (TyApp (TyCon "List") (TyCon "PredicateSlot")))))))
(DFunDef false "writtenPredicates" ((PVar "mctx") (PVar "ty") (PVar "tvs") (PVar "sigVars")) (EApp (EApp (EVar "declaredPredicateSlots") (EApp (EApp (EVar "constraintVarIfaceMonos") (EApp (EVar "sigConstraints") (EVar "ty"))) (EVar "tvs"))) (EApp (EApp (EApp (EApp (EVar "constraintVarArgMonos") (EVar "mctx")) (EApp (EVar "sigConstraintArgTys") (EVar "ty"))) (EVar "sigVars")) (EVar "tvs"))))
(DTypeSig true "standsAtLevel" (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "standsAtLevel" ((PVar "level") (PVar "t")) (EApp (EApp (EVar "allList") (EBinOp ">>" (EVar "snd") (ELam ((PVar "$sec$s")) (EBinOp ">=" (EVar "$sec$s") (EVar "level"))))) (EApp (EVar "monoUnboundVarLevels") (EVar "t"))))
(DTypeSig true "checkAnnotationRow" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyCon "Unit"))))
(DFunDef false "checkAnnotationRow" ((PVar "mctx") (PVar "ty")) (EMatch (EApp (EApp (EVar "signatureSpine") (EVar "mctx")) (EVar "ty")) (arm (POr (PCon "TyEffect" PWild PWild PWild) (PCon "TyConstrained" PWild (PCon "TyEffect" PWild PWild PWild))) () (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EVar "TEffectKindMismatch")) (EApp (EVar "annotationRowMsg") (EVar "ty")))) (arm PWild () (ELit LUnit))))
(DTypeSig true "declareRigidVars" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit"))))
(DFunDef false "declareRigidVars" ((PVar "_mctx") (PList)) (ELit LUnit))
(DFunDef false "declareRigidVars" ((PVar "mctx") (PVar "keys")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "declaredSigVarIds")) (EApp (EApp (EVar "omFromNames") (EVar "keys")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "declaredSigVarIds") "value"))))
(DTypeSig true "preunifySigsEx" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "ScopedMember")) (TyTuple (TyApp (TyCon "List") (TyCon "ConstraintReg")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono")))))))))
(DFunDef false "preunifySigsEx" ((PVar "mctx") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ETuple (EListLit) (EListLit))) (clause ((PCons (PVar "member") (PVar "rest"))) (EBlock (DoLet false false (PVar "m") (EFieldAccess (EVar "member") "smName")) (DoLet false false (PVar "v") (EFieldAccess (EVar "member") "smMono")) (DoLet false false (PTuple (PVar "restRegs") (PVar "restTvs")) (EApp (EVar "go") (EVar "rest"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "m")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "sigTyMapRef") "value")) (arm (PCon "Some" (PVar "ty")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "member") "smSigned")) (EVar "True"))) (DoLet false false (PTuple (PVar "signedMono") (PVar "tvs") (PVar "sigVars") (PVar "forceBound")) (EApp (EApp (EVar "instantiateSigTracked") (EVar "mctx")) (EVar "ty"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "noteDeclaration") (EVar "mctx")) (EFieldAccess (EVar "member") "smScope")) (EVar "tvs")) (EVar "None"))) (DoLet false false (PVar "contextArgs") (EApp (EApp (EApp (EApp (EVar "constraintVarArgMonos") (EVar "mctx")) (EApp (EVar "sigConstraintArgTys") (EVar "ty"))) (EVar "sigVars")) (EVar "tvs"))) (DoLet false false (PVar "ifaceMonos") (EApp (EApp (EVar "constraintVarIfaceMonos") (EApp (EVar "sigConstraints") (EVar "ty"))) (EVar "tvs"))) (DoLet false false (PVar "contract") (ERecordCreate "DeclaredContract" ((fa "dclBy" (EVar "ByDeclaration")) (fa "dclScope" (EFieldAccess (EVar "member") "smScope")) (fa "dclHeads" (EListLit)) (fa "dclType" (EVar "signedMono")) (fa "dclForce" (EApp (EApp (EVar "optionOr") (EVar "pureRow")) (EVar "forceBound"))) (fa "dclContext" (EApp (EApp (EVar "declaredPredicateSlots") (EVar "ifaceMonos")) (EVar "contextArgs")))))) (DoLet false false (PVar "named") (EApp (EVar "instantiatedIndices") (EVar "contract"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "member") "smDeclaredVars")) (EApp (EApp (EVar "declaredVarMonos") (EVar "tvs")) (EApp (EApp (EApp (EVar "sigVarsIn") (EFieldAccess (EVar "named") "dxRows")) (EFieldAccess (EVar "named") "dxAuths")) (EVar "sigVars"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "member") "smDeclared")) (EApp (EApp (EVar "declareContract") (EVar "mctx")) (EVar "contract")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "member") "smForceBound")) (EVar "forceBound"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "member") "smRecursive")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "contractBinding") (EVar "mctx")) (EVar "ty")) (EIf (EApp (EVar "isSome") (EVar "forceBound")) (EVar "None") (EFieldAccess (EVar "member") "smForce")))))) (DoExpr (EApp (EApp (EApp (EVar "bindFrom") (EApp (EVar "dynFor") (EVar "mctx"))) (EVar "v")) (EVar "signedMono"))) (DoLet false false (PVar "reg") (ERecordCreate "ConstraintReg" ((fa "crName" (EVar "m")) (fa "crScope" (EFieldAccess (EVar "member") "smScope")) (fa "crSigVars" (EVar "sigVars")) (fa "crIfaceMonos" (EVar "ifaceMonos")) (fa "crArgVecs" (EVar "contextArgs"))))) (DoExpr (ETuple (EBinOp "::" (EVar "reg") (EVar "restRegs")) (EBinOp "::" (ETuple (EVar "m") (EVar "ty") (EVar "tvs")) (EVar "restTvs")))))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EApp (EVar "unify") (EVar "mctx")) (EVar "v")) (EFieldAccess (EFieldAccess (EVar "member") "smOwned") "bsValue"))) (DoExpr (ETuple (EVar "restRegs") (EVar "restTvs"))))))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "contractBinding" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "Option") (TyCon "EffRow")) (TyCon "EnvBinding")))))
(DFunDef false "contractBinding" ((PVar "mctx") (PVar "ty") (PVar "inferredForce")) (EBlock (DoLet false false (PRec "SigScheme" ((rf "ssScheme" (PVar "declared")) (rf "ssVars" (PVar "tvs")) (rf "ssSigVars" (PVar "sigVars"))) false) (EApp (EApp (EVar "sigToSchemeTvs") (EVar "mctx")) (EVar "ty"))) (DoLet false false (PVar "slots") (EApp (EApp (EApp (EApp (EVar "writtenPredicates") (EVar "mctx")) (EVar "ty")) (EVar "tvs")) (EVar "sigVars"))) (DoLet false false (PCon "Forall" (PVar "ids") (PVar "eids") (PVar "aids") (PVar "sources") (PVar "declaredForce") (PVar "declaredValue")) (EVar "declared")) (DoExpr (ERecordCreate "EnvBinding" ((fa "ebValue" (ERecordCreate "ValueScheme" ((fa "vsScheme" (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Forall") (EVar "ids")) (EVar "eids")) (EVar "aids")) (EVar "sources")) (EApp (EApp (EVar "optionOr") (EVar "declaredForce")) (EVar "inferredForce"))) (EVar "declaredValue"))) (fa "vsDeclared" (EApp (EVar "Some") (ERecordCreate "CDeclared" ((fa "cdSlots" (EApp (EVar "predicateSlotCSlots") (EVar "slots"))) (fa "cdPrefix" (EApp (EVar "CDPLen") (EApp (EVar "listLen") (EVar "slots")))) (fa "cdArgs" (EApp (EVar "predicateSlotArgs") (EVar "slots")))))))))) (fa "ebMethodRow" (EVar "None")) (fa "ebStandalone" (EVar "None")) (fa "ebBuiltBy" (EVar "None")))))))
# MARK
(DUse false (UseGroup ("types" "tc_effects") ((mem "DeclaredBy" true) (mem "DeclaredContract" true) (mem "declareContract" false) (mem "instantiatedIndices" false))))
(DUse false (UseGroup ("types" "tc_scheme") ((mem "predicateSlotCSlots" false) (mem "predicateSlotArgs" false))))
(DUse false (UseGroup ("types" "tc_solve") ((mem "equateGoalIndices" false) (mem "improveAnnotatedGoals" false) (mem "uOblArgs" false))))
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "annotationRowMsg" false))))
(DUse false (UseGroup ("types" "tc_solve_check") ((mem "declaredPredicateSlots" false) (mem "withKnownSupers" false))))
(DUse false (UseGroup ("types" "tc_unify") ((mem "bindFrom" false) (mem "unify" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "TcEnv" true) (mem "dynFor" false) (mem "ModuleCtx" false))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "pushTypeError" false))))
(DUse false (UseGroup ("types" "tc_slots") ((mem "CDeclared" true) (mem "CDeclaredPrefix" true) (mem "PredicateSlot" false))))
(DUse false (UseGroup ("types" "tc_recording") ((mem "openScope" false) (mem "captureScope" false))))
(DUse false (UseGroup ("types" "tc_decl_envs") ((mem "SigVars" false))))
(DUse false (UseGroup ("types" "tc_groups") ((mem "constraintVarArgMonos" false) (mem "constraintVarIfaceMonos" false) (mem "sccProtectedSignatureIds" false) (mem "sigConstraintArgTys" false) (mem "sigConstraints" false))))
(DUse false (UseGroup ("types" "tc_boundary_goals") ((mem "DeclaringBinder" true) (mem "WrittenContext" true))))
(DUse false (UseGroup ("types" "tc_decls_alias") ((mem "signatureSpine" false))))
(DUse false (UseGroup ("types" "tc_state") ((mem "callUOblsWindow" false) (mem "currentScopeStore" false) (mem "wWindow" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "monoUnboundIds" false))))
(DUse false (UseGroup ("types" "tc_bodies") ((mem "ConstraintReg" true) (mem "ScopedMember" false))))
(DUse false (UseGroup ("types" "tc_occurrence") ((mem "noteDeclaration" false))))
(DUse false (UseGroup ("types" "tc_decls") ((mem "declaredVarMonos" false) (mem "sigVarsIn" false) (mem "instantiateSigTracked" false) (mem "sigToSchemeTvs" false) (mem "SigScheme" true))))
(DUse false (UseGroup ("types" "tc_bindings") ((mem "EnvBinding" true) (mem "ValueScheme" true))))
(DUse false (UseGroup ("types" "tc_vars") ((mem "monoUnboundVarLevels" false))))
(DUse false (UseGroup ("types" "tc_written_context") ((mem "checkWrittenContext" false) (mem "gateRefutesSigned" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Ty" true))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "EffRow" true) (mem "pureRow" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" true) (mem "Scheme" true))))
(DUse false (UseGroup ("types" "scopes") ((mem "ScopeOwner" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omFromNames" false) (mem "omHasKey" false) (mem "omLookup" false) (mem "omSize" false))))
(DUse false (UseGroup ("types" "evidence") ((mem "ScopeId" true))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "anyList" false) (mem "listLen" false) (mem "filterList" false))))
(DUse false (UseAlias ("types" "scopes") "Scopes"))
(DTypeSig true "openAnnotationScope" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyCon "PredicateSlot")) (TyCon "ScopeId")))))
(DFunDef false "openAnnotationScope" ((PVar "mctx") PWild (PList)) (EApp (EApp (EVar "captureScope") (EVar "mctx")) (ELit LUnit)))
(DFunDef false "openAnnotationScope" ((PVar "mctx") (PVar "annot") (PVar "given")) (EBlock (DoLet false false (PVar "parent") (EApp (EApp (EVar "captureScope") (EVar "mctx")) (ELit LUnit))) (DoLet false false (PVar "store") (EApp (EApp (EVar "currentScopeStore") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit))) (DoLet false false (PVar "scope") (EApp (EApp (EApp (EApp (EApp (EVar "Scopes.freshScope") (EVar "store")) (EApp (EVar "Some") (EVar "parent"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (EFieldAccess (EApp (EApp (EVar "Scopes.scopeFrame") (EVar "store")) (EVar "parent")) "sfModuleId")) (EVar "AnnotationOwner"))) (DoLet false false PWild (EApp (EApp (EVar "declareContract") (EVar "mctx")) (ERecordCreate "DeclaredContract" ((fa "dclBy" (EVar "ByAnnotation")) (fa "dclScope" (EVar "scope")) (fa "dclHeads" (EListLit)) (fa "dclType" (EVar "annot")) (fa "dclForce" (EVar "pureRow")) (fa "dclContext" (EVar "given")))))) (DoExpr (EApp (EApp (EVar "openScope") (EVar "mctx")) (EVar "scope"))) (DoExpr (EVar "scope"))))
(DTypeSig true "checkAnnotatedGoals" (TyFun (TyCon "TcEnv") (TyFun (TyTuple (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "List") (TyCon "PredicateSlot"))) (TyFun (TyCon "ScopeId") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit")))))))
(DFunDef false "checkAnnotatedGoals" ((PVar "env") (PTuple (PVar "ty") (PVar "own") (PVar "given")) (PVar "scope") (PVar "oblN0") (PVar "callN0")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EFieldAccess (EVar "env") "teDyn") "dcModule")) (DoLet false false (PVar "annotation") (EListLit (ETuple (ELit (LString "")) (EVar "ty") (EVar "own")))) (DoLet false false (PVar "declared") (EApp (EVar "sccProtectedSignatureIds") (EVar "annotation"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "omSize") (EVar "declared")) (ELit (LInt 0))) (ELit LUnit) (EBlock (DoLet false false (PVar "goals") (EBinOp "++" (EApp (EApp (EVar "wWindow") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "implObls")) (EVar "oblN0")) (EApp (EApp (EVar "callUOblsWindow") (EVar "mctx")) (EVar "callN0")))) (DoLet false false (PVar "givens") (EApp (EApp (EVar "withKnownSupers") (EVar "mctx")) (EVar "given"))) (DoExpr (EApp (EApp (EApp (EVar "improveAnnotatedGoals") (EFieldAccess (EVar "env") "teDyn")) (EVar "declared")) (EVar "goals"))) (DoLet false true (PVar "mentionsOwn") (ELam ((PVar "args")) (EApp (EApp (EVar "anyList") (ELam ((PVar "id")) (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EVar "id"))) (EVar "declared")))) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "args"))))) (DoExpr (EApp (EApp (EApp (EVar "equateGoalIndices") (EFieldAccess (EVar "env") "teDyn")) (EVar "declared")) (EApp (EApp (EVar "filterList") (EBinOp ">>" (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "mentionsOwn"))) (EVar "goals")))) (DoExpr (EApp (EApp (EApp (EVar "checkWrittenContext") (EVar "mctx")) (ERecordCreate "WrittenContext" ((fa "wcBinder" (EApp (EVar "DeclaredByAnnotation") (EVar "scope"))) (fa "wcVarMaps" (EVar "annotation")) (fa "wcVars" (EVar "declared")) (fa "wcRigid" (EVar "declared")) (fa "wcGivens" (EVar "givens")) (fa "wcReported" (EApp (EVar "gateRefutesSigned") (EVar "mctx")))))) (EVar "goals"))))))))
(DTypeSig true "writtenPredicates" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyFun (TyCon "SigVars") (TyApp (TyCon "List") (TyCon "PredicateSlot")))))))
(DFunDef false "writtenPredicates" ((PVar "mctx") (PVar "ty") (PVar "tvs") (PVar "sigVars")) (EApp (EApp (EVar "declaredPredicateSlots") (EApp (EApp (EVar "constraintVarIfaceMonos") (EApp (EVar "sigConstraints") (EVar "ty"))) (EVar "tvs"))) (EApp (EApp (EApp (EApp (EVar "constraintVarArgMonos") (EVar "mctx")) (EApp (EVar "sigConstraintArgTys") (EVar "ty"))) (EVar "sigVars")) (EVar "tvs"))))
(DTypeSig true "standsAtLevel" (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "standsAtLevel" ((PVar "level") (PVar "t")) (EApp (EApp (EVar "allList") (EBinOp ">>" (EVar "snd") (ELam ((PVar "$sec$s")) (EBinOp ">=" (EVar "$sec$s") (EVar "level"))))) (EApp (EVar "monoUnboundVarLevels") (EVar "t"))))
(DTypeSig true "checkAnnotationRow" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyCon "Unit"))))
(DFunDef false "checkAnnotationRow" ((PVar "mctx") (PVar "ty")) (EMatch (EApp (EApp (EVar "signatureSpine") (EVar "mctx")) (EVar "ty")) (arm (POr (PCon "TyEffect" PWild PWild PWild) (PCon "TyConstrained" PWild (PCon "TyEffect" PWild PWild PWild))) () (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EVar "TEffectKindMismatch")) (EApp (EVar "annotationRowMsg") (EVar "ty")))) (arm PWild () (ELit LUnit))))
(DTypeSig true "declareRigidVars" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit"))))
(DFunDef false "declareRigidVars" ((PVar "_mctx") (PList)) (ELit LUnit))
(DFunDef false "declareRigidVars" ((PVar "mctx") (PVar "keys")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "declaredSigVarIds")) (EApp (EApp (EVar "omFromNames") (EVar "keys")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "declaredSigVarIds") "value"))))
(DTypeSig true "preunifySigsEx" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "ScopedMember")) (TyTuple (TyApp (TyCon "List") (TyCon "ConstraintReg")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Ty") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono")))))))))
(DFunDef false "preunifySigsEx" ((PVar "mctx") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ETuple (EListLit) (EListLit))) (clause ((PCons (PVar "member") (PVar "rest"))) (EBlock (DoLet false false (PVar "m") (EFieldAccess (EVar "member") "smName")) (DoLet false false (PVar "v") (EFieldAccess (EVar "member") "smMono")) (DoLet false false (PTuple (PVar "restRegs") (PVar "restTvs")) (EApp (EVar "go") (EVar "rest"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "m")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "sigTyMapRef") "value")) (arm (PCon "Some" (PVar "ty")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "member") "smSigned")) (EVar "True"))) (DoLet false false (PTuple (PVar "signedMono") (PVar "tvs") (PVar "sigVars") (PVar "forceBound")) (EApp (EApp (EVar "instantiateSigTracked") (EVar "mctx")) (EVar "ty"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "noteDeclaration") (EVar "mctx")) (EFieldAccess (EVar "member") "smScope")) (EVar "tvs")) (EVar "None"))) (DoLet false false (PVar "contextArgs") (EApp (EApp (EApp (EApp (EVar "constraintVarArgMonos") (EVar "mctx")) (EApp (EVar "sigConstraintArgTys") (EVar "ty"))) (EVar "sigVars")) (EVar "tvs"))) (DoLet false false (PVar "ifaceMonos") (EApp (EApp (EVar "constraintVarIfaceMonos") (EApp (EVar "sigConstraints") (EVar "ty"))) (EVar "tvs"))) (DoLet false false (PVar "contract") (ERecordCreate "DeclaredContract" ((fa "dclBy" (EVar "ByDeclaration")) (fa "dclScope" (EFieldAccess (EVar "member") "smScope")) (fa "dclHeads" (EListLit)) (fa "dclType" (EVar "signedMono")) (fa "dclForce" (EApp (EApp (EVar "optionOr") (EVar "pureRow")) (EVar "forceBound"))) (fa "dclContext" (EApp (EApp (EVar "declaredPredicateSlots") (EVar "ifaceMonos")) (EVar "contextArgs")))))) (DoLet false false (PVar "named") (EApp (EVar "instantiatedIndices") (EVar "contract"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "member") "smDeclaredVars")) (EApp (EApp (EVar "declaredVarMonos") (EVar "tvs")) (EApp (EApp (EApp (EVar "sigVarsIn") (EFieldAccess (EVar "named") "dxRows")) (EFieldAccess (EVar "named") "dxAuths")) (EVar "sigVars"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "member") "smDeclared")) (EApp (EApp (EVar "declareContract") (EVar "mctx")) (EVar "contract")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "member") "smForceBound")) (EVar "forceBound"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "member") "smRecursive")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "contractBinding") (EVar "mctx")) (EVar "ty")) (EIf (EApp (EVar "isSome") (EVar "forceBound")) (EVar "None") (EFieldAccess (EVar "member") "smForce")))))) (DoExpr (EApp (EApp (EApp (EVar "bindFrom") (EApp (EVar "dynFor") (EVar "mctx"))) (EVar "v")) (EVar "signedMono"))) (DoLet false false (PVar "reg") (ERecordCreate "ConstraintReg" ((fa "crName" (EVar "m")) (fa "crScope" (EFieldAccess (EVar "member") "smScope")) (fa "crSigVars" (EVar "sigVars")) (fa "crIfaceMonos" (EVar "ifaceMonos")) (fa "crArgVecs" (EVar "contextArgs"))))) (DoExpr (ETuple (EBinOp "::" (EVar "reg") (EVar "restRegs")) (EBinOp "::" (ETuple (EVar "m") (EVar "ty") (EVar "tvs")) (EVar "restTvs")))))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EApp (EVar "unify") (EVar "mctx")) (EVar "v")) (EFieldAccess (EFieldAccess (EVar "member") "smOwned") "bsValue"))) (DoExpr (ETuple (EVar "restRegs") (EVar "restTvs"))))))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "contractBinding" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Ty") (TyFun (TyApp (TyCon "Option") (TyCon "EffRow")) (TyCon "EnvBinding")))))
(DFunDef false "contractBinding" ((PVar "mctx") (PVar "ty") (PVar "inferredForce")) (EBlock (DoLet false false (PRec "SigScheme" ((rf "ssScheme" (PVar "declared")) (rf "ssVars" (PVar "tvs")) (rf "ssSigVars" (PVar "sigVars"))) false) (EApp (EApp (EVar "sigToSchemeTvs") (EVar "mctx")) (EVar "ty"))) (DoLet false false (PVar "slots") (EApp (EApp (EApp (EApp (EVar "writtenPredicates") (EVar "mctx")) (EVar "ty")) (EVar "tvs")) (EVar "sigVars"))) (DoLet false false (PCon "Forall" (PVar "ids") (PVar "eids") (PVar "aids") (PVar "sources") (PVar "declaredForce") (PVar "declaredValue")) (EVar "declared")) (DoExpr (ERecordCreate "EnvBinding" ((fa "ebValue" (ERecordCreate "ValueScheme" ((fa "vsScheme" (EApp (EApp (EApp (EApp (EApp (EApp (EVar "Forall") (EVar "ids")) (EVar "eids")) (EVar "aids")) (EVar "sources")) (EApp (EApp (EVar "optionOr") (EVar "declaredForce")) (EVar "inferredForce"))) (EVar "declaredValue"))) (fa "vsDeclared" (EApp (EVar "Some") (ERecordCreate "CDeclared" ((fa "cdSlots" (EApp (EVar "predicateSlotCSlots") (EVar "slots"))) (fa "cdPrefix" (EApp (EVar "CDPLen") (EApp (EVar "listLen") (EVar "slots")))) (fa "cdArgs" (EApp (EVar "predicateSlotArgs") (EVar "slots")))))))))) (fa "ebMethodRow" (EVar "None")) (fa "ebStandalone" (EVar "None")) (fa "ebBuiltBy" (EVar "None")))))))
