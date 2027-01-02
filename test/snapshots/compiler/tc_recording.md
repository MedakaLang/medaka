# META
source_lines=153
stages=DESUGAR,MARK
# SOURCE
-- tc_recording: what inference records for a later judgment: the effects a body performs with
-- their sites, the row relations a scope defers, class obligations, file values and
-- absorptions; and the opening and closing of the scope that collects them.
--
-- Spec: EFFECTS section 2.4, section 5; DICT section 4 (the goals a use poses).
--
-- Closure rule: this module may not import `tc_unify` or a module above it.

import types.tc_goals.{
  ObligationSite(..), OblProjection(..), Predicate(..), Provenance(..),
  UObligation(..)
}
import types.tc_types.{ModuleCtx}
import types.tc_state.{wPush, currentScopeStore}
import types.tc_held.{AbsorptionEvent(..)}
import types.effect_rows.{
  Atom(..), EffRow(..), Effvar(..), atomAuth, atomKey, rowFlat
}
import types.repr.{Mono(..)}
import frontend.ast.{Loc(..)}
import types.evidence.{ScopeId(..)}
import support.ordmap.{omInsert, omLookup}
import types.effect_infer.{recordEffect}
import types.effect_solver as EffectSolver
import types.scopes as Scopes

-- Accumulation records what ran. It never solves the performed row's variables:
-- two independently effectful computations contribute their join, not equality.
export
performEffect : ModuleCtx -> Ref (List EffRow) -> EffRow -> Unit
performEffect mctx cur eff =
  recordEffectSites mctx eff
  recordEffect cur eff

-- Most performed rows carry no atom of their own: a pure call costs nothing
-- here, and a row that is one open tail is kept as it is, since the key is built
-- only for an atom that is present.  A row that is only a tail already solved
-- carries the atoms it was solved to, as `async.run`'s row does once its
-- argument has fixed it, and is followed.
recordEffectSites : ModuleCtx -> EffRow -> Unit
recordEffectSites _mctx (EffRow [] None) = ()
recordEffectSites mctx (eff@(EffRow [] (Some cell))) = match cell.value
  EUnbound _ _ => match mctx.mcLoc
    Some loc =>
      mctx.mcCells.openRowSites :=
        (mctx.mcCells.currentFn.value, eff, loc)
          :: mctx.mcCells.openRowSites.value
    None => ()
  _ => recordAtomSites mctx eff
recordEffectSites mctx eff = recordAtomSites mctx eff

recordAtomSites : ModuleCtx -> EffRow -> Unit
recordAtomSites mctx eff =
  fold
    (_ atom =>
      let key = effectSiteKey mctx.mcCells.currentFn.value (atomKey atom)
      let sites = optionOr [] (omLookup key mctx.mcCells.effectSitesRef.value)
      mctx.mcCells.effectSitesRef :=
        omInsert
          key
          ((atomAuth atom, mctx.mcLoc) :: sites)
          mctx.mcCells.effectSitesRef.value)
    ()
    (fst (rowFlat eff))

export
effectSiteKey : String -> String -> String
effectSiteKey fn label = "\{fn}\t\{label}"

export
obligationSiteHere : ModuleCtx -> Bool -> ObligationSite
obligationSiteHere mctx covering = ObligationSite {
  osLoc = mctx.mcLoc,
  osBody = mctx.mcJudged,
  osFn = mctx.mcCells.currentFn.value,
  osCovering = covering,
  osPlainPart = False,
}

export
deferEffectRelation : ModuleCtx -> Bool -> EffRow -> EffRow -> Unit
deferEffectRelation mctx exact lower upper =
  EffectSolver.recordRelation
    mctx.mcCells.effectSummaries
    exact
    (obligationSiteHere mctx False)
    lower
    upper

-- The single recorder for the (now-ported) call channel: every producer becomes a
-- thin caller stamping its own provenance.
export
recordObl : ModuleCtx -> Predicate -> Int -> Provenance -> Option Loc -> Unit
recordObl mctx p originId prov loc =
  recordOblAt mctx p originId prov loc (captureScope mctx ())

export
recordOblAt : ModuleCtx ->
  Predicate ->
  Int ->
  Provenance ->
  Option Loc ->
  ScopeId ->
  Unit
recordOblAt mctx p originId prov loc scope = wPush
  mctx.mcCells.obls
  UObligation {
    pred = p,
    originId = originId,
    prov = prov,
    loc = loc,
    uoScope = scope,
    oblProj = OpProjected,
  }

-- Record that the tail [cell] absorbed each of the atoms, at the span of the construct
-- around the check (`AbsorptionEvent`).
export
recordAbsorptions : ModuleCtx -> List Atom -> Ref Effvar -> Unit
recordAbsorptions mctx xs0 cell = go xs0
  where
    go [] = ()
    go (a :: rest) =
      wPush mctx.mcCells.absorptions AbsorptionEvent {
        atom = a,
        cell = cell,
        loc = mctx.mcLoc,
      }
      go rest

export
captureScope : ModuleCtx -> Unit -> ScopeId
captureScope mctx _ = Scopes.captureScopeCursor mctx.mcCells.currentScope.value

export
closeScope : ModuleCtx -> Unit -> Unit
closeScope mctx _ =
  mctx.mcCells.currentScope :=
    Scopes.closeScopeCursor
      (currentScopeStore mctx.mcGraph ())
      mctx.mcCells.currentScope.value

export
openScope : ModuleCtx -> ScopeId -> Unit
openScope mctx sid = mctx.mcCells.currentScope := Scopes.openScopeCursor sid

-- Container covariance cannot install a confinement wrapper on a function
-- already packed inside the value. Retain the directed flows until the row
-- solver closes, including the lower rows of produced-value joins.
export
recordFileValueFlow : ModuleCtx -> Option Loc -> Mono -> Mono -> Unit
recordFileValueFlow mctx loc upper lower =
  wPush mctx.mcCells.fileValueFlows (loc, upper, lower)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_goals") ((mem "ObligationSite" true) (mem "OblProjection" true) (mem "Predicate" true) (mem "Provenance" true) (mem "UObligation" true))))
(DUse false (UseGroup ("types" "tc_types") ((mem "ModuleCtx" false))))
(DUse false (UseGroup ("types" "tc_state") ((mem "wPush" false) (mem "currentScopeStore" false))))
(DUse false (UseGroup ("types" "tc_held") ((mem "AbsorptionEvent" true))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "Atom" true) (mem "EffRow" true) (mem "Effvar" true) (mem "atomAuth" false) (mem "atomKey" false) (mem "rowFlat" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("types" "evidence") ((mem "ScopeId" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("types" "effect_infer") ((mem "recordEffect" false))))
(DUse false (UseAlias ("types" "effect_solver") "EffectSolver"))
(DUse false (UseAlias ("types" "scopes") "Scopes"))
(DTypeSig true "performEffect" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "EffRow"))) (TyFun (TyCon "EffRow") (TyCon "Unit")))))
(DFunDef false "performEffect" ((PVar "mctx") (PVar "cur") (PVar "eff")) (EBlock (DoExpr (EApp (EApp (EVar "recordEffectSites") (EVar "mctx")) (EVar "eff"))) (DoExpr (EApp (EApp (EVar "recordEffect") (EVar "cur")) (EVar "eff")))))
(DTypeSig false "recordEffectSites" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "EffRow") (TyCon "Unit"))))
(DFunDef false "recordEffectSites" ((PVar "_mctx") (PCon "EffRow" (PList) (PCon "None"))) (ELit LUnit))
(DFunDef false "recordEffectSites" ((PVar "mctx") (PAs "eff" (PCon "EffRow" (PList) (PCon "Some" (PVar "cell"))))) (EMatch (EFieldAccess (EVar "cell") "value") (arm (PCon "EUnbound" PWild PWild) () (EMatch (EFieldAccess (EVar "mctx") "mcLoc") (arm (PCon "Some" (PVar "loc")) () (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openRowSites")) (EBinOp "::" (ETuple (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentFn") "value") (EVar "eff") (EVar "loc")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openRowSites") "value")))) (arm (PCon "None") () (ELit LUnit)))) (arm PWild () (EApp (EApp (EVar "recordAtomSites") (EVar "mctx")) (EVar "eff")))))
(DFunDef false "recordEffectSites" ((PVar "mctx") (PVar "eff")) (EApp (EApp (EVar "recordAtomSites") (EVar "mctx")) (EVar "eff")))
(DTypeSig false "recordAtomSites" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "EffRow") (TyCon "Unit"))))
(DFunDef false "recordAtomSites" ((PVar "mctx") (PVar "eff")) (EApp (EApp (EApp (EVar "fold") (ELam (PWild (PVar "atom")) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EVar "effectSiteKey") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentFn") "value")) (EApp (EVar "atomKey") (EVar "atom")))) (DoLet false false (PVar "sites") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSitesRef") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSitesRef")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EBinOp "::" (ETuple (EApp (EVar "atomAuth") (EVar "atom")) (EFieldAccess (EVar "mctx") "mcLoc")) (EVar "sites"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSitesRef") "value"))))))) (ELit LUnit)) (EApp (EVar "fst") (EApp (EVar "rowFlat") (EVar "eff")))))
(DTypeSig true "effectSiteKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "effectSiteKey" ((PVar "fn") (PVar "label")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "fn"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString ""))))
(DTypeSig true "obligationSiteHere" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyCon "ObligationSite"))))
(DFunDef false "obligationSiteHere" ((PVar "mctx") (PVar "covering")) (ERecordCreate "ObligationSite" ((fa "osLoc" (EFieldAccess (EVar "mctx") "mcLoc")) (fa "osBody" (EFieldAccess (EVar "mctx") "mcJudged")) (fa "osFn" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentFn") "value")) (fa "osCovering" (EVar "covering")) (fa "osPlainPart" (EVar "False")))))
(DTypeSig true "deferEffectRelation" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyFun (TyCon "EffRow") (TyFun (TyCon "EffRow") (TyCon "Unit"))))))
(DFunDef false "deferEffectRelation" ((PVar "mctx") (PVar "exact") (PVar "lower") (PVar "upper")) (EApp (EApp (EApp (EApp (EApp (EVar "EffectSolver.recordRelation") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSummaries")) (EVar "exact")) (EApp (EApp (EVar "obligationSiteHere") (EVar "mctx")) (EVar "False"))) (EVar "lower")) (EVar "upper")))
(DTypeSig true "recordObl" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Predicate") (TyFun (TyCon "Int") (TyFun (TyCon "Provenance") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Unit")))))))
(DFunDef false "recordObl" ((PVar "mctx") (PVar "p") (PVar "originId") (PVar "prov") (PVar "loc")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recordOblAt") (EVar "mctx")) (EVar "p")) (EVar "originId")) (EVar "prov")) (EVar "loc")) (EApp (EApp (EVar "captureScope") (EVar "mctx")) (ELit LUnit))))
(DTypeSig true "recordOblAt" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Predicate") (TyFun (TyCon "Int") (TyFun (TyCon "Provenance") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ScopeId") (TyCon "Unit"))))))))
(DFunDef false "recordOblAt" ((PVar "mctx") (PVar "p") (PVar "originId") (PVar "prov") (PVar "loc") (PVar "scope")) (EApp (EApp (EVar "wPush") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "obls")) (ERecordCreate "UObligation" ((fa "pred" (EVar "p")) (fa "originId" (EVar "originId")) (fa "prov" (EVar "prov")) (fa "loc" (EVar "loc")) (fa "uoScope" (EVar "scope")) (fa "oblProj" (EVar "OpProjected"))))))
(DTypeSig true "recordAbsorptions" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyCon "Unit")))))
(DFunDef false "recordAbsorptions" ((PVar "mctx") (PVar "xs0") (PVar "cell")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "a") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EVar "wPush") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "absorptions")) (ERecordCreate "AbsorptionEvent" ((fa "atom" (EVar "a")) (fa "cell" (EVar "cell")) (fa "loc" (EFieldAccess (EVar "mctx") "mcLoc")))))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "captureScope" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Unit") (TyCon "ScopeId"))))
(DFunDef false "captureScope" ((PVar "mctx") PWild) (EApp (EVar "Scopes.captureScopeCursor") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentScope") "value")))
(DTypeSig true "closeScope" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Unit") (TyCon "Unit"))))
(DFunDef false "closeScope" ((PVar "mctx") PWild) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentScope")) (EApp (EApp (EVar "Scopes.closeScopeCursor") (EApp (EApp (EVar "currentScopeStore") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentScope") "value"))))
(DTypeSig true "openScope" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ScopeId") (TyCon "Unit"))))
(DFunDef false "openScope" ((PVar "mctx") (PVar "sid")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentScope")) (EApp (EVar "Scopes.openScopeCursor") (EVar "sid"))))
(DTypeSig true "recordFileValueFlow" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit"))))))
(DFunDef false "recordFileValueFlow" ((PVar "mctx") (PVar "loc") (PVar "upper") (PVar "lower")) (EApp (EApp (EVar "wPush") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fileValueFlows")) (ETuple (EVar "loc") (EVar "upper") (EVar "lower"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_goals") ((mem "ObligationSite" true) (mem "OblProjection" true) (mem "Predicate" true) (mem "Provenance" true) (mem "UObligation" true))))
(DUse false (UseGroup ("types" "tc_types") ((mem "ModuleCtx" false))))
(DUse false (UseGroup ("types" "tc_state") ((mem "wPush" false) (mem "currentScopeStore" false))))
(DUse false (UseGroup ("types" "tc_held") ((mem "AbsorptionEvent" true))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "Atom" true) (mem "EffRow" true) (mem "Effvar" true) (mem "atomAuth" false) (mem "atomKey" false) (mem "rowFlat" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("types" "evidence") ((mem "ScopeId" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("types" "effect_infer") ((mem "recordEffect" false))))
(DUse false (UseAlias ("types" "effect_solver") "EffectSolver"))
(DUse false (UseAlias ("types" "scopes") "Scopes"))
(DTypeSig true "performEffect" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "EffRow"))) (TyFun (TyCon "EffRow") (TyCon "Unit")))))
(DFunDef false "performEffect" ((PVar "mctx") (PVar "cur") (PVar "eff")) (EBlock (DoExpr (EApp (EApp (EVar "recordEffectSites") (EVar "mctx")) (EVar "eff"))) (DoExpr (EApp (EApp (EVar "recordEffect") (EVar "cur")) (EVar "eff")))))
(DTypeSig false "recordEffectSites" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "EffRow") (TyCon "Unit"))))
(DFunDef false "recordEffectSites" ((PVar "_mctx") (PCon "EffRow" (PList) (PCon "None"))) (ELit LUnit))
(DFunDef false "recordEffectSites" ((PVar "mctx") (PAs "eff" (PCon "EffRow" (PList) (PCon "Some" (PVar "cell"))))) (EMatch (EFieldAccess (EVar "cell") "value") (arm (PCon "EUnbound" PWild PWild) () (EMatch (EFieldAccess (EVar "mctx") "mcLoc") (arm (PCon "Some" (PVar "loc")) () (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openRowSites")) (EBinOp "::" (ETuple (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentFn") "value") (EVar "eff") (EVar "loc")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openRowSites") "value")))) (arm (PCon "None") () (ELit LUnit)))) (arm PWild () (EApp (EApp (EVar "recordAtomSites") (EVar "mctx")) (EVar "eff")))))
(DFunDef false "recordEffectSites" ((PVar "mctx") (PVar "eff")) (EApp (EApp (EVar "recordAtomSites") (EVar "mctx")) (EVar "eff")))
(DTypeSig false "recordAtomSites" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "EffRow") (TyCon "Unit"))))
(DFunDef false "recordAtomSites" ((PVar "mctx") (PVar "eff")) (EApp (EApp (EApp (EMethodRef "fold") (ELam (PWild (PVar "atom")) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EVar "effectSiteKey") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentFn") "value")) (EApp (EVar "atomKey") (EVar "atom")))) (DoLet false false (PVar "sites") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSitesRef") "value")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSitesRef")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EBinOp "::" (ETuple (EApp (EVar "atomAuth") (EVar "atom")) (EFieldAccess (EVar "mctx") "mcLoc")) (EVar "sites"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSitesRef") "value"))))))) (ELit LUnit)) (EApp (EVar "fst") (EApp (EVar "rowFlat") (EVar "eff")))))
(DTypeSig true "effectSiteKey" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "effectSiteKey" ((PVar "fn") (PVar "label")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "fn"))) (ELit (LString "\t"))) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString ""))))
(DTypeSig true "obligationSiteHere" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyCon "ObligationSite"))))
(DFunDef false "obligationSiteHere" ((PVar "mctx") (PVar "covering")) (ERecordCreate "ObligationSite" ((fa "osLoc" (EFieldAccess (EVar "mctx") "mcLoc")) (fa "osBody" (EFieldAccess (EVar "mctx") "mcJudged")) (fa "osFn" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentFn") "value")) (fa "osCovering" (EVar "covering")) (fa "osPlainPart" (EVar "False")))))
(DTypeSig true "deferEffectRelation" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyFun (TyCon "EffRow") (TyFun (TyCon "EffRow") (TyCon "Unit"))))))
(DFunDef false "deferEffectRelation" ((PVar "mctx") (PVar "exact") (PVar "lower") (PVar "upper")) (EApp (EApp (EApp (EApp (EApp (EVar "EffectSolver.recordRelation") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSummaries")) (EVar "exact")) (EApp (EApp (EVar "obligationSiteHere") (EVar "mctx")) (EVar "False"))) (EVar "lower")) (EVar "upper")))
(DTypeSig true "recordObl" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Predicate") (TyFun (TyCon "Int") (TyFun (TyCon "Provenance") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Unit")))))))
(DFunDef false "recordObl" ((PVar "mctx") (PVar "p") (PVar "originId") (PVar "prov") (PVar "loc")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "recordOblAt") (EVar "mctx")) (EVar "p")) (EVar "originId")) (EVar "prov")) (EVar "loc")) (EApp (EApp (EVar "captureScope") (EVar "mctx")) (ELit LUnit))))
(DTypeSig true "recordOblAt" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Predicate") (TyFun (TyCon "Int") (TyFun (TyCon "Provenance") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "ScopeId") (TyCon "Unit"))))))))
(DFunDef false "recordOblAt" ((PVar "mctx") (PVar "p") (PVar "originId") (PVar "prov") (PVar "loc") (PVar "scope")) (EApp (EApp (EVar "wPush") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "obls")) (ERecordCreate "UObligation" ((fa "pred" (EVar "p")) (fa "originId" (EVar "originId")) (fa "prov" (EVar "prov")) (fa "loc" (EVar "loc")) (fa "uoScope" (EVar "scope")) (fa "oblProj" (EVar "OpProjected"))))))
(DTypeSig true "recordAbsorptions" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyCon "Unit")))))
(DFunDef false "recordAbsorptions" ((PVar "mctx") (PVar "xs0") (PVar "cell")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "a") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EVar "wPush") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "absorptions")) (ERecordCreate "AbsorptionEvent" ((fa "atom" (EVar "a")) (fa "cell" (EVar "cell")) (fa "loc" (EFieldAccess (EVar "mctx") "mcLoc")))))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "captureScope" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Unit") (TyCon "ScopeId"))))
(DFunDef false "captureScope" ((PVar "mctx") PWild) (EApp (EVar "Scopes.captureScopeCursor") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentScope") "value")))
(DTypeSig true "closeScope" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Unit") (TyCon "Unit"))))
(DFunDef false "closeScope" ((PVar "mctx") PWild) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentScope")) (EApp (EApp (EVar "Scopes.closeScopeCursor") (EApp (EApp (EVar "currentScopeStore") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentScope") "value"))))
(DTypeSig true "openScope" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "ScopeId") (TyCon "Unit"))))
(DFunDef false "openScope" ((PVar "mctx") (PVar "sid")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentScope")) (EApp (EVar "Scopes.openScopeCursor") (EVar "sid"))))
(DTypeSig true "recordFileValueFlow" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit"))))))
(DFunDef false "recordFileValueFlow" ((PVar "mctx") (PVar "loc") (PVar "upper") (PVar "lower")) (EApp (EApp (EVar "wPush") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "fileValueFlows")) (ETuple (EVar "loc") (EVar "upper") (EVar "lower"))))
