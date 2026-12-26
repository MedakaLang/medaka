# META
source_lines=432
stages=DESUGAR,MARK
# SOURCE
-- The open rows of a boundary's goals, solved from the evidence each goal takes
-- (EFFECTS-SEMANTICS §6.9).  Selection compares no rows, so a goal can take its one
-- instance, or the one predicate its context states, while a row of its type is still a
-- variable.  The evidence holds at its own rows alone, so such a variable is solved from
-- them as a type variable is from the head's types, before the boundary's scope takes
-- the least solution of what is left.
--
-- Nothing is selected or refused here.  A row that is closed, declared or another
-- boundary's is left as it is, and the checker holds every goal to its evidence once
-- the rows are solved: a goal this leaves apart from its evidence is refused there.
--
-- Closure rule: this module may not import `types.typecheck`, nor any of `tc_shadow`,
-- `tc_grants`, `tc_effects`, `tc_occurrence`, `tc_mark`, `tc_groups`, `tc_pat`,
-- `tc_infer_records`, `tc_infer`, `tc_elab`, `tc_global`, `tc_stamp`, `tc_module`.

import list.{partition, zip}
import map as IdMap
import map.{Map}
import support.ordmap.{OrdMap}
import support.util.{
  allList, anyList, filterList, isEmptyL, isNonEmptyL, listLen
}
import types.effect_authority.{authNorm, authVars}
import types.effect_rows.{
  Atom, EffRow(..), Effvar(..), atomAuth, atomKey, effvarId, findAtom, rowFlat
}
import types.effect_solver as EffectSolver
import types.evidence.{ScopeId}
import types.repr.{IfaceRef, Mono(..), Tyvar(..), normalize}
import types.tc_decls.{implHeadScope}
import types.tc_mono.{
  cohEqMono, effectCells, effectRoots, effvarLevel, monoUnboundIds, peelQual,
  qualifierDebtsOf, rowOfMembers, tyvarId
}
import types.tc_solve.{
  goalWindowOf, noteWalkGoalFollowed, posedByLocalUses, reqToObligation,
  uOblArgs, walkGoalFollowed, withDeclaredVars
}
import types.tc_solve_check.{evidenceRow}
import types.tc_solve_entail.{
  directSuperGoals, heldRowReqs, reqWalkEnter, reqWalkStart, wantQualifierDebts
}
import types.tc_solve_givens.{ifaceVectorsAt}
import types.tc_state.{mctxAtIfSome}
import types.tc_types.{
  GoalWindow, HeadUse(..), ImplRow(..), ModuleCtx, QualifierDebt(..),
  ReqStep(..), ReqWalk, SiteCtx(..), UObligation, siteFor
}
import types.tc_unify.{
  atomsEscape, bindRow, enterLevel, exitLevel, freshEffvarAt, isRigidCell,
  lowerRowLevels
}

-- What a boundary may do with the rows of its goals.
--   [rbRigid]: the type variables no type will replace, as determination holds them.
--   [rbOwns]: whether an unsolved row belongs to the boundary.
--   [rbHeld]: the owned rows its members' types leave to their uses, given whether the
--     goal has a type variable left.  The row a head writes is not taken for one; a row
--     equated with another of the same goal is, as improvement binds a type variable
--     there.
--   [rbOuter]: the enclosing boundary's level.  A goal still to be decided there leaves
--     its open rows to it.
export data RowBoundary = RowBoundary {
  rbRigid : OrdMap Unit,
  rbOwns : Ref Effvar -> Bool,
  rbHeld : Bool -> Map Int Unit,
  rbOuter : Option Int,
}

-- The rows of a scope still open, which owns every unsolved row made in it that no
-- signature declares and no closed local's scheme quantifies.
export
scopeRows : ModuleCtx ->
  OrdMap Unit ->
  Option Int ->
  (Bool -> Map Int Unit) ->
  RowBoundary
scopeRows mctx rigidIds outer held =
  let solver = mctx.mcCells.effectSummaries
  let quantified = mctx.mcGraph.graphRun.localAbs.lasQuantifiedRows
  RowBoundary {
    rbRigid = rigidIds,
    rbOwns =
      cell =>
        EffectSolver.ownsRow solver cell
          && not (isRigidCell mctx cell)
          && not (IdMap.has (effvarId cell) quantified.value),
    rbHeld = held,
    rbOuter = outer,
  }

-- The unsolved rows the callers of a group choose by its arguments, as
-- `groupArgUnboundIds` gives its type variables: those in an argument position of some
-- member's type and in the type of every member.
export
groupArgRows : List Mono -> Map Int Unit
groupArgRows members =
  let inArgs = fold (ids member => argRows member ids) IdMap.empty members
  fold
    (ids member =>
      let own = effectRoots member IdMap.empty
      IdMap.filterWithKey (id _ => IdMap.has id own) ids)
    inArgs
    members

argRows : Mono -> Map Int Unit -> Map Int Unit
argRows member ids = match normalize member
  TFun a _ b => argRows b (effectRoots a ids)
  _ => ids

-- The unsolved rows of the types of [members].
export
memberRows : List Mono -> Map Int Unit
memberRows members =
  fold (ids member => effectRoots member ids) IdMap.empty members

-- The rows a module's end owns: those of [ids], which no scheme of it quantifies.
export
moduleRows : Map Int Unit -> OrdMap Unit -> RowBoundary
moduleRows ids rigidIds = RowBoundary {
  rbRigid = rigidIds,
  rbOwns = cell => IdMap.has (effvarId cell) ids,
  rbHeld = _ => IdMap.empty,
  rbOuter = None,
}

-- Solves the open rows of the goals [obls] that [boundary] owns.
export
settleGoalRows : ModuleCtx -> RowBoundary -> List UObligation -> Unit
settleGoalRows mctx boundary obls =
  let argsOf o = map normalize (uOblArgs mctx.mcGraph o)
  match filterList (o => anyList (hasOwnRow boundary) (argsOf o)) obls
    [] => ()
    open =>
      let solving = RowSolving {
        rsBoundary = boundary,
        rsWindow = goalWindowOf mctx.mcGraph obls,
        rsBounds = EffectSolver.rowBounds mctx.mcCells.effectSummaries,
        rsImagined = IdMap.empty,
      }
      each
        (o =>
          settleRowsAt
            { siteFor (mctxAtIfSome o.loc mctx) | sxSite = o.loc }
            solving
            (reqWalkStart ())
            o.uoScope
            (o.pred.iface, argsOf o))
        open

-- [rsImagined]: rows of heads that unification with a goal's open type variables brought
-- in.  Nothing gives those variables the types, so such a row solves none.
data RowSolving = RowSolving {
  rsBoundary : RowBoundary,
  rsWindow : GoalWindow,
  rsBounds : EffectSolver.RowBounds,
  rsImagined : Map Int Unit,
}

hasOwnRow : RowBoundary -> Mono -> Bool
hasOwnRow boundary mono = isNonEmptyL (ownRowCells boundary mono)

ownRowCells : RowBoundary -> Mono -> List (Ref Effvar)
ownRowCells boundary mono =
  filterList boundary.rbOwns (IdMap.values (effectCells mono IdMap.empty))

-- The goal [iface args], then what its instance requires and its supers, which are
-- held at the rows this gives the goal.
settleRowsAt : SiteCtx ->
  RowSolving ->
  ReqWalk ->
  ScopeId ->
  (IfaceRef, List Mono) ->
  Unit
settleRowsAt sx solving walk scope (iface, args) =
  let mctx = sx.sxModule
  if anyList (hasOwnRow solving.rsBoundary) args
    && not
      (posedByLocalUses
        mctx.mcGraph
        (flatMap monoUnboundIds args)) then match reqWalkEnter walk iface args
    ReqOn next if not (walkGoalFollowed next iface args) =>
      noteWalkGoalFollowed next iface args
      settleEntered sx solving (walk, next) scope iface args
    _ => ()

settleEntered : SiteCtx ->
  RowSolving ->
  (ReqWalk, ReqWalk) ->
  ScopeId ->
  IfaceRef ->
  List Mono ->
  Unit
settleEntered sx solving (walk, entered) scope iface args =
  let mctx = sx.sxModule
  let boundary = solving.rsBoundary
  let rigidIds = withDeclaredVars mctx boundary.rbRigid args
  let stated =
    filterList (sameShape args) (ifaceVectorsAt mctx iface args scope)
  match (
    stated,
    evidenceRow mctx walk rigidIds solving.rsWindow iface args scope,
  )
    ([given], None) =>
      each
        ((evidence, goal) => takeRows sx solving args evidence goal)
        (zip given args)
    ([], Some (row, reached)) =>
      let own = fold (ids arg => effectRoots arg ids) IdMap.empty args
      let minted =
        IdMap.filterWithKey
          (id _ => not (IdMap.has id own))
          (memberRows reached)
      let inside =
        { solving | rsImagined = IdMap.union minted solving.rsImagined }
      takeHeadRows sx inside row reached
      let (ImplRow _ _ _ tys reqs _ _) = row
      let below = match heldRowReqs ReadsHead sx iface tys reqs reached
        Some (subst, held) => map (reqToObligation mctx subst) held
        None => []
      each (settleRowsAt sx inside entered scope) below
      let supers =
        filterMap
          ((sup, vector) => map (goals => (sup, goals)) vector)
          (directSuperGoals mctx.mcGraph iface reached)
      each (settleRowsAt sx inside walk scope) supers
    ([], None) => match boundary.rbOuter
      Some level if isNonEmptyL (flatMap monoUnboundIds args) =>
        let typed = boundary.rbHeld True
        each
          (cell =>
            if not (IdMap.has (effvarId cell) typed) then
              lowerRowLevels level (EffRow [] (Some cell)))
          (flatMap (ownRowCells boundary) args)
      _ => ()
    _ => ()

-- Whether a predicate in scope is the goal but for the rows and authorities of its
-- types.
sameShape : List Mono -> List Mono -> Bool
sameShape args vector =
  listLen args == listLen vector
    && all (pair => cohEqMono (fst pair) (snd pair)) (zip args vector)

-- The rows of [row]'s head at the goal [args], which it has the shape of.  A variable of
-- the head is one type, so where it is repeated the goal's types there are equated, rows
-- and authorities included.
takeHeadRows : SiteCtx -> RowSolving -> ImplRow -> List Mono -> Unit
takeHeadRows sx solving (ImplRow _ _ _ tys _ _ _) args =
  let boundary = solving.rsBoundary
  -- minted inside the boundary's level, so that a row of the goal linked to one of these
  -- keeps its level
  enterLevel sx.sxModule ()
  let (_, headSig, heads) = implHeadScope sx.sxModule tys
  exitLevel sx.sxModule ()
  let headRows =
    fold
      (ids (_, cell) => IdMap.insert (effvarId cell) () ids)
      IdMap.empty
      headSig.svRows
  let bound = Ref IdMap.empty
  let takes = determinedRow sx.sxModule solving args
  let ofHead cell = IdMap.has (effvarId cell) headRows
  let equate head goal =
    -- a row variable an earlier position bound reads as the goal's row there, so
    -- meeting it again equates two rows of the goal
    equateRows
      sx
      solving
      (cell => ofHead cell || boundary.rbOwns cell)
      (if readsGoal ofHead head then boundary.rbOwns else takes)
      head
      goal
  let go head goal = match (peelQual head, peelQual goal)
    (TVar cell, _) => match IdMap.get (tyvarId cell) bound.value
      Some earlier => equateTypes sx solving earlier goal
      None => bound := IdMap.insert (tyvarId cell) goal bound.value
    (TApp h1 h2, TApp g1 g2) =>
      go h1 g1
      go h2 g2
    (TFun h1 hr h2, TFun g1 gr g2) =>
      go h1 g1
      equate hr gr
      go h2 g2
    (TEff hr, TEff gr) => equate hr gr
    _ => ()
  each ((head, goal) => go head goal) (zip heads args)

-- Whether a row of a head already names a row of the goal.
readsGoal : (Ref Effvar -> Bool) -> EffRow -> Bool
readsGoal ofHead row = anyList (cell => not (ofHead cell)) (snd (rowFlat row))

-- An unsolved row of the goal [args] the boundary may solve from what a head or a given
-- writes at its position.  A row that must cover one its callers choose, or an enclosing
-- binder's, is theirs with it: solving it would fix that one.
determinedRow : ModuleCtx -> RowSolving -> List Mono -> Ref Effvar -> Bool
determinedRow mctx solving args =
  let boundary = solving.rsBoundary
  let held = boundary.rbHeld (isNonEmptyL (flatMap monoUnboundIds args))
  let isOwn cell = boundary.rbOwns cell && not (IdMap.has (effvarId cell) held)
  cell =>
    isOwn cell
      && allList
        (below => isOwn below || isBodyRow mctx below)
        (snd (coveredRow mctx solving.rsBounds cell))

-- Whether [cell] is the row a body of the boundary performs, still being gathered.
isBodyRow : ModuleCtx -> Ref Effvar -> Bool
isBodyRow mctx cell =
  let solver = mctx.mcCells.effectSummaries
  isSummary cell
    && EffectSolver.hasSummaryScope solver
    && EffectSolver.isOwnedSummary solver (EffRow [] (Some cell))

coveredRow : ModuleCtx ->
  EffectSolver.RowBounds ->
  Ref Effvar ->
  (List Atom, List (Ref Effvar))
coveredRow mctx bounds cell =
  EffectSolver.coveredBy bounds (atomsEscape mctx.mcGraph) cell

-- The rows of a given at the goal's.
takeRows : SiteCtx -> RowSolving -> List Mono -> Mono -> Mono -> Unit
takeRows sx solving args evidence goal =
  walkRows
    (equateRows
      sx
      solving
      (_ => False)
      (determinedRow sx.sxModule solving args))
    evidence
    goal

-- Two types of one goal that must be one type.
equateTypes : SiteCtx -> RowSolving -> Mono -> Mono -> Unit
equateTypes sx solving left right =
  let owns = solving.rsBoundary.rbOwns
  walkRows (equateRows sx solving owns owns) left right
  wantQualifierDebts sx (qualifierDebtsOf [left] [right])

-- [act] on each pair of rows at one position of the two types.
walkRows : (EffRow -> EffRow -> Unit) -> Mono -> Mono -> Unit
walkRows act left0 right0 = go left0 right0
  where
    go left right = match (peelQual left, peelQual right)
      (TApp l1 l2, TApp r1 r2) =>
        go l1 r1
        go l2 r2
      (TFun l1 lr l2, TFun r1 rr r2) =>
        go l1 r1
        act lr rr
        go l2 r2
      (TEff lr, TEff rr) => act lr rr
      _ => ()

-- Solves the unsolved tails of two rows that must be one row, where one solution makes
-- them so: [takesLeft] and [takesRight] are the tails of each that may be solved.
-- Where no such tail is left on a side that lacks an atom, the rows differ, and are
-- left to differ; so is a tail that must cover an atom its solution would not, whose
-- goal the checker refuses by the instance.
equateRows : SiteCtx ->
  RowSolving ->
  (Ref Effvar -> Bool) ->
  (Ref Effvar -> Bool) ->
  EffRow ->
  EffRow ->
  Unit
equateRows sx solving takesLeft takesRight left right =
  let mctx = sx.sxModule
  let (atomsL, cellsL) = rowFlat left
  let (atomsR, cellsR) = rowFlat right
  let onlyL = cellsApart cellsL cellsR
  let onlyR = cellsApart cellsR cellsL
  let isApart cell =
    isSummary cell || IdMap.has (effvarId cell) solving.rsImagined
  if not (anyList isApart (onlyL ++ onlyR)) then
    let lackR = lackingAtoms mctx atomsL atomsR
    let lackL = lackingAtoms mctx atomsR atomsL
    let (openL, fixedL) = partition takesLeft onlyL
    let (openR, fixedR) = partition takesRight onlyR
    let solve cell atoms cells =
      let needed = fst (coveredRow mctx solving.rsBounds cell)
      if isNonEmptyL cells
        || isEmptyL (atomsEscape mctx.mcGraph needed atoms) then
        match cells
          [tail] => EffectSolver.boundsMoved solving.rsBounds cell atoms tail
          _ => ()
        bindRow cell (rowOfMembers mctx.mcGraph atoms cells)
    match (openL, openR)
      ([cell], _) if isEmptyL lackR && isEmptyL fixedL => solve cell lackL onlyR
      ([], [cell]) if isEmptyL lackL && isEmptyL fixedR =>
        solve cell lackR onlyL
      ([l], [r]) =>
        let shared = freshEffvarAt mctx.mcGraph (effvarLevel r)
        EffectSolver.registerExistential mctx.mcCells.effectSummaries shared
        solve l lackL (shared :: fixedR)
        solve r lackR (shared :: fixedL)
      _ => ()
    wantQualifierDebts sx (sharedAtomDebts atomsL atomsR)

cellsApart : List (Ref Effvar) -> List (Ref Effvar) -> List (Ref Effvar)
cellsApart cells others =
  filterList
    (cell => not (anyList (other => effvarId cell == effvarId other) others))
    cells

isSummary : Ref Effvar -> Bool
isSummary cell = match !cell
  ESummary _ _ _ => True
  _ => False

-- The atoms of [atoms] that [others] do not cover.  A label both rows carry at an
-- authority still open is no atom apart: its authorities are equated.
lackingAtoms : ModuleCtx -> List Atom -> List Atom -> List Atom
lackingAtoms mctx atoms others =
  filterList
    (atom => match findAtom (atomKey atom) others
      Some other => not (isOpenAtom atom || isOpenAtom other)
      None => True)
    (atomsEscape mctx.mcGraph atoms others)

isOpenAtom : Atom -> Bool
isOpenAtom atom = isNonEmptyL (authVars (authNorm (atomAuth atom)))

sharedAtomDebts : List Atom -> List Atom -> List QualifierDebt
sharedAtomDebts atoms others =
  filterMap
    (atom => match findAtom (atomKey atom) others
      Some other if isOpenAtom atom || isOpenAtom other =>
        Some (QualifierSame (atomAuth atom) (atomAuth other))
      _ => None)
    atoms
# DESUGAR
(DUse false (UseGroup ("list") ((mem "partition" false) (mem "zip" false))))
(DUse false (UseAlias ("map") "IdMap"))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "anyList" false) (mem "filterList" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false) (mem "listLen" false))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "authNorm" false) (mem "authVars" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "Atom" false) (mem "EffRow" true) (mem "Effvar" true) (mem "atomAuth" false) (mem "atomKey" false) (mem "effvarId" false) (mem "findAtom" false) (mem "rowFlat" false))))
(DUse false (UseAlias ("types" "effect_solver") "EffectSolver"))
(DUse false (UseGroup ("types" "evidence") ((mem "ScopeId" false))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" false) (mem "Mono" true) (mem "Tyvar" true) (mem "normalize" false))))
(DUse false (UseGroup ("types" "tc_decls") ((mem "implHeadScope" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "cohEqMono" false) (mem "effectCells" false) (mem "effectRoots" false) (mem "effvarLevel" false) (mem "monoUnboundIds" false) (mem "peelQual" false) (mem "qualifierDebtsOf" false) (mem "rowOfMembers" false) (mem "tyvarId" false))))
(DUse false (UseGroup ("types" "tc_solve") ((mem "goalWindowOf" false) (mem "noteWalkGoalFollowed" false) (mem "posedByLocalUses" false) (mem "reqToObligation" false) (mem "uOblArgs" false) (mem "walkGoalFollowed" false) (mem "withDeclaredVars" false))))
(DUse false (UseGroup ("types" "tc_solve_check") ((mem "evidenceRow" false))))
(DUse false (UseGroup ("types" "tc_solve_entail") ((mem "directSuperGoals" false) (mem "heldRowReqs" false) (mem "reqWalkEnter" false) (mem "reqWalkStart" false) (mem "wantQualifierDebts" false))))
(DUse false (UseGroup ("types" "tc_solve_givens") ((mem "ifaceVectorsAt" false))))
(DUse false (UseGroup ("types" "tc_state") ((mem "mctxAtIfSome" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "GoalWindow" false) (mem "HeadUse" true) (mem "ImplRow" true) (mem "ModuleCtx" false) (mem "QualifierDebt" true) (mem "ReqStep" true) (mem "ReqWalk" false) (mem "SiteCtx" true) (mem "UObligation" false) (mem "siteFor" false))))
(DUse false (UseGroup ("types" "tc_unify") ((mem "atomsEscape" false) (mem "bindRow" false) (mem "enterLevel" false) (mem "exitLevel" false) (mem "freshEffvarAt" false) (mem "isRigidCell" false) (mem "lowerRowLevels" false))))
(DData Abstract "RowBoundary" () ((variant "RowBoundary" (ConNamed (field "rbRigid" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "rbOwns" (TyFun (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyCon "Bool"))) (field "rbHeld" (TyFun (TyCon "Bool") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "rbOuter" (TyApp (TyCon "Option") (TyCon "Int")))))) ())
(DTypeSig true "scopeRows" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyFun (TyCon "Bool") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))) (TyCon "RowBoundary"))))))
(DFunDef false "scopeRows" ((PVar "mctx") (PVar "rigidIds") (PVar "outer") (PVar "held")) (EBlock (DoLet false false (PVar "solver") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSummaries")) (DoLet false false (PVar "quantified") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun") "localAbs") "lasQuantifiedRows")) (DoExpr (ERecordCreate "RowBoundary" ((fa "rbRigid" (EVar "rigidIds")) (fa "rbOwns" (ELam ((PVar "cell")) (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "EffectSolver.ownsRow") (EVar "solver")) (EVar "cell")) (EApp (EVar "not") (EApp (EApp (EVar "isRigidCell") (EVar "mctx")) (EVar "cell")))) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EApp (EVar "effvarId") (EVar "cell"))) (EFieldAccess (EVar "quantified") "value")))))) (fa "rbHeld" (EVar "held")) (fa "rbOuter" (EVar "outer")))))))
(DTypeSig true "groupArgRows" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))))
(DFunDef false "groupArgRows" ((PVar "members")) (EBlock (DoLet false false (PVar "inArgs") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "ids") (PVar "member")) (EApp (EApp (EVar "argRows") (EVar "member")) (EVar "ids")))) (EVar "IdMap.empty")) (EVar "members"))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "ids") (PVar "member")) (EBlock (DoLet false false (PVar "own") (EApp (EApp (EVar "effectRoots") (EVar "member")) (EVar "IdMap.empty"))) (DoExpr (EApp (EApp (EVar "IdMap.filterWithKey") (ELam ((PVar "id") PWild) (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EVar "own")))) (EVar "ids")))))) (EVar "inArgs")) (EVar "members")))))
(DTypeSig false "argRows" (TyFun (TyCon "Mono") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))
(DFunDef false "argRows" ((PVar "member") (PVar "ids")) (EMatch (EApp (EVar "normalize") (EVar "member")) (arm (PCon "TFun" (PVar "a") PWild (PVar "b")) () (EApp (EApp (EVar "argRows") (EVar "b")) (EApp (EApp (EVar "effectRoots") (EVar "a")) (EVar "ids")))) (arm PWild () (EVar "ids"))))
(DTypeSig true "memberRows" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))))
(DFunDef false "memberRows" ((PVar "members")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "ids") (PVar "member")) (EApp (EApp (EVar "effectRoots") (EVar "member")) (EVar "ids")))) (EVar "IdMap.empty")) (EVar "members")))
(DTypeSig true "moduleRows" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyCon "RowBoundary"))))
(DFunDef false "moduleRows" ((PVar "ids") (PVar "rigidIds")) (ERecordCreate "RowBoundary" ((fa "rbRigid" (EVar "rigidIds")) (fa "rbOwns" (ELam ((PVar "cell")) (EApp (EApp (EVar "IdMap.has") (EApp (EVar "effvarId") (EVar "cell"))) (EVar "ids")))) (fa "rbHeld" (ELam (PWild) (EVar "IdMap.empty"))) (fa "rbOuter" (EVar "None")))))
(DTypeSig true "settleGoalRows" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "RowBoundary") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "Unit")))))
(DFunDef false "settleGoalRows" ((PVar "mctx") (PVar "boundary") (PVar "obls")) (EBlock (DoLet false true (PVar "argsOf") (ELam ((PVar "o")) (EApp (EApp (EVar "map") (EVar "normalize")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o"))))) (DoExpr (EMatch (EApp (EApp (EVar "filterList") (ELam ((PVar "o")) (EApp (EApp (EVar "anyList") (EApp (EVar "hasOwnRow") (EVar "boundary"))) (EApp (EVar "argsOf") (EVar "o"))))) (EVar "obls")) (arm (PList) () (ELit LUnit)) (arm (PVar "open") () (EBlock (DoLet false false (PVar "solving") (ERecordCreate "RowSolving" ((fa "rsBoundary" (EVar "boundary")) (fa "rsWindow" (EApp (EApp (EVar "goalWindowOf") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "obls"))) (fa "rsBounds" (EApp (EVar "EffectSolver.rowBounds") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSummaries"))) (fa "rsImagined" (EVar "IdMap.empty"))))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "o")) (EApp (EApp (EApp (EApp (EApp (EVar "settleRowsAt") (ERecordUpdate (EApp (EVar "siteFor") (EApp (EApp (EVar "mctxAtIfSome") (EFieldAccess (EVar "o") "loc")) (EVar "mctx"))) ((fa "sxSite" (EFieldAccess (EVar "o") "loc"))))) (EVar "solving")) (EApp (EVar "reqWalkStart") (ELit LUnit))) (EFieldAccess (EVar "o") "uoScope")) (ETuple (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface") (EApp (EVar "argsOf") (EVar "o")))))) (EVar "open")))))))))
(DData Private "RowSolving" () ((variant "RowSolving" (ConNamed (field "rsBoundary" (TyCon "RowBoundary")) (field "rsWindow" (TyCon "GoalWindow")) (field "rsBounds" (TyCon "EffectSolver.RowBounds")) (field "rsImagined" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))) ())
(DTypeSig false "hasOwnRow" (TyFun (TyCon "RowBoundary") (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "hasOwnRow" ((PVar "boundary") (PVar "mono")) (EApp (EVar "isNonEmptyL") (EApp (EApp (EVar "ownRowCells") (EVar "boundary")) (EVar "mono"))))
(DTypeSig false "ownRowCells" (TyFun (TyCon "RowBoundary") (TyFun (TyCon "Mono") (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))))))
(DFunDef false "ownRowCells" ((PVar "boundary") (PVar "mono")) (EApp (EApp (EVar "filterList") (EFieldAccess (EVar "boundary") "rbOwns")) (EApp (EVar "IdMap.values") (EApp (EApp (EVar "effectCells") (EVar "mono")) (EVar "IdMap.empty")))))
(DTypeSig false "settleRowsAt" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "RowSolving") (TyFun (TyCon "ReqWalk") (TyFun (TyCon "ScopeId") (TyFun (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))) (TyCon "Unit")))))))
(DFunDef false "settleRowsAt" ((PVar "sx") (PVar "solving") (PVar "walk") (PVar "scope") (PTuple (PVar "iface") (PVar "args"))) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EVar "sx") "sxModule")) (DoExpr (EIf (EBinOp "&&" (EApp (EApp (EVar "anyList") (EApp (EVar "hasOwnRow") (EFieldAccess (EVar "solving") "rsBoundary"))) (EVar "args")) (EApp (EVar "not") (EApp (EApp (EVar "posedByLocalUses") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "args"))))) (EMatch (EApp (EApp (EApp (EVar "reqWalkEnter") (EVar "walk")) (EVar "iface")) (EVar "args")) (arm (PCon "ReqOn" (PVar "next")) ((GBool (EApp (EVar "not") (EApp (EApp (EApp (EVar "walkGoalFollowed") (EVar "next")) (EVar "iface")) (EVar "args"))))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "noteWalkGoalFollowed") (EVar "next")) (EVar "iface")) (EVar "args"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "settleEntered") (EVar "sx")) (EVar "solving")) (ETuple (EVar "walk") (EVar "next"))) (EVar "scope")) (EVar "iface")) (EVar "args"))))) (arm PWild () (ELit LUnit))) (ELit LUnit)))))
(DTypeSig false "settleEntered" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "RowSolving") (TyFun (TyTuple (TyCon "ReqWalk") (TyCon "ReqWalk")) (TyFun (TyCon "ScopeId") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit"))))))))
(DFunDef false "settleEntered" ((PVar "sx") (PVar "solving") (PTuple (PVar "walk") (PVar "entered")) (PVar "scope") (PVar "iface") (PVar "args")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EVar "sx") "sxModule")) (DoLet false false (PVar "boundary") (EFieldAccess (EVar "solving") "rsBoundary")) (DoLet false false (PVar "rigidIds") (EApp (EApp (EApp (EVar "withDeclaredVars") (EVar "mctx")) (EFieldAccess (EVar "boundary") "rbRigid")) (EVar "args"))) (DoLet false false (PVar "stated") (EApp (EApp (EVar "filterList") (EApp (EVar "sameShape") (EVar "args"))) (EApp (EApp (EApp (EApp (EVar "ifaceVectorsAt") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EVar "scope")))) (DoExpr (EMatch (ETuple (EVar "stated") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "evidenceRow") (EVar "mctx")) (EVar "walk")) (EVar "rigidIds")) (EFieldAccess (EVar "solving") "rsWindow")) (EVar "iface")) (EVar "args")) (EVar "scope"))) (arm (PTuple (PList (PVar "given")) (PCon "None")) () (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "evidence") (PVar "goal"))) (EApp (EApp (EApp (EApp (EApp (EVar "takeRows") (EVar "sx")) (EVar "solving")) (EVar "args")) (EVar "evidence")) (EVar "goal")))) (EApp (EApp (EVar "zip") (EVar "given")) (EVar "args")))) (arm (PTuple (PList) (PCon "Some" (PTuple (PVar "row") (PVar "reached")))) () (EBlock (DoLet false false (PVar "own") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "ids") (PVar "arg")) (EApp (EApp (EVar "effectRoots") (EVar "arg")) (EVar "ids")))) (EVar "IdMap.empty")) (EVar "args"))) (DoLet false false (PVar "minted") (EApp (EApp (EVar "IdMap.filterWithKey") (ELam ((PVar "id") PWild) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EVar "own"))))) (EApp (EVar "memberRows") (EVar "reached")))) (DoLet false false (PVar "inside") (ERecordUpdate (EVar "solving") ((fa "rsImagined" (EApp (EApp (EVar "IdMap.union") (EVar "minted")) (EFieldAccess (EVar "solving") "rsImagined")))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "takeHeadRows") (EVar "sx")) (EVar "inside")) (EVar "row")) (EVar "reached"))) (DoLet false false (PCon "ImplRow" PWild PWild PWild (PVar "tys") (PVar "reqs") PWild PWild) (EVar "row")) (DoLet false false (PVar "below") (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "heldRowReqs") (EVar "ReadsHead")) (EVar "sx")) (EVar "iface")) (EVar "tys")) (EVar "reqs")) (EVar "reached")) (arm (PCon "Some" (PTuple (PVar "subst") (PVar "held"))) () (EApp (EApp (EVar "map") (EApp (EApp (EVar "reqToObligation") (EVar "mctx")) (EVar "subst"))) (EVar "held"))) (arm (PCon "None") () (EListLit)))) (DoExpr (EApp (EApp (EVar "each") (EApp (EApp (EApp (EApp (EVar "settleRowsAt") (EVar "sx")) (EVar "inside")) (EVar "entered")) (EVar "scope"))) (EVar "below"))) (DoLet false false (PVar "supers") (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "sup") (PVar "vector"))) (EApp (EApp (EVar "map") (ELam ((PVar "goals")) (ETuple (EVar "sup") (EVar "goals")))) (EVar "vector")))) (EApp (EApp (EApp (EVar "directSuperGoals") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "iface")) (EVar "reached")))) (DoExpr (EApp (EApp (EVar "each") (EApp (EApp (EApp (EApp (EVar "settleRowsAt") (EVar "sx")) (EVar "inside")) (EVar "walk")) (EVar "scope"))) (EVar "supers"))))) (arm (PTuple (PList) (PCon "None")) () (EMatch (EFieldAccess (EVar "boundary") "rbOuter") (arm (PCon "Some" (PVar "level")) ((GBool (EApp (EVar "isNonEmptyL") (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "args"))))) (EBlock (DoLet false false (PVar "typed") (EApp (EFieldAccess (EVar "boundary") "rbHeld") (EVar "True"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "cell")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EApp (EVar "effvarId") (EVar "cell"))) (EVar "typed"))) (EApp (EApp (EVar "lowerRowLevels") (EVar "level")) (EApp (EApp (EVar "EffRow") (EListLit)) (EApp (EVar "Some") (EVar "cell")))) (ELit LUnit)))) (EApp (EApp (EVar "flatMap") (EApp (EVar "ownRowCells") (EVar "boundary"))) (EVar "args")))))) (arm PWild () (ELit LUnit)))) (arm PWild () (ELit LUnit))))))
(DTypeSig false "sameShape" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))))
(DFunDef false "sameShape" ((PVar "args") (PVar "vector")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "listLen") (EVar "args")) (EApp (EVar "listLen") (EVar "vector"))) (EApp (EApp (EVar "all") (ELam ((PVar "pair")) (EApp (EApp (EVar "cohEqMono") (EApp (EVar "fst") (EVar "pair"))) (EApp (EVar "snd") (EVar "pair"))))) (EApp (EApp (EVar "zip") (EVar "args")) (EVar "vector")))))
(DTypeSig false "takeHeadRows" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "RowSolving") (TyFun (TyCon "ImplRow") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit"))))))
(DFunDef false "takeHeadRows" ((PVar "sx") (PVar "solving") (PCon "ImplRow" PWild PWild PWild (PVar "tys") PWild PWild PWild) (PVar "args")) (EBlock (DoLet false false (PVar "boundary") (EFieldAccess (EVar "solving") "rsBoundary")) (DoExpr (EApp (EApp (EVar "enterLevel") (EFieldAccess (EVar "sx") "sxModule")) (ELit LUnit))) (DoLet false false (PTuple PWild (PVar "headSig") (PVar "heads")) (EApp (EApp (EVar "implHeadScope") (EFieldAccess (EVar "sx") "sxModule")) (EVar "tys"))) (DoExpr (EApp (EApp (EVar "exitLevel") (EFieldAccess (EVar "sx") "sxModule")) (ELit LUnit))) (DoLet false false (PVar "headRows") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "ids") (PTuple PWild (PVar "cell"))) (EApp (EApp (EApp (EVar "IdMap.insert") (EApp (EVar "effvarId") (EVar "cell"))) (ELit LUnit)) (EVar "ids")))) (EVar "IdMap.empty")) (EFieldAccess (EVar "headSig") "svRows"))) (DoLet false false (PVar "bound") (EApp (EVar "Ref") (EVar "IdMap.empty"))) (DoLet false false (PVar "takes") (EApp (EApp (EApp (EVar "determinedRow") (EFieldAccess (EVar "sx") "sxModule")) (EVar "solving")) (EVar "args"))) (DoLet false true (PVar "ofHead") (ELam ((PVar "cell")) (EApp (EApp (EVar "IdMap.has") (EApp (EVar "effvarId") (EVar "cell"))) (EVar "headRows")))) (DoLet false true (PVar "equate") (ELam ((PVar "head")) (ELam ((PVar "goal")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "equateRows") (EVar "sx")) (EVar "solving")) (ELam ((PVar "cell")) (EBinOp "||" (EApp (EVar "ofHead") (EVar "cell")) (EApp (EFieldAccess (EVar "boundary") "rbOwns") (EVar "cell"))))) (EIf (EApp (EApp (EVar "readsGoal") (EVar "ofHead")) (EVar "head")) (EFieldAccess (EVar "boundary") "rbOwns") (EVar "takes"))) (EVar "head")) (EVar "goal"))))) (DoLet false true (PVar "go") (ELam ((PVar "head")) (ELam ((PVar "goal")) (EMatch (ETuple (EApp (EVar "peelQual") (EVar "head")) (EApp (EVar "peelQual") (EVar "goal"))) (arm (PTuple (PCon "TVar" (PVar "cell")) PWild) () (EMatch (EApp (EApp (EVar "IdMap.get") (EApp (EVar "tyvarId") (EVar "cell"))) (EFieldAccess (EVar "bound") "value")) (arm (PCon "Some" (PVar "earlier")) () (EApp (EApp (EApp (EApp (EVar "equateTypes") (EVar "sx")) (EVar "solving")) (EVar "earlier")) (EVar "goal"))) (arm (PCon "None") () (EApp (EApp (EVar "$setRef") (EVar "bound")) (EApp (EApp (EApp (EVar "IdMap.insert") (EApp (EVar "tyvarId") (EVar "cell"))) (EVar "goal")) (EFieldAccess (EVar "bound") "value")))))) (arm (PTuple (PCon "TApp" (PVar "h1") (PVar "h2")) (PCon "TApp" (PVar "g1") (PVar "g2"))) () (EBlock (DoExpr (EApp (EApp (EVar "go") (EVar "h1")) (EVar "g1"))) (DoExpr (EApp (EApp (EVar "go") (EVar "h2")) (EVar "g2"))))) (arm (PTuple (PCon "TFun" (PVar "h1") (PVar "hr") (PVar "h2")) (PCon "TFun" (PVar "g1") (PVar "gr") (PVar "g2"))) () (EBlock (DoExpr (EApp (EApp (EVar "go") (EVar "h1")) (EVar "g1"))) (DoExpr (EApp (EApp (EVar "equate") (EVar "hr")) (EVar "gr"))) (DoExpr (EApp (EApp (EVar "go") (EVar "h2")) (EVar "g2"))))) (arm (PTuple (PCon "TEff" (PVar "hr")) (PCon "TEff" (PVar "gr"))) () (EApp (EApp (EVar "equate") (EVar "hr")) (EVar "gr"))) (arm PWild () (ELit LUnit)))))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "head") (PVar "goal"))) (EApp (EApp (EVar "go") (EVar "head")) (EVar "goal")))) (EApp (EApp (EVar "zip") (EVar "heads")) (EVar "args"))))))
(DTypeSig false "readsGoal" (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyCon "Bool")) (TyFun (TyCon "EffRow") (TyCon "Bool"))))
(DFunDef false "readsGoal" ((PVar "ofHead") (PVar "row")) (EApp (EApp (EVar "anyList") (ELam ((PVar "cell")) (EApp (EVar "not") (EApp (EVar "ofHead") (EVar "cell"))))) (EApp (EVar "snd") (EApp (EVar "rowFlat") (EVar "row")))))
(DTypeSig false "determinedRow" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "RowSolving") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyCon "Bool"))))))
(DFunDef false "determinedRow" ((PVar "mctx") (PVar "solving") (PVar "args")) (EBlock (DoLet false false (PVar "boundary") (EFieldAccess (EVar "solving") "rsBoundary")) (DoLet false false (PVar "held") (EApp (EFieldAccess (EVar "boundary") "rbHeld") (EApp (EVar "isNonEmptyL") (EApp (EApp (EVar "flatMap") (EVar "monoUnboundIds")) (EVar "args"))))) (DoLet false true (PVar "isOwn") (ELam ((PVar "cell")) (EBinOp "&&" (EApp (EFieldAccess (EVar "boundary") "rbOwns") (EVar "cell")) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EApp (EVar "effvarId") (EVar "cell"))) (EVar "held")))))) (DoExpr (ELam ((PVar "cell")) (EBinOp "&&" (EApp (EVar "isOwn") (EVar "cell")) (EApp (EApp (EVar "allList") (ELam ((PVar "below")) (EBinOp "||" (EApp (EVar "isOwn") (EVar "below")) (EApp (EApp (EVar "isBodyRow") (EVar "mctx")) (EVar "below"))))) (EApp (EVar "snd") (EApp (EApp (EApp (EVar "coveredRow") (EVar "mctx")) (EFieldAccess (EVar "solving") "rsBounds")) (EVar "cell")))))))))
(DTypeSig false "isBodyRow" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyCon "Bool"))))
(DFunDef false "isBodyRow" ((PVar "mctx") (PVar "cell")) (EBlock (DoLet false false (PVar "solver") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSummaries")) (DoExpr (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isSummary") (EVar "cell")) (EApp (EVar "EffectSolver.hasSummaryScope") (EVar "solver"))) (EApp (EApp (EVar "EffectSolver.isOwnedSummary") (EVar "solver")) (EApp (EApp (EVar "EffRow") (EListLit)) (EApp (EVar "Some") (EVar "cell"))))))))
(DTypeSig false "coveredRow" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "EffectSolver.RowBounds") (TyFun (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyTuple (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))))))))
(DFunDef false "coveredRow" ((PVar "mctx") (PVar "bounds") (PVar "cell")) (EApp (EApp (EApp (EVar "EffectSolver.coveredBy") (EVar "bounds")) (EApp (EVar "atomsEscape") (EFieldAccess (EVar "mctx") "mcGraph"))) (EVar "cell")))
(DTypeSig false "takeRows" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "RowSolving") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))))
(DFunDef false "takeRows" ((PVar "sx") (PVar "solving") (PVar "args") (PVar "evidence") (PVar "goal")) (EApp (EApp (EApp (EVar "walkRows") (EApp (EApp (EApp (EApp (EVar "equateRows") (EVar "sx")) (EVar "solving")) (ELam (PWild) (EVar "False"))) (EApp (EApp (EApp (EVar "determinedRow") (EFieldAccess (EVar "sx") "sxModule")) (EVar "solving")) (EVar "args")))) (EVar "evidence")) (EVar "goal")))
(DTypeSig false "equateTypes" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "RowSolving") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit"))))))
(DFunDef false "equateTypes" ((PVar "sx") (PVar "solving") (PVar "left") (PVar "right")) (EBlock (DoLet false false (PVar "owns") (EFieldAccess (EFieldAccess (EVar "solving") "rsBoundary") "rbOwns")) (DoExpr (EApp (EApp (EApp (EVar "walkRows") (EApp (EApp (EApp (EApp (EVar "equateRows") (EVar "sx")) (EVar "solving")) (EVar "owns")) (EVar "owns"))) (EVar "left")) (EVar "right"))) (DoExpr (EApp (EApp (EVar "wantQualifierDebts") (EVar "sx")) (EApp (EApp (EVar "qualifierDebtsOf") (EListLit (EVar "left"))) (EListLit (EVar "right")))))))
(DTypeSig false "walkRows" (TyFun (TyFun (TyCon "EffRow") (TyFun (TyCon "EffRow") (TyCon "Unit"))) (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "walkRows" ((PVar "act") (PVar "left0") (PVar "right0")) (ELetGroup ((lgb "go" (clause ((PVar "left") (PVar "right")) (EMatch (ETuple (EApp (EVar "peelQual") (EVar "left")) (EApp (EVar "peelQual") (EVar "right"))) (arm (PTuple (PCon "TApp" (PVar "l1") (PVar "l2")) (PCon "TApp" (PVar "r1") (PVar "r2"))) () (EBlock (DoExpr (EApp (EApp (EVar "go") (EVar "l1")) (EVar "r1"))) (DoExpr (EApp (EApp (EVar "go") (EVar "l2")) (EVar "r2"))))) (arm (PTuple (PCon "TFun" (PVar "l1") (PVar "lr") (PVar "l2")) (PCon "TFun" (PVar "r1") (PVar "rr") (PVar "r2"))) () (EBlock (DoExpr (EApp (EApp (EVar "go") (EVar "l1")) (EVar "r1"))) (DoExpr (EApp (EApp (EVar "act") (EVar "lr")) (EVar "rr"))) (DoExpr (EApp (EApp (EVar "go") (EVar "l2")) (EVar "r2"))))) (arm (PTuple (PCon "TEff" (PVar "lr")) (PCon "TEff" (PVar "rr"))) () (EApp (EApp (EVar "act") (EVar "lr")) (EVar "rr"))) (arm PWild () (ELit LUnit)))))) (EApp (EApp (EVar "go") (EVar "left0")) (EVar "right0"))))
(DTypeSig false "equateRows" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "RowSolving") (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyCon "Bool")) (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyCon "Bool")) (TyFun (TyCon "EffRow") (TyFun (TyCon "EffRow") (TyCon "Unit"))))))))
(DFunDef false "equateRows" ((PVar "sx") (PVar "solving") (PVar "takesLeft") (PVar "takesRight") (PVar "left") (PVar "right")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EVar "sx") "sxModule")) (DoLet false false (PTuple (PVar "atomsL") (PVar "cellsL")) (EApp (EVar "rowFlat") (EVar "left"))) (DoLet false false (PTuple (PVar "atomsR") (PVar "cellsR")) (EApp (EVar "rowFlat") (EVar "right"))) (DoLet false false (PVar "onlyL") (EApp (EApp (EVar "cellsApart") (EVar "cellsL")) (EVar "cellsR"))) (DoLet false false (PVar "onlyR") (EApp (EApp (EVar "cellsApart") (EVar "cellsR")) (EVar "cellsL"))) (DoLet false true (PVar "isApart") (ELam ((PVar "cell")) (EBinOp "||" (EApp (EVar "isSummary") (EVar "cell")) (EApp (EApp (EVar "IdMap.has") (EApp (EVar "effvarId") (EVar "cell"))) (EFieldAccess (EVar "solving") "rsImagined"))))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EVar "isApart")) (EBinOp "++" (EVar "onlyL") (EVar "onlyR")))) (EBlock (DoLet false false (PVar "lackR") (EApp (EApp (EApp (EVar "lackingAtoms") (EVar "mctx")) (EVar "atomsL")) (EVar "atomsR"))) (DoLet false false (PVar "lackL") (EApp (EApp (EApp (EVar "lackingAtoms") (EVar "mctx")) (EVar "atomsR")) (EVar "atomsL"))) (DoLet false false (PTuple (PVar "openL") (PVar "fixedL")) (EApp (EApp (EVar "partition") (EVar "takesLeft")) (EVar "onlyL"))) (DoLet false false (PTuple (PVar "openR") (PVar "fixedR")) (EApp (EApp (EVar "partition") (EVar "takesRight")) (EVar "onlyR"))) (DoLet false true (PVar "solve") (ELam ((PVar "cell")) (ELam ((PVar "atoms")) (ELam ((PVar "cells")) (EBlock (DoLet false false (PVar "needed") (EApp (EVar "fst") (EApp (EApp (EApp (EVar "coveredRow") (EVar "mctx")) (EFieldAccess (EVar "solving") "rsBounds")) (EVar "cell")))) (DoExpr (EIf (EBinOp "||" (EApp (EVar "isNonEmptyL") (EVar "cells")) (EApp (EVar "isEmptyL") (EApp (EApp (EApp (EVar "atomsEscape") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "needed")) (EVar "atoms")))) (EBlock (DoExpr (EMatch (EVar "cells") (arm (PList (PVar "tail")) () (EApp (EApp (EApp (EApp (EVar "EffectSolver.boundsMoved") (EFieldAccess (EVar "solving") "rsBounds")) (EVar "cell")) (EVar "atoms")) (EVar "tail"))) (arm PWild () (ELit LUnit)))) (DoExpr (EApp (EApp (EVar "bindRow") (EVar "cell")) (EApp (EApp (EApp (EVar "rowOfMembers") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "atoms")) (EVar "cells"))))) (ELit LUnit)))))))) (DoExpr (EMatch (ETuple (EVar "openL") (EVar "openR")) (arm (PTuple (PList (PVar "cell")) PWild) ((GBool (EBinOp "&&" (EApp (EVar "isEmptyL") (EVar "lackR")) (EApp (EVar "isEmptyL") (EVar "fixedL"))))) (EApp (EApp (EApp (EVar "solve") (EVar "cell")) (EVar "lackL")) (EVar "onlyR"))) (arm (PTuple (PList) (PList (PVar "cell"))) ((GBool (EBinOp "&&" (EApp (EVar "isEmptyL") (EVar "lackL")) (EApp (EVar "isEmptyL") (EVar "fixedR"))))) (EApp (EApp (EApp (EVar "solve") (EVar "cell")) (EVar "lackR")) (EVar "onlyL"))) (arm (PTuple (PList (PVar "l")) (PList (PVar "r"))) () (EBlock (DoLet false false (PVar "shared") (EApp (EApp (EVar "freshEffvarAt") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EVar "effvarLevel") (EVar "r")))) (DoExpr (EApp (EApp (EVar "EffectSolver.registerExistential") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSummaries")) (EVar "shared"))) (DoExpr (EApp (EApp (EApp (EVar "solve") (EVar "l")) (EVar "lackL")) (EBinOp "::" (EVar "shared") (EVar "fixedR")))) (DoExpr (EApp (EApp (EApp (EVar "solve") (EVar "r")) (EVar "lackR")) (EBinOp "::" (EVar "shared") (EVar "fixedL")))))) (arm PWild () (ELit LUnit)))) (DoExpr (EApp (EApp (EVar "wantQualifierDebts") (EVar "sx")) (EApp (EApp (EVar "sharedAtomDebts") (EVar "atomsL")) (EVar "atomsR"))))) (ELit LUnit)))))
(DTypeSig false "cellsApart" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))))))
(DFunDef false "cellsApart" ((PVar "cells") (PVar "others")) (EApp (EApp (EVar "filterList") (ELam ((PVar "cell")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "other")) (EBinOp "==" (EApp (EVar "effvarId") (EVar "cell")) (EApp (EVar "effvarId") (EVar "other"))))) (EVar "others"))))) (EVar "cells")))
(DTypeSig false "isSummary" (TyFun (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyCon "Bool")))
(DFunDef false "isSummary" ((PVar "cell")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "ESummary" PWild PWild PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "lackingAtoms" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyCon "Atom"))))))
(DFunDef false "lackingAtoms" ((PVar "mctx") (PVar "atoms") (PVar "others")) (EApp (EApp (EVar "filterList") (ELam ((PVar "atom")) (EMatch (EApp (EApp (EVar "findAtom") (EApp (EVar "atomKey") (EVar "atom"))) (EVar "others")) (arm (PCon "Some" (PVar "other")) () (EApp (EVar "not") (EBinOp "||" (EApp (EVar "isOpenAtom") (EVar "atom")) (EApp (EVar "isOpenAtom") (EVar "other"))))) (arm (PCon "None") () (EVar "True"))))) (EApp (EApp (EApp (EVar "atomsEscape") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "atoms")) (EVar "others"))))
(DTypeSig false "isOpenAtom" (TyFun (TyCon "Atom") (TyCon "Bool")))
(DFunDef false "isOpenAtom" ((PVar "atom")) (EApp (EVar "isNonEmptyL") (EApp (EVar "authVars") (EApp (EVar "authNorm") (EApp (EVar "atomAuth") (EVar "atom"))))))
(DTypeSig false "sharedAtomDebts" (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyCon "QualifierDebt")))))
(DFunDef false "sharedAtomDebts" ((PVar "atoms") (PVar "others")) (EApp (EApp (EVar "filterMap") (ELam ((PVar "atom")) (EMatch (EApp (EApp (EVar "findAtom") (EApp (EVar "atomKey") (EVar "atom"))) (EVar "others")) (arm (PCon "Some" (PVar "other")) ((GBool (EBinOp "||" (EApp (EVar "isOpenAtom") (EVar "atom")) (EApp (EVar "isOpenAtom") (EVar "other"))))) (EApp (EVar "Some") (EApp (EApp (EVar "QualifierSame") (EApp (EVar "atomAuth") (EVar "atom"))) (EApp (EVar "atomAuth") (EVar "other"))))) (arm PWild () (EVar "None"))))) (EVar "atoms")))
# MARK
(DUse false (UseGroup ("list") ((mem "partition" false) (mem "zip" false))))
(DUse false (UseAlias ("map") "IdMap"))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false))))
(DUse false (UseGroup ("support" "util") ((mem "allList" false) (mem "anyList" false) (mem "filterList" false) (mem "isEmptyL" false) (mem "isNonEmptyL" false) (mem "listLen" false))))
(DUse false (UseGroup ("types" "effect_authority") ((mem "authNorm" false) (mem "authVars" false))))
(DUse false (UseGroup ("types" "effect_rows") ((mem "Atom" false) (mem "EffRow" true) (mem "Effvar" true) (mem "atomAuth" false) (mem "atomKey" false) (mem "effvarId" false) (mem "findAtom" false) (mem "rowFlat" false))))
(DUse false (UseAlias ("types" "effect_solver") "EffectSolver"))
(DUse false (UseGroup ("types" "evidence") ((mem "ScopeId" false))))
(DUse false (UseGroup ("types" "repr") ((mem "IfaceRef" false) (mem "Mono" true) (mem "Tyvar" true) (mem "normalize" false))))
(DUse false (UseGroup ("types" "tc_decls") ((mem "implHeadScope" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "cohEqMono" false) (mem "effectCells" false) (mem "effectRoots" false) (mem "effvarLevel" false) (mem "monoUnboundIds" false) (mem "peelQual" false) (mem "qualifierDebtsOf" false) (mem "rowOfMembers" false) (mem "tyvarId" false))))
(DUse false (UseGroup ("types" "tc_solve") ((mem "goalWindowOf" false) (mem "noteWalkGoalFollowed" false) (mem "posedByLocalUses" false) (mem "reqToObligation" false) (mem "uOblArgs" false) (mem "walkGoalFollowed" false) (mem "withDeclaredVars" false))))
(DUse false (UseGroup ("types" "tc_solve_check") ((mem "evidenceRow" false))))
(DUse false (UseGroup ("types" "tc_solve_entail") ((mem "directSuperGoals" false) (mem "heldRowReqs" false) (mem "reqWalkEnter" false) (mem "reqWalkStart" false) (mem "wantQualifierDebts" false))))
(DUse false (UseGroup ("types" "tc_solve_givens") ((mem "ifaceVectorsAt" false))))
(DUse false (UseGroup ("types" "tc_state") ((mem "mctxAtIfSome" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "GoalWindow" false) (mem "HeadUse" true) (mem "ImplRow" true) (mem "ModuleCtx" false) (mem "QualifierDebt" true) (mem "ReqStep" true) (mem "ReqWalk" false) (mem "SiteCtx" true) (mem "UObligation" false) (mem "siteFor" false))))
(DUse false (UseGroup ("types" "tc_unify") ((mem "atomsEscape" false) (mem "bindRow" false) (mem "enterLevel" false) (mem "exitLevel" false) (mem "freshEffvarAt" false) (mem "isRigidCell" false) (mem "lowerRowLevels" false))))
(DData Abstract "RowBoundary" () ((variant "RowBoundary" (ConNamed (field "rbRigid" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "rbOwns" (TyFun (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyCon "Bool"))) (field "rbHeld" (TyFun (TyCon "Bool") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))) (field "rbOuter" (TyApp (TyCon "Option") (TyCon "Int")))))) ())
(DTypeSig true "scopeRows" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyFun (TyCon "Bool") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))) (TyCon "RowBoundary"))))))
(DFunDef false "scopeRows" ((PVar "mctx") (PVar "rigidIds") (PVar "outer") (PVar "held")) (EBlock (DoLet false false (PVar "solver") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSummaries")) (DoLet false false (PVar "quantified") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun") "localAbs") "lasQuantifiedRows")) (DoExpr (ERecordCreate "RowBoundary" ((fa "rbRigid" (EVar "rigidIds")) (fa "rbOwns" (ELam ((PVar "cell")) (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "EffectSolver.ownsRow") (EVar "solver")) (EVar "cell")) (EApp (EVar "not") (EApp (EApp (EVar "isRigidCell") (EVar "mctx")) (EVar "cell")))) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EApp (EVar "effvarId") (EVar "cell"))) (EFieldAccess (EVar "quantified") "value")))))) (fa "rbHeld" (EVar "held")) (fa "rbOuter" (EVar "outer")))))))
(DTypeSig true "groupArgRows" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))))
(DFunDef false "groupArgRows" ((PVar "members")) (EBlock (DoLet false false (PVar "inArgs") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "ids") (PVar "member")) (EApp (EApp (EVar "argRows") (EVar "member")) (EVar "ids")))) (EVar "IdMap.empty")) (EVar "members"))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "ids") (PVar "member")) (EBlock (DoLet false false (PVar "own") (EApp (EApp (EVar "effectRoots") (EVar "member")) (EVar "IdMap.empty"))) (DoExpr (EApp (EApp (EVar "IdMap.filterWithKey") (ELam ((PVar "id") PWild) (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EVar "own")))) (EVar "ids")))))) (EVar "inArgs")) (EVar "members")))))
(DTypeSig false "argRows" (TyFun (TyCon "Mono") (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))
(DFunDef false "argRows" ((PVar "member") (PVar "ids")) (EMatch (EApp (EVar "normalize") (EVar "member")) (arm (PCon "TFun" (PVar "a") PWild (PVar "b")) () (EApp (EApp (EVar "argRows") (EVar "b")) (EApp (EApp (EVar "effectRoots") (EVar "a")) (EVar "ids")))) (arm PWild () (EVar "ids"))))
(DTypeSig true "memberRows" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit"))))
(DFunDef false "memberRows" ((PVar "members")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "ids") (PVar "member")) (EApp (EApp (EVar "effectRoots") (EVar "member")) (EVar "ids")))) (EVar "IdMap.empty")) (EVar "members")))
(DTypeSig true "moduleRows" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyCon "RowBoundary"))))
(DFunDef false "moduleRows" ((PVar "ids") (PVar "rigidIds")) (ERecordCreate "RowBoundary" ((fa "rbRigid" (EVar "rigidIds")) (fa "rbOwns" (ELam ((PVar "cell")) (EApp (EApp (EVar "IdMap.has") (EApp (EVar "effvarId") (EVar "cell"))) (EVar "ids")))) (fa "rbHeld" (ELam (PWild) (EVar "IdMap.empty"))) (fa "rbOuter" (EVar "None")))))
(DTypeSig true "settleGoalRows" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "RowBoundary") (TyFun (TyApp (TyCon "List") (TyCon "UObligation")) (TyCon "Unit")))))
(DFunDef false "settleGoalRows" ((PVar "mctx") (PVar "boundary") (PVar "obls")) (EBlock (DoLet false true (PVar "argsOf") (ELam ((PVar "o")) (EApp (EApp (EMethodRef "map") (EVar "normalize")) (EApp (EApp (EVar "uOblArgs") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "o"))))) (DoExpr (EMatch (EApp (EApp (EVar "filterList") (ELam ((PVar "o")) (EApp (EApp (EVar "anyList") (EApp (EVar "hasOwnRow") (EVar "boundary"))) (EApp (EVar "argsOf") (EVar "o"))))) (EVar "obls")) (arm (PList) () (ELit LUnit)) (arm (PVar "open") () (EBlock (DoLet false false (PVar "solving") (ERecordCreate "RowSolving" ((fa "rsBoundary" (EVar "boundary")) (fa "rsWindow" (EApp (EApp (EVar "goalWindowOf") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "obls"))) (fa "rsBounds" (EApp (EVar "EffectSolver.rowBounds") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSummaries"))) (fa "rsImagined" (EVar "IdMap.empty"))))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "o")) (EApp (EApp (EApp (EApp (EApp (EVar "settleRowsAt") (ERecordUpdate (EApp (EVar "siteFor") (EApp (EApp (EVar "mctxAtIfSome") (EFieldAccess (EVar "o") "loc")) (EVar "mctx"))) ((fa "sxSite" (EFieldAccess (EVar "o") "loc"))))) (EVar "solving")) (EApp (EVar "reqWalkStart") (ELit LUnit))) (EFieldAccess (EVar "o") "uoScope")) (ETuple (EFieldAccess (EFieldAccess (EVar "o") "pred") "iface") (EApp (EVar "argsOf") (EVar "o")))))) (EVar "open")))))))))
(DData Private "RowSolving" () ((variant "RowSolving" (ConNamed (field "rsBoundary" (TyCon "RowBoundary")) (field "rsWindow" (TyCon "GoalWindow")) (field "rsBounds" (TyCon "EffectSolver.RowBounds")) (field "rsImagined" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Unit")))))) ())
(DTypeSig false "hasOwnRow" (TyFun (TyCon "RowBoundary") (TyFun (TyCon "Mono") (TyCon "Bool"))))
(DFunDef false "hasOwnRow" ((PVar "boundary") (PVar "mono")) (EApp (EVar "isNonEmptyL") (EApp (EApp (EVar "ownRowCells") (EVar "boundary")) (EVar "mono"))))
(DTypeSig false "ownRowCells" (TyFun (TyCon "RowBoundary") (TyFun (TyCon "Mono") (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))))))
(DFunDef false "ownRowCells" ((PVar "boundary") (PVar "mono")) (EApp (EApp (EVar "filterList") (EFieldAccess (EVar "boundary") "rbOwns")) (EApp (EVar "IdMap.values") (EApp (EApp (EVar "effectCells") (EVar "mono")) (EVar "IdMap.empty")))))
(DTypeSig false "settleRowsAt" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "RowSolving") (TyFun (TyCon "ReqWalk") (TyFun (TyCon "ScopeId") (TyFun (TyTuple (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))) (TyCon "Unit")))))))
(DFunDef false "settleRowsAt" ((PVar "sx") (PVar "solving") (PVar "walk") (PVar "scope") (PTuple (PVar "iface") (PVar "args"))) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EVar "sx") "sxModule")) (DoExpr (EIf (EBinOp "&&" (EApp (EApp (EVar "anyList") (EApp (EVar "hasOwnRow") (EFieldAccess (EVar "solving") "rsBoundary"))) (EVar "args")) (EApp (EVar "not") (EApp (EApp (EVar "posedByLocalUses") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "args"))))) (EMatch (EApp (EApp (EApp (EVar "reqWalkEnter") (EVar "walk")) (EVar "iface")) (EVar "args")) (arm (PCon "ReqOn" (PVar "next")) ((GBool (EApp (EVar "not") (EApp (EApp (EApp (EVar "walkGoalFollowed") (EVar "next")) (EVar "iface")) (EVar "args"))))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "noteWalkGoalFollowed") (EVar "next")) (EVar "iface")) (EVar "args"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "settleEntered") (EVar "sx")) (EVar "solving")) (ETuple (EVar "walk") (EVar "next"))) (EVar "scope")) (EVar "iface")) (EVar "args"))))) (arm PWild () (ELit LUnit))) (ELit LUnit)))))
(DTypeSig false "settleEntered" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "RowSolving") (TyFun (TyTuple (TyCon "ReqWalk") (TyCon "ReqWalk")) (TyFun (TyCon "ScopeId") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit"))))))))
(DFunDef false "settleEntered" ((PVar "sx") (PVar "solving") (PTuple (PVar "walk") (PVar "entered")) (PVar "scope") (PVar "iface") (PVar "args")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EVar "sx") "sxModule")) (DoLet false false (PVar "boundary") (EFieldAccess (EVar "solving") "rsBoundary")) (DoLet false false (PVar "rigidIds") (EApp (EApp (EApp (EVar "withDeclaredVars") (EVar "mctx")) (EFieldAccess (EVar "boundary") "rbRigid")) (EVar "args"))) (DoLet false false (PVar "stated") (EApp (EApp (EVar "filterList") (EApp (EVar "sameShape") (EVar "args"))) (EApp (EApp (EApp (EApp (EVar "ifaceVectorsAt") (EVar "mctx")) (EVar "iface")) (EVar "args")) (EVar "scope")))) (DoExpr (EMatch (ETuple (EVar "stated") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "evidenceRow") (EVar "mctx")) (EVar "walk")) (EVar "rigidIds")) (EFieldAccess (EVar "solving") "rsWindow")) (EVar "iface")) (EVar "args")) (EVar "scope"))) (arm (PTuple (PList (PVar "given")) (PCon "None")) () (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "evidence") (PVar "goal"))) (EApp (EApp (EApp (EApp (EApp (EVar "takeRows") (EVar "sx")) (EVar "solving")) (EVar "args")) (EVar "evidence")) (EVar "goal")))) (EApp (EApp (EVar "zip") (EVar "given")) (EVar "args")))) (arm (PTuple (PList) (PCon "Some" (PTuple (PVar "row") (PVar "reached")))) () (EBlock (DoLet false false (PVar "own") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "ids") (PVar "arg")) (EApp (EApp (EVar "effectRoots") (EVar "arg")) (EVar "ids")))) (EVar "IdMap.empty")) (EVar "args"))) (DoLet false false (PVar "minted") (EApp (EApp (EVar "IdMap.filterWithKey") (ELam ((PVar "id") PWild) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EVar "id")) (EVar "own"))))) (EApp (EVar "memberRows") (EVar "reached")))) (DoLet false false (PVar "inside") (ERecordUpdate (EVar "solving") ((fa "rsImagined" (EApp (EApp (EVar "IdMap.union") (EVar "minted")) (EFieldAccess (EVar "solving") "rsImagined")))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "takeHeadRows") (EVar "sx")) (EVar "inside")) (EVar "row")) (EVar "reached"))) (DoLet false false (PCon "ImplRow" PWild PWild PWild (PVar "tys") (PVar "reqs") PWild PWild) (EVar "row")) (DoLet false false (PVar "below") (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "heldRowReqs") (EVar "ReadsHead")) (EVar "sx")) (EVar "iface")) (EVar "tys")) (EVar "reqs")) (EVar "reached")) (arm (PCon "Some" (PTuple (PVar "subst") (PVar "held"))) () (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "reqToObligation") (EVar "mctx")) (EVar "subst"))) (EVar "held"))) (arm (PCon "None") () (EListLit)))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EApp (EApp (EApp (EVar "settleRowsAt") (EVar "sx")) (EVar "inside")) (EVar "entered")) (EVar "scope"))) (EVar "below"))) (DoLet false false (PVar "supers") (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "sup") (PVar "vector"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "goals")) (ETuple (EVar "sup") (EVar "goals")))) (EVar "vector")))) (EApp (EApp (EApp (EVar "directSuperGoals") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "iface")) (EVar "reached")))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EApp (EApp (EApp (EVar "settleRowsAt") (EVar "sx")) (EVar "inside")) (EVar "walk")) (EVar "scope"))) (EVar "supers"))))) (arm (PTuple (PList) (PCon "None")) () (EMatch (EFieldAccess (EVar "boundary") "rbOuter") (arm (PCon "Some" (PVar "level")) ((GBool (EApp (EVar "isNonEmptyL") (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "args"))))) (EBlock (DoLet false false (PVar "typed") (EApp (EFieldAccess (EVar "boundary") "rbHeld") (EVar "True"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "cell")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EApp (EVar "effvarId") (EVar "cell"))) (EVar "typed"))) (EApp (EApp (EVar "lowerRowLevels") (EVar "level")) (EApp (EApp (EVar "EffRow") (EListLit)) (EApp (EVar "Some") (EVar "cell")))) (ELit LUnit)))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "ownRowCells") (EVar "boundary"))) (EVar "args")))))) (arm PWild () (ELit LUnit)))) (arm PWild () (ELit LUnit))))))
(DTypeSig false "sameShape" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Bool"))))
(DFunDef false "sameShape" ((PVar "args") (PVar "vector")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "listLen") (EVar "args")) (EApp (EVar "listLen") (EVar "vector"))) (EApp (EApp (EDictApp "all") (ELam ((PVar "pair")) (EApp (EApp (EVar "cohEqMono") (EApp (EVar "fst") (EVar "pair"))) (EApp (EVar "snd") (EVar "pair"))))) (EApp (EApp (EVar "zip") (EVar "args")) (EVar "vector")))))
(DTypeSig false "takeHeadRows" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "RowSolving") (TyFun (TyCon "ImplRow") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyCon "Unit"))))))
(DFunDef false "takeHeadRows" ((PVar "sx") (PVar "solving") (PCon "ImplRow" PWild PWild PWild (PVar "tys") PWild PWild PWild) (PVar "args")) (EBlock (DoLet false false (PVar "boundary") (EFieldAccess (EVar "solving") "rsBoundary")) (DoExpr (EApp (EApp (EVar "enterLevel") (EFieldAccess (EVar "sx") "sxModule")) (ELit LUnit))) (DoLet false false (PTuple PWild (PVar "headSig") (PVar "heads")) (EApp (EApp (EVar "implHeadScope") (EFieldAccess (EVar "sx") "sxModule")) (EVar "tys"))) (DoExpr (EApp (EApp (EVar "exitLevel") (EFieldAccess (EVar "sx") "sxModule")) (ELit LUnit))) (DoLet false false (PVar "headRows") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "ids") (PTuple PWild (PVar "cell"))) (EApp (EApp (EApp (EVar "IdMap.insert") (EApp (EVar "effvarId") (EVar "cell"))) (ELit LUnit)) (EVar "ids")))) (EVar "IdMap.empty")) (EFieldAccess (EVar "headSig") "svRows"))) (DoLet false false (PVar "bound") (EApp (EVar "Ref") (EVar "IdMap.empty"))) (DoLet false false (PVar "takes") (EApp (EApp (EApp (EVar "determinedRow") (EFieldAccess (EVar "sx") "sxModule")) (EVar "solving")) (EVar "args"))) (DoLet false true (PVar "ofHead") (ELam ((PVar "cell")) (EApp (EApp (EVar "IdMap.has") (EApp (EVar "effvarId") (EVar "cell"))) (EVar "headRows")))) (DoLet false true (PVar "equate") (ELam ((PVar "head")) (ELam ((PVar "goal")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "equateRows") (EVar "sx")) (EVar "solving")) (ELam ((PVar "cell")) (EBinOp "||" (EApp (EVar "ofHead") (EVar "cell")) (EApp (EFieldAccess (EVar "boundary") "rbOwns") (EVar "cell"))))) (EIf (EApp (EApp (EVar "readsGoal") (EVar "ofHead")) (EVar "head")) (EFieldAccess (EVar "boundary") "rbOwns") (EVar "takes"))) (EVar "head")) (EVar "goal"))))) (DoLet false true (PVar "go") (ELam ((PVar "head")) (ELam ((PVar "goal")) (EMatch (ETuple (EApp (EVar "peelQual") (EVar "head")) (EApp (EVar "peelQual") (EVar "goal"))) (arm (PTuple (PCon "TVar" (PVar "cell")) PWild) () (EMatch (EApp (EApp (EVar "IdMap.get") (EApp (EVar "tyvarId") (EVar "cell"))) (EFieldAccess (EVar "bound") "value")) (arm (PCon "Some" (PVar "earlier")) () (EApp (EApp (EApp (EApp (EVar "equateTypes") (EVar "sx")) (EVar "solving")) (EVar "earlier")) (EVar "goal"))) (arm (PCon "None") () (EApp (EApp (EVar "$setRef") (EVar "bound")) (EApp (EApp (EApp (EVar "IdMap.insert") (EApp (EVar "tyvarId") (EVar "cell"))) (EVar "goal")) (EFieldAccess (EVar "bound") "value")))))) (arm (PTuple (PCon "TApp" (PVar "h1") (PVar "h2")) (PCon "TApp" (PVar "g1") (PVar "g2"))) () (EBlock (DoExpr (EApp (EApp (EVar "go") (EVar "h1")) (EVar "g1"))) (DoExpr (EApp (EApp (EVar "go") (EVar "h2")) (EVar "g2"))))) (arm (PTuple (PCon "TFun" (PVar "h1") (PVar "hr") (PVar "h2")) (PCon "TFun" (PVar "g1") (PVar "gr") (PVar "g2"))) () (EBlock (DoExpr (EApp (EApp (EVar "go") (EVar "h1")) (EVar "g1"))) (DoExpr (EApp (EApp (EVar "equate") (EVar "hr")) (EVar "gr"))) (DoExpr (EApp (EApp (EVar "go") (EVar "h2")) (EVar "g2"))))) (arm (PTuple (PCon "TEff" (PVar "hr")) (PCon "TEff" (PVar "gr"))) () (EApp (EApp (EVar "equate") (EVar "hr")) (EVar "gr"))) (arm PWild () (ELit LUnit)))))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "head") (PVar "goal"))) (EApp (EApp (EVar "go") (EVar "head")) (EVar "goal")))) (EApp (EApp (EVar "zip") (EVar "heads")) (EVar "args"))))))
(DTypeSig false "readsGoal" (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyCon "Bool")) (TyFun (TyCon "EffRow") (TyCon "Bool"))))
(DFunDef false "readsGoal" ((PVar "ofHead") (PVar "row")) (EApp (EApp (EVar "anyList") (ELam ((PVar "cell")) (EApp (EVar "not") (EApp (EVar "ofHead") (EVar "cell"))))) (EApp (EVar "snd") (EApp (EVar "rowFlat") (EVar "row")))))
(DTypeSig false "determinedRow" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "RowSolving") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyCon "Bool"))))))
(DFunDef false "determinedRow" ((PVar "mctx") (PVar "solving") (PVar "args")) (EBlock (DoLet false false (PVar "boundary") (EFieldAccess (EVar "solving") "rsBoundary")) (DoLet false false (PVar "held") (EApp (EFieldAccess (EVar "boundary") "rbHeld") (EApp (EVar "isNonEmptyL") (EApp (EApp (EDictApp "flatMap") (EVar "monoUnboundIds")) (EVar "args"))))) (DoLet false true (PVar "isOwn") (ELam ((PVar "cell")) (EBinOp "&&" (EApp (EFieldAccess (EVar "boundary") "rbOwns") (EVar "cell")) (EApp (EVar "not") (EApp (EApp (EVar "IdMap.has") (EApp (EVar "effvarId") (EVar "cell"))) (EVar "held")))))) (DoExpr (ELam ((PVar "cell")) (EBinOp "&&" (EApp (EVar "isOwn") (EVar "cell")) (EApp (EApp (EVar "allList") (ELam ((PVar "below")) (EBinOp "||" (EApp (EVar "isOwn") (EVar "below")) (EApp (EApp (EVar "isBodyRow") (EVar "mctx")) (EVar "below"))))) (EApp (EVar "snd") (EApp (EApp (EApp (EVar "coveredRow") (EVar "mctx")) (EFieldAccess (EVar "solving") "rsBounds")) (EVar "cell")))))))))
(DTypeSig false "isBodyRow" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyCon "Bool"))))
(DFunDef false "isBodyRow" ((PVar "mctx") (PVar "cell")) (EBlock (DoLet false false (PVar "solver") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSummaries")) (DoExpr (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isSummary") (EVar "cell")) (EApp (EVar "EffectSolver.hasSummaryScope") (EVar "solver"))) (EApp (EApp (EVar "EffectSolver.isOwnedSummary") (EVar "solver")) (EApp (EApp (EVar "EffRow") (EListLit)) (EApp (EVar "Some") (EVar "cell"))))))))
(DTypeSig false "coveredRow" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "EffectSolver.RowBounds") (TyFun (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyTuple (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))))))))
(DFunDef false "coveredRow" ((PVar "mctx") (PVar "bounds") (PVar "cell")) (EApp (EApp (EApp (EVar "EffectSolver.coveredBy") (EVar "bounds")) (EApp (EVar "atomsEscape") (EFieldAccess (EVar "mctx") "mcGraph"))) (EVar "cell")))
(DTypeSig false "takeRows" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "RowSolving") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))))
(DFunDef false "takeRows" ((PVar "sx") (PVar "solving") (PVar "args") (PVar "evidence") (PVar "goal")) (EApp (EApp (EApp (EVar "walkRows") (EApp (EApp (EApp (EApp (EVar "equateRows") (EVar "sx")) (EVar "solving")) (ELam (PWild) (EVar "False"))) (EApp (EApp (EApp (EVar "determinedRow") (EFieldAccess (EVar "sx") "sxModule")) (EVar "solving")) (EVar "args")))) (EVar "evidence")) (EVar "goal")))
(DTypeSig false "equateTypes" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "RowSolving") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit"))))))
(DFunDef false "equateTypes" ((PVar "sx") (PVar "solving") (PVar "left") (PVar "right")) (EBlock (DoLet false false (PVar "owns") (EFieldAccess (EFieldAccess (EVar "solving") "rsBoundary") "rbOwns")) (DoExpr (EApp (EApp (EApp (EVar "walkRows") (EApp (EApp (EApp (EApp (EVar "equateRows") (EVar "sx")) (EVar "solving")) (EVar "owns")) (EVar "owns"))) (EVar "left")) (EVar "right"))) (DoExpr (EApp (EApp (EVar "wantQualifierDebts") (EVar "sx")) (EApp (EApp (EVar "qualifierDebtsOf") (EListLit (EVar "left"))) (EListLit (EVar "right")))))))
(DTypeSig false "walkRows" (TyFun (TyFun (TyCon "EffRow") (TyFun (TyCon "EffRow") (TyCon "Unit"))) (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyCon "Unit")))))
(DFunDef false "walkRows" ((PVar "act") (PVar "left0") (PVar "right0")) (ELetGroup ((lgb "go" (clause ((PVar "left") (PVar "right")) (EMatch (ETuple (EApp (EVar "peelQual") (EVar "left")) (EApp (EVar "peelQual") (EVar "right"))) (arm (PTuple (PCon "TApp" (PVar "l1") (PVar "l2")) (PCon "TApp" (PVar "r1") (PVar "r2"))) () (EBlock (DoExpr (EApp (EApp (EVar "go") (EVar "l1")) (EVar "r1"))) (DoExpr (EApp (EApp (EVar "go") (EVar "l2")) (EVar "r2"))))) (arm (PTuple (PCon "TFun" (PVar "l1") (PVar "lr") (PVar "l2")) (PCon "TFun" (PVar "r1") (PVar "rr") (PVar "r2"))) () (EBlock (DoExpr (EApp (EApp (EVar "go") (EVar "l1")) (EVar "r1"))) (DoExpr (EApp (EApp (EVar "act") (EVar "lr")) (EVar "rr"))) (DoExpr (EApp (EApp (EVar "go") (EVar "l2")) (EVar "r2"))))) (arm (PTuple (PCon "TEff" (PVar "lr")) (PCon "TEff" (PVar "rr"))) () (EApp (EApp (EVar "act") (EVar "lr")) (EVar "rr"))) (arm PWild () (ELit LUnit)))))) (EApp (EApp (EVar "go") (EVar "left0")) (EVar "right0"))))
(DTypeSig false "equateRows" (TyFun (TyCon "SiteCtx") (TyFun (TyCon "RowSolving") (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyCon "Bool")) (TyFun (TyFun (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyCon "Bool")) (TyFun (TyCon "EffRow") (TyFun (TyCon "EffRow") (TyCon "Unit"))))))))
(DFunDef false "equateRows" ((PVar "sx") (PVar "solving") (PVar "takesLeft") (PVar "takesRight") (PVar "left") (PVar "right")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EVar "sx") "sxModule")) (DoLet false false (PTuple (PVar "atomsL") (PVar "cellsL")) (EApp (EVar "rowFlat") (EVar "left"))) (DoLet false false (PTuple (PVar "atomsR") (PVar "cellsR")) (EApp (EVar "rowFlat") (EVar "right"))) (DoLet false false (PVar "onlyL") (EApp (EApp (EVar "cellsApart") (EVar "cellsL")) (EVar "cellsR"))) (DoLet false false (PVar "onlyR") (EApp (EApp (EVar "cellsApart") (EVar "cellsR")) (EVar "cellsL"))) (DoLet false true (PVar "isApart") (ELam ((PVar "cell")) (EBinOp "||" (EApp (EVar "isSummary") (EVar "cell")) (EApp (EApp (EVar "IdMap.has") (EApp (EVar "effvarId") (EVar "cell"))) (EFieldAccess (EVar "solving") "rsImagined"))))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EVar "anyList") (EVar "isApart")) (EBinOp "++" (EVar "onlyL") (EVar "onlyR")))) (EBlock (DoLet false false (PVar "lackR") (EApp (EApp (EApp (EVar "lackingAtoms") (EVar "mctx")) (EVar "atomsL")) (EVar "atomsR"))) (DoLet false false (PVar "lackL") (EApp (EApp (EApp (EVar "lackingAtoms") (EVar "mctx")) (EVar "atomsR")) (EVar "atomsL"))) (DoLet false false (PTuple (PVar "openL") (PVar "fixedL")) (EApp (EApp (EVar "partition") (EVar "takesLeft")) (EVar "onlyL"))) (DoLet false false (PTuple (PVar "openR") (PVar "fixedR")) (EApp (EApp (EVar "partition") (EVar "takesRight")) (EVar "onlyR"))) (DoLet false true (PVar "solve") (ELam ((PVar "cell")) (ELam ((PVar "atoms")) (ELam ((PVar "cells")) (EBlock (DoLet false false (PVar "needed") (EApp (EVar "fst") (EApp (EApp (EApp (EVar "coveredRow") (EVar "mctx")) (EFieldAccess (EVar "solving") "rsBounds")) (EVar "cell")))) (DoExpr (EIf (EBinOp "||" (EApp (EVar "isNonEmptyL") (EVar "cells")) (EApp (EVar "isEmptyL") (EApp (EApp (EApp (EVar "atomsEscape") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "needed")) (EVar "atoms")))) (EBlock (DoExpr (EMatch (EVar "cells") (arm (PList (PVar "tail")) () (EApp (EApp (EApp (EApp (EVar "EffectSolver.boundsMoved") (EFieldAccess (EVar "solving") "rsBounds")) (EVar "cell")) (EVar "atoms")) (EVar "tail"))) (arm PWild () (ELit LUnit)))) (DoExpr (EApp (EApp (EVar "bindRow") (EVar "cell")) (EApp (EApp (EApp (EVar "rowOfMembers") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "atoms")) (EVar "cells"))))) (ELit LUnit)))))))) (DoExpr (EMatch (ETuple (EVar "openL") (EVar "openR")) (arm (PTuple (PList (PVar "cell")) PWild) ((GBool (EBinOp "&&" (EApp (EVar "isEmptyL") (EVar "lackR")) (EApp (EVar "isEmptyL") (EVar "fixedL"))))) (EApp (EApp (EApp (EVar "solve") (EVar "cell")) (EVar "lackL")) (EVar "onlyR"))) (arm (PTuple (PList) (PList (PVar "cell"))) ((GBool (EBinOp "&&" (EApp (EVar "isEmptyL") (EVar "lackL")) (EApp (EVar "isEmptyL") (EVar "fixedR"))))) (EApp (EApp (EApp (EVar "solve") (EVar "cell")) (EVar "lackR")) (EVar "onlyL"))) (arm (PTuple (PList (PVar "l")) (PList (PVar "r"))) () (EBlock (DoLet false false (PVar "shared") (EApp (EApp (EVar "freshEffvarAt") (EFieldAccess (EVar "mctx") "mcGraph")) (EApp (EVar "effvarLevel") (EVar "r")))) (DoExpr (EApp (EApp (EVar "EffectSolver.registerExistential") (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "effectSummaries")) (EVar "shared"))) (DoExpr (EApp (EApp (EApp (EVar "solve") (EVar "l")) (EVar "lackL")) (EBinOp "::" (EVar "shared") (EVar "fixedR")))) (DoExpr (EApp (EApp (EApp (EVar "solve") (EVar "r")) (EVar "lackR")) (EBinOp "::" (EVar "shared") (EVar "fixedL")))))) (arm PWild () (ELit LUnit)))) (DoExpr (EApp (EApp (EVar "wantQualifierDebts") (EVar "sx")) (EApp (EApp (EVar "sharedAtomDebts") (EVar "atomsL")) (EVar "atomsR"))))) (ELit LUnit)))))
(DTypeSig false "cellsApart" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))) (TyApp (TyCon "List") (TyApp (TyCon "Ref") (TyCon "Effvar"))))))
(DFunDef false "cellsApart" ((PVar "cells") (PVar "others")) (EApp (EApp (EVar "filterList") (ELam ((PVar "cell")) (EApp (EVar "not") (EApp (EApp (EVar "anyList") (ELam ((PVar "other")) (EBinOp "==" (EApp (EVar "effvarId") (EVar "cell")) (EApp (EVar "effvarId") (EVar "other"))))) (EVar "others"))))) (EVar "cells")))
(DTypeSig false "isSummary" (TyFun (TyApp (TyCon "Ref") (TyCon "Effvar")) (TyCon "Bool")))
(DFunDef false "isSummary" ((PVar "cell")) (EMatch (EUnOp "!" (EVar "cell")) (arm (PCon "ESummary" PWild PWild PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "lackingAtoms" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyCon "Atom"))))))
(DFunDef false "lackingAtoms" ((PVar "mctx") (PVar "atoms") (PVar "others")) (EApp (EApp (EVar "filterList") (ELam ((PVar "atom")) (EMatch (EApp (EApp (EVar "findAtom") (EApp (EVar "atomKey") (EVar "atom"))) (EVar "others")) (arm (PCon "Some" (PVar "other")) () (EApp (EVar "not") (EBinOp "||" (EApp (EVar "isOpenAtom") (EVar "atom")) (EApp (EVar "isOpenAtom") (EVar "other"))))) (arm (PCon "None") () (EVar "True"))))) (EApp (EApp (EApp (EVar "atomsEscape") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "atoms")) (EVar "others"))))
(DTypeSig false "isOpenAtom" (TyFun (TyCon "Atom") (TyCon "Bool")))
(DFunDef false "isOpenAtom" ((PVar "atom")) (EApp (EVar "isNonEmptyL") (EApp (EVar "authVars") (EApp (EVar "authNorm") (EApp (EVar "atomAuth") (EVar "atom"))))))
(DTypeSig false "sharedAtomDebts" (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyFun (TyApp (TyCon "List") (TyCon "Atom")) (TyApp (TyCon "List") (TyCon "QualifierDebt")))))
(DFunDef false "sharedAtomDebts" ((PVar "atoms") (PVar "others")) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "atom")) (EMatch (EApp (EApp (EVar "findAtom") (EApp (EVar "atomKey") (EVar "atom"))) (EVar "others")) (arm (PCon "Some" (PVar "other")) ((GBool (EBinOp "||" (EApp (EVar "isOpenAtom") (EVar "atom")) (EApp (EVar "isOpenAtom") (EVar "other"))))) (EApp (EVar "Some") (EApp (EApp (EVar "QualifierSame") (EApp (EVar "atomAuth") (EVar "atom"))) (EApp (EVar "atomAuth") (EVar "other"))))) (arm PWild () (EVar "None"))))) (EVar "atoms")))
