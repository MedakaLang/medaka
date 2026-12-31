# META
source_lines=496
stages=DESUGAR,MARK
# SOURCE
-- tc_vars: the inference variables of types, rows and authorities: minting one at a level,
-- lowering it to the level of what it meets (the occurs check among them), closing it when its
-- level ends, reading the variables a type still leaves open, and marking those an error has
-- explained (`refusedVar`, `poisonVars`) so that no second report names them.
--
-- Spec: HM-CORE section 3, section 4 (owed, #2555).
--
-- Closure rule: this module may not import `tc_unify` or a module above it.

import types.tc_diag_text.{closedVariableMsg, existentialEscapeMsg}
import types.tc_types.{GraphCtx, ModuleCtx}
import types.tc_diag.{pushTypeError, pushTypeErrorOnce}
import types.tc_mono.{
  authCellsIn, effectCells, effvarLevel, monoUnboundIds, newEffvarId, tyvarId
}
import types.tc_held.{LiveMembers(..)}
import support.diag_codes.{DiagCode(..)}
import types.effect_authority.{
  AuthBinder(..), Authority(..), Authvar(..), closedLevel, isClosedLevel,
  scopeLevel, authNorm, authvarLevel, authvarName, plainBinder, authVars
}
import types.effect_rows.{
  EffRow(..), Effvar(..), atomAuth, effvarId, pureRow, rowFlat
}
import types.repr.{Mono(..), Tyvar(..), normalize, ppMono}
import frontend.ast.{EffAtomTy(..), binderDomainSurface}
import map.{Map}
import types.effect_domain.{Param(..)}
import support.util.{filterList, lookupAssoc}
import support.ordmap.{omDelete, omSize}
import types.effect_solver as EffectSolver
import map as IdMap

newTyvarId : GraphCtx -> Unit -> Int
newTyvarId gctx _ =
  let n = gctx.graphRun.tyvarCounter.value
  gctx.graphRun.tyvarCounter := n + 1
  n

export
freshVar : ModuleCtx -> Unit -> Mono
freshVar mctx _ =
  TVar
    (Ref (Unbound (newTyvarId mctx.mcGraph ()) mctx.mcCells.currentLevel.value))

export
freshEffvar : ModuleCtx -> Unit -> Ref Effvar
freshEffvar mctx _ =
  Ref (EUnbound (newEffvarId mctx.mcGraph ()) mctx.mcCells.currentLevel.value)

export
freshEffvarAt : GraphCtx -> Int -> Ref Effvar
freshEffvarAt gctx lvl = Ref (EUnbound (newEffvarId gctx ()) lvl)

-- An inference-created row is a local existential choice. Publication retains
-- it if it is still reachable from the inferred value; otherwise scope solving
-- may close it. Declaration variables use freshEffvar directly, not this path.
export
freshInferenceEffvar : ModuleCtx -> Unit -> Ref Effvar
freshInferenceEffvar mctx _ =
  let cell = freshEffvar mctx ()
  EffectSolver.registerExistential mctx.mcCells.effectSummaries cell
  cell

export
openRow : ModuleCtx -> Unit -> EffRow
openRow mctx _ = EffRow [] (Some (freshInferenceEffvar mctx ()))

export
enterLevel : ModuleCtx -> Unit -> Unit
enterLevel mctx _ =
  mctx.mcCells.currentLevel := mctx.mcCells.currentLevel.value + 1

-- Whether the row variable is one the caller of the method being checked chooses.  Two such
-- tails are never made one; where they meet in the ambient row they join instead.
export
isRigidCell : ModuleCtx -> Ref Effvar -> Bool
isRigidCell mctx cell =
  IdMap.has (effvarId cell) mctx.mcCells.rigidEffvarsRef.value

-- Lower the level of a row to at most [level], with the variable being bound.
-- A row's level is its tail's and every authority its atoms name: a row that
-- reaches an older binding carries its atoms' authorities with it, so they
-- are lowered with the tail (an authority left at an arm's level would read
-- as local to the arm after it escaped through the row).
export
lowerRowLevels : ModuleCtx -> Int -> EffRow -> Unit
lowerRowLevels _ _ (EffRow [] None) = ()
lowerRowLevels mctx level r =
  let (atoms, members) = rowFlat r
  lowerMembers mctx level members
  fold (_ a => lowerAuthLevels mctx level (atomAuth a)) () atoms

lowerMembers : ModuleCtx -> Int -> List (Ref Effvar) -> Unit
lowerMembers mctx level members =
  each
    (m => match !m
      EUnbound id lvl =>
        if lvl > level then
          m := EUnbound id (loweredLevel mctx id None lvl level)
      _ => ())
    members

-- free generalizable effect variables: a row tail effvar deeper than the current
-- scope (deduped by the caller, mirroring freeGenVars)
export
freeEffvars : ModuleCtx -> Mono -> List Int
freeEffvars mctx t = match normalize t
  TVar cell => match !cell
    Link t2 => freeEffvars mctx t2
    Unbound _ _ => []
  TCon _ _ => []
  TRigid _ => []
  TApp a b => freeEffvars mctx a ++ freeEffvars mctx b
  TFun a r b =>
    freeEffvars mctx a ++ rowFreeEffvars mctx r ++ freeEffvars mctx b
  TEff r => rowFreeEffvars mctx r
  TQual a _ => freeEffvars mctx a
  TAuth _ => []

export
rowFreeEffvars : ModuleCtx -> EffRow -> List Int
rowFreeEffvars mctx r = flatMap (generalizableEffvar mctx) (snd (rowFlat r))

generalizableEffvar : ModuleCtx -> Ref Effvar -> List Int
generalizableEffvar mctx v = match !v
  EUnbound id lvl => if lvl > mctx.mcCells.currentLevel.value then [id] else []
  ELink _ _ => []
  EJoin _ _ _ => []
  ESummary _ _ _ => []

-- The level the variable [id], at [old], takes in a term bound at the older [level].
loweredLevel : ModuleCtx -> Int -> Option String -> Int -> Int -> Int
loweredLevel mctx id name old level
  | not (isClosedLevel old) = level
  | level >= scopeLevel old = old
  | otherwise =
    reportClosedVariable mctx id name
    level

export
reportClosedVariable : ModuleCtx -> Int -> Option String -> Unit
reportClosedVariable mctx id name =
  if IdMap.has id mctx.mcCells.openedAuthvarsRef.value then
    mctx.mcCells.escapedExistentialsRef :=
      IdMap.insert id () mctx.mcCells.escapedExistentialsRef.value
    pushTypeErrorOnce mctx TAuthorityEscape (existentialEscapeMsg name)
  else
    pushTypeErrorOnce mctx TTypeTooGeneral (closedVariableMsg name)

-- Ends the scope of every variable of [t] and [force] deeper than the current level.
export
closeVariables : ModuleCtx -> EffRow -> Mono -> Unit
closeVariables mctx force t0 =
  closeRow force
  go t0
  where
    outer = mctx.mcCells.currentLevel.value
    closes level = level > outer && not (isClosedLevel level)
    closeAuth cell = match !cell
      AUnbound id level top pat name if closes level =>
        cell := AUnbound id (closedLevel level) top pat name
      _ => ()
    closeRow row =
      let (atoms, members) = rowFlat row
      each
        (m => match !m
          EUnbound id level if closes level =>
            m := EUnbound id (closedLevel level)
          _ => ())
        members
      each (a => each closeAuth (authVars (atomAuth a))) atoms
    go t = match normalize t
      TVar cell => match !cell
        Unbound id level if closes level =>
          cell := Unbound id (closedLevel level)
        _ => ()
      TCon _ _ | TRigid _ => ()
      TApp a b =>
        go a
        go b
      TFun a r b =>
        go a
        closeRow r
        go b
      TEff r => closeRow r
      TQual a q =>
        each closeAuth (authVars q)
        go a
      TAuth q => each closeAuth (authVars q)

-- Ends the scope of the variables [declared] once the body they were declared for is
-- checked.
export
closeDeclared : ModuleCtx -> List (String, Mono) -> Unit
closeDeclared mctx declared = each (closeVariables mctx pureRow << snd) declared

export
tyvarLevel : Ref Tyvar -> Int
tyvarLevel cell = match !cell
  Unbound _ lvl => lvl
  Link _ => 0

-- [run] at the level of the deepest variable of [types], a closed one counted at the
-- level its scope had, and no older than the current one.
export
atDepthOf : ModuleCtx -> List Mono -> (Unit -> a) -> a
atDepthOf mctx types run =
  let level = mctx.mcCells.currentLevel.value
  let rows = fold (acc t => effectCells t acc) Map.empty types
  let auths = fold (acc t => authCellsIn t acc) Map.empty types
  let levels =
    map snd (flatMap monoUnboundVarLevels types)
      ++ map effvarLevel (IdMap.values rows)
      ++ map authvarLevel (IdMap.values auths)
  mctx.mcCells.currentLevel :=
    fold (deepest l => max deepest (scopeLevel l)) level levels
  let result = run ()
  mctx.mcCells.currentLevel := level
  result

-- The occurs check of the variable [id] in [t], which also lowers the variables of [t] to
-- at most [level].
-- Bound: recurses once per level of a type on a path Wasm runs, where a where-local go can cost a stack frame per level.
export
occursAdjust : ModuleCtx -> Int -> Int -> Mono -> Unit
-- lint-disable-next-line rule-threaded-invariant
occursAdjust mctx id level t = match normalize t
  TVar cell => occursAdjustVar mctx id level cell
  TCon _ _ => ()
  TRigid _ => ()
  TApp a b =>
    occursAdjust mctx id level a
    occursAdjust mctx id level b
  TFun a r b =>
    occursAdjust mctx id level a
    lowerRowLevels mctx level r
    occursAdjust mctx id level b
  TEff r => lowerRowLevels mctx level r
  TQual a q =>
    lowerAuthLevels mctx level q
    occursAdjust mctx id level a
  TAuth q => lowerAuthLevels mctx level q

occursAdjustVar : ModuleCtx -> Int -> Int -> Ref Tyvar -> Unit
occursAdjustVar mctx id level cell = match !cell
  Unbound id2 lvl2 => occursAdjustUnbound mctx id level cell id2 lvl2
  Link t => occursAdjust mctx id level t

occursAdjustUnbound : ModuleCtx -> Int -> Int -> Ref Tyvar -> Int -> Int -> Unit
occursAdjustUnbound mctx id level cell id2 lvl2
  | id2 == id =
    mctx.mcCells.occursCheckFailed := True
    pushTypeError
      mctx
      TInfiniteType
      ("cannot construct an infinite type involving `"
        ++ ppMono (TVar cell)
        ++ "`")
  | lvl2 > level = cell := Unbound id2 (loweredLevel mctx id2 None lvl2 level)
  | otherwise = ()

-- Whether an error already explains the variable [id]: one this module poisoned, or one
-- that stands for a refused type (`refusedVar`), whichever module refused it.
export
isPoisoned : ModuleCtx -> Int -> Bool
isPoisoned mctx id = id < 0 || IdMap.has id mctx.mcCells.poisonedVars.value

export
poisonVars : ModuleCtx -> List Int -> Unit
poisonVars mctx ids =
  mctx.mcCells.poisonedVars :=
    fold (acc id => IdMap.insert id () acc) mctx.mcCells.poisonedVars.value ids
  dropLiveVars mctx ids

-- Takes [ids], variables an error now explains or a scheme now quantifies, out of the
-- module's live ones (`LiveMembers`).
export
dropLiveVars : ModuleCtx -> List Int -> Unit
dropLiveVars mctx ids =
  let live = mctx.mcCells.liveMembersRef.value
  if omSize live.lmIds > 0 then
    mctx.mcCells.liveMembersRef := { live |
      lmIds = fold (acc id => omDelete (intToString id) acc) live.lmIds ids,
    }

-- Poison every free variable on either side of a unification failure, so that no later
-- check reports an ambiguity on a variable the mismatch already explains.
export
poisonMismatchVars : ModuleCtx -> Mono -> Mono -> Unit
poisonMismatchVars mctx a b =
  poisonVars mctx (monoUnboundIds a ++ monoUnboundIds b)

-- Lower every variable of [t] deeper than the current level to it, so that no enclosing
-- `let` quantifies a variable of a binding that the value restriction kept from being
-- generalized.  `occursAdjust` does the same where a variable is bound.
export
lowerToCurrent : ModuleCtx -> Mono -> Unit
lowerToCurrent mctx t = match normalize t
  TVar cell => match !cell
    Unbound id lvl =>
      let current = mctx.mcCells.currentLevel.value
      if lvl > current then
        cell := Unbound id (loweredLevel mctx id None lvl current)
    Link t2 => lowerToCurrent mctx t2
  TCon _ _ => ()
  TRigid _ => ()
  TApp a b =>
    lowerToCurrent mctx a
    lowerToCurrent mctx b
  TFun a r b =>
    lowerToCurrent mctx a
    lowerRowLevels mctx mctx.mcCells.currentLevel.value r
    lowerToCurrent mctx b
  TAuth q => lowerAuthLevels mctx mctx.mcCells.currentLevel.value q
  TEff r => lowerRowLevels mctx mctx.mcCells.currentLevel.value r
  TQual a q =>
    lowerAuthLevels mctx mctx.mcCells.currentLevel.value q
    lowerToCurrent mctx a

-- The declared variables among [vars], a type variable, a row or an authority
-- each, that a binding older than the just-closed scope now holds.  That
-- binding has one type, so such a variable is no longer the caller's to choose
-- (EFFECTS-SEMANTICS §5.1).  One solved to anything but a variable is not
-- listed: the checks of what a body requires report it.
export
escapedVariables : ModuleCtx -> List (String, Mono) -> List String
escapedVariables mctx vars =
  let outer = mctx.mcCells.currentLevel.value
  map fst (filterList (p => variableEscaped outer (snd p)) vars)

variableEscaped : Int -> Mono -> Bool
variableEscaped outer m = match normalize m
  TVar cell => tyvarLevel cell <= outer
  TEff row => match rowFlat row
    ([], [cell]) => effvarLevel cell <= outer
    _ => False
  TAuth q => match authNorm q
    AVar cell => authvarLevel cell <= outer
    _ => False
  _ => False

export
freeGenVars : Int -> Mono -> List Int
freeGenVars lvl t0 = before t0 []
  where
    -- The variables of [t], in order, before [later]: a spine nests to the left.
    before t later = match normalize t
      TVar cell =>
        if tyvarLevel cell > lvl then tyvarId cell :: later else later
      TApp a b => before a (before b later)
      TFun a _ b => before a (before b later)
      TQual a _ => before a later
      TCon _ _ | TRigid _ | TEff _ | TAuth _ => later

-- The quantified id of an error-recovery scheme for an ambiguous import.
-- `newTyvarId` counts up from zero, so a negative id stands for what a reported
-- error left unknown: each occurrence instantiates to a variable that is poisoned
-- on arrival, and no secondary obligation diagnostic is raised on it, in the
-- module of the error or in one that imports the scheme.
export
ambiguousImportTyvarId : Int
ambiguousImportTyvarId = 0 - 1

-- [names], each with a variable for a written type the program's error refuses:
-- poisoned here, and through its negative id (`ambiguousImportTyvarId`) in every
-- instance of a scheme that quantifies it.
export
refusedTvMap : ModuleCtx -> List String -> List (String, Mono)
refusedTvMap mctx names = map (n => (n, refusedVar mctx)) names

export
refusedVar : ModuleCtx -> Mono
refusedVar mctx =
  let id = ambiguousImportTyvarId - 1 - newTyvarId mctx.mcGraph ()
  let v = TVar (Ref (Unbound id mctx.mcCells.currentLevel.value))
  poisonMismatchVars mctx v v
  v

export
lowerAuthLevels : ModuleCtx -> Int -> Authority -> Unit
lowerAuthLevels _ _ (AConst _) = ()
lowerAuthLevels mctx level q =
  fold
    (_ cell => match !cell
      AUnbound id lvl top pat name =>
        if lvl > level then
          let lowered = loweredLevel mctx id (authvarName cell) lvl level
          cell := AUnbound id lowered top pat name
      ALink _ _ _ _ => ())
    ()
    (authVars q)

export
freshTvMap : ModuleCtx -> List String -> List (String, Mono)
freshTvMap mctx names = map (n => (n, freshVar mctx ())) names

export
freshEffMap : ModuleCtx -> List String -> List (String, Ref Effvar)
freshEffMap mctx names = map (n => (n, freshEffvar mctx ())) names

export
freshAuthBinderRanged : ModuleCtx ->
  Bool ->
  (String, Param) ->
  (String, Ref Authvar)
freshAuthBinderRanged mctx pat (n, top) =
  (n, freshAuthvarRanged mctx top pat (Some (plainBinder n)))

-- [binder] with the domain a named argument of [written] writes for it.
export
withWrittenDomain : List (String, Option EffAtomTy) ->
  (String, Ref Authvar) ->
  (String, Ref Authvar)
withWrittenDomain written (n, cell) =
  let domain = binderDomainSurface (optionOr None (lookupAssoc n written))
  match !cell
    AUnbound id level top pat _ =>
      cell :=
        AUnbound
          id
          level
          top
          pat
          (Some AuthBinder { abName = n, abDomain = domain, abBound = None })
    ALink _ _ _ _ => ()
  (n, cell)

export
freshAuthvar : ModuleCtx -> Param -> Option String -> Ref Authvar
freshAuthvar mctx top name =
  freshAuthvarRanged mctx top False (map plainBinder name)

-- [pat]: the variable ranges over the domain's patterns only (a binder
-- written `@L*` or `Authority L*`); its id is recorded so an instantiation
-- that cannot find its cell fails loudly (`freshInferenceAuthvar`).
export
freshAuthvarRanged : ModuleCtx ->
  Param ->
  Bool ->
  Option AuthBinder ->
  Ref Authvar
freshAuthvarRanged mctx top pat binder =
  let id = newEffvarId mctx.mcGraph ()
  if pat then
    mctx.mcGraph.graphRun.patternAuthIdsRef :=
      IdMap.insert id () mctx.mcGraph.graphRun.patternAuthIdsRef.value
  Ref (AUnbound id mctx.mcCells.currentLevel.value top pat binder)

export
lowerTyvarLevel : ModuleCtx -> Int -> Mono -> Unit
lowerTyvarLevel mctx level t = match normalize t
  TVar cell => match !cell
    Unbound id old =>
      if old > level then
        cell := Unbound id (loweredLevel mctx id None old level)
    Link _ => ()
  _ => ()

export
optionOrFresh : ModuleCtx -> Option Mono -> Mono
optionOrFresh mctx None = freshVar mctx ()
optionOrFresh _mctx (Some value) = value

export
raiseAuthvarLevel : Int -> Ref Authvar -> Unit
raiseAuthvarLevel level cell = match !cell
  AUnbound id _ top pat name => cell := AUnbound id level top pat name
  ALink _ _ _ _ => ()

export
freshVars : ModuleCtx -> Int -> List Mono
freshVars mctx n
  | n <= 0 = []
  | otherwise = freshVar mctx () :: freshVars mctx (n - 1)

export
lowerOwnedRoot : ModuleCtx -> Int -> Mono -> Unit
lowerOwnedRoot mctx owner m = match normalize m
  TVar cell => if tyvarLevel cell == owner then lowerToCurrent mctx m
  _ => ()

-- the (id, level) of every UNBOUND tyvar in [t] (sibling of monoUnboundIds, but
-- carrying the level so registerOneAmbiguous can tell a this-group constraint var
-- from a deeper inner-generalized one that merely leaked into the obligation list).
export
monoUnboundVarLevels : Mono -> List (Int, Int)
monoUnboundVarLevels t = match normalize t
  TVar cell => [(tyvarId cell, tyvarLevel cell)]
  TCon _ _ => []
  TRigid _ => []
  TApp a b => monoUnboundVarLevels a ++ monoUnboundVarLevels b
  TFun a _ b => monoUnboundVarLevels a ++ monoUnboundVarLevels b
  TEff _ => []
  TAuth _ => []
  TQual a _ => monoUnboundVarLevels a
# DESUGAR
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "closedVariableMsg" false) (mem "existentialEscapeMsg" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "GraphCtx" false) (mem "ModuleCtx" false))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "pushTypeError" false) (mem "pushTypeErrorOnce" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "authCellsIn" false) (mem "effectCells" false) (mem "effvarLevel" false) (mem "monoUnboundIds" false) (mem "newEffvarId" false) (mem "tyvarId" false))))
(DUse false (UseGroup ("types" "tc_held") ((mem "LiveMembers" true))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "AuthBinder" true) (mem "Authority" true) (mem "Authvar" true) (mem "closedLevel" false) (mem "isClosedLevel" false) (mem "scopeLevel" false) (mem "authNorm" false) (mem "authvarLevel" false) (mem "authvarName" false) (mem "plainBinder" false) (mem "authVars" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "EffRow" true) (mem "Effvar" true) (mem "atomAuth" false) (mem "effvarId" false) (mem "pureRow" false) (mem "rowFlat" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" true) (mem "Tyvar" true) (mem "normalize" false) (mem "ppMono" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "EffAtomTy" true) (mem "binderDomainSurface" false))))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseAlias ("map") "Map"))
(DUse false (UseGroup ("types" "effect_domain") ((mem "Param" true))))
(DUse false (UseGroup ("support" "util") ((mem "filterList" false) (mem "lookupAssoc" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omDelete" false) (mem "omSize" false))))
(DUse false (UseAlias ("types" "effect_solver") "EffectSolver"))
(DUse false (UseAlias ("map") "IdMap"))
(DTypeSig false "newTyvarId" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Unit") (TyCon "Int"))))
(DFunDef false "newTyvarId" ((PVar "gctx") PWild) (EBlock (DoLet false false (PVar "n") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "tyvarCounter") "value")) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "tyvarCounter")) (EBinOp "+" (EVar "n") (ELit (LInt 1))))) (DoExpr (EVar "n"))))
(DTypeSig true "freshVar" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Unit") (TyCon "Mono"))))
(DFunDef false "freshVar" ((PVar "mctx") PWild) (EApp (EVar "TVar") (EApp (EVar "Ref") (EApp (EApp (EVar "Unbound") (EApp (EApp (EVar "newTyvarId") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")))))
(DTypeSig true "freshEffvar" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Unit") (TyApp (TyCon "Ref") (TyCon "Effvar")))))
(DFunDef false "freshEffvar" ((PVar "mctx") PWild) (EApp (EVar "Ref") (EApp (EApp (EVar "EUnbound") (EApp (EApp (EVar "newEffvarId") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value"))))
(DTypeSig true "freshEffvarAt" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Int") (TyApp (TyCon "Ref") (TyCon "Effvar")))))
(DFunDef false "freshEffvarAt" ((PVar "gctx") (PVar "lvl")) (EApp (EVar "Ref") (EApp (EApp (EVar "EUnbound") (EApp (EApp (EVar "newEffvarId") (EVar "gctx")) (ELit LUnit))) (EVar "lvl"))))
(DTypeSig true "freshInferenceEffvar" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Unit") (TyApp (TyCon "Ref") (TyCon "Effvar")))))
(DFunDef false "freshInferenceEffvar" ((PVar "mctx") PWild) (EBlock (DoLet false false (PVar "cell") (EApp (EApp (EVar "freshEffvar") (EVar "mctx")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "EffectSolver.registerExistential") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSummaries")) (EVar "cell"))) (DoExpr (EVar "cell"))))
(DTypeSig true "openRow" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Unit") (TyCon "EffRow"))))
(DFunDef false "openRow" ((PVar "mctx") PWild) (EApp (EApp (EVar "EffRow") (EListLit)) (EApp (EVar "Some") (EApp (EApp (EVar "freshInferenceEffvar") (EVar "mctx")) (ELit LUnit)))))
(DTypeSig true "enterLevel" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Unit") (TyCon "Unit"))))
(DFunDef false "enterLevel" ((PVar "mctx") PWild) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel")) (EBinOp "+" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value") (ELit (LInt 1)))))
(DTypeSig true "isRigidCell" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyCon "Bool"))))
(DFunDef false "isRigidCell" ((PVar "mctx") (PVar "cell")) (EApp (EApp (EVar "IdMap.has") (EApp (EVar "effvarId") (EVar "cell"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "rigidEffvarsRef") "value")))
(DTypeSig true "lowerRowLevels" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyCon "EffRow") (TyCon "Unit")))))
(DFunDef false "lowerRowLevels" (PWild PWild (PCon "EffRow" (PList) (PCon "None"))) (ELit LUnit))
(DFunDef false "lowerRowLevels" ((PVar "mctx") (PVar "level") (PVar "r")) (EBlock (DoLet false false (PTuple (PVar "atoms") (PVar "members")) (EApp (EVar "rowFlat") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EVar "lowerMembers") (EVar "mctx")) (EVar "level")) (EVar "members"))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam (PWild (PVar "a")) (EApp (EApp (EApp (EVar "lowerAuthLevels") (EVar "mctx")) (EVar "level")) (EApp (EVar "atomAuth") (EVar "a"))))) (ELit LUnit)) (EVar "atoms")))))
(DTypeSig false "lowerMembers" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyCon "Unit")))))
(DFunDef false "lowerMembers" ((PVar "mctx") (PVar "level") (PVar "members")) (EApp (EApp (EVar "each") (ELam ((PVar "m")) (EMatch (EUnOp "!" (EVar "m")) (arm (PCon "EUnbound" (PVar "id") (PVar "lvl")) () (EIf (EBinOp ">" (EVar "lvl") (EVar "level")) (EApp (EApp (EVar "$setRef") (EVar "m")) (EApp (EApp (EVar "EUnbound") (EVar "id")) (EApp (EApp (EApp (EApp (EApp (EVar "loweredLevel") (EVar "mctx")) (EVar "id")) (EVar "None")) (EVar "lvl")) (EVar "level")))) (ELit LUnit))) (arm PWild () (ELit LUnit))))) (EVar "members")))
(DTypeSig true "freeEffvars" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "freeEffvars" ((PVar "mctx") (PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TVar" (PVar "cell")) () (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "Link" (PVar "t2")) () (EApp (EApp (EVar "freeEffvars") (EVar "mctx")) (EVar "t2"))) (arm (PCon "Unbound" PWild PWild) () (EListLit)))) (arm (PCon "TCon" PWild PWild) () (EListLit)) (arm (PCon "TRigid" PWild) () (EListLit)) (arm (PCon "TApp" (PVar "a") (PVar "b")) () (EBinOp "++" (EApp (EApp (EVar "freeEffvars") (EVar "mctx")) (EVar "a")) (EApp (EApp (EVar "freeEffvars") (EVar "mctx")) (EVar "b")))) (arm (PCon "TFun" (PVar "a") (PVar "r") (PVar "b")) () (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "freeEffvars") (EVar "mctx")) (EVar "a")) (EApp (EApp (EVar "rowFreeEffvars") (EVar "mctx")) (EVar "r"))) (EApp (EApp (EVar "freeEffvars") (EVar "mctx")) (EVar "b")))) (arm (PCon "TEff" (PVar "r")) () (EApp (EApp (EVar "rowFreeEffvars") (EVar "mctx")) (EVar "r"))) (arm (PCon "TQual" (PVar "a") PWild) () (EApp (EApp (EVar "freeEffvars") (EVar "mctx")) (EVar "a"))) (arm (PCon "TAuth" PWild) () (EListLit))))
(DTypeSig true "rowFreeEffvars" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "EffRow") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "rowFreeEffvars" ((PVar "mctx") (PVar "r")) (EApp (EApp (EVar "flatMap") (EApp (EVar "generalizableEffvar") (EVar "mctx"))) (EApp (EVar "snd") (EApp (EVar "rowFlat") (EVar "r")))))
(DTypeSig false "generalizableEffvar" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "generalizableEffvar" ((PVar "mctx") (PVar "v")) (EMatch (EUnOp "!" (EVar "v")) (arm (PCon "EUnbound" (PVar "id") (PVar "lvl")) () (EIf (EBinOp ">" (EVar "lvl") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (EListLit (EVar "id")) (EListLit))) (arm (PCon "ELink" PWild PWild) () (EListLit)) (arm (PCon "EJoin" PWild PWild PWild) () (EListLit)) (arm (PCon "ESummary" PWild PWild PWild) () (EListLit))))
(DTypeSig false "loweredLevel" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))))
(DFunDef false "loweredLevel" ((PVar "mctx") (PVar "id") (PVar "name") (PVar "old") (PVar "level")) (EIf (EApp (EVar "not") (EApp (EVar "isClosedLevel") (EVar "old"))) (EVar "level") (EIf (EBinOp ">=" (EVar "level") (EApp (EVar "scopeLevel") (EVar "old"))) (EVar "old") (EIf (EVar "otherwise") (EBlock (DoExpr (EApp (EApp (EApp (EVar "reportClosedVariable") (EVar "mctx")) (EVar "id")) (EVar "name"))) (DoExpr (EVar "level"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "reportClosedVariable" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "reportClosedVariable" ((PVar "mctx") (PVar "id") (PVar "name")) (EIf (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openedAuthvarsRef") "value")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "escapedExistentialsRef")) (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "id")) (ELit LUnit)) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "escapedExistentialsRef") "value")))) (DoExpr (EApp (EApp (EApp (EVar "pushTypeErrorOnce") (EVar "mctx")) (EVar "TAuthorityEscape")) (EApp (EVar "existentialEscapeMsg") (EVar "name"))))) (EApp (EApp (EApp (EVar "pushTypeErrorOnce") (EVar "mctx")) (EVar "TTypeTooGeneral")) (EApp (EVar "closedVariableMsg") (EVar "name")))))
(DTypeSig true "closeVariables" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "EffRow") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "closeVariables" ((PVar "mctx") (PVar "force") (PVar "t0")) (ELetGroup ((lgb "outer" (clause () (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value"))) (lgb "closes" (clause ((PVar "level")) (EBinOp "&&" (EBinOp ">" (EVar "level") (EVar "outer")) (EApp (EVar "not") (EApp (EVar "isClosedLevel") (EVar "level")))))) (lgb "closeAuth" (clause ((PVar "cell")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "AUnbound" (PVar "id") (PVar "level") (PVar "top") (PVar "pat") (PVar "name")) ((GBool (EApp (EVar "closes") (EVar "level")))) (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EApp (EApp (EApp (EApp (EVar "AUnbound") (EVar "id")) (EApp (EVar "closedLevel") (EVar "level"))) (EVar "top")) (EVar "pat")) (EVar "name")))) (arm PWild () (ELit LUnit))))) (lgb "closeRow" (clause ((PVar "row")) (EBlock (DoLet false false (PTuple (PVar "atoms") (PVar "members")) (EApp (EVar "rowFlat") (EVar "row"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "m")) (EMatch (EUnOp "!" (EVar "m")) (arm (PCon "EUnbound" (PVar "id") (PVar "level")) ((GBool (EApp (EVar "closes") (EVar "level")))) (EApp (EApp (EVar "$setRef") (EVar "m")) (EApp (EApp (EVar "EUnbound") (EVar "id")) (EApp (EVar "closedLevel") (EVar "level"))))) (arm PWild () (ELit LUnit))))) (EVar "members"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "a")) (EApp (EApp (EVar "each") (EVar "closeAuth")) (EApp (EVar "authVars") (EApp (EVar "atomAuth") (EVar "a")))))) (EVar "atoms")))))) (lgb "go" (clause ((PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TVar" (PVar "cell")) () (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "Unbound" (PVar "id") (PVar "level")) ((GBool (EApp (EVar "closes") (EVar "level")))) (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EApp (EVar "Unbound") (EVar "id")) (EApp (EVar "closedLevel") (EVar "level"))))) (arm PWild () (ELit LUnit)))) (arm (POr (PCon "TCon" PWild PWild) (PCon "TRigid" PWild)) () (ELit LUnit)) (arm (PCon "TApp" (PVar "a") (PVar "b")) () (EBlock (DoExpr (EApp (EVar "go") (EVar "a"))) (DoExpr (EApp (EVar "go") (EVar "b"))))) (arm (PCon "TFun" (PVar "a") (PVar "r") (PVar "b")) () (EBlock (DoExpr (EApp (EVar "go") (EVar "a"))) (DoExpr (EApp (EVar "closeRow") (EVar "r"))) (DoExpr (EApp (EVar "go") (EVar "b"))))) (arm (PCon "TEff" (PVar "r")) () (EApp (EVar "closeRow") (EVar "r"))) (arm (PCon "TQual" (PVar "a") (PVar "q")) () (EBlock (DoExpr (EApp (EApp (EVar "each") (EVar "closeAuth")) (EApp (EVar "authVars") (EVar "q")))) (DoExpr (EApp (EVar "go") (EVar "a"))))) (arm (PCon "TAuth" (PVar "q")) () (EApp (EApp (EVar "each") (EVar "closeAuth")) (EApp (EVar "authVars") (EVar "q")))))))) (EBlock (DoExpr (EApp (EVar "closeRow") (EVar "force"))) (DoExpr (EApp (EVar "go") (EVar "t0"))))))
(DTypeSig true "closeDeclared" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyCon "Unit"))))
(DFunDef false "closeDeclared" ((PVar "mctx") (PVar "declared")) (EApp (EApp (EVar "each") (EBinOp "<<" (EApp (EApp (EVar "closeVariables") (EVar "mctx")) (EVar "pureRow")) (EVar "snd"))) (EVar "declared")))
(DTypeSig true "tyvarLevel" (TyFun (TyApp (TyCon "Ref") (TyCon "Tyvar")) (TyCon "Int")))
(DFunDef false "tyvarLevel" ((PVar "cell")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "Unbound" PWild (PVar "lvl")) () (EVar "lvl")) (arm (PCon "Link" PWild) () (ELit (LInt 0)))))
(DTypeSig true "atDepthOf" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyFun (TyCon "Unit") (TyVar "a")) (TyVar "a")))))
(DFunDef false "atDepthOf" ((PVar "mctx") (PVar "types") (PVar "run")) (EBlock (DoLet false false (PVar "level") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (DoLet false false (PVar "rows") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "t")) (EApp (EApp (EVar "effectCells") (EVar "t")) (EVar "acc")))) (EVar "Map.empty")) (EVar "types"))) (DoLet false false (PVar "auths") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "t")) (EApp (EApp (EVar "authCellsIn") (EVar "t")) (EVar "acc")))) (EVar "Map.empty")) (EVar "types"))) (DoLet false false (PVar "levels") (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundVarLevels")) (EVar "types"))) (EApp (EApp (EVar "map") (EVar "effvarLevel")) (EApp (EVar "IdMap.values") (EVar "rows")))) (EApp (EApp (EVar "map") (EVar "authvarLevel")) (EApp (EVar "IdMap.values") (EVar "auths"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "deepest") (PVar "l")) (EApp (EApp (EVar "max") (EVar "deepest")) (EApp (EVar "scopeLevel") (EVar "l"))))) (EVar "level")) (EVar "levels")))) (DoLet false false (PVar "result") (EApp (EVar "run") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel")) (EVar "level"))) (DoExpr (EVar "result"))))
(DTypeSig true "occursAdjust" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyCon "Unit"))))))
(DFunDef false "occursAdjust" ((PVar "mctx") (PVar "id") (PVar "level") (PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TVar" (PVar "cell")) () (EApp (EApp (EApp (EApp (EVar "occursAdjustVar") (EVar "mctx")) (EVar "id")) (EVar "level")) (EVar "cell"))) (arm (PCon "TCon" PWild PWild) () (ELit LUnit)) (arm (PCon "TRigid" PWild) () (ELit LUnit)) (arm (PCon "TApp" (PVar "a") (PVar "b")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "occursAdjust") (EVar "mctx")) (EVar "id")) (EVar "level")) (EVar "a"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "occursAdjust") (EVar "mctx")) (EVar "id")) (EVar "level")) (EVar "b"))))) (arm (PCon "TFun" (PVar "a") (PVar "r") (PVar "b")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "occursAdjust") (EVar "mctx")) (EVar "id")) (EVar "level")) (EVar "a"))) (DoExpr (EApp (EApp (EApp (EVar "lowerRowLevels") (EVar "mctx")) (EVar "level")) (EVar "r"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "occursAdjust") (EVar "mctx")) (EVar "id")) (EVar "level")) (EVar "b"))))) (arm (PCon "TEff" (PVar "r")) () (EApp (EApp (EApp (EVar "lowerRowLevels") (EVar "mctx")) (EVar "level")) (EVar "r"))) (arm (PCon "TQual" (PVar "a") (PVar "q")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "lowerAuthLevels") (EVar "mctx")) (EVar "level")) (EVar "q"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "occursAdjust") (EVar "mctx")) (EVar "id")) (EVar "level")) (EVar "a"))))) (arm (PCon "TAuth" (PVar "q")) () (EApp (EApp (EApp (EVar "lowerAuthLevels") (EVar "mctx")) (EVar "level")) (EVar "q")))))
(DTypeSig false "occursAdjustVar" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyCon "Tyvar")) (TyCon "Unit"))))))
(DFunDef false "occursAdjustVar" ((PVar "mctx") (PVar "id") (PVar "level") (PVar "cell")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "Unbound" (PVar "id2") (PVar "lvl2")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "occursAdjustUnbound") (EVar "mctx")) (EVar "id")) (EVar "level")) (EVar "cell")) (EVar "id2")) (EVar "lvl2"))) (arm (PCon "Link" (PVar "t")) () (EApp (EApp (EApp (EApp (EVar "occursAdjust") (EVar "mctx")) (EVar "id")) (EVar "level")) (EVar "t")))))
(DTypeSig false "occursAdjustUnbound" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyCon "Tyvar")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit"))))))))
(DFunDef false "occursAdjustUnbound" ((PVar "mctx") (PVar "id") (PVar "level") (PVar "cell") (PVar "id2") (PVar "lvl2")) (EIf (EBinOp "==" (EVar "id2") (EVar "id")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "occursCheckFailed")) (EVar "True"))) (DoExpr (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EVar "TInfiniteType")) (EBinOp "++" (EBinOp "++" (ELit (LString "cannot construct an infinite type involving `")) (EApp (EVar "ppMono") (EApp (EVar "TVar") (EVar "cell")))) (ELit (LString "`")))))) (EIf (EBinOp ">" (EVar "lvl2") (EVar "level")) (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EApp (EVar "Unbound") (EVar "id2")) (EApp (EApp (EApp (EApp (EApp (EVar "loweredLevel") (EVar "mctx")) (EVar "id2")) (EVar "None")) (EVar "lvl2")) (EVar "level")))) (EIf (EVar "otherwise") (ELit LUnit) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "isPoisoned" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "isPoisoned" ((PVar "mctx") (PVar "id")) (EBinOp "||" (EBinOp "<" (EVar "id") (ELit (LInt 0))) (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "poisonedVars") "value"))))
(DTypeSig true "poisonVars" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Unit"))))
(DFunDef false "poisonVars" ((PVar "mctx") (PVar "ids")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "poisonedVars")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "id")) (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "id")) (ELit LUnit)) (EVar "acc")))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "poisonedVars") "value")) (EVar "ids")))) (DoExpr (EApp (EApp (EVar "dropLiveVars") (EVar "mctx")) (EVar "ids")))))
(DTypeSig true "dropLiveVars" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Unit"))))
(DFunDef false "dropLiveVars" ((PVar "mctx") (PVar "ids")) (EBlock (DoLet false false (PVar "live") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "liveMembersRef") "value")) (DoExpr (EIf (EBinOp ">" (EApp (EVar "omSize") (EFieldAccess (EVar "live") "lmIds")) (ELit (LInt 0))) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "liveMembersRef")) (ERecordUpdate (EVar "live") ((fa "lmIds" (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "id")) (EApp (EApp (EVar "omDelete") (EApp (EVar "intToString") (EVar "id"))) (EVar "acc")))) (EFieldAccess (EVar "live") "lmIds")) (EVar "ids")))))) (ELit LUnit)))))
(DTypeSig true "poisonMismatchVars" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "poisonMismatchVars" ((PVar "mctx") (PVar "a") (PVar "b")) (EApp (EApp (EVar "poisonVars") (EVar "mctx")) (EBinOp "++" (EApp (EVar "monoUnboundIds") (EVar "a")) (EApp (EVar "monoUnboundIds") (EVar "b")))))
(DTypeSig true "lowerToCurrent" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyCon "Unit"))))
(DFunDef false "lowerToCurrent" ((PVar "mctx") (PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TVar" (PVar "cell")) () (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "Unbound" (PVar "id") (PVar "lvl")) () (EBlock (DoLet false false (PVar "current") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (DoExpr (EIf (EBinOp ">" (EVar "lvl") (EVar "current")) (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EApp (EVar "Unbound") (EVar "id")) (EApp (EApp (EApp (EApp (EApp (EVar "loweredLevel") (EVar "mctx")) (EVar "id")) (EVar "None")) (EVar "lvl")) (EVar "current")))) (ELit LUnit))))) (arm (PCon "Link" (PVar "t2")) () (EApp (EApp (EVar "lowerToCurrent") (EVar "mctx")) (EVar "t2"))))) (arm (PCon "TCon" PWild PWild) () (ELit LUnit)) (arm (PCon "TRigid" PWild) () (ELit LUnit)) (arm (PCon "TApp" (PVar "a") (PVar "b")) () (EBlock (DoExpr (EApp (EApp (EVar "lowerToCurrent") (EVar "mctx")) (EVar "a"))) (DoExpr (EApp (EApp (EVar "lowerToCurrent") (EVar "mctx")) (EVar "b"))))) (arm (PCon "TFun" (PVar "a") (PVar "r") (PVar "b")) () (EBlock (DoExpr (EApp (EApp (EVar "lowerToCurrent") (EVar "mctx")) (EVar "a"))) (DoExpr (EApp (EApp (EApp (EVar "lowerRowLevels") (EVar "mctx")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (EVar "r"))) (DoExpr (EApp (EApp (EVar "lowerToCurrent") (EVar "mctx")) (EVar "b"))))) (arm (PCon "TAuth" (PVar "q")) () (EApp (EApp (EApp (EVar "lowerAuthLevels") (EVar "mctx")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (EVar "q"))) (arm (PCon "TEff" (PVar "r")) () (EApp (EApp (EApp (EVar "lowerRowLevels") (EVar "mctx")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (EVar "r"))) (arm (PCon "TQual" (PVar "a") (PVar "q")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "lowerAuthLevels") (EVar "mctx")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (EVar "q"))) (DoExpr (EApp (EApp (EVar "lowerToCurrent") (EVar "mctx")) (EVar "a")))))))
(DTypeSig true "escapedVariables" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "escapedVariables" ((PVar "mctx") (PVar "vars")) (EBlock (DoLet false false (PVar "outer") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (DoExpr (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EVar "filterList") (ELam ((PVar "p")) (EApp (EApp (EVar "variableEscaped") (EVar "outer")) (EApp (EVar "snd") (EVar "p"))))) (EVar "vars"))))))
(DTypeSig false "variableEscaped" (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "variableEscaped" ((PVar "outer") (PVar "m")) (EMatch (EApp (EVar "normalize") (EVar "m")) (arm (PCon "TVar" (PVar "cell")) () (EBinOp "<=" (EApp (EVar "tyvarLevel") (EVar "cell")) (EVar "outer"))) (arm (PCon "TEff" (PVar "row")) () (EMatch (EApp (EVar "rowFlat") (EVar "row")) (arm (PTuple (PList) (PList (PVar "cell"))) () (EBinOp "<=" (EApp (EVar "effvarLevel") (EVar "cell")) (EVar "outer"))) (arm PWild () (EVar "False")))) (arm (PCon "TAuth" (PVar "q")) () (EMatch (EApp (EVar "authNorm") (EVar "q")) (arm (PCon "AVar" (PVar "cell")) () (EBinOp "<=" (EApp (EVar "authvarLevel") (EVar "cell")) (EVar "outer"))) (arm PWild () (EVar "False")))) (arm PWild () (EVar "False"))))
(DTypeSig true "freeGenVars" (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "freeGenVars" ((PVar "lvl") (PVar "t0")) (ELetGroup ((lgb "before" (clause ((PVar "t") (PVar "later")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TVar" (PVar "cell")) () (EIf (EBinOp ">" (EApp (EVar "tyvarLevel") (EVar "cell")) (EVar "lvl")) (EBinOp "::" (EApp (EVar "tyvarId") (EVar "cell")) (EVar "later")) (EVar "later"))) (arm (PCon "TApp" (PVar "a") (PVar "b")) () (EApp (EApp (EVar "before") (EVar "a")) (EApp (EApp (EVar "before") (EVar "b")) (EVar "later")))) (arm (PCon "TFun" (PVar "a") PWild (PVar "b")) () (EApp (EApp (EVar "before") (EVar "a")) (EApp (EApp (EVar "before") (EVar "b")) (EVar "later")))) (arm (PCon "TQual" (PVar "a") PWild) () (EApp (EApp (EVar "before") (EVar "a")) (EVar "later"))) (arm (POr (PCon "TCon" PWild PWild) (PCon "TRigid" PWild) (PCon "TEff" PWild) (PCon "TAuth" PWild)) () (EVar "later")))))) (EApp (EApp (EVar "before") (EVar "t0")) (EListLit))))
(DTypeSig true "ambiguousImportTyvarId" (TyCon "Int"))
(DFunDef false "ambiguousImportTyvarId" () (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1))))
(DTypeSig true "refusedTvMap" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))))
(DFunDef false "refusedTvMap" ((PVar "mctx") (PVar "names")) (EApp (EApp (EVar "map") (ELam ((PVar "n")) (ETuple (EVar "n") (EApp (EVar "refusedVar") (EVar "mctx"))))) (EVar "names")))
(DTypeSig true "refusedVar" (TyFun (TyCon "ModuleCtx") (TyCon "Mono")))
(DFunDef false "refusedVar" ((PVar "mctx")) (EBlock (DoLet false false (PVar "id") (EBinOp "-" (EBinOp "-" (EVar "ambiguousImportTyvarId") (ELit (LInt 1))) (EApp (EApp (EVar "newTyvarId") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit)))) (DoLet false false (PVar "v") (EApp (EVar "TVar") (EApp (EVar "Ref") (EApp (EApp (EVar "Unbound") (EVar "id")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value"))))) (DoExpr (EApp (EApp (EApp (EVar "poisonMismatchVars") (EVar "mctx")) (EVar "v")) (EVar "v"))) (DoExpr (EVar "v"))))
(DTypeSig true "lowerAuthLevels" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyCon "Authority") (TyCon "Unit")))))
(DFunDef false "lowerAuthLevels" (PWild PWild (PCon "AConst" PWild)) (ELit LUnit))
(DFunDef false "lowerAuthLevels" ((PVar "mctx") (PVar "level") (PVar "q")) (EApp (EApp (EApp (EVar "fold") (ELam (PWild (PVar "cell")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "AUnbound" (PVar "id") (PVar "lvl") (PVar "top") (PVar "pat") (PVar "name")) () (EIf (EBinOp ">" (EVar "lvl") (EVar "level")) (EBlock (DoLet false false (PVar "lowered") (EApp (EApp (EApp (EApp (EApp (EVar "loweredLevel") (EVar "mctx")) (EVar "id")) (EApp (EVar "authvarName") (EVar "cell"))) (EVar "lvl")) (EVar "level"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EApp (EApp (EApp (EApp (EVar "AUnbound") (EVar "id")) (EVar "lowered")) (EVar "top")) (EVar "pat")) (EVar "name"))))) (ELit LUnit))) (arm (PCon "ALink" PWild PWild PWild PWild) () (ELit LUnit))))) (ELit LUnit)) (EApp (EVar "authVars") (EVar "q"))))
(DTypeSig true "freshTvMap" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))))
(DFunDef false "freshTvMap" ((PVar "mctx") (PVar "names")) (EApp (EApp (EVar "map") (ELam ((PVar "n")) (ETuple (EVar "n") (EApp (EApp (EVar "freshVar") (EVar "mctx")) (ELit LUnit))))) (EVar "names")))
(DTypeSig true "freshEffMap" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyCon "Effvar")))))))
(DFunDef false "freshEffMap" ((PVar "mctx") (PVar "names")) (EApp (EApp (EVar "map") (ELam ((PVar "n")) (ETuple (EVar "n") (EApp (EApp (EVar "freshEffvar") (EVar "mctx")) (ELit LUnit))))) (EVar "names")))
(DTypeSig true "freshAuthBinderRanged" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyFun (TyTuple (TyCon "String") (TyCon "Param")) (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyCon "Authvar")))))))
(DFunDef false "freshAuthBinderRanged" ((PVar "mctx") (PVar "pat") (PTuple (PVar "n") (PVar "top"))) (ETuple (EVar "n") (EApp (EApp (EApp (EApp (EVar "freshAuthvarRanged") (EVar "mctx")) (EVar "top")) (EVar "pat")) (EApp (EVar "Some") (EApp (EVar "plainBinder") (EVar "n"))))))
(DTypeSig true "withWrittenDomain" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "EffAtomTy")))) (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyCon "Authvar"))) (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyCon "Authvar"))))))
(DFunDef false "withWrittenDomain" ((PVar "written") (PTuple (PVar "n") (PVar "cell"))) (EBlock (DoLet false false (PVar "domain") (EApp (EVar "binderDomainSurface") (EApp (EApp (EVar "optionOr") (EVar "None")) (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "written"))))) (DoExpr (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "AUnbound" (PVar "id") (PVar "level") (PVar "top") (PVar "pat") PWild) () (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EApp (EApp (EApp (EApp (EVar "AUnbound") (EVar "id")) (EVar "level")) (EVar "top")) (EVar "pat")) (EApp (EVar "Some") (ERecordCreate "AuthBinder" ((fa "abName" (EVar "n")) (fa "abDomain" (EVar "domain")) (fa "abBound" (EVar "None")))))))) (arm (PCon "ALink" PWild PWild PWild PWild) () (ELit LUnit)))) (DoExpr (ETuple (EVar "n") (EVar "cell")))))
(DTypeSig true "freshAuthvar" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Param") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Ref") (TyCon "Authvar"))))))
(DFunDef false "freshAuthvar" ((PVar "mctx") (PVar "top") (PVar "name")) (EApp (EApp (EApp (EApp (EVar "freshAuthvarRanged") (EVar "mctx")) (EVar "top")) (EVar "False")) (EApp (EApp (EVar "map") (EVar "plainBinder")) (EVar "name"))))
(DTypeSig true "freshAuthvarRanged" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Param") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Option") (TyCon "AuthBinder")) (TyApp (TyCon "Ref") (TyCon "Authvar")))))))
(DFunDef false "freshAuthvarRanged" ((PVar "mctx") (PVar "top") (PVar "pat") (PVar "binder")) (EBlock (DoLet false false (PVar "id") (EApp (EApp (EVar "newEffvarId") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit))) (DoExpr (EIf (EVar "pat") (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun") "patternAuthIdsRef")) (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "id")) (ELit LUnit)) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun") "patternAuthIdsRef") "value"))) (ELit LUnit))) (DoExpr (EApp (EVar "Ref") (EApp (EApp (EApp (EApp (EApp (EVar "AUnbound") (EVar "id")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (EVar "top")) (EVar "pat")) (EVar "binder"))))))
(DTypeSig true "lowerTyvarLevel" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "lowerTyvarLevel" ((PVar "mctx") (PVar "level") (PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TVar" (PVar "cell")) () (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "Unbound" (PVar "id") (PVar "old")) () (EIf (EBinOp ">" (EVar "old") (EVar "level")) (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EApp (EVar "Unbound") (EVar "id")) (EApp (EApp (EApp (EApp (EApp (EVar "loweredLevel") (EVar "mctx")) (EVar "id")) (EVar "None")) (EVar "old")) (EVar "level")))) (ELit LUnit))) (arm (PCon "Link" PWild) () (ELit LUnit)))) (arm PWild () (ELit LUnit))))
(DTypeSig true "optionOrFresh" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyCon "Mono"))))
(DFunDef false "optionOrFresh" ((PVar "mctx") (PCon "None")) (EApp (EApp (EVar "freshVar") (EVar "mctx")) (ELit LUnit)))
(DFunDef false "optionOrFresh" ((PVar "_mctx") (PCon "Some" (PVar "value"))) (EVar "value"))
(DTypeSig true "raiseAuthvarLevel" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Unit"))))
(DFunDef false "raiseAuthvarLevel" ((PVar "level") (PVar "cell")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "AUnbound" (PVar "id") PWild (PVar "top") (PVar "pat") (PVar "name")) () (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EApp (EApp (EApp (EApp (EVar "AUnbound") (EVar "id")) (EVar "level")) (EVar "top")) (EVar "pat")) (EVar "name")))) (arm (PCon "ALink" PWild PWild PWild PWild) () (ELit LUnit))))
(DTypeSig true "freshVars" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Mono")))))
(DFunDef false "freshVars" ((PVar "mctx") (PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EListLit) (EIf (EVar "otherwise") (EBinOp "::" (EApp (EApp (EVar "freshVar") (EVar "mctx")) (ELit LUnit)) (EApp (EApp (EVar "freshVars") (EVar "mctx")) (EBinOp "-" (EVar "n") (ELit (LInt 1))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "lowerOwnedRoot" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "lowerOwnedRoot" ((PVar "mctx") (PVar "owner") (PVar "m")) (EMatch (EApp (EVar "normalize") (EVar "m")) (arm (PCon "TVar" (PVar "cell")) () (EIf (EBinOp "==" (EApp (EVar "tyvarLevel") (EVar "cell")) (EVar "owner")) (EApp (EApp (EVar "lowerToCurrent") (EVar "mctx")) (EVar "m")) (ELit LUnit))) (arm PWild () (ELit LUnit))))
(DTypeSig true "monoUnboundVarLevels" (TyFun (TyCon "Mono") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "monoUnboundVarLevels" ((PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TVar" (PVar "cell")) () (EListLit (ETuple (EApp (EVar "tyvarId") (EVar "cell")) (EApp (EVar "tyvarLevel") (EVar "cell"))))) (arm (PCon "TCon" PWild PWild) () (EListLit)) (arm (PCon "TRigid" PWild) () (EListLit)) (arm (PCon "TApp" (PVar "a") (PVar "b")) () (EBinOp "++" (EApp (EVar "monoUnboundVarLevels") (EVar "a")) (EApp (EVar "monoUnboundVarLevels") (EVar "b")))) (arm (PCon "TFun" (PVar "a") PWild (PVar "b")) () (EBinOp "++" (EApp (EVar "monoUnboundVarLevels") (EVar "a")) (EApp (EVar "monoUnboundVarLevels") (EVar "b")))) (arm (PCon "TEff" PWild) () (EListLit)) (arm (PCon "TAuth" PWild) () (EListLit)) (arm (PCon "TQual" (PVar "a") PWild) () (EApp (EVar "monoUnboundVarLevels") (EVar "a")))))
# MARK
(DUse false (UseGroup ("types" "tc_diag_text") ((mem "closedVariableMsg" false) (mem "existentialEscapeMsg" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "GraphCtx" false) (mem "ModuleCtx" false))))
(DUse false (UseGroup ("types" "tc_diag") ((mem "pushTypeError" false) (mem "pushTypeErrorOnce" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "authCellsIn" false) (mem "effectCells" false) (mem "effvarLevel" false) (mem "monoUnboundIds" false) (mem "newEffvarId" false) (mem "tyvarId" false))))
(DUse false (UseGroup ("types" "tc_held") ((mem "LiveMembers" true))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "AuthBinder" true) (mem "Authority" true) (mem "Authvar" true) (mem "closedLevel" false) (mem "isClosedLevel" false) (mem "scopeLevel" false) (mem "authNorm" false) (mem "authvarLevel" false) (mem "authvarName" false) (mem "plainBinder" false) (mem "authVars" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "EffRow" true) (mem "Effvar" true) (mem "atomAuth" false) (mem "effvarId" false) (mem "pureRow" false) (mem "rowFlat" false))))
(DUse false (UseGroup ("types" "repr") ((mem "Mono" true) (mem "Tyvar" true) (mem "normalize" false) (mem "ppMono" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "EffAtomTy" true) (mem "binderDomainSurface" false))))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseAlias ("map") "Map"))
(DUse false (UseGroup ("types" "effect_domain") ((mem "Param" true))))
(DUse false (UseGroup ("support" "util") ((mem "filterList" false) (mem "lookupAssoc" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omDelete" false) (mem "omSize" false))))
(DUse false (UseAlias ("types" "effect_solver") "EffectSolver"))
(DUse false (UseAlias ("map") "IdMap"))
(DTypeSig false "newTyvarId" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Unit") (TyCon "Int"))))
(DFunDef false "newTyvarId" ((PVar "gctx") PWild) (EBlock (DoLet false false (PVar "n") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "tyvarCounter") "value")) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "gctx") "graphRun") "tyvarCounter")) (EBinOp "+" (EVar "n") (ELit (LInt 1))))) (DoExpr (EVar "n"))))
(DTypeSig true "freshVar" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Unit") (TyCon "Mono"))))
(DFunDef false "freshVar" ((PVar "mctx") PWild) (EApp (EVar "TVar") (EApp (EVar "Ref") (EApp (EApp (EVar "Unbound") (EApp (EApp (EVar "newTyvarId") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")))))
(DTypeSig true "freshEffvar" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Unit") (TyApp (TyCon "Ref") (TyCon "Effvar")))))
(DFunDef false "freshEffvar" ((PVar "mctx") PWild) (EApp (EVar "Ref") (EApp (EApp (EVar "EUnbound") (EApp (EApp (EVar "newEffvarId") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value"))))
(DTypeSig true "freshEffvarAt" (TyFun (TyCon "GraphCtx") (TyFun (TyCon "Int") (TyApp (TyCon "Ref") (TyCon "Effvar")))))
(DFunDef false "freshEffvarAt" ((PVar "gctx") (PVar "lvl")) (EApp (EVar "Ref") (EApp (EApp (EVar "EUnbound") (EApp (EApp (EVar "newEffvarId") (EVar "gctx")) (ELit LUnit))) (EVar "lvl"))))
(DTypeSig true "freshInferenceEffvar" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Unit") (TyApp (TyCon "Ref") (TyCon "Effvar")))))
(DFunDef false "freshInferenceEffvar" ((PVar "mctx") PWild) (EBlock (DoLet false false (PVar "cell") (EApp (EApp (EVar "freshEffvar") (EVar "mctx")) (ELit LUnit))) (DoExpr (EApp (EApp (EVar "EffectSolver.registerExistential") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSummaries")) (EVar "cell"))) (DoExpr (EVar "cell"))))
(DTypeSig true "openRow" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Unit") (TyCon "EffRow"))))
(DFunDef false "openRow" ((PVar "mctx") PWild) (EApp (EApp (EVar "EffRow") (EListLit)) (EApp (EVar "Some") (EApp (EApp (EVar "freshInferenceEffvar") (EVar "mctx")) (ELit LUnit)))))
(DTypeSig true "enterLevel" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Unit") (TyCon "Unit"))))
(DFunDef false "enterLevel" ((PVar "mctx") PWild) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel")) (EBinOp "+" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value") (ELit (LInt 1)))))
(DTypeSig true "isRigidCell" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyCon "Bool"))))
(DFunDef false "isRigidCell" ((PVar "mctx") (PVar "cell")) (EApp (EApp (EVar "IdMap.has") (EApp (EVar "effvarId") (EVar "cell"))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "rigidEffvarsRef") "value")))
(DTypeSig true "lowerRowLevels" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyCon "EffRow") (TyCon "Unit")))))
(DFunDef false "lowerRowLevels" (PWild PWild (PCon "EffRow" (PList) (PCon "None"))) (ELit LUnit))
(DFunDef false "lowerRowLevels" ((PVar "mctx") (PVar "level") (PVar "r")) (EBlock (DoLet false false (PTuple (PVar "atoms") (PVar "members")) (EApp (EVar "rowFlat") (EVar "r"))) (DoExpr (EApp (EApp (EApp (EVar "lowerMembers") (EVar "mctx")) (EVar "level")) (EVar "members"))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam (PWild (PVar "a")) (EApp (EApp (EApp (EVar "lowerAuthLevels") (EVar "mctx")) (EVar "level")) (EApp (EVar "atomAuth") (EVar "a"))))) (ELit LUnit)) (EVar "atoms")))))
(DTypeSig false "lowerMembers" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyCon "Unit")))))
(DFunDef false "lowerMembers" ((PVar "mctx") (PVar "level") (PVar "members")) (EApp (EApp (EDictApp "each") (ELam ((PVar "m")) (EMatch (EUnOp "!" (EVar "m")) (arm (PCon "EUnbound" (PVar "id") (PVar "lvl")) () (EIf (EBinOp ">" (EVar "lvl") (EVar "level")) (EApp (EApp (EVar "$setRef") (EVar "m")) (EApp (EApp (EVar "EUnbound") (EVar "id")) (EApp (EApp (EApp (EApp (EApp (EVar "loweredLevel") (EVar "mctx")) (EVar "id")) (EVar "None")) (EVar "lvl")) (EVar "level")))) (ELit LUnit))) (arm PWild () (ELit LUnit))))) (EVar "members")))
(DTypeSig true "freeEffvars" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "freeEffvars" ((PVar "mctx") (PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TVar" (PVar "cell")) () (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "Link" (PVar "t2")) () (EApp (EApp (EVar "freeEffvars") (EVar "mctx")) (EVar "t2"))) (arm (PCon "Unbound" PWild PWild) () (EListLit)))) (arm (PCon "TCon" PWild PWild) () (EListLit)) (arm (PCon "TRigid" PWild) () (EListLit)) (arm (PCon "TApp" (PVar "a") (PVar "b")) () (EBinOp "++" (EApp (EApp (EVar "freeEffvars") (EVar "mctx")) (EVar "a")) (EApp (EApp (EVar "freeEffvars") (EVar "mctx")) (EVar "b")))) (arm (PCon "TFun" (PVar "a") (PVar "r") (PVar "b")) () (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "freeEffvars") (EVar "mctx")) (EVar "a")) (EApp (EApp (EVar "rowFreeEffvars") (EVar "mctx")) (EVar "r"))) (EApp (EApp (EVar "freeEffvars") (EVar "mctx")) (EVar "b")))) (arm (PCon "TEff" (PVar "r")) () (EApp (EApp (EVar "rowFreeEffvars") (EVar "mctx")) (EVar "r"))) (arm (PCon "TQual" (PVar "a") PWild) () (EApp (EApp (EVar "freeEffvars") (EVar "mctx")) (EVar "a"))) (arm (PCon "TAuth" PWild) () (EListLit))))
(DTypeSig true "rowFreeEffvars" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "EffRow") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "rowFreeEffvars" ((PVar "mctx") (PVar "r")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "generalizableEffvar") (EVar "mctx"))) (EApp (EVar "snd") (EApp (EVar "rowFlat") (EVar "r")))))
(DTypeSig false "generalizableEffvar" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "generalizableEffvar" ((PVar "mctx") (PVar "v")) (EMatch (EUnOp "!" (EVar "v")) (arm (PCon "EUnbound" (PVar "id") (PVar "lvl")) () (EIf (EBinOp ">" (EVar "lvl") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (EListLit (EVar "id")) (EListLit))) (arm (PCon "ELink" PWild PWild) () (EListLit)) (arm (PCon "EJoin" PWild PWild PWild) () (EListLit)) (arm (PCon "ESummary" PWild PWild PWild) () (EListLit))))
(DTypeSig false "loweredLevel" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))))
(DFunDef false "loweredLevel" ((PVar "mctx") (PVar "id") (PVar "name") (PVar "old") (PVar "level")) (EIf (EApp (EVar "not") (EApp (EVar "isClosedLevel") (EVar "old"))) (EVar "level") (EIf (EBinOp ">=" (EVar "level") (EApp (EVar "scopeLevel") (EVar "old"))) (EVar "old") (EIf (EVar "otherwise") (EBlock (DoExpr (EApp (EApp (EApp (EVar "reportClosedVariable") (EVar "mctx")) (EVar "id")) (EVar "name"))) (DoExpr (EVar "level"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "reportClosedVariable" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "reportClosedVariable" ((PVar "mctx") (PVar "id") (PVar "name")) (EIf (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "openedAuthvarsRef") "value")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "escapedExistentialsRef")) (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "id")) (ELit LUnit)) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "escapedExistentialsRef") "value")))) (DoExpr (EApp (EApp (EApp (EVar "pushTypeErrorOnce") (EVar "mctx")) (EVar "TAuthorityEscape")) (EApp (EVar "existentialEscapeMsg") (EVar "name"))))) (EApp (EApp (EApp (EVar "pushTypeErrorOnce") (EVar "mctx")) (EVar "TTypeTooGeneral")) (EApp (EVar "closedVariableMsg") (EVar "name")))))
(DTypeSig true "closeVariables" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "EffRow") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "closeVariables" ((PVar "mctx") (PVar "force") (PVar "t0")) (ELetGroup ((lgb "outer" (clause () (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value"))) (lgb "closes" (clause ((PVar "level")) (EBinOp "&&" (EBinOp ">" (EVar "level") (EVar "outer")) (EApp (EVar "not") (EApp (EVar "isClosedLevel") (EVar "level")))))) (lgb "closeAuth" (clause ((PVar "cell")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "AUnbound" (PVar "id") (PVar "level") (PVar "top") (PVar "pat") (PVar "name")) ((GBool (EApp (EVar "closes") (EVar "level")))) (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EApp (EApp (EApp (EApp (EVar "AUnbound") (EVar "id")) (EApp (EVar "closedLevel") (EVar "level"))) (EVar "top")) (EVar "pat")) (EVar "name")))) (arm PWild () (ELit LUnit))))) (lgb "closeRow" (clause ((PVar "row")) (EBlock (DoLet false false (PTuple (PVar "atoms") (PVar "members")) (EApp (EVar "rowFlat") (EVar "row"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "m")) (EMatch (EUnOp "!" (EVar "m")) (arm (PCon "EUnbound" (PVar "id") (PVar "level")) ((GBool (EApp (EVar "closes") (EVar "level")))) (EApp (EApp (EVar "$setRef") (EVar "m")) (EApp (EApp (EVar "EUnbound") (EVar "id")) (EApp (EVar "closedLevel") (EVar "level"))))) (arm PWild () (ELit LUnit))))) (EVar "members"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "a")) (EApp (EApp (EDictApp "each") (EVar "closeAuth")) (EApp (EVar "authVars") (EApp (EVar "atomAuth") (EVar "a")))))) (EVar "atoms")))))) (lgb "go" (clause ((PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TVar" (PVar "cell")) () (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "Unbound" (PVar "id") (PVar "level")) ((GBool (EApp (EVar "closes") (EVar "level")))) (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EApp (EVar "Unbound") (EVar "id")) (EApp (EVar "closedLevel") (EVar "level"))))) (arm PWild () (ELit LUnit)))) (arm (POr (PCon "TCon" PWild PWild) (PCon "TRigid" PWild)) () (ELit LUnit)) (arm (PCon "TApp" (PVar "a") (PVar "b")) () (EBlock (DoExpr (EApp (EVar "go") (EVar "a"))) (DoExpr (EApp (EVar "go") (EVar "b"))))) (arm (PCon "TFun" (PVar "a") (PVar "r") (PVar "b")) () (EBlock (DoExpr (EApp (EVar "go") (EVar "a"))) (DoExpr (EApp (EVar "closeRow") (EVar "r"))) (DoExpr (EApp (EVar "go") (EVar "b"))))) (arm (PCon "TEff" (PVar "r")) () (EApp (EVar "closeRow") (EVar "r"))) (arm (PCon "TQual" (PVar "a") (PVar "q")) () (EBlock (DoExpr (EApp (EApp (EDictApp "each") (EVar "closeAuth")) (EApp (EVar "authVars") (EVar "q")))) (DoExpr (EApp (EVar "go") (EVar "a"))))) (arm (PCon "TAuth" (PVar "q")) () (EApp (EApp (EDictApp "each") (EVar "closeAuth")) (EApp (EVar "authVars") (EVar "q")))))))) (EBlock (DoExpr (EApp (EVar "closeRow") (EVar "force"))) (DoExpr (EApp (EVar "go") (EVar "t0"))))))
(DTypeSig true "closeDeclared" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyCon "Unit"))))
(DFunDef false "closeDeclared" ((PVar "mctx") (PVar "declared")) (EApp (EApp (EDictApp "each") (EBinOp "<<" (EApp (EApp (EVar "closeVariables") (EVar "mctx")) (EVar "pureRow")) (EVar "snd"))) (EVar "declared")))
(DTypeSig true "tyvarLevel" (TyFun (TyApp (TyCon "Ref") (TyCon "Tyvar")) (TyCon "Int")))
(DFunDef false "tyvarLevel" ((PVar "cell")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "Unbound" PWild (PVar "lvl")) () (EVar "lvl")) (arm (PCon "Link" PWild) () (ELit (LInt 0)))))
(DTypeSig true "atDepthOf" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyFun (TyCon "Unit") (TyVar "a")) (TyVar "a")))))
(DFunDef false "atDepthOf" ((PVar "mctx") (PVar "types") (PVar "run")) (EBlock (DoLet false false (PVar "level") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (DoLet false false (PVar "rows") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "t")) (EApp (EApp (EVar "effectCells") (EVar "t")) (EVar "acc")))) (EVar "Map.empty")) (EVar "types"))) (DoLet false false (PVar "auths") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "t")) (EApp (EApp (EVar "authCellsIn") (EVar "t")) (EVar "acc")))) (EVar "Map.empty")) (EVar "types"))) (DoLet false false (PVar "levels") (EBinOp "++" (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundVarLevels")) (EVar "types"))) (EApp (EApp (EMethodRef "map") (EVar "effvarLevel")) (EApp (EVar "IdMap.values") (EVar "rows")))) (EApp (EApp (EMethodRef "map") (EVar "authvarLevel")) (EApp (EVar "IdMap.values") (EVar "auths"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "deepest") (PVar "l")) (EApp (EApp (EMethodRef "max") (EVar "deepest")) (EApp (EVar "scopeLevel") (EVar "l"))))) (EVar "level")) (EVar "levels")))) (DoLet false false (PVar "result") (EApp (EVar "run") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel")) (EVar "level"))) (DoExpr (EVar "result"))))
(DTypeSig true "occursAdjust" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyCon "Unit"))))))
(DFunDef false "occursAdjust" ((PVar "mctx") (PVar "id") (PVar "level") (PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TVar" (PVar "cell")) () (EApp (EApp (EApp (EApp (EVar "occursAdjustVar") (EVar "mctx")) (EVar "id")) (EVar "level")) (EVar "cell"))) (arm (PCon "TCon" PWild PWild) () (ELit LUnit)) (arm (PCon "TRigid" PWild) () (ELit LUnit)) (arm (PCon "TApp" (PVar "a") (PVar "b")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "occursAdjust") (EVar "mctx")) (EVar "id")) (EVar "level")) (EVar "a"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "occursAdjust") (EVar "mctx")) (EVar "id")) (EVar "level")) (EVar "b"))))) (arm (PCon "TFun" (PVar "a") (PVar "r") (PVar "b")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "occursAdjust") (EVar "mctx")) (EVar "id")) (EVar "level")) (EVar "a"))) (DoExpr (EApp (EApp (EApp (EVar "lowerRowLevels") (EVar "mctx")) (EVar "level")) (EVar "r"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "occursAdjust") (EVar "mctx")) (EVar "id")) (EVar "level")) (EVar "b"))))) (arm (PCon "TEff" (PVar "r")) () (EApp (EApp (EApp (EVar "lowerRowLevels") (EVar "mctx")) (EVar "level")) (EVar "r"))) (arm (PCon "TQual" (PVar "a") (PVar "q")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "lowerAuthLevels") (EVar "mctx")) (EVar "level")) (EVar "q"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "occursAdjust") (EVar "mctx")) (EVar "id")) (EVar "level")) (EVar "a"))))) (arm (PCon "TAuth" (PVar "q")) () (EApp (EApp (EApp (EVar "lowerAuthLevels") (EVar "mctx")) (EVar "level")) (EVar "q")))))
(DTypeSig false "occursAdjustVar" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyCon "Tyvar")) (TyCon "Unit"))))))
(DFunDef false "occursAdjustVar" ((PVar "mctx") (PVar "id") (PVar "level") (PVar "cell")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "Unbound" (PVar "id2") (PVar "lvl2")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "occursAdjustUnbound") (EVar "mctx")) (EVar "id")) (EVar "level")) (EVar "cell")) (EVar "id2")) (EVar "lvl2"))) (arm (PCon "Link" (PVar "t")) () (EApp (EApp (EApp (EApp (EVar "occursAdjust") (EVar "mctx")) (EVar "id")) (EVar "level")) (EVar "t")))))
(DTypeSig false "occursAdjustUnbound" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyCon "Tyvar")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit"))))))))
(DFunDef false "occursAdjustUnbound" ((PVar "mctx") (PVar "id") (PVar "level") (PVar "cell") (PVar "id2") (PVar "lvl2")) (EIf (EBinOp "==" (EVar "id2") (EVar "id")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "occursCheckFailed")) (EVar "True"))) (DoExpr (EApp (EApp (EApp (EVar "pushTypeError") (EVar "mctx")) (EVar "TInfiniteType")) (EBinOp "++" (EBinOp "++" (ELit (LString "cannot construct an infinite type involving `")) (EApp (EVar "ppMono") (EApp (EVar "TVar") (EVar "cell")))) (ELit (LString "`")))))) (EIf (EBinOp ">" (EVar "lvl2") (EVar "level")) (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EApp (EVar "Unbound") (EVar "id2")) (EApp (EApp (EApp (EApp (EApp (EVar "loweredLevel") (EVar "mctx")) (EVar "id2")) (EVar "None")) (EVar "lvl2")) (EVar "level")))) (EIf (EVar "otherwise") (ELit LUnit) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "isPoisoned" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "isPoisoned" ((PVar "mctx") (PVar "id")) (EBinOp "||" (EBinOp "<" (EVar "id") (ELit (LInt 0))) (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "poisonedVars") "value"))))
(DTypeSig true "poisonVars" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Unit"))))
(DFunDef false "poisonVars" ((PVar "mctx") (PVar "ids")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "poisonedVars")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "id")) (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "id")) (ELit LUnit)) (EVar "acc")))) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "poisonedVars") "value")) (EVar "ids")))) (DoExpr (EApp (EApp (EVar "dropLiveVars") (EVar "mctx")) (EVar "ids")))))
(DTypeSig true "dropLiveVars" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Unit"))))
(DFunDef false "dropLiveVars" ((PVar "mctx") (PVar "ids")) (EBlock (DoLet false false (PVar "live") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "liveMembersRef") "value")) (DoExpr (EIf (EBinOp ">" (EApp (EVar "omSize") (EFieldAccess (EVar "live") "lmIds")) (ELit (LInt 0))) (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "liveMembersRef")) (ERecordUpdate (EVar "live") ((fa "lmIds" (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "id")) (EApp (EApp (EVar "omDelete") (EApp (EVar "intToString") (EVar "id"))) (EVar "acc")))) (EFieldAccess (EVar "live") "lmIds")) (EVar "ids")))))) (ELit LUnit)))))
(DTypeSig true "poisonMismatchVars" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "poisonMismatchVars" ((PVar "mctx") (PVar "a") (PVar "b")) (EApp (EApp (EVar "poisonVars") (EVar "mctx")) (EBinOp "++" (EApp (EVar "monoUnboundIds") (EVar "a")) (EApp (EVar "monoUnboundIds") (EVar "b")))))
(DTypeSig true "lowerToCurrent" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Mono") (TyCon "Unit"))))
(DFunDef false "lowerToCurrent" ((PVar "mctx") (PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TVar" (PVar "cell")) () (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "Unbound" (PVar "id") (PVar "lvl")) () (EBlock (DoLet false false (PVar "current") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (DoExpr (EIf (EBinOp ">" (EVar "lvl") (EVar "current")) (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EApp (EVar "Unbound") (EVar "id")) (EApp (EApp (EApp (EApp (EApp (EVar "loweredLevel") (EVar "mctx")) (EVar "id")) (EVar "None")) (EVar "lvl")) (EVar "current")))) (ELit LUnit))))) (arm (PCon "Link" (PVar "t2")) () (EApp (EApp (EVar "lowerToCurrent") (EVar "mctx")) (EVar "t2"))))) (arm (PCon "TCon" PWild PWild) () (ELit LUnit)) (arm (PCon "TRigid" PWild) () (ELit LUnit)) (arm (PCon "TApp" (PVar "a") (PVar "b")) () (EBlock (DoExpr (EApp (EApp (EVar "lowerToCurrent") (EVar "mctx")) (EVar "a"))) (DoExpr (EApp (EApp (EVar "lowerToCurrent") (EVar "mctx")) (EVar "b"))))) (arm (PCon "TFun" (PVar "a") (PVar "r") (PVar "b")) () (EBlock (DoExpr (EApp (EApp (EVar "lowerToCurrent") (EVar "mctx")) (EVar "a"))) (DoExpr (EApp (EApp (EApp (EVar "lowerRowLevels") (EVar "mctx")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (EVar "r"))) (DoExpr (EApp (EApp (EVar "lowerToCurrent") (EVar "mctx")) (EVar "b"))))) (arm (PCon "TAuth" (PVar "q")) () (EApp (EApp (EApp (EVar "lowerAuthLevels") (EVar "mctx")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (EVar "q"))) (arm (PCon "TEff" (PVar "r")) () (EApp (EApp (EApp (EVar "lowerRowLevels") (EVar "mctx")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (EVar "r"))) (arm (PCon "TQual" (PVar "a") (PVar "q")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "lowerAuthLevels") (EVar "mctx")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (EVar "q"))) (DoExpr (EApp (EApp (EVar "lowerToCurrent") (EVar "mctx")) (EVar "a")))))))
(DTypeSig true "escapedVariables" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "escapedVariables" ((PVar "mctx") (PVar "vars")) (EBlock (DoLet false false (PVar "outer") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (DoExpr (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EVar "filterList") (ELam ((PVar "p")) (EApp (EApp (EVar "variableEscaped") (EVar "outer")) (EApp (EVar "snd") (EVar "p"))))) (EVar "vars"))))))
(DTypeSig false "variableEscaped" (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "variableEscaped" ((PVar "outer") (PVar "m")) (EMatch (EApp (EVar "normalize") (EVar "m")) (arm (PCon "TVar" (PVar "cell")) () (EBinOp "<=" (EApp (EVar "tyvarLevel") (EVar "cell")) (EVar "outer"))) (arm (PCon "TEff" (PVar "row")) () (EMatch (EApp (EVar "rowFlat") (EVar "row")) (arm (PTuple (PList) (PList (PVar "cell"))) () (EBinOp "<=" (EApp (EVar "effvarLevel") (EVar "cell")) (EVar "outer"))) (arm PWild () (EVar "False")))) (arm (PCon "TAuth" (PVar "q")) () (EMatch (EApp (EVar "authNorm") (EVar "q")) (arm (PCon "AVar" (PVar "cell")) () (EBinOp "<=" (EApp (EVar "authvarLevel") (EVar "cell")) (EVar "outer"))) (arm PWild () (EVar "False")))) (arm PWild () (EVar "False"))))
(DTypeSig true "freeGenVars" (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "freeGenVars" ((PVar "lvl") (PVar "t0")) (ELetGroup ((lgb "before" (clause ((PVar "t") (PVar "later")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TVar" (PVar "cell")) () (EIf (EBinOp ">" (EApp (EVar "tyvarLevel") (EVar "cell")) (EVar "lvl")) (EBinOp "::" (EApp (EVar "tyvarId") (EVar "cell")) (EVar "later")) (EVar "later"))) (arm (PCon "TApp" (PVar "a") (PVar "b")) () (EApp (EApp (EVar "before") (EVar "a")) (EApp (EApp (EVar "before") (EVar "b")) (EVar "later")))) (arm (PCon "TFun" (PVar "a") PWild (PVar "b")) () (EApp (EApp (EVar "before") (EVar "a")) (EApp (EApp (EVar "before") (EVar "b")) (EVar "later")))) (arm (PCon "TQual" (PVar "a") PWild) () (EApp (EApp (EVar "before") (EVar "a")) (EVar "later"))) (arm (POr (PCon "TCon" PWild PWild) (PCon "TRigid" PWild) (PCon "TEff" PWild) (PCon "TAuth" PWild)) () (EVar "later")))))) (EApp (EApp (EVar "before") (EVar "t0")) (EListLit))))
(DTypeSig true "ambiguousImportTyvarId" (TyCon "Int"))
(DFunDef false "ambiguousImportTyvarId" () (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1))))
(DTypeSig true "refusedTvMap" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))))
(DFunDef false "refusedTvMap" ((PVar "mctx") (PVar "names")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (ETuple (EVar "n") (EApp (EVar "refusedVar") (EVar "mctx"))))) (EVar "names")))
(DTypeSig true "refusedVar" (TyFun (TyCon "ModuleCtx") (TyCon "Mono")))
(DFunDef false "refusedVar" ((PVar "mctx")) (EBlock (DoLet false false (PVar "id") (EBinOp "-" (EBinOp "-" (EVar "ambiguousImportTyvarId") (ELit (LInt 1))) (EApp (EApp (EVar "newTyvarId") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit)))) (DoLet false false (PVar "v") (EApp (EVar "TVar") (EApp (EVar "Ref") (EApp (EApp (EVar "Unbound") (EVar "id")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value"))))) (DoExpr (EApp (EApp (EApp (EVar "poisonMismatchVars") (EVar "mctx")) (EVar "v")) (EVar "v"))) (DoExpr (EVar "v"))))
(DTypeSig true "lowerAuthLevels" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyCon "Authority") (TyCon "Unit")))))
(DFunDef false "lowerAuthLevels" (PWild PWild (PCon "AConst" PWild)) (ELit LUnit))
(DFunDef false "lowerAuthLevels" ((PVar "mctx") (PVar "level") (PVar "q")) (EApp (EApp (EApp (EMethodRef "fold") (ELam (PWild (PVar "cell")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "AUnbound" (PVar "id") (PVar "lvl") (PVar "top") (PVar "pat") (PVar "name")) () (EIf (EBinOp ">" (EVar "lvl") (EVar "level")) (EBlock (DoLet false false (PVar "lowered") (EApp (EApp (EApp (EApp (EApp (EVar "loweredLevel") (EVar "mctx")) (EVar "id")) (EApp (EVar "authvarName") (EVar "cell"))) (EVar "lvl")) (EVar "level"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EApp (EApp (EApp (EApp (EVar "AUnbound") (EVar "id")) (EVar "lowered")) (EVar "top")) (EVar "pat")) (EVar "name"))))) (ELit LUnit))) (arm (PCon "ALink" PWild PWild PWild PWild) () (ELit LUnit))))) (ELit LUnit)) (EApp (EVar "authVars") (EVar "q"))))
(DTypeSig true "freshTvMap" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))))))
(DFunDef false "freshTvMap" ((PVar "mctx") (PVar "names")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (ETuple (EVar "n") (EApp (EApp (EVar "freshVar") (EVar "mctx")) (ELit LUnit))))) (EVar "names")))
(DTypeSig true "freshEffMap" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyCon "Effvar")))))))
(DFunDef false "freshEffMap" ((PVar "mctx") (PVar "names")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (ETuple (EVar "n") (EApp (EApp (EVar "freshEffvar") (EVar "mctx")) (ELit LUnit))))) (EVar "names")))
(DTypeSig true "freshAuthBinderRanged" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Bool") (TyFun (TyTuple (TyCon "String") (TyCon "Param")) (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyCon "Authvar")))))))
(DFunDef false "freshAuthBinderRanged" ((PVar "mctx") (PVar "pat") (PTuple (PVar "n") (PVar "top"))) (ETuple (EVar "n") (EApp (EApp (EApp (EApp (EVar "freshAuthvarRanged") (EVar "mctx")) (EVar "top")) (EVar "pat")) (EApp (EVar "Some") (EApp (EVar "plainBinder") (EVar "n"))))))
(DTypeSig true "withWrittenDomain" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "EffAtomTy")))) (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyCon "Authvar"))) (TyTuple (TyCon "String") (TyApp (TyCon "Ref") (TyCon "Authvar"))))))
(DFunDef false "withWrittenDomain" ((PVar "written") (PTuple (PVar "n") (PVar "cell"))) (EBlock (DoLet false false (PVar "domain") (EApp (EVar "binderDomainSurface") (EApp (EApp (EVar "optionOr") (EVar "None")) (EApp (EApp (EVar "lookupAssoc") (EVar "n")) (EVar "written"))))) (DoExpr (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "AUnbound" (PVar "id") (PVar "level") (PVar "top") (PVar "pat") PWild) () (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EApp (EApp (EApp (EApp (EVar "AUnbound") (EVar "id")) (EVar "level")) (EVar "top")) (EVar "pat")) (EApp (EVar "Some") (ERecordCreate "AuthBinder" ((fa "abName" (EVar "n")) (fa "abDomain" (EVar "domain")) (fa "abBound" (EVar "None")))))))) (arm (PCon "ALink" PWild PWild PWild PWild) () (ELit LUnit)))) (DoExpr (ETuple (EVar "n") (EVar "cell")))))
(DTypeSig true "freshAuthvar" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Param") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Ref") (TyCon "Authvar"))))))
(DFunDef false "freshAuthvar" ((PVar "mctx") (PVar "top") (PVar "name")) (EApp (EApp (EApp (EApp (EVar "freshAuthvarRanged") (EVar "mctx")) (EVar "top")) (EVar "False")) (EApp (EApp (EMethodRef "map") (EVar "plainBinder")) (EVar "name"))))
(DTypeSig true "freshAuthvarRanged" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Param") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Option") (TyCon "AuthBinder")) (TyApp (TyCon "Ref") (TyCon "Authvar")))))))
(DFunDef false "freshAuthvarRanged" ((PVar "mctx") (PVar "top") (PVar "pat") (PVar "binder")) (EBlock (DoLet false false (PVar "id") (EApp (EApp (EVar "newEffvarId") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit))) (DoExpr (EIf (EVar "pat") (EApp (EApp (EVar "$setRef") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun") "patternAuthIdsRef")) (EApp (EApp (EApp (EVar "IdMap.insert") (EVar "id")) (ELit LUnit)) (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun") "patternAuthIdsRef") "value"))) (ELit LUnit))) (DoExpr (EApp (EVar "Ref") (EApp (EApp (EApp (EApp (EApp (EVar "AUnbound") (EVar "id")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentLevel") "value")) (EVar "top")) (EVar "pat")) (EVar "binder"))))))
(DTypeSig true "lowerTyvarLevel" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "lowerTyvarLevel" ((PVar "mctx") (PVar "level") (PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TVar" (PVar "cell")) () (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "Unbound" (PVar "id") (PVar "old")) () (EIf (EBinOp ">" (EVar "old") (EVar "level")) (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EApp (EVar "Unbound") (EVar "id")) (EApp (EApp (EApp (EApp (EApp (EVar "loweredLevel") (EVar "mctx")) (EVar "id")) (EVar "None")) (EVar "old")) (EVar "level")))) (ELit LUnit))) (arm (PCon "Link" PWild) () (ELit LUnit)))) (arm PWild () (ELit LUnit))))
(DTypeSig true "optionOrFresh" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Option") (TyCon "Mono")) (TyCon "Mono"))))
(DFunDef false "optionOrFresh" ((PVar "mctx") (PCon "None")) (EApp (EApp (EVar "freshVar") (EVar "mctx")) (ELit LUnit)))
(DFunDef false "optionOrFresh" ((PVar "_mctx") (PCon "Some" (PVar "value"))) (EVar "value"))
(DTypeSig true "raiseAuthvarLevel" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Ref") (TyCon "Authvar")) (TyCon "Unit"))))
(DFunDef false "raiseAuthvarLevel" ((PVar "level") (PVar "cell")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "AUnbound" (PVar "id") PWild (PVar "top") (PVar "pat") (PVar "name")) () (EApp (EApp (EVar "$setRef") (EVar "cell")) (EApp (EApp (EApp (EApp (EApp (EVar "AUnbound") (EVar "id")) (EVar "level")) (EVar "top")) (EVar "pat")) (EVar "name")))) (arm (PCon "ALink" PWild PWild PWild PWild) () (ELit LUnit))))
(DTypeSig true "freshVars" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Mono")))))
(DFunDef false "freshVars" ((PVar "mctx") (PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EListLit) (EIf (EVar "otherwise") (EBinOp "::" (EApp (EApp (EVar "freshVar") (EVar "mctx")) (ELit LUnit)) (EApp (EApp (EVar "freshVars") (EVar "mctx")) (EBinOp "-" (EVar "n") (ELit (LInt 1))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "lowerOwnedRoot" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Int") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "lowerOwnedRoot" ((PVar "mctx") (PVar "owner") (PVar "m")) (EMatch (EApp (EVar "normalize") (EVar "m")) (arm (PCon "TVar" (PVar "cell")) () (EIf (EBinOp "==" (EApp (EVar "tyvarLevel") (EVar "cell")) (EVar "owner")) (EApp (EApp (EVar "lowerToCurrent") (EVar "mctx")) (EVar "m")) (ELit LUnit))) (arm PWild () (ELit LUnit))))
(DTypeSig true "monoUnboundVarLevels" (TyFun (TyCon "Mono") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "monoUnboundVarLevels" ((PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TVar" (PVar "cell")) () (EListLit (ETuple (EApp (EVar "tyvarId") (EVar "cell")) (EApp (EVar "tyvarLevel") (EVar "cell"))))) (arm (PCon "TCon" PWild PWild) () (EListLit)) (arm (PCon "TRigid" PWild) () (EListLit)) (arm (PCon "TApp" (PVar "a") (PVar "b")) () (EBinOp "++" (EApp (EVar "monoUnboundVarLevels") (EVar "a")) (EApp (EVar "monoUnboundVarLevels") (EVar "b")))) (arm (PCon "TFun" (PVar "a") PWild (PVar "b")) () (EBinOp "++" (EApp (EVar "monoUnboundVarLevels") (EVar "a")) (EApp (EVar "monoUnboundVarLevels") (EVar "b")))) (arm (PCon "TEff" PWild) () (EListLit)) (arm (PCon "TAuth" PWild) () (EListLit)) (arm (PCon "TQual" (PVar "a") PWild) () (EApp (EVar "monoUnboundVarLevels") (EVar "a")))))
