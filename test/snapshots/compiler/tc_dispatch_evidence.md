# META
source_lines=782
stages=DESUGAR,MARK
# SOURCE
-- tc_dispatch_evidence: the recorder a traced drive is given (`TraceSink.tsDispatch`): it
-- reads a drained module's goals and the cells the stampers wrote, and renders each dispatch
-- as a `DispatchSite`.  It solves nothing: a route is read back, and the predicates beside it
-- are projections of the row, the interface or the occurrence the route was built from, so a
-- record cannot disagree with the published evidence.
--
-- Spec: DICT section 2, section 3 (rules inst, assum and super), section 6.1 (the goal's
-- unique minimum).
-- Closure rule: no module of the typechecker imports this one; a drive reaches it only
-- through the sink its caller built.

import types.tc_solve.{admittedDeclGoal, localSourceName, reqToObligation}
import types.tc_goals.{
  EvCell(..), EvDest(..), GoalKind(..), GoalPayload(..),
  MethodReturnRequest(..), MethodReturnResolution(..), Obligation(..),
  PendingDictApp(..), PendingMethodDict(..), RecDictApp(..), SiteCell(..),
  SiteKind(..)
}
import types.tc_types.{
  DeclarationNote(..), DispatchRecorder, DispatchTrace(..), TraceSink(..),
  GraphCtx(..), GraphRun(..), ModuleCells(..), ModuleCtx(..), SelectionNote(..)
}
import types.tc_slots.{
  GivenEntry(..), GivenProvenance(..), PredicateSlot(..), PredicateSlotArgs(..)
}
import types.tc_shadow.{methodCellOf}
import types.tc_solve_entail.{
  builtinOperandHead, directSuperGoals, occurrenceVector, rowRouteKey,
  selectedRowReqMatch
}
import types.tc_decl_envs.{ImplRow(..), InstRef(..)}
import types.tc_method_env.{originMethodName}
import types.tc_state.{
  currentScopeStore, defaultReceiverOrdinal, renderEvidenceBinder
}
import types.tc_mono.{
  monoUnboundIds, monoVecSameGiven, selectionArgKey, tyvarId
}
import types.tc_scope.{methodAdmittedHere, methodIfaceHere, methodVisibleHere}
import types.tc_impl_env.{ieRowsAll}
import types.tc_occurrence.{siteCellOf}
import types.tc_env.{builtinClassOfMethod, builtinIfaceRef}
import types.tc_solve_givens.{lookupPredicateSlots}
import frontend.route.{
  instanceRoute, noteRoute, RouteMemo, routeAnswer, routeMemo
}
import frontend.ast.{
  EvId(..), ImplSource(..), Loc, Require(..), Route(..), Ty, TyConOrigin(..),
  preludeQualified
}
import list.{
  drop, findMap, get, indexed, reverse, sortBy, unique, uniqueBy, zip
}
import map as IntMap
import map.{Map}
import string.{join, stripPrefix}
import support.ordmap.{
  omEmpty, omFromNames, omHasKey, omInsert, omLookup, OrdMap
}
import support.util.{contains, isNonEmptyL}
import types.dispatch_evidence.{
  DispatchSite(..), Evidence(..), GivenFacts(..), Goal(..), ImplFacts(..),
  ImplHead(..), InstanceFacts(..), InterfaceId(..), MethodBody(..),
  ModuleDispatches(..), NoEvidenceReason(..), Owner(..), Premise(..),
  SitePlace(..), SiteUse(..)
}
import types.evidence.{EvidenceBinderId(..), ScopeId}
import types.expr_loc.{isNoLoc}
import types.repr.{
  TypeNames, typeNamesOf, IfaceRef(..), Mono(..), normalize, ppGo, ppTyAtom
}
import types.route_key.{ifaceWordOf}
import types.runtime_ops.{arithmeticTag}
import types.scopes as Scopes
import types.scopes.{DefaultBodyIdentity(..), ScopeOwner(..)}
import types.solver_contract.{ClassPredicate(..)}

-- What a module's records are built from: its record, its visible impls by route word, its
-- givens by the dictionary parameter that holds them, its bindings whose constraints were
-- inferred, the selections made in it by their goal (`goalKey`), and by scope what the
-- source calls each declaration and the givens it holds, in the order of their places.
data Recorder = Recorder {
  rcModule : ModuleCtx,
  rcRows : OrdMap ImplRow,
  rcGivens : OrdMap (List GivenEntry),
  rcInferred : OrdMap Unit,
  rcSelections : OrdMap (List SelectionNote),
  rcDeclarations : Map Int DeclarationNote,
  rcScopeGivens : Map Int (List GivenEntry),
}

-- The type-variable names of one site's record, shared by every goal it renders.
data VarNames = VarNames (Ref TypeNames) (Ref Int)

-- One site being read: the module's recorder, the site's scope and its variable names.
data Reader = Reader {
  rdRecorder : Recorder,
  rdScope : ScopeId,
  rdNames : VarNames,
  -- the goals the site's evidence has shown each dictionary for
  rdShown : RouteMemo (List Goal),
}

-- A predicate as the solver holds it, before its arguments are rendered.
data PosedGoal = PosedGoal IfaceRef (List Mono)

-- One dispatch before rendering: what was written there, the goal it posed, the route
-- that answers it, and the built-in operation that would leave no route.
data SolvedUse = SolvedUse {
  suUse : SiteUse,
  suPlace : SitePlace,
  suGoal : Option PosedGoal,
  suRoute : Route,
  suBuiltin : Option String,
  -- the method whose body the site runs; `None` where a dictionary is only passed on
  suMethod : Option String,
}

-- A trace whose drive adds to [record] the dispatches of each module it drains, the latest
-- module first, and records nothing else.
export
dispatchTrace : Ref (List ModuleDispatches) -> TraceSink
dispatchTrace record =
  let declarations = Ref IntMap.empty
  TraceSink {
    tsAssumptionEnabled = False,
    tsAssumptionEntries = Ref [],
    tsNumericPredicateEnabled = False,
    tsNumericPredicateEntries = Ref [],
    tsMethodReturnEnabled = False,
    tsMethodReturnEntries = Ref [],
    tsDispatch = Some DispatchTrace {
      dtRecorder = dispatchRecorder record declarations,
      dtSelections = Ref omEmpty,
      dtDeclarations = declarations,
    },
  }

-- The recorder that adds each module's dispatches to [record], a module's in the order
-- their goals were recorded.
dispatchRecorder : Ref (List ModuleDispatches) ->
  Ref (Map Int DeclarationNote) ->
  DispatchRecorder
dispatchRecorder record declarations mctx selections goals =
  let givens = directGivens mctx
  let rc = Recorder {
    rcModule = mctx,
    rcRows = rowsByWord mctx,
    rcGivens = givensByName mctx givens,
    rcInferred = omFromNames mctx.mcCells.promotedRef.value omEmpty,
    rcSelections = selectionsByGoal selections,
    rcDeclarations = !declarations,
    rcScopeGivens = givensByScope givens,
  }
  let here = ModuleDispatches {
    mdModule = mctx.mcCells.currentModuleRef.value,
    mdSites = flatMap (sitesOf rc) (reverse goals),
  }
  record := here :: record.value

-- Two impls sharing a word are a conflict the program is rejected for; the first stands.
rowsByWord : ModuleCtx -> OrdMap ImplRow
rowsByWord mctx =
  fold
    (acc row => omInsert (rowRouteKey row) row acc)
    omEmpty
    (reverse (ieRowsAll mctx.mcCells.bodyImplEnvRef.value))

-- The givens a predicate of the source states or inference abstracted over; a given's
-- superinterfaces are read through it, never listed beside it.
directGivens : ModuleCtx -> List GivenEntry
directGivens mctx =
  let store = currentScopeStore mctx.mcGraph ()
  let here = mctx.mcCells.currentModuleRef.value
  let declaredHere entry =
    entry.geProvenance == DirectGiven
      && (Scopes.scopeFrame
          store
          (Scopes.binderScope entry.geBinder)).sfModuleId
        == here
  filter
    declaredHere
    (flatMap (g => g.sgAll) (IntMap.values mctx.mcGraph.graphRun.gGiven.value))

-- A name is the parameter's in the elaborated code, so two impls' methods of one name share
-- it: the scope of a use tells them apart (`givenAt`).
givensByName : ModuleCtx -> List GivenEntry -> OrdMap (List GivenEntry)
givensByName mctx entries =
  fold
    (acc entry =>
      let name = renderEvidenceBinder mctx.mcGraph entry.geBinder
      omInsert name (entry :: optionOr [] (omLookup name acc)) acc)
    omEmpty
    entries

givensByScope : List GivenEntry -> Map Int (List GivenEntry)
givensByScope entries =
  let scopeOf entry = Scopes.scopeOrdinal (Scopes.binderScope entry.geBinder)
  fold
    (acc entry =>
      let scope = scopeOf entry
      IntMap.insert scope (entry :: optionOr [] (IntMap.get scope acc)) acc)
    IntMap.empty
    (sortBy
      (a b => compare (binderPosition b.geBinder) (binderPosition a.geBinder))
      entries)

-- A given's place among its owner's dictionary parameters.
binderPosition : EvidenceBinderId -> Int
binderPosition (EvidenceBinderId _ position) = position

-- Latest first within a key: a goal selected on again after inference bound more of it is
-- read as it was last decided.
selectionsByGoal : List SelectionNote -> OrdMap (List SelectionNote)
selectionsByGoal notes =
  fold
    (acc note =>
      let key = goalKey (PosedGoal note.snIface note.snArgs)
      omInsert key (note :: optionOr [] (omLookup key acc)) acc)
    omEmpty
    (reverse notes)

-- A key that equal goals share; `selectionFor` compares the goals themselves.
goalKey : PosedGoal -> String
goalKey (PosedGoal iface args) =
  "\{ifaceWordOf iface.irOrigin iface.irName}|\{join "" (map selectionArgKey args)}"

selectionFor : Recorder -> PosedGoal -> Option SelectionNote
selectionFor rc (goal@(PosedGoal _ args)) = do
  notes <- omLookup (goalKey goal) rc.rcSelections
  find (note => monoVecSameGiven note.snArgs args) notes

sitesOf : Recorder -> Obligation -> List DispatchSite
sitesOf rc o = map (siteOf rc o) (solvedUses rc.rcModule o)

siteOf : Recorder -> Obligation -> SolvedUse -> DispatchSite
siteOf rc o use =
  let (EvId mid node) = o.oNode
  let chain =
    Scopes.visibleChain (currentScopeStore rc.rcModule.mcGraph ()) o.oScope
  let notes = filterMap (scope => IntMap.get scope rc.rcDeclarations) chain
  let names = declaredNames rc chain notes
  let rd = Reader {
    rdRecorder = rc,
    rdScope = o.oScope,
    rdNames = names,
    rdShown = routeMemo (),
  }
  let goal = map (renderGoal names) use.suGoal
  let evidence = evidenceAt rd use
  DispatchSite {
    dsModule = mid,
    dsNode = node,
    dsPlace =
      option use.suPlace (at => option Unplaced AtToken at) (derivedFrom notes),
    dsOwner = ownerAt rc o.oScope,
    dsUse = use.suUse,
    dsGoal = goal,
    dsEvidence = evidence,
    dsBody = andThen use.suMethod (bodyIn rc evidence),
  }

-- The names a site's record starts from: the declared type variables of the scopes on
-- [chain], innermost first, then letters for the others those scopes' givens mention, in
-- the order of their places.  A name two of the scopes declare is the inner one's.  So one
-- variable has one name in every record of a declaration, and two of its constraints never
-- read alike.
declaredNames : Recorder -> List Int -> List DeclarationNote -> VarNames
declaredNames rc chain notes =
  let named = flatMap (note => filterMap variableName note.dnVars) notes
  let names =
    VarNames
      (Ref (typeNamesOf (uniqueBy (a b => snd a == snd b) named)))
      (Ref 0)
  let givens =
    flatMap (scope => optionOr [] (IntMap.get scope rc.rcScopeGivens)) chain
  let _ = map (entry => renderGoal names (givenGoal entry.geSlot)) givens
  names

variableName : (String, Mono) -> Option (Int, String)
variableName (name, var) = match normalize var
  TVar cell => Some (tyvarId cell, name)
  _ => None

-- The span of the `deriving` name that wrote the code of a scope; `None` for code the
-- source writes out.
derivedFrom : List DeclarationNote -> Option (Option Loc)
derivedFrom = findMap (note => match note.dnImpl
  Some (_, DerivedImpl at) => Some at
  Some (_, WrittenImpl _) | None => None)

-- Whether the instance chosen supplies [method] or leaves it to the interface's default;
-- `None` where no instance was chosen here.
bodyIn : Recorder -> Evidence -> String -> Option MethodBody
bodyIn rc (FromInstance ins) method = do
  (ImplRow _ _ _ _ _ supplied _) <- omLookup ins.insImpl.implId rc.rcRows
  if contains (originMethodName rc.rcModule method) supplied then
    Some SuppliedBody
  else
    Some DefaultBody
bodyIn _ (FromGiven _ _ | BuiltIn _ | NoEvidence _) _ = None

-- ── what a goal's site wrote, and the predicate it posed ──────────────────────

solvedUses : ModuleCtx -> Obligation -> List SolvedUse
solvedUses mctx o = match o.oPayload
  GPSite name m (SKArg _ full omitted) =>
    [methodUse mctx o (occurrenceGoal mctx name m full omitted)]
  GPSite name m (SKReturn _ full) =>
    [methodUse mctx o (occurrenceGoal mctx name m full [])]
  GPSite name m (SKExactReturn _ request) =>
    [methodUse mctx o (Some (exactReturnGoal mctx name m request))]
  GPSite name _ (SKAdmittedReturn iface _ full) =>
    [methodUse mctx o (admittedGoal mctx name iface.value full)]
  GPSite name _ (SKNumReturn predicate _) => [
    siteUse
      o
      (option Unplaced AtToken o.oLoc)
      LiteralUse
      (Some name)
      (Some (predicateGoal predicate))
      None,
  ]
  GPSite method m (site@(SKPredicateOp predicate)) =>
    let builtin = builtinOperandHead (isBinopGoal o.oKind) site method m
    [
      siteUse
        o
        (operatorPlace mctx o)
        (OperatorUse method)
        (Some method)
        (Some (predicateGoal predicate))
        builtin,
    ]
  GPSite method m (site@SKOp) =>
    let iface = map (builtinIfaceRef mctx.mcGraph) (builtinClassOfMethod method)
    let builtin = builtinOperandHead (isBinopGoal o.oKind) site method m
    [
      siteUse
        o
        (operatorPlace mctx o)
        (OperatorUse method)
        (Some method)
        (map (i => PosedGoal i [m]) iface)
        builtin,
    ]
  -- Arithmetic checked without the prelude's `Num` names no method: a scalar operation,
  -- or no answer at all.
  GPArith m =>
    [siteUse o (operatorPlace mctx o) ArithmeticUse None None (arithmeticTag m)]
  GPDictApp app =>
    slotUses
      (placeOfName app.pdaCallee app.pdaAt)
      (CallConstraint (writtenName app.pdaCallee))
      (dictAppGoals app.pdaMonos app.pdaIfaces app.pdaArgVecs)
      (solvedRoutes o.oDest)
  GPRecDictApp (RecDictApp _ callee _ _ _ _) =>
    slotUses
      Unplaced
      (CallConstraint (writtenName callee))
      (map
        slotGoal
        (optionOr
          []
          (lookupPredicateSlots
            callee
            mctx.mcCells.funPredicateSlotsIdxRef.value)))
      (solvedRoutes o.oDest)
  GPMethodDict pmd => match pmd.pmdSlots
    [] => []
    slots =>
      let cell = methodCellOf mctx.mcGraph o.oNode
      slotUses
        (placeOfName cell.ecName.value cell.ecLoc.value)
        (MethodConstraint (writtenName cell.ecName.value))
        (map slotGoal slots)
        (solvedRoutes o.oDest)

-- The goal of an occurrence of [name] at type [full] (`occurrenceVector`).
occurrenceGoal : ModuleCtx ->
  String ->
  Mono ->
  Mono ->
  List (String, Mono) ->
  Option PosedGoal
occurrenceGoal mctx name m full omitted =
  let args = occurrenceVector mctx name m full omitted
  map (iface => PosedGoal iface args) (methodIfaceHere mctx name)

isBinopGoal : GoalKind -> Bool
isBinopGoal GKBinopSite = True
isBinopGoal _ = False

-- A method occurrence reads its cell: the span and spelling written there, and the
-- instance's `requires` dictionaries, which the cell keeps apart from the route.
methodUse : ModuleCtx -> Obligation -> Option PosedGoal -> SolvedUse
methodUse mctx o goal =
  let cell = methodCellOf mctx.mcGraph o.oNode
  SolvedUse {
    suUse = MethodUse (writtenName cell.ecName.value),
    suPlace = placeOfName cell.ecName.value cell.ecLoc.value,
    suGoal = goal,
    suRoute = match cell.ecTag.value
      RKey _ word reqs sups =>
        instanceRoute word (reqs ++ cell.ecImpl.value) sups
      route => route,
    suBuiltin = None,
    suMethod = Some cell.ecName.value,
  }

-- The name of an occurrence as the source would write it: desugaring reaches the prelude
-- through an alias no source can spell.
writtenName : String -> String
writtenName name = optionOr name (stripPrefix (preludeQualified "") name)

-- An occurrence of a name at its own token, unless desugaring made it.
placeOfName : String -> Option Loc -> SitePlace
placeOfName name at =
  if isSome (stripPrefix (preludeQualified "") name) then
    InNotation at
  else
    option Unplaced AtToken at

-- An operator is at its own token; one with none is desugaring's.  [oLoc] is the place a
-- check reports at, the operands'.
operatorPlace : ModuleCtx -> Obligation -> SitePlace
operatorPlace mctx o = match siteCellOf mctx.mcGraph o.oNode
  OpSite _ at if not (isNoLoc at) => AtToken at
  _ => InNotation o.oLoc

-- An operator or a literal: its one route cell, dispatching to [method].
siteUse : Obligation ->
  SitePlace ->
  SiteUse ->
  Option String ->
  Option PosedGoal ->
  Option String ->
  SolvedUse
siteUse o place use method goal builtin = SolvedUse {
  suUse = use,
  suPlace = place,
  suGoal = goal,
  suRoute = match o.oDest
    EvRoute r => r.value
    EvRoutes _ => RNone,
  suBuiltin = builtin,
  suMethod = method,
}

-- One use per dictionary a call passes, [goals] and [routes] by slot.
slotUses : SitePlace ->
  (Int -> SiteUse) ->
  List (Option PosedGoal) ->
  List Route ->
  List SolvedUse
slotUses place useAt goals routes =
  map
    ((slot, (goal, route)) => SolvedUse {
      suUse = useAt slot,
      suPlace = place,
      suGoal = goal,
      suRoute = route,
      suBuiltin = None,
      suMethod = None,
    })
    (indexed (zip goals routes))

solvedRoutes : EvDest -> List Route
solvedRoutes (EvRoute r) = [r.value]
solvedRoutes (EvRoutes rs) = rs.value

predicateGoal : ClassPredicate -> PosedGoal
predicateGoal predicate =
  PosedGoal predicate.predicateInterface predicate.predicateArguments

-- The predicate the return solver answered; a request it never took has the occurrence's.
exactReturnGoal : ModuleCtx ->
  String ->
  Mono ->
  MethodReturnRequest ->
  PosedGoal
exactReturnGoal mctx name m request = match request.mrrResolution.value
  Some resolution => predicateGoal resolution.mrrWanted.predicate
  None =>
    PosedGoal
      request.mrrIface
      (occurrenceVector mctx name m request.mrrOccurrence [])

-- The goal of an occurrence whose spelling several visible interfaces declare: the one
-- the stamper committed the cell to, by its [word], and no goal while it chose none.
admittedGoal : ModuleCtx -> String -> String -> Mono -> Option PosedGoal
admittedGoal mctx name word full = do
  iface <- find
    (i => ifaceWordOf i.irOrigin i.irName == word)
    (methodAdmittedHere mctx name)
  (declared, args) <- admittedDeclGoal (methodVisibleHere mctx name) full iface
  Some (PosedGoal declared args)

-- The predicate of each dictionary a constrained call passes: a slot's whole argument
-- vector when it recorded one, its lead alone otherwise.  A slot with no interface
-- poses no predicate.
dictAppGoals : List Mono ->
  List IfaceRef ->
  List (List Mono) ->
  List (Option PosedGoal)
dictAppGoals [] _ _ = []
dictAppGoals (_ :: ms) [] vecs = None :: dictAppGoals ms [] (drop 1 vecs)
dictAppGoals (m :: ms) (iface :: ifaces) vecs =
  let args = match vecs
    v :: _ if isNonEmptyL v => v
    _ => [m]
  namedGoal iface args :: dictAppGoals ms ifaces (drop 1 vecs)

namedGoal : IfaceRef -> List Mono -> Option PosedGoal
namedGoal iface args =
  if iface.irName == "" then None else Some (PosedGoal iface args)

slotGoal : PredicateSlot -> Option PosedGoal
slotGoal slot = match givenGoal slot
  PosedGoal iface args => namedGoal iface args

-- ── routes as evidence ────────────────────────────────────────────────────────

evidenceAt : Reader -> SolvedUse -> Evidence
evidenceAt rd use = match (use.suRoute, use.suBuiltin, use.suGoal)
  (RNone, Some head, _) => BuiltIn head
  (RNone, None, None) => NoEvidence UndecidedInterface
  (route, _, None) => givenEvidence rd route
  (route, _, Some goal) => routeEvidence rd goal route

-- The evidence [route] holds for [goal].
routeEvidence : Reader -> PosedGoal -> Route -> Evidence
routeEvidence rd goal RNone = NoEvidence (missingReason rd goal)
routeEvidence _ _ (RScalar head) = BuiltIn head
routeEvidence rd _ (route@(RDict _ | RDictFwd _ | RProj _ _)) =
  givenEvidence rd route
routeEvidence rd goal (route@(RKey _ word reqs sups)) = match (
  omLookup word rd.rdRecorder.rcRows,
  ambiguity rd goal,
)
  (_, Some candidates) => NoEvidence (AmbiguousInstances candidates)
  (None, None) => NoEvidence Unexplained
  (Some row, None) =>
    let shown = shownBefore rd goal route
    FromInstance (instanceFacts rd goal row shown reqs sups)

-- Whether the site's evidence has shown [route]'s dictionary for [goal], which it is now
-- taken to have.  A dictionary is named along as many paths as its type has, so evidence
-- that followed each would be exponential in the depth of the type.
shownBefore : Reader -> PosedGoal -> Route -> Bool
shownBefore rd goal route =
  let shown = renderGoal rd.rdNames goal
  let before = optionOr [] (routeAnswer rd.rdShown route)
  if elem shown before then
    True
  else
    noteRoute rd.rdShown route (shown :: before)
    False

missingReason : Reader -> PosedGoal -> NoEvidenceReason
missingReason rd goal = match ambiguity rd goal
  Some candidates => AmbiguousInstances candidates
  None =>
    match map (note => note.snCandidates) (selectionFor rd.rdRecorder goal)
      Some [] => NoInstance
      Some _ | None => NoRoute

-- The impls that match [goal] where none of them is the most specific.  The solver
-- reports such a goal and still commits its route to the first of them, so a route there
-- is no evidence.
ambiguity : Reader -> PosedGoal -> Option (List ImplFacts)
ambiguity rd goal = match selectionFor rd.rdRecorder goal
  Some note if isNone note.snChosen && isNonEmptyL note.snCandidates =>
    Some (map implFacts note.snCandidates)
  _ => None

instanceFacts : Reader ->
  PosedGoal ->
  ImplRow ->
  Bool ->
  List Route ->
  List Route ->
  InstanceFacts
instanceFacts rd (goal@(PosedGoal _ args)) row shown reqs sups =
  let mctx = rd.rdRecorder.rcModule
  let (ImplRow _ _ iface _ _ _ _) = row
  InstanceFacts {
    insImpl = implFacts row,
    insCandidates = candidatesOf rd goal row,
    insShown = shown,
    insRequires =
      if shown then [] else premises rd (requiredGoals mctx args row) reqs,
    insSupers =
      if shown then [] else premises rd (superGoals mctx iface args) sups,
  }

-- The impls the selection of [row] for [goal] compared: absent where the goal's recorded
-- selection is not the one that chose [row].
candidatesOf : Reader -> PosedGoal -> ImplRow -> Option (List ImplFacts)
candidatesOf rd goal row = do
  note <- selectionFor rd.rdRecorder goal
  chosen <- note.snChosen
  if rowRouteKey chosen == rowRouteKey row then
    Some (map implFacts note.snCandidates)
  else
    None

givenEvidence : Reader -> Route -> Evidence
givenEvidence rd route =
  let found = do
    (name, path) <- givenPath route
    entry <- givenAt rd name
    let predicate = givenGoal entry.geSlot
    supers <- superPath rd.rdRecorder.rcModule predicate path
    Some (FromGiven (givenFacts rd entry predicate) supers)
  optionOr (NoEvidence Unexplained) found

-- The dictionary parameter a route reads, and the position of the superinterface taken at
-- each step.
givenPath : Route -> Option (String, List Int)
givenPath (RDict name | RDictFwd name) = Some (name, [])
givenPath (RProj base path) = do
  (name, inner) <- givenPath base
  Some (name, inner ++ path)
givenPath (RKey _ _ _ _ | RScalar _ | RNone) = None

-- The given the parameter [name] holds at the site: the one of the innermost scope that
-- encloses it.
givenAt : Reader -> String -> Option GivenEntry
givenAt rd name = do
  entries <- omLookup name rd.rdRecorder.rcGivens
  let store = currentScopeStore rd.rdRecorder.rcModule.mcGraph ()
  findMap
    (scope =>
      find
        (entry =>
          Scopes.visibleOnChain [scope] (Scopes.binderScope entry.geBinder))
        entries)
    (Scopes.visibleChain store rd.rdScope)

givenGoal : PredicateSlot -> PosedGoal
givenGoal slot = match slot.psArgs
  PSArgsKnown args => PosedGoal slot.psIface args
  PSArgsUnknown => PosedGoal slot.psIface []

-- The interfaces [path] takes from [goal], each a direct superinterface of the last.
superPath : ModuleCtx -> PosedGoal -> List Int -> Option (List InterfaceId)
superPath _ _ [] = Some []
superPath mctx (PosedGoal iface args) (step :: path) = do
  next <- get step (superGoals mctx iface args)
  rest <- superPath mctx next path
  let (PosedGoal superIface _) = next
  Some (interfaceId superIface :: rest)

givenFacts : Reader -> GivenEntry -> PosedGoal -> GivenFacts
givenFacts rd entry predicate =
  let rc = rd.rdRecorder
  let owner = ownerAt rc (Scopes.binderScope entry.geBinder)
  let position = binderPosition entry.geBinder
  GivenFacts {
    givenOwner = owner,
    givenPredicate = renderGoal rd.rdNames predicate,
    givenPosition =
      if position == defaultReceiverOrdinal then None else Some position,
    givenDeclared = declaredBy rc owner,
  }

-- Whether the source states the constraints of [owner]: a local binding has no signature
-- to state one in.
declaredBy : Recorder -> Owner -> Bool
declaredBy rc (InBinding name) = not (omHasKey name rc.rcInferred)
declaredBy _ (InLocal _) = False
declaredBy _ (InImplMethod _ _ | InDefaultBody _ _ | InModule | InProp _ | InTest _) =
  True

superGoals : ModuleCtx -> IfaceRef -> List Mono -> List PosedGoal
superGoals mctx iface args =
  map
    ((superIface, superArgs) => PosedGoal superIface (optionOr [] superArgs))
    (directSuperGoals mctx.mcGraph iface args)

-- Each goal beside its route, both in declaration order; a goal past the last route is
-- one the dictionary leaves out.
premises : Reader -> List PosedGoal -> List Route -> List Premise
premises rd goals0 routes0 = go goals0 routes0
  where
    go [] _ = []
    go (goal :: goals) [] =
      Premise (renderGoal rd.rdNames goal) (NoEvidence NotCarried)
        :: go goals []
    go (goal :: goals) (route :: routes) =
      Premise (renderGoal rd.rdNames goal) (routeEvidence rd goal route)
        :: go goals routes

-- The `requires` of [row] at a goal of arguments [args].
requiredGoals : ModuleCtx -> List Mono -> ImplRow -> List PosedGoal
requiredGoals mctx args (row@(ImplRow _ _ _ _ written _ _)) =
  match selectedRowReqMatch mctx args row
    Some (subst, reqs) =>
      map
        (req => match reqToObligation mctx subst req
          (iface, reqArgs) => PosedGoal iface reqArgs)
        reqs
    None => map (req => PosedGoal (requireInterface req) []) written

requireInterface : Require -> IfaceRef
requireInterface (Require { requireHead = name, requireOrigin = origin, ... }) =
  IfaceRef { irName = name, irOrigin = origin }

-- ── rendering ─────────────────────────────────────────────────────────────────

renderGoal : VarNames -> PosedGoal -> Goal
renderGoal (VarNames seen count) (PosedGoal iface args) = Goal {
  goalInterface = interfaceId iface,
  -- the precedence at which a compound argument takes its parentheses
  goalArgs = map (ppGo seen count 3) args,
  goalOpen = any (arg => isNonEmptyL (monoUnboundIds arg)) args,
  goalTypes = unique (flatMap declaredTypes args),
}

-- The types of [t] that a module declares, each with the module.
declaredTypes : Mono -> List (String, String)
declaredTypes t = match normalize t
  TCon name (OriginModule m) => [(name, m)]
  TApp a b | TFun a _ b => declaredTypes a ++ declaredTypes b
  TQual a _ => declaredTypes a
  TCon _ _ | TVar _ | TRigid _ | TEff _ | TAuth _ => []

interfaceId : IfaceRef -> InterfaceId
interfaceId iface = InterfaceId {
  interfaceModule = match iface.irOrigin
    OriginModule m => Some m
    OriginBuiltin | OriginUnresolved => None,
  interfaceName = iface.irName,
}

implFacts : ImplRow -> ImplFacts
implFacts (row@(ImplRow _ (InstRef mid _ _) iface heads reqs _ source)) = ImplFacts {
  implId = rowRouteKey row,
  implModule = mid,
  implHead = headOf iface heads,
  implRequires = map requireText reqs,
  implSource = source,
}

headOf : IfaceRef -> List Ty -> String
headOf iface heads = "\{iface.irName} \{join " " (map ppTyAtom heads)}"

requireText : Require -> String
requireText (Require { requireHead = name, requireArgs = args, ... }) =
  "\{name} \{join " " (map ppTyAtom args)}"

ownerAt : Recorder -> ScopeId -> Owner
ownerAt rc scope =
  let frame = Scopes.scopeFrame (currentScopeStore rc.rcModule.mcGraph ()) scope
  match frame.sfOwner
    -- an annotation owns nothing: its goals are those of the body it is written in
    AnnotationOwner => option InModule (ownerAt rc) frame.sfParent
    ModuleOwner => InModule
    BindingOwner name => InBinding name
    ImplMethodOwner iface name => InImplMethod (implHeadAt rc scope iface) name
    LocalBindingOwner name => InLocal (localSourceName name)
    DefaultBodyOwner owner =>
      InDefaultBody (interfaceId owner.dbiIface) owner.dbiMethod
    PropOwner name => InProp name
    TestOwner name => InTest name

-- The impl whose method [scope] is the body of; its interface alone where the drive took
-- the body's check from an earlier one.
implHeadAt : Recorder -> ScopeId -> IfaceRef -> ImplHead
implHeadAt rc scope iface =
  let written = do
    note <- IntMap.get (Scopes.scopeOrdinal scope) rc.rcDeclarations
    note.dnImpl
  let (text, source) = match written
    Some (heads, source) => (headOf iface heads, source)
    None => (iface.irName, WrittenImpl None)
  ImplHead {
    headInterface = interfaceId iface,
    headText = text,
    headSource = source,
  }
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_solve") ((mem "admittedDeclGoal" false) (mem "localSourceName" false) (mem "reqToObligation" false))))
(DUse false (UseGroup ("types" "tc_goals") ((mem "EvCell" true) (mem "EvDest" true) (mem "GoalKind" true) (mem "GoalPayload" true) (mem "MethodReturnRequest" true) (mem "MethodReturnResolution" true) (mem "Obligation" true) (mem "PendingDictApp" true) (mem "PendingMethodDict" true) (mem "RecDictApp" true) (mem "SiteCell" true) (mem "SiteKind" true))))
(DUse false (UseGroup ("types" "tc_types") ((mem "DeclarationNote" true) (mem "DispatchRecorder" false) (mem "DispatchTrace" true) (mem "TraceSink" true) (mem "GraphCtx" true) (mem "GraphRun" true) (mem "ModuleCells" true) (mem "ModuleCtx" true) (mem "SelectionNote" true))))
(DUse false (UseGroup ("types" "tc_slots") ((mem "GivenEntry" true) (mem "GivenProvenance" true) (mem "PredicateSlot" true) (mem "PredicateSlotArgs" true))))
(DUse false (UseGroup ("types" "tc_shadow") ((mem "methodCellOf" false))))
(DUse false (UseGroup ("types" "tc_solve_entail") ((mem "builtinOperandHead" false) (mem "directSuperGoals" false) (mem "occurrenceVector" false) (mem "rowRouteKey" false) (mem "selectedRowReqMatch" false))))
(DUse false (UseGroup ("types" "tc_decl_envs") ((mem "ImplRow" true) (mem "InstRef" true))))
(DUse false (UseGroup ("types" "tc_method_env") ((mem "originMethodName" false))))
(DUse false (UseGroup ("types" "tc_state") ((mem "currentScopeStore" false) (mem "defaultReceiverOrdinal" false) (mem "renderEvidenceBinder" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "monoUnboundIds" false) (mem "monoVecSameGiven" false) (mem "selectionArgKey" false) (mem "tyvarId" false))))
(DUse false (UseGroup ("types" "tc_scope") ((mem "methodAdmittedHere" false) (mem "methodIfaceHere" false) (mem "methodVisibleHere" false))))
(DUse false (UseGroup ("types" "tc_impl_env") ((mem "ieRowsAll" false))))
(DUse false (UseGroup ("types" "tc_occurrence") ((mem "siteCellOf" false))))
(DUse false (UseGroup ("types" "tc_env") ((mem "builtinClassOfMethod" false) (mem "builtinIfaceRef" false))))
(DUse false (UseGroup ("types" "tc_solve_givens") ((mem "lookupPredicateSlots" false))))
(DUse false (UseGroup ("frontend" "route") ((mem "instanceRoute" false) (mem "noteRoute" false) (mem "RouteMemo" false) (mem "routeAnswer" false) (mem "routeMemo" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "EvId" true) (mem "ImplSource" true) (mem "Loc" false) (mem "Require" true) (mem "Route" true) (mem "Ty" false) (mem "TyConOrigin" true) (mem "preludeQualified" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "findMap" false) (mem "get" false) (mem "indexed" false) (mem "reverse" false) (mem "sortBy" false) (mem "unique" false) (mem "uniqueBy" false) (mem "zip" false))))
(DUse false (UseAlias ("map") "IntMap"))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseGroup ("string") ((mem "join" false) (mem "stripPrefix" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false) (mem "OrdMap" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "isNonEmptyL" false))))
(DUse false (UseGroup ("types" "dispatch_evidence") ((mem "DispatchSite" true) (mem "Evidence" true) (mem "GivenFacts" true) (mem "Goal" true) (mem "ImplFacts" true) (mem "ImplHead" true) (mem "InstanceFacts" true) (mem "InterfaceId" true) (mem "MethodBody" true) (mem "ModuleDispatches" true) (mem "NoEvidenceReason" true) (mem "Owner" true) (mem "Premise" true) (mem "SitePlace" true) (mem "SiteUse" true))))
(DUse false (UseGroup ("types" "evidence") ((mem "EvidenceBinderId" true) (mem "ScopeId" false))))
(DUse false (UseGroup ("types" "expr_loc") ((mem "isNoLoc" false))))
(DUse false (UseGroup ("types" "repr") ((mem "TypeNames" false) (mem "typeNamesOf" false) (mem "IfaceRef" true) (mem "Mono" true) (mem "normalize" false) (mem "ppGo" false) (mem "ppTyAtom" false))))
(DUse false (UseGroup ("types" "route_key") ((mem "ifaceWordOf" false))))
(DUse false (UseGroup ("types" "runtime_ops") ((mem "arithmeticTag" false))))
(DUse false (UseAlias ("types" "scopes") "Scopes"))
(DUse false (UseGroup ("types" "scopes") ((mem "DefaultBodyIdentity" true) (mem "ScopeOwner" true))))
(DUse false (UseGroup ("types" "solver_contract") ((mem "ClassPredicate" true))))
(DData Private "Recorder" () ((variant "Recorder" (ConNamed (field "rcModule" (TyCon "ModuleCtx")) (field "rcRows" (TyApp (TyCon "OrdMap") (TyCon "ImplRow"))) (field "rcGivens" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "GivenEntry")))) (field "rcInferred" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "rcSelections" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "SelectionNote")))) (field "rcDeclarations" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "DeclarationNote"))) (field "rcScopeGivens" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "GivenEntry"))))))) ())
(DData Private "VarNames" () ((variant "VarNames" (ConPos (TyApp (TyCon "Ref") (TyCon "TypeNames")) (TyApp (TyCon "Ref") (TyCon "Int"))))) ())
(DData Private "Reader" () ((variant "Reader" (ConNamed (field "rdRecorder" (TyCon "Recorder")) (field "rdScope" (TyCon "ScopeId")) (field "rdNames" (TyCon "VarNames")) (field "rdShown" (TyApp (TyCon "RouteMemo") (TyApp (TyCon "List") (TyCon "Goal"))))))) ())
(DData Private "PosedGoal" () ((variant "PosedGoal" (ConPos (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))))) ())
(DData Private "SolvedUse" () ((variant "SolvedUse" (ConNamed (field "suUse" (TyCon "SiteUse")) (field "suPlace" (TyCon "SitePlace")) (field "suGoal" (TyApp (TyCon "Option") (TyCon "PosedGoal"))) (field "suRoute" (TyCon "Route")) (field "suBuiltin" (TyApp (TyCon "Option") (TyCon "String"))) (field "suMethod" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DTypeSig true "dispatchTrace" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "ModuleDispatches"))) (TyCon "TraceSink")))
(DFunDef false "dispatchTrace" ((PVar "record")) (EBlock (DoLet false false (PVar "declarations") (EApp (EVar "Ref") (EVar "IntMap.empty"))) (DoExpr (ERecordCreate "TraceSink" ((fa "tsAssumptionEnabled" (EVar "False")) (fa "tsAssumptionEntries" (EApp (EVar "Ref") (EListLit))) (fa "tsNumericPredicateEnabled" (EVar "False")) (fa "tsNumericPredicateEntries" (EApp (EVar "Ref") (EListLit))) (fa "tsMethodReturnEnabled" (EVar "False")) (fa "tsMethodReturnEntries" (EApp (EVar "Ref") (EListLit))) (fa "tsDispatch" (EApp (EVar "Some") (ERecordCreate "DispatchTrace" ((fa "dtRecorder" (EApp (EApp (EVar "dispatchRecorder") (EVar "record")) (EVar "declarations"))) (fa "dtSelections" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "dtDeclarations" (EVar "declarations")))))))))))
(DTypeSig false "dispatchRecorder" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "ModuleDispatches"))) (TyFun (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "DeclarationNote"))) (TyCon "DispatchRecorder"))))
(DFunDef false "dispatchRecorder" ((PVar "record") (PVar "declarations") (PVar "mctx") (PVar "selections") (PVar "goals")) (EBlock (DoLet false false (PVar "givens") (EApp (EVar "directGivens") (EVar "mctx"))) (DoLet false false (PVar "rc") (ERecordCreate "Recorder" ((fa "rcModule" (EVar "mctx")) (fa "rcRows" (EApp (EVar "rowsByWord") (EVar "mctx"))) (fa "rcGivens" (EApp (EApp (EVar "givensByName") (EVar "mctx")) (EVar "givens"))) (fa "rcInferred" (EApp (EApp (EVar "omFromNames") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "promotedRef") "value")) (EVar "omEmpty"))) (fa "rcSelections" (EApp (EVar "selectionsByGoal") (EVar "selections"))) (fa "rcDeclarations" (EUnOp "!" (EVar "declarations"))) (fa "rcScopeGivens" (EApp (EVar "givensByScope") (EVar "givens")))))) (DoLet false false (PVar "here") (ERecordCreate "ModuleDispatches" ((fa "mdModule" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value")) (fa "mdSites" (EApp (EApp (EVar "flatMap") (EApp (EVar "sitesOf") (EVar "rc"))) (EApp (EVar "reverse") (EVar "goals"))))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "record")) (EBinOp "::" (EVar "here") (EFieldAccess (EVar "record") "value"))))))
(DTypeSig false "rowsByWord" (TyFun (TyCon "ModuleCtx") (TyApp (TyCon "OrdMap") (TyCon "ImplRow"))))
(DFunDef false "rowsByWord" ((PVar "mctx")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "row")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "rowRouteKey") (EVar "row"))) (EVar "row")) (EVar "acc")))) (EVar "omEmpty")) (EApp (EVar "reverse") (EApp (EVar "ieRowsAll") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "bodyImplEnvRef") "value")))))
(DTypeSig false "directGivens" (TyFun (TyCon "ModuleCtx") (TyApp (TyCon "List") (TyCon "GivenEntry"))))
(DFunDef false "directGivens" ((PVar "mctx")) (EBlock (DoLet false false (PVar "store") (EApp (EApp (EVar "currentScopeStore") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit))) (DoLet false false (PVar "here") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value")) (DoLet false true (PVar "declaredHere") (ELam ((PVar "entry")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "entry") "geProvenance") (EVar "DirectGiven")) (EBinOp "==" (EFieldAccess (EApp (EApp (EVar "Scopes.scopeFrame") (EVar "store")) (EApp (EVar "Scopes.binderScope") (EFieldAccess (EVar "entry") "geBinder"))) "sfModuleId") (EVar "here"))))) (DoExpr (EApp (EApp (EVar "filter") (EVar "declaredHere")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "g")) (EFieldAccess (EVar "g") "sgAll"))) (EApp (EVar "IntMap.values") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun") "gGiven") "value")))))))
(DTypeSig false "givensByName" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "GivenEntry")) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "GivenEntry"))))))
(DFunDef false "givensByName" ((PVar "mctx") (PVar "entries")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "entry")) (EBlock (DoLet false false (PVar "name") (EApp (EApp (EVar "renderEvidenceBinder") (EFieldAccess (EVar "mctx") "mcGraph")) (EFieldAccess (EVar "entry") "geBinder"))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EBinOp "::" (EVar "entry") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "acc"))))) (EVar "acc")))))) (EVar "omEmpty")) (EVar "entries")))
(DTypeSig false "givensByScope" (TyFun (TyApp (TyCon "List") (TyCon "GivenEntry")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "GivenEntry")))))
(DFunDef false "givensByScope" ((PVar "entries")) (EBlock (DoLet false true (PVar "scopeOf") (ELam ((PVar "entry")) (EApp (EVar "Scopes.scopeOrdinal") (EApp (EVar "Scopes.binderScope") (EFieldAccess (EVar "entry") "geBinder"))))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "entry")) (EBlock (DoLet false false (PVar "scope") (EApp (EVar "scopeOf") (EVar "entry"))) (DoExpr (EApp (EApp (EApp (EVar "IntMap.insert") (EVar "scope")) (EBinOp "::" (EVar "entry") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "IntMap.get") (EVar "scope")) (EVar "acc"))))) (EVar "acc")))))) (EVar "IntMap.empty")) (EApp (EApp (EVar "sortBy") (ELam ((PVar "a") (PVar "b")) (EApp (EApp (EVar "compare") (EApp (EVar "binderPosition") (EFieldAccess (EVar "b") "geBinder"))) (EApp (EVar "binderPosition") (EFieldAccess (EVar "a") "geBinder"))))) (EVar "entries"))))))
(DTypeSig false "binderPosition" (TyFun (TyCon "EvidenceBinderId") (TyCon "Int")))
(DFunDef false "binderPosition" ((PCon "EvidenceBinderId" PWild (PVar "position"))) (EVar "position"))
(DTypeSig false "selectionsByGoal" (TyFun (TyApp (TyCon "List") (TyCon "SelectionNote")) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "SelectionNote")))))
(DFunDef false "selectionsByGoal" ((PVar "notes")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "note")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "goalKey") (EApp (EApp (EVar "PosedGoal") (EFieldAccess (EVar "note") "snIface")) (EFieldAccess (EVar "note") "snArgs")))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EBinOp "::" (EVar "note") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "acc"))))) (EVar "acc")))))) (EVar "omEmpty")) (EApp (EVar "reverse") (EVar "notes"))))
(DTypeSig false "goalKey" (TyFun (TyCon "PosedGoal") (TyCon "String")))
(DFunDef false "goalKey" ((PCon "PosedGoal" (PVar "iface") (PVar "args"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "ifaceWordOf") (EFieldAccess (EVar "iface") "irOrigin")) (EFieldAccess (EVar "iface") "irName")))) (ELit (LString "|"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ""))) (EApp (EApp (EVar "map") (EVar "selectionArgKey")) (EVar "args"))))) (ELit (LString ""))))
(DTypeSig false "selectionFor" (TyFun (TyCon "Recorder") (TyFun (TyCon "PosedGoal") (TyApp (TyCon "Option") (TyCon "SelectionNote")))))
(DFunDef false "selectionFor" ((PVar "rc") (PAs "goal" (PCon "PosedGoal" PWild (PVar "args")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EApp (EVar "goalKey") (EVar "goal"))) (EFieldAccess (EVar "rc") "rcSelections"))) (ELam ((PVar "notes")) (EApp (EApp (EVar "find") (ELam ((PVar "note")) (EApp (EApp (EVar "monoVecSameGiven") (EFieldAccess (EVar "note") "snArgs")) (EVar "args")))) (EVar "notes")))))
(DTypeSig false "sitesOf" (TyFun (TyCon "Recorder") (TyFun (TyCon "Obligation") (TyApp (TyCon "List") (TyCon "DispatchSite")))))
(DFunDef false "sitesOf" ((PVar "rc") (PVar "o")) (EApp (EApp (EVar "map") (EApp (EApp (EVar "siteOf") (EVar "rc")) (EVar "o"))) (EApp (EApp (EVar "solvedUses") (EFieldAccess (EVar "rc") "rcModule")) (EVar "o"))))
(DTypeSig false "siteOf" (TyFun (TyCon "Recorder") (TyFun (TyCon "Obligation") (TyFun (TyCon "SolvedUse") (TyCon "DispatchSite")))))
(DFunDef false "siteOf" ((PVar "rc") (PVar "o") (PVar "use")) (EBlock (DoLet false false (PCon "EvId" (PVar "mid") (PVar "node")) (EFieldAccess (EVar "o") "oNode")) (DoLet false false (PVar "chain") (EApp (EApp (EVar "Scopes.visibleChain") (EApp (EApp (EVar "currentScopeStore") (EFieldAccess (EFieldAccess (EVar "rc") "rcModule") "mcGraph")) (ELit LUnit))) (EFieldAccess (EVar "o") "oScope"))) (DoLet false false (PVar "notes") (EApp (EApp (EVar "filterMap") (ELam ((PVar "scope")) (EApp (EApp (EVar "IntMap.get") (EVar "scope")) (EFieldAccess (EVar "rc") "rcDeclarations")))) (EVar "chain"))) (DoLet false false (PVar "names") (EApp (EApp (EApp (EVar "declaredNames") (EVar "rc")) (EVar "chain")) (EVar "notes"))) (DoLet false false (PVar "rd") (ERecordCreate "Reader" ((fa "rdRecorder" (EVar "rc")) (fa "rdScope" (EFieldAccess (EVar "o") "oScope")) (fa "rdNames" (EVar "names")) (fa "rdShown" (EApp (EVar "routeMemo") (ELit LUnit)))))) (DoLet false false (PVar "goal") (EApp (EApp (EVar "map") (EApp (EVar "renderGoal") (EVar "names"))) (EFieldAccess (EVar "use") "suGoal"))) (DoLet false false (PVar "evidence") (EApp (EApp (EVar "evidenceAt") (EVar "rd")) (EVar "use"))) (DoExpr (ERecordCreate "DispatchSite" ((fa "dsModule" (EVar "mid")) (fa "dsNode" (EVar "node")) (fa "dsPlace" (EApp (EApp (EApp (EVar "option") (EFieldAccess (EVar "use") "suPlace")) (ELam ((PVar "at")) (EApp (EApp (EApp (EVar "option") (EVar "Unplaced")) (EVar "AtToken")) (EVar "at")))) (EApp (EVar "derivedFrom") (EVar "notes")))) (fa "dsOwner" (EApp (EApp (EVar "ownerAt") (EVar "rc")) (EFieldAccess (EVar "o") "oScope"))) (fa "dsUse" (EFieldAccess (EVar "use") "suUse")) (fa "dsGoal" (EVar "goal")) (fa "dsEvidence" (EVar "evidence")) (fa "dsBody" (EApp (EApp (EVar "andThen") (EFieldAccess (EVar "use") "suMethod")) (EApp (EApp (EVar "bodyIn") (EVar "rc")) (EVar "evidence")))))))))
(DTypeSig false "declaredNames" (TyFun (TyCon "Recorder") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "DeclarationNote")) (TyCon "VarNames")))))
(DFunDef false "declaredNames" ((PVar "rc") (PVar "chain") (PVar "notes")) (EBlock (DoLet false false (PVar "named") (EApp (EApp (EVar "flatMap") (ELam ((PVar "note")) (EApp (EApp (EVar "filterMap") (EVar "variableName")) (EFieldAccess (EVar "note") "dnVars")))) (EVar "notes"))) (DoLet false false (PVar "names") (EApp (EApp (EVar "VarNames") (EApp (EVar "Ref") (EApp (EVar "typeNamesOf") (EApp (EApp (EVar "uniqueBy") (ELam ((PVar "a") (PVar "b")) (EBinOp "==" (EApp (EVar "snd") (EVar "a")) (EApp (EVar "snd") (EVar "b"))))) (EVar "named"))))) (EApp (EVar "Ref") (ELit (LInt 0))))) (DoLet false false (PVar "givens") (EApp (EApp (EVar "flatMap") (ELam ((PVar "scope")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "IntMap.get") (EVar "scope")) (EFieldAccess (EVar "rc") "rcScopeGivens"))))) (EVar "chain"))) (DoLet false false PWild (EApp (EApp (EVar "map") (ELam ((PVar "entry")) (EApp (EApp (EVar "renderGoal") (EVar "names")) (EApp (EVar "givenGoal") (EFieldAccess (EVar "entry") "geSlot"))))) (EVar "givens"))) (DoExpr (EVar "names"))))
(DTypeSig false "variableName" (TyFun (TyTuple (TyCon "String") (TyCon "Mono")) (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "String")))))
(DFunDef false "variableName" ((PTuple (PVar "name") (PVar "var"))) (EMatch (EApp (EVar "normalize") (EVar "var")) (arm (PCon "TVar" (PVar "cell")) () (EApp (EVar "Some") (ETuple (EApp (EVar "tyvarId") (EVar "cell")) (EVar "name")))) (arm PWild () (EVar "None"))))
(DTypeSig false "derivedFrom" (TyFun (TyApp (TyCon "List") (TyCon "DeclarationNote")) (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "derivedFrom" () (EApp (EVar "findMap") (ELam ((PVar "note")) (EMatch (EFieldAccess (EVar "note") "dnImpl") (arm (PCon "Some" (PTuple PWild (PCon "DerivedImpl" (PVar "at")))) () (EApp (EVar "Some") (EVar "at"))) (arm (POr (PCon "Some" (PTuple PWild (PCon "WrittenImpl" PWild))) (PCon "None")) () (EVar "None"))))))
(DTypeSig false "bodyIn" (TyFun (TyCon "Recorder") (TyFun (TyCon "Evidence") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "MethodBody"))))))
(DFunDef false "bodyIn" ((PVar "rc") (PCon "FromInstance" (PVar "ins")) (PVar "method")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EFieldAccess (EFieldAccess (EVar "ins") "insImpl") "implId")) (EFieldAccess (EVar "rc") "rcRows"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PCon "ImplRow" PWild PWild PWild PWild PWild (PVar "supplied") PWild) () (EIf (EApp (EApp (EVar "contains") (EApp (EApp (EVar "originMethodName") (EFieldAccess (EVar "rc") "rcModule")) (EVar "method"))) (EVar "supplied")) (EApp (EVar "Some") (EVar "SuppliedBody")) (EApp (EVar "Some") (EVar "DefaultBody"))))))))
(DFunDef false "bodyIn" (PWild (POr (PCon "FromGiven" PWild PWild) (PCon "BuiltIn" PWild) (PCon "NoEvidence" PWild)) PWild) (EVar "None"))
(DTypeSig false "solvedUses" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Obligation") (TyApp (TyCon "List") (TyCon "SolvedUse")))))
(DFunDef false "solvedUses" ((PVar "mctx") (PVar "o")) (EMatch (EFieldAccess (EVar "o") "oPayload") (arm (PCon "GPSite" (PVar "name") (PVar "m") (PCon "SKArg" PWild (PVar "full") (PVar "omitted"))) () (EListLit (EApp (EApp (EApp (EVar "methodUse") (EVar "mctx")) (EVar "o")) (EApp (EApp (EApp (EApp (EApp (EVar "occurrenceGoal") (EVar "mctx")) (EVar "name")) (EVar "m")) (EVar "full")) (EVar "omitted"))))) (arm (PCon "GPSite" (PVar "name") (PVar "m") (PCon "SKReturn" PWild (PVar "full"))) () (EListLit (EApp (EApp (EApp (EVar "methodUse") (EVar "mctx")) (EVar "o")) (EApp (EApp (EApp (EApp (EApp (EVar "occurrenceGoal") (EVar "mctx")) (EVar "name")) (EVar "m")) (EVar "full")) (EListLit))))) (arm (PCon "GPSite" (PVar "name") (PVar "m") (PCon "SKExactReturn" PWild (PVar "request"))) () (EListLit (EApp (EApp (EApp (EVar "methodUse") (EVar "mctx")) (EVar "o")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "exactReturnGoal") (EVar "mctx")) (EVar "name")) (EVar "m")) (EVar "request")))))) (arm (PCon "GPSite" (PVar "name") PWild (PCon "SKAdmittedReturn" (PVar "iface") PWild (PVar "full"))) () (EListLit (EApp (EApp (EApp (EVar "methodUse") (EVar "mctx")) (EVar "o")) (EApp (EApp (EApp (EApp (EVar "admittedGoal") (EVar "mctx")) (EVar "name")) (EFieldAccess (EVar "iface") "value")) (EVar "full"))))) (arm (PCon "GPSite" (PVar "name") PWild (PCon "SKNumReturn" (PVar "predicate") PWild)) () (EListLit (EApp (EApp (EApp (EApp (EApp (EApp (EVar "siteUse") (EVar "o")) (EApp (EApp (EApp (EVar "option") (EVar "Unplaced")) (EVar "AtToken")) (EFieldAccess (EVar "o") "oLoc"))) (EVar "LiteralUse")) (EApp (EVar "Some") (EVar "name"))) (EApp (EVar "Some") (EApp (EVar "predicateGoal") (EVar "predicate")))) (EVar "None")))) (arm (PCon "GPSite" (PVar "method") (PVar "m") (PAs "site" (PCon "SKPredicateOp" (PVar "predicate")))) () (EBlock (DoLet false false (PVar "builtin") (EApp (EApp (EApp (EApp (EVar "builtinOperandHead") (EApp (EVar "isBinopGoal") (EFieldAccess (EVar "o") "oKind"))) (EVar "site")) (EVar "method")) (EVar "m"))) (DoExpr (EListLit (EApp (EApp (EApp (EApp (EApp (EApp (EVar "siteUse") (EVar "o")) (EApp (EApp (EVar "operatorPlace") (EVar "mctx")) (EVar "o"))) (EApp (EVar "OperatorUse") (EVar "method"))) (EApp (EVar "Some") (EVar "method"))) (EApp (EVar "Some") (EApp (EVar "predicateGoal") (EVar "predicate")))) (EVar "builtin")))))) (arm (PCon "GPSite" (PVar "method") (PVar "m") (PAs "site" (PCon "SKOp"))) () (EBlock (DoLet false false (PVar "iface") (EApp (EApp (EVar "map") (EApp (EVar "builtinIfaceRef") (EFieldAccess (EVar "mctx") "mcGraph"))) (EApp (EVar "builtinClassOfMethod") (EVar "method")))) (DoLet false false (PVar "builtin") (EApp (EApp (EApp (EApp (EVar "builtinOperandHead") (EApp (EVar "isBinopGoal") (EFieldAccess (EVar "o") "oKind"))) (EVar "site")) (EVar "method")) (EVar "m"))) (DoExpr (EListLit (EApp (EApp (EApp (EApp (EApp (EApp (EVar "siteUse") (EVar "o")) (EApp (EApp (EVar "operatorPlace") (EVar "mctx")) (EVar "o"))) (EApp (EVar "OperatorUse") (EVar "method"))) (EApp (EVar "Some") (EVar "method"))) (EApp (EApp (EVar "map") (ELam ((PVar "i")) (EApp (EApp (EVar "PosedGoal") (EVar "i")) (EListLit (EVar "m"))))) (EVar "iface"))) (EVar "builtin")))))) (arm (PCon "GPArith" (PVar "m")) () (EListLit (EApp (EApp (EApp (EApp (EApp (EApp (EVar "siteUse") (EVar "o")) (EApp (EApp (EVar "operatorPlace") (EVar "mctx")) (EVar "o"))) (EVar "ArithmeticUse")) (EVar "None")) (EVar "None")) (EApp (EVar "arithmeticTag") (EVar "m"))))) (arm (PCon "GPDictApp" (PVar "app")) () (EApp (EApp (EApp (EApp (EVar "slotUses") (EApp (EApp (EVar "placeOfName") (EFieldAccess (EVar "app") "pdaCallee")) (EFieldAccess (EVar "app") "pdaAt"))) (EApp (EVar "CallConstraint") (EApp (EVar "writtenName") (EFieldAccess (EVar "app") "pdaCallee")))) (EApp (EApp (EApp (EVar "dictAppGoals") (EFieldAccess (EVar "app") "pdaMonos")) (EFieldAccess (EVar "app") "pdaIfaces")) (EFieldAccess (EVar "app") "pdaArgVecs"))) (EApp (EVar "solvedRoutes") (EFieldAccess (EVar "o") "oDest")))) (arm (PCon "GPRecDictApp" (PCon "RecDictApp" PWild (PVar "callee") PWild PWild PWild PWild)) () (EApp (EApp (EApp (EApp (EVar "slotUses") (EVar "Unplaced")) (EApp (EVar "CallConstraint") (EApp (EVar "writtenName") (EVar "callee")))) (EApp (EApp (EVar "map") (EVar "slotGoal")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "lookupPredicateSlots") (EVar "callee")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "funPredicateSlotsIdxRef") "value"))))) (EApp (EVar "solvedRoutes") (EFieldAccess (EVar "o") "oDest")))) (arm (PCon "GPMethodDict" (PVar "pmd")) () (EMatch (EFieldAccess (EVar "pmd") "pmdSlots") (arm (PList) () (EListLit)) (arm (PVar "slots") () (EBlock (DoLet false false (PVar "cell") (EApp (EApp (EVar "methodCellOf") (EFieldAccess (EVar "mctx") "mcGraph")) (EFieldAccess (EVar "o") "oNode"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "slotUses") (EApp (EApp (EVar "placeOfName") (EFieldAccess (EFieldAccess (EVar "cell") "ecName") "value")) (EFieldAccess (EFieldAccess (EVar "cell") "ecLoc") "value"))) (EApp (EVar "MethodConstraint") (EApp (EVar "writtenName") (EFieldAccess (EFieldAccess (EVar "cell") "ecName") "value")))) (EApp (EApp (EVar "map") (EVar "slotGoal")) (EVar "slots"))) (EApp (EVar "solvedRoutes") (EFieldAccess (EVar "o") "oDest"))))))))))
(DTypeSig false "occurrenceGoal" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "Option") (TyCon "PosedGoal"))))))))
(DFunDef false "occurrenceGoal" ((PVar "mctx") (PVar "name") (PVar "m") (PVar "full") (PVar "omitted")) (EBlock (DoLet false false (PVar "args") (EApp (EApp (EApp (EApp (EApp (EVar "occurrenceVector") (EVar "mctx")) (EVar "name")) (EVar "m")) (EVar "full")) (EVar "omitted"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "iface")) (EApp (EApp (EVar "PosedGoal") (EVar "iface")) (EVar "args")))) (EApp (EApp (EVar "methodIfaceHere") (EVar "mctx")) (EVar "name"))))))
(DTypeSig false "isBinopGoal" (TyFun (TyCon "GoalKind") (TyCon "Bool")))
(DFunDef false "isBinopGoal" ((PCon "GKBinopSite")) (EVar "True"))
(DFunDef false "isBinopGoal" (PWild) (EVar "False"))
(DTypeSig false "methodUse" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Obligation") (TyFun (TyApp (TyCon "Option") (TyCon "PosedGoal")) (TyCon "SolvedUse")))))
(DFunDef false "methodUse" ((PVar "mctx") (PVar "o") (PVar "goal")) (EBlock (DoLet false false (PVar "cell") (EApp (EApp (EVar "methodCellOf") (EFieldAccess (EVar "mctx") "mcGraph")) (EFieldAccess (EVar "o") "oNode"))) (DoExpr (ERecordCreate "SolvedUse" ((fa "suUse" (EApp (EVar "MethodUse") (EApp (EVar "writtenName") (EFieldAccess (EFieldAccess (EVar "cell") "ecName") "value")))) (fa "suPlace" (EApp (EApp (EVar "placeOfName") (EFieldAccess (EFieldAccess (EVar "cell") "ecName") "value")) (EFieldAccess (EFieldAccess (EVar "cell") "ecLoc") "value"))) (fa "suGoal" (EVar "goal")) (fa "suRoute" (EMatch (EFieldAccess (EFieldAccess (EVar "cell") "ecTag") "value") (arm (PCon "RKey" PWild (PVar "word") (PVar "reqs") (PVar "sups")) () (EApp (EApp (EApp (EVar "instanceRoute") (EVar "word")) (EBinOp "++" (EVar "reqs") (EFieldAccess (EFieldAccess (EVar "cell") "ecImpl") "value"))) (EVar "sups"))) (arm (PVar "route") () (EVar "route")))) (fa "suBuiltin" (EVar "None")) (fa "suMethod" (EApp (EVar "Some") (EFieldAccess (EFieldAccess (EVar "cell") "ecName") "value"))))))))
(DTypeSig false "writtenName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "writtenName" ((PVar "name")) (EApp (EApp (EVar "optionOr") (EVar "name")) (EApp (EApp (EVar "stripPrefix") (EApp (EVar "preludeQualified") (ELit (LString "")))) (EVar "name"))))
(DTypeSig false "placeOfName" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "SitePlace"))))
(DFunDef false "placeOfName" ((PVar "name") (PVar "at")) (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "stripPrefix") (EApp (EVar "preludeQualified") (ELit (LString "")))) (EVar "name"))) (EApp (EVar "InNotation") (EVar "at")) (EApp (EApp (EApp (EVar "option") (EVar "Unplaced")) (EVar "AtToken")) (EVar "at"))))
(DTypeSig false "operatorPlace" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Obligation") (TyCon "SitePlace"))))
(DFunDef false "operatorPlace" ((PVar "mctx") (PVar "o")) (EMatch (EApp (EApp (EVar "siteCellOf") (EFieldAccess (EVar "mctx") "mcGraph")) (EFieldAccess (EVar "o") "oNode")) (arm (PCon "OpSite" PWild (PVar "at")) ((GBool (EApp (EVar "not") (EApp (EVar "isNoLoc") (EVar "at"))))) (EApp (EVar "AtToken") (EVar "at"))) (arm PWild () (EApp (EVar "InNotation") (EFieldAccess (EVar "o") "oLoc")))))
(DTypeSig false "siteUse" (TyFun (TyCon "Obligation") (TyFun (TyCon "SitePlace") (TyFun (TyCon "SiteUse") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "PosedGoal")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "SolvedUse"))))))))
(DFunDef false "siteUse" ((PVar "o") (PVar "place") (PVar "use") (PVar "method") (PVar "goal") (PVar "builtin")) (ERecordCreate "SolvedUse" ((fa "suUse" (EVar "use")) (fa "suPlace" (EVar "place")) (fa "suGoal" (EVar "goal")) (fa "suRoute" (EMatch (EFieldAccess (EVar "o") "oDest") (arm (PCon "EvRoute" (PVar "r")) () (EFieldAccess (EVar "r") "value")) (arm (PCon "EvRoutes" PWild) () (EVar "RNone")))) (fa "suBuiltin" (EVar "builtin")) (fa "suMethod" (EVar "method")))))
(DTypeSig false "slotUses" (TyFun (TyCon "SitePlace") (TyFun (TyFun (TyCon "Int") (TyCon "SiteUse")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "PosedGoal"))) (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyApp (TyCon "List") (TyCon "SolvedUse")))))))
(DFunDef false "slotUses" ((PVar "place") (PVar "useAt") (PVar "goals") (PVar "routes")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "slot") (PTuple (PVar "goal") (PVar "route")))) (ERecordCreate "SolvedUse" ((fa "suUse" (EApp (EVar "useAt") (EVar "slot"))) (fa "suPlace" (EVar "place")) (fa "suGoal" (EVar "goal")) (fa "suRoute" (EVar "route")) (fa "suBuiltin" (EVar "None")) (fa "suMethod" (EVar "None")))))) (EApp (EVar "indexed") (EApp (EApp (EVar "zip") (EVar "goals")) (EVar "routes")))))
(DTypeSig false "solvedRoutes" (TyFun (TyCon "EvDest") (TyApp (TyCon "List") (TyCon "Route"))))
(DFunDef false "solvedRoutes" ((PCon "EvRoute" (PVar "r"))) (EListLit (EFieldAccess (EVar "r") "value")))
(DFunDef false "solvedRoutes" ((PCon "EvRoutes" (PVar "rs"))) (EFieldAccess (EVar "rs") "value"))
(DTypeSig false "predicateGoal" (TyFun (TyCon "ClassPredicate") (TyCon "PosedGoal")))
(DFunDef false "predicateGoal" ((PVar "predicate")) (EApp (EApp (EVar "PosedGoal") (EFieldAccess (EVar "predicate") "predicateInterface")) (EFieldAccess (EVar "predicate") "predicateArguments")))
(DTypeSig false "exactReturnGoal" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyFun (TyCon "MethodReturnRequest") (TyCon "PosedGoal"))))))
(DFunDef false "exactReturnGoal" ((PVar "mctx") (PVar "name") (PVar "m") (PVar "request")) (EMatch (EFieldAccess (EFieldAccess (EVar "request") "mrrResolution") "value") (arm (PCon "Some" (PVar "resolution")) () (EApp (EVar "predicateGoal") (EFieldAccess (EFieldAccess (EVar "resolution") "mrrWanted") "predicate"))) (arm (PCon "None") () (EApp (EApp (EVar "PosedGoal") (EFieldAccess (EVar "request") "mrrIface")) (EApp (EApp (EApp (EApp (EApp (EVar "occurrenceVector") (EVar "mctx")) (EVar "name")) (EVar "m")) (EFieldAccess (EVar "request") "mrrOccurrence")) (EListLit))))))
(DTypeSig false "admittedGoal" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "PosedGoal")))))))
(DFunDef false "admittedGoal" ((PVar "mctx") (PVar "name") (PVar "word") (PVar "full")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "find") (ELam ((PVar "i")) (EBinOp "==" (EApp (EApp (EVar "ifaceWordOf") (EFieldAccess (EVar "i") "irOrigin")) (EFieldAccess (EVar "i") "irName")) (EVar "word")))) (EApp (EApp (EVar "methodAdmittedHere") (EVar "mctx")) (EVar "name")))) (ELam ((PVar "iface")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "admittedDeclGoal") (EApp (EApp (EVar "methodVisibleHere") (EVar "mctx")) (EVar "name"))) (EVar "full")) (EVar "iface"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "declared") (PVar "args")) () (EApp (EVar "Some") (EApp (EApp (EVar "PosedGoal") (EVar "declared")) (EVar "args"))))))))))
(DTypeSig false "dictAppGoals" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "IfaceRef")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Mono"))) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "PosedGoal")))))))
(DFunDef false "dictAppGoals" ((PList) PWild PWild) (EListLit))
(DFunDef false "dictAppGoals" ((PCons PWild (PVar "ms")) (PList) (PVar "vecs")) (EBinOp "::" (EVar "None") (EApp (EApp (EApp (EVar "dictAppGoals") (EVar "ms")) (EListLit)) (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EVar "vecs")))))
(DFunDef false "dictAppGoals" ((PCons (PVar "m") (PVar "ms")) (PCons (PVar "iface") (PVar "ifaces")) (PVar "vecs")) (EBlock (DoLet false false (PVar "args") (EMatch (EVar "vecs") (arm (PCons (PVar "v") PWild) ((GBool (EApp (EVar "isNonEmptyL") (EVar "v")))) (EVar "v")) (arm PWild () (EListLit (EVar "m"))))) (DoExpr (EBinOp "::" (EApp (EApp (EVar "namedGoal") (EVar "iface")) (EVar "args")) (EApp (EApp (EApp (EVar "dictAppGoals") (EVar "ms")) (EVar "ifaces")) (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EVar "vecs")))))))
(DTypeSig false "namedGoal" (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "PosedGoal")))))
(DFunDef false "namedGoal" ((PVar "iface") (PVar "args")) (EIf (EBinOp "==" (EFieldAccess (EVar "iface") "irName") (ELit (LString ""))) (EVar "None") (EApp (EVar "Some") (EApp (EApp (EVar "PosedGoal") (EVar "iface")) (EVar "args")))))
(DTypeSig false "slotGoal" (TyFun (TyCon "PredicateSlot") (TyApp (TyCon "Option") (TyCon "PosedGoal"))))
(DFunDef false "slotGoal" ((PVar "slot")) (EMatch (EApp (EVar "givenGoal") (EVar "slot")) (arm (PCon "PosedGoal" (PVar "iface") (PVar "args")) () (EApp (EApp (EVar "namedGoal") (EVar "iface")) (EVar "args")))))
(DTypeSig false "evidenceAt" (TyFun (TyCon "Reader") (TyFun (TyCon "SolvedUse") (TyCon "Evidence"))))
(DFunDef false "evidenceAt" ((PVar "rd") (PVar "use")) (EMatch (ETuple (EFieldAccess (EVar "use") "suRoute") (EFieldAccess (EVar "use") "suBuiltin") (EFieldAccess (EVar "use") "suGoal")) (arm (PTuple (PCon "RNone") (PCon "Some" (PVar "head")) PWild) () (EApp (EVar "BuiltIn") (EVar "head"))) (arm (PTuple (PCon "RNone") (PCon "None") (PCon "None")) () (EApp (EVar "NoEvidence") (EVar "UndecidedInterface"))) (arm (PTuple (PVar "route") PWild (PCon "None")) () (EApp (EApp (EVar "givenEvidence") (EVar "rd")) (EVar "route"))) (arm (PTuple (PVar "route") PWild (PCon "Some" (PVar "goal"))) () (EApp (EApp (EApp (EVar "routeEvidence") (EVar "rd")) (EVar "goal")) (EVar "route")))))
(DTypeSig false "routeEvidence" (TyFun (TyCon "Reader") (TyFun (TyCon "PosedGoal") (TyFun (TyCon "Route") (TyCon "Evidence")))))
(DFunDef false "routeEvidence" ((PVar "rd") (PVar "goal") (PCon "RNone")) (EApp (EVar "NoEvidence") (EApp (EApp (EVar "missingReason") (EVar "rd")) (EVar "goal"))))
(DFunDef false "routeEvidence" (PWild PWild (PCon "RScalar" (PVar "head"))) (EApp (EVar "BuiltIn") (EVar "head")))
(DFunDef false "routeEvidence" ((PVar "rd") PWild (PAs "route" (POr (PCon "RDict" PWild) (PCon "RDictFwd" PWild) (PCon "RProj" PWild PWild)))) (EApp (EApp (EVar "givenEvidence") (EVar "rd")) (EVar "route")))
(DFunDef false "routeEvidence" ((PVar "rd") (PVar "goal") (PAs "route" (PCon "RKey" PWild (PVar "word") (PVar "reqs") (PVar "sups")))) (EMatch (ETuple (EApp (EApp (EVar "omLookup") (EVar "word")) (EFieldAccess (EFieldAccess (EVar "rd") "rdRecorder") "rcRows")) (EApp (EApp (EVar "ambiguity") (EVar "rd")) (EVar "goal"))) (arm (PTuple PWild (PCon "Some" (PVar "candidates"))) () (EApp (EVar "NoEvidence") (EApp (EVar "AmbiguousInstances") (EVar "candidates")))) (arm (PTuple (PCon "None") (PCon "None")) () (EApp (EVar "NoEvidence") (EVar "Unexplained"))) (arm (PTuple (PCon "Some" (PVar "row")) (PCon "None")) () (EBlock (DoLet false false (PVar "shown") (EApp (EApp (EApp (EVar "shownBefore") (EVar "rd")) (EVar "goal")) (EVar "route"))) (DoExpr (EApp (EVar "FromInstance") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "instanceFacts") (EVar "rd")) (EVar "goal")) (EVar "row")) (EVar "shown")) (EVar "reqs")) (EVar "sups"))))))))
(DTypeSig false "shownBefore" (TyFun (TyCon "Reader") (TyFun (TyCon "PosedGoal") (TyFun (TyCon "Route") (TyCon "Bool")))))
(DFunDef false "shownBefore" ((PVar "rd") (PVar "goal") (PVar "route")) (EBlock (DoLet false false (PVar "shown") (EApp (EApp (EVar "renderGoal") (EFieldAccess (EVar "rd") "rdNames")) (EVar "goal"))) (DoLet false false (PVar "before") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "routeAnswer") (EFieldAccess (EVar "rd") "rdShown")) (EVar "route")))) (DoExpr (EIf (EApp (EApp (EVar "elem") (EVar "shown")) (EVar "before")) (EVar "True") (EBlock (DoExpr (EApp (EApp (EApp (EVar "noteRoute") (EFieldAccess (EVar "rd") "rdShown")) (EVar "route")) (EBinOp "::" (EVar "shown") (EVar "before")))) (DoExpr (EVar "False")))))))
(DTypeSig false "missingReason" (TyFun (TyCon "Reader") (TyFun (TyCon "PosedGoal") (TyCon "NoEvidenceReason"))))
(DFunDef false "missingReason" ((PVar "rd") (PVar "goal")) (EMatch (EApp (EApp (EVar "ambiguity") (EVar "rd")) (EVar "goal")) (arm (PCon "Some" (PVar "candidates")) () (EApp (EVar "AmbiguousInstances") (EVar "candidates"))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "map") (ELam ((PVar "note")) (EFieldAccess (EVar "note") "snCandidates"))) (EApp (EApp (EVar "selectionFor") (EFieldAccess (EVar "rd") "rdRecorder")) (EVar "goal"))) (arm (PCon "Some" (PList)) () (EVar "NoInstance")) (arm (POr (PCon "Some" PWild) (PCon "None")) () (EVar "NoRoute"))))))
(DTypeSig false "ambiguity" (TyFun (TyCon "Reader") (TyFun (TyCon "PosedGoal") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "ImplFacts"))))))
(DFunDef false "ambiguity" ((PVar "rd") (PVar "goal")) (EMatch (EApp (EApp (EVar "selectionFor") (EFieldAccess (EVar "rd") "rdRecorder")) (EVar "goal")) (arm (PCon "Some" (PVar "note")) ((GBool (EBinOp "&&" (EApp (EVar "isNone") (EFieldAccess (EVar "note") "snChosen")) (EApp (EVar "isNonEmptyL") (EFieldAccess (EVar "note") "snCandidates"))))) (EApp (EVar "Some") (EApp (EApp (EVar "map") (EVar "implFacts")) (EFieldAccess (EVar "note") "snCandidates")))) (arm PWild () (EVar "None"))))
(DTypeSig false "instanceFacts" (TyFun (TyCon "Reader") (TyFun (TyCon "PosedGoal") (TyFun (TyCon "ImplRow") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyCon "InstanceFacts"))))))))
(DFunDef false "instanceFacts" ((PVar "rd") (PAs "goal" (PCon "PosedGoal" PWild (PVar "args"))) (PVar "row") (PVar "shown") (PVar "reqs") (PVar "sups")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EFieldAccess (EVar "rd") "rdRecorder") "rcModule")) (DoLet false false (PCon "ImplRow" PWild PWild (PVar "iface") PWild PWild PWild PWild) (EVar "row")) (DoExpr (ERecordCreate "InstanceFacts" ((fa "insImpl" (EApp (EVar "implFacts") (EVar "row"))) (fa "insCandidates" (EApp (EApp (EApp (EVar "candidatesOf") (EVar "rd")) (EVar "goal")) (EVar "row"))) (fa "insShown" (EVar "shown")) (fa "insRequires" (EIf (EVar "shown") (EListLit) (EApp (EApp (EApp (EVar "premises") (EVar "rd")) (EApp (EApp (EApp (EVar "requiredGoals") (EVar "mctx")) (EVar "args")) (EVar "row"))) (EVar "reqs")))) (fa "insSupers" (EIf (EVar "shown") (EListLit) (EApp (EApp (EApp (EVar "premises") (EVar "rd")) (EApp (EApp (EApp (EVar "superGoals") (EVar "mctx")) (EVar "iface")) (EVar "args"))) (EVar "sups")))))))))
(DTypeSig false "candidatesOf" (TyFun (TyCon "Reader") (TyFun (TyCon "PosedGoal") (TyFun (TyCon "ImplRow") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "ImplFacts")))))))
(DFunDef false "candidatesOf" ((PVar "rd") (PVar "goal") (PVar "row")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "selectionFor") (EFieldAccess (EVar "rd") "rdRecorder")) (EVar "goal"))) (ELam ((PVar "note")) (EApp (EApp (EVar "$core.andThen") (EFieldAccess (EVar "note") "snChosen")) (ELam ((PVar "chosen")) (EIf (EBinOp "==" (EApp (EVar "rowRouteKey") (EVar "chosen")) (EApp (EVar "rowRouteKey") (EVar "row"))) (EApp (EVar "Some") (EApp (EApp (EVar "map") (EVar "implFacts")) (EFieldAccess (EVar "note") "snCandidates"))) (EVar "None")))))))
(DTypeSig false "givenEvidence" (TyFun (TyCon "Reader") (TyFun (TyCon "Route") (TyCon "Evidence"))))
(DFunDef false "givenEvidence" ((PVar "rd") (PVar "route")) (EBlock (DoLet false false (PVar "found") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "givenPath") (EVar "route"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "name") (PVar "path")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "givenAt") (EVar "rd")) (EVar "name"))) (ELam ((PVar "entry")) (ELet false (PVar "predicate") (EApp (EVar "givenGoal") (EFieldAccess (EVar "entry") "geSlot")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "superPath") (EFieldAccess (EFieldAccess (EVar "rd") "rdRecorder") "rcModule")) (EVar "predicate")) (EVar "path"))) (ELam ((PVar "supers")) (EApp (EVar "Some") (EApp (EApp (EVar "FromGiven") (EApp (EApp (EApp (EVar "givenFacts") (EVar "rd")) (EVar "entry")) (EVar "predicate"))) (EVar "supers"))))))))))))) (DoExpr (EApp (EApp (EVar "optionOr") (EApp (EVar "NoEvidence") (EVar "Unexplained"))) (EVar "found")))))
(DTypeSig false "givenPath" (TyFun (TyCon "Route") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "givenPath" ((POr (PCon "RDict" (PVar "name")) (PCon "RDictFwd" (PVar "name")))) (EApp (EVar "Some") (ETuple (EVar "name") (EListLit))))
(DFunDef false "givenPath" ((PCon "RProj" (PVar "base") (PVar "path"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "givenPath") (EVar "base"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "name") (PVar "inner")) () (EApp (EVar "Some") (ETuple (EVar "name") (EBinOp "++" (EVar "inner") (EVar "path")))))))))
(DFunDef false "givenPath" ((POr (PCon "RKey" PWild PWild PWild PWild) (PCon "RScalar" PWild) (PCon "RNone"))) (EVar "None"))
(DTypeSig false "givenAt" (TyFun (TyCon "Reader") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "GivenEntry")))))
(DFunDef false "givenAt" ((PVar "rd") (PVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EFieldAccess (EVar "rd") "rdRecorder") "rcGivens"))) (ELam ((PVar "entries")) (ELet false (PVar "store") (EApp (EApp (EVar "currentScopeStore") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "rd") "rdRecorder") "rcModule") "mcGraph")) (ELit LUnit)) (EApp (EApp (EVar "findMap") (ELam ((PVar "scope")) (EApp (EApp (EVar "find") (ELam ((PVar "entry")) (EApp (EApp (EVar "Scopes.visibleOnChain") (EListLit (EVar "scope"))) (EApp (EVar "Scopes.binderScope") (EFieldAccess (EVar "entry") "geBinder"))))) (EVar "entries")))) (EApp (EApp (EVar "Scopes.visibleChain") (EVar "store")) (EFieldAccess (EVar "rd") "rdScope")))))))
(DTypeSig false "givenGoal" (TyFun (TyCon "PredicateSlot") (TyCon "PosedGoal")))
(DFunDef false "givenGoal" ((PVar "slot")) (EMatch (EFieldAccess (EVar "slot") "psArgs") (arm (PCon "PSArgsKnown" (PVar "args")) () (EApp (EApp (EVar "PosedGoal") (EFieldAccess (EVar "slot") "psIface")) (EVar "args"))) (arm (PCon "PSArgsUnknown") () (EApp (EApp (EVar "PosedGoal") (EFieldAccess (EVar "slot") "psIface")) (EListLit)))))
(DTypeSig false "superPath" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "PosedGoal") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "InterfaceId")))))))
(DFunDef false "superPath" (PWild PWild (PList)) (EApp (EVar "Some") (EListLit)))
(DFunDef false "superPath" ((PVar "mctx") (PCon "PosedGoal" (PVar "iface") (PVar "args")) (PCons (PVar "step") (PVar "path"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "get") (EVar "step")) (EApp (EApp (EApp (EVar "superGoals") (EVar "mctx")) (EVar "iface")) (EVar "args")))) (ELam ((PVar "next")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "superPath") (EVar "mctx")) (EVar "next")) (EVar "path"))) (ELam ((PVar "rest")) (ELet false (PCon "PosedGoal" (PVar "superIface") PWild) (EVar "next") (EApp (EVar "Some") (EBinOp "::" (EApp (EVar "interfaceId") (EVar "superIface")) (EVar "rest")))))))))
(DTypeSig false "givenFacts" (TyFun (TyCon "Reader") (TyFun (TyCon "GivenEntry") (TyFun (TyCon "PosedGoal") (TyCon "GivenFacts")))))
(DFunDef false "givenFacts" ((PVar "rd") (PVar "entry") (PVar "predicate")) (EBlock (DoLet false false (PVar "rc") (EFieldAccess (EVar "rd") "rdRecorder")) (DoLet false false (PVar "owner") (EApp (EApp (EVar "ownerAt") (EVar "rc")) (EApp (EVar "Scopes.binderScope") (EFieldAccess (EVar "entry") "geBinder")))) (DoLet false false (PVar "position") (EApp (EVar "binderPosition") (EFieldAccess (EVar "entry") "geBinder"))) (DoExpr (ERecordCreate "GivenFacts" ((fa "givenOwner" (EVar "owner")) (fa "givenPredicate" (EApp (EApp (EVar "renderGoal") (EFieldAccess (EVar "rd") "rdNames")) (EVar "predicate"))) (fa "givenPosition" (EIf (EBinOp "==" (EVar "position") (EVar "defaultReceiverOrdinal")) (EVar "None") (EApp (EVar "Some") (EVar "position")))) (fa "givenDeclared" (EApp (EApp (EVar "declaredBy") (EVar "rc")) (EVar "owner"))))))))
(DTypeSig false "declaredBy" (TyFun (TyCon "Recorder") (TyFun (TyCon "Owner") (TyCon "Bool"))))
(DFunDef false "declaredBy" ((PVar "rc") (PCon "InBinding" (PVar "name"))) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EFieldAccess (EVar "rc") "rcInferred"))))
(DFunDef false "declaredBy" (PWild (PCon "InLocal" PWild)) (EVar "False"))
(DFunDef false "declaredBy" (PWild (POr (PCon "InImplMethod" PWild PWild) (PCon "InDefaultBody" PWild PWild) (PCon "InModule") (PCon "InProp" PWild) (PCon "InTest" PWild))) (EVar "True"))
(DTypeSig false "superGoals" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "PosedGoal"))))))
(DFunDef false "superGoals" ((PVar "mctx") (PVar "iface") (PVar "args")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "superIface") (PVar "superArgs"))) (EApp (EApp (EVar "PosedGoal") (EVar "superIface")) (EApp (EApp (EVar "optionOr") (EListLit)) (EVar "superArgs"))))) (EApp (EApp (EApp (EVar "directSuperGoals") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "iface")) (EVar "args"))))
(DTypeSig false "premises" (TyFun (TyCon "Reader") (TyFun (TyApp (TyCon "List") (TyCon "PosedGoal")) (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyApp (TyCon "List") (TyCon "Premise"))))))
(DFunDef false "premises" ((PVar "rd") (PVar "goals0") (PVar "routes0")) (ELetGroup ((lgb "go" (clause ((PList) PWild) (EListLit)) (clause ((PCons (PVar "goal") (PVar "goals")) (PList)) (EBinOp "::" (EApp (EApp (EVar "Premise") (EApp (EApp (EVar "renderGoal") (EFieldAccess (EVar "rd") "rdNames")) (EVar "goal"))) (EApp (EVar "NoEvidence") (EVar "NotCarried"))) (EApp (EApp (EVar "go") (EVar "goals")) (EListLit)))) (clause ((PCons (PVar "goal") (PVar "goals")) (PCons (PVar "route") (PVar "routes"))) (EBinOp "::" (EApp (EApp (EVar "Premise") (EApp (EApp (EVar "renderGoal") (EFieldAccess (EVar "rd") "rdNames")) (EVar "goal"))) (EApp (EApp (EApp (EVar "routeEvidence") (EVar "rd")) (EVar "goal")) (EVar "route"))) (EApp (EApp (EVar "go") (EVar "goals")) (EVar "routes")))))) (EApp (EApp (EVar "go") (EVar "goals0")) (EVar "routes0"))))
(DTypeSig false "requiredGoals" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ImplRow") (TyApp (TyCon "List") (TyCon "PosedGoal"))))))
(DFunDef false "requiredGoals" ((PVar "mctx") (PVar "args") (PAs "row" (PCon "ImplRow" PWild PWild PWild PWild (PVar "written") PWild PWild))) (EMatch (EApp (EApp (EApp (EVar "selectedRowReqMatch") (EVar "mctx")) (EVar "args")) (EVar "row")) (arm (PCon "Some" (PTuple (PVar "subst") (PVar "reqs"))) () (EApp (EApp (EVar "map") (ELam ((PVar "req")) (EMatch (EApp (EApp (EApp (EVar "reqToObligation") (EVar "mctx")) (EVar "subst")) (EVar "req")) (arm (PTuple (PVar "iface") (PVar "reqArgs")) () (EApp (EApp (EVar "PosedGoal") (EVar "iface")) (EVar "reqArgs")))))) (EVar "reqs"))) (arm (PCon "None") () (EApp (EApp (EVar "map") (ELam ((PVar "req")) (EApp (EApp (EVar "PosedGoal") (EApp (EVar "requireInterface") (EVar "req"))) (EListLit)))) (EVar "written")))))
(DTypeSig false "requireInterface" (TyFun (TyCon "Require") (TyCon "IfaceRef")))
(DFunDef false "requireInterface" ((PRec "Require" ((rf "requireHead" (PVar "name")) (rf "requireOrigin" (PVar "origin"))) true)) (ERecordCreate "IfaceRef" ((fa "irName" (EVar "name")) (fa "irOrigin" (EVar "origin")))))
(DTypeSig false "renderGoal" (TyFun (TyCon "VarNames") (TyFun (TyCon "PosedGoal") (TyCon "Goal"))))
(DFunDef false "renderGoal" ((PCon "VarNames" (PVar "seen") (PVar "count")) (PCon "PosedGoal" (PVar "iface") (PVar "args"))) (ERecordCreate "Goal" ((fa "goalInterface" (EApp (EVar "interfaceId") (EVar "iface"))) (fa "goalArgs" (EApp (EApp (EVar "map") (EApp (EApp (EApp (EVar "ppGo") (EVar "seen")) (EVar "count")) (ELit (LInt 3)))) (EVar "args"))) (fa "goalOpen" (EApp (EApp (EVar "any") (ELam ((PVar "arg")) (EApp (EVar "isNonEmptyL") (EApp (EVar "monoUnboundIds") (EVar "arg"))))) (EVar "args"))) (fa "goalTypes" (EApp (EVar "unique") (EApp (EApp (EVar "flatMap") (EVar "declaredTypes")) (EVar "args")))))))
(DTypeSig false "declaredTypes" (TyFun (TyCon "Mono") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "declaredTypes" ((PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TCon" (PVar "name") (PCon "OriginModule" (PVar "m"))) () (EListLit (ETuple (EVar "name") (EVar "m")))) (arm (POr (PCon "TApp" (PVar "a") (PVar "b")) (PCon "TFun" (PVar "a") PWild (PVar "b"))) () (EBinOp "++" (EApp (EVar "declaredTypes") (EVar "a")) (EApp (EVar "declaredTypes") (EVar "b")))) (arm (PCon "TQual" (PVar "a") PWild) () (EApp (EVar "declaredTypes") (EVar "a"))) (arm (POr (PCon "TCon" PWild PWild) (PCon "TVar" PWild) (PCon "TRigid" PWild) (PCon "TEff" PWild) (PCon "TAuth" PWild)) () (EListLit))))
(DTypeSig false "interfaceId" (TyFun (TyCon "IfaceRef") (TyCon "InterfaceId")))
(DFunDef false "interfaceId" ((PVar "iface")) (ERecordCreate "InterfaceId" ((fa "interfaceModule" (EMatch (EFieldAccess (EVar "iface") "irOrigin") (arm (PCon "OriginModule" (PVar "m")) () (EApp (EVar "Some") (EVar "m"))) (arm (POr (PCon "OriginBuiltin") (PCon "OriginUnresolved")) () (EVar "None")))) (fa "interfaceName" (EFieldAccess (EVar "iface") "irName")))))
(DTypeSig false "implFacts" (TyFun (TyCon "ImplRow") (TyCon "ImplFacts")))
(DFunDef false "implFacts" ((PAs "row" (PCon "ImplRow" PWild (PCon "InstRef" (PVar "mid") PWild PWild) (PVar "iface") (PVar "heads") (PVar "reqs") PWild (PVar "source")))) (ERecordCreate "ImplFacts" ((fa "implId" (EApp (EVar "rowRouteKey") (EVar "row"))) (fa "implModule" (EVar "mid")) (fa "implHead" (EApp (EApp (EVar "headOf") (EVar "iface")) (EVar "heads"))) (fa "implRequires" (EApp (EApp (EVar "map") (EVar "requireText")) (EVar "reqs"))) (fa "implSource" (EVar "source")))))
(DTypeSig false "headOf" (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "String"))))
(DFunDef false "headOf" ((PVar "iface") (PVar "heads")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "iface") "irName"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString " "))) (EApp (EApp (EVar "map") (EVar "ppTyAtom")) (EVar "heads"))))) (ELit (LString ""))))
(DTypeSig false "requireText" (TyFun (TyCon "Require") (TyCon "String")))
(DFunDef false "requireText" ((PRec "Require" ((rf "requireHead" (PVar "name")) (rf "requireArgs" (PVar "args"))) true)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString " "))) (EApp (EApp (EVar "map") (EVar "ppTyAtom")) (EVar "args"))))) (ELit (LString ""))))
(DTypeSig false "ownerAt" (TyFun (TyCon "Recorder") (TyFun (TyCon "ScopeId") (TyCon "Owner"))))
(DFunDef false "ownerAt" ((PVar "rc") (PVar "scope")) (EBlock (DoLet false false (PVar "frame") (EApp (EApp (EVar "Scopes.scopeFrame") (EApp (EApp (EVar "currentScopeStore") (EFieldAccess (EFieldAccess (EVar "rc") "rcModule") "mcGraph")) (ELit LUnit))) (EVar "scope"))) (DoExpr (EMatch (EFieldAccess (EVar "frame") "sfOwner") (arm (PCon "AnnotationOwner") () (EApp (EApp (EApp (EVar "option") (EVar "InModule")) (EApp (EVar "ownerAt") (EVar "rc"))) (EFieldAccess (EVar "frame") "sfParent"))) (arm (PCon "ModuleOwner") () (EVar "InModule")) (arm (PCon "BindingOwner" (PVar "name")) () (EApp (EVar "InBinding") (EVar "name"))) (arm (PCon "ImplMethodOwner" (PVar "iface") (PVar "name")) () (EApp (EApp (EVar "InImplMethod") (EApp (EApp (EApp (EVar "implHeadAt") (EVar "rc")) (EVar "scope")) (EVar "iface"))) (EVar "name"))) (arm (PCon "LocalBindingOwner" (PVar "name")) () (EApp (EVar "InLocal") (EApp (EVar "localSourceName") (EVar "name")))) (arm (PCon "DefaultBodyOwner" (PVar "owner")) () (EApp (EApp (EVar "InDefaultBody") (EApp (EVar "interfaceId") (EFieldAccess (EVar "owner") "dbiIface"))) (EFieldAccess (EVar "owner") "dbiMethod"))) (arm (PCon "PropOwner" (PVar "name")) () (EApp (EVar "InProp") (EVar "name"))) (arm (PCon "TestOwner" (PVar "name")) () (EApp (EVar "InTest") (EVar "name")))))))
(DTypeSig false "implHeadAt" (TyFun (TyCon "Recorder") (TyFun (TyCon "ScopeId") (TyFun (TyCon "IfaceRef") (TyCon "ImplHead")))))
(DFunDef false "implHeadAt" ((PVar "rc") (PVar "scope") (PVar "iface")) (EBlock (DoLet false false (PVar "written") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "IntMap.get") (EApp (EVar "Scopes.scopeOrdinal") (EVar "scope"))) (EFieldAccess (EVar "rc") "rcDeclarations"))) (ELam ((PVar "note")) (EFieldAccess (EVar "note") "dnImpl")))) (DoLet false false (PTuple (PVar "text") (PVar "source")) (EMatch (EVar "written") (arm (PCon "Some" (PTuple (PVar "heads") (PVar "source"))) () (ETuple (EApp (EApp (EVar "headOf") (EVar "iface")) (EVar "heads")) (EVar "source"))) (arm (PCon "None") () (ETuple (EFieldAccess (EVar "iface") "irName") (EApp (EVar "WrittenImpl") (EVar "None")))))) (DoExpr (ERecordCreate "ImplHead" ((fa "headInterface" (EApp (EVar "interfaceId") (EVar "iface"))) (fa "headText" (EVar "text")) (fa "headSource" (EVar "source")))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("types" "tc_solve") ((mem "admittedDeclGoal" false) (mem "localSourceName" false) (mem "reqToObligation" false))))
(DUse false (UseGroup ("types" "tc_goals") ((mem "EvCell" true) (mem "EvDest" true) (mem "GoalKind" true) (mem "GoalPayload" true) (mem "MethodReturnRequest" true) (mem "MethodReturnResolution" true) (mem "Obligation" true) (mem "PendingDictApp" true) (mem "PendingMethodDict" true) (mem "RecDictApp" true) (mem "SiteCell" true) (mem "SiteKind" true))))
(DUse false (UseGroup ("types" "tc_types") ((mem "DeclarationNote" true) (mem "DispatchRecorder" false) (mem "DispatchTrace" true) (mem "TraceSink" true) (mem "GraphCtx" true) (mem "GraphRun" true) (mem "ModuleCells" true) (mem "ModuleCtx" true) (mem "SelectionNote" true))))
(DUse false (UseGroup ("types" "tc_slots") ((mem "GivenEntry" true) (mem "GivenProvenance" true) (mem "PredicateSlot" true) (mem "PredicateSlotArgs" true))))
(DUse false (UseGroup ("types" "tc_shadow") ((mem "methodCellOf" false))))
(DUse false (UseGroup ("types" "tc_solve_entail") ((mem "builtinOperandHead" false) (mem "directSuperGoals" false) (mem "occurrenceVector" false) (mem "rowRouteKey" false) (mem "selectedRowReqMatch" false))))
(DUse false (UseGroup ("types" "tc_decl_envs") ((mem "ImplRow" true) (mem "InstRef" true))))
(DUse false (UseGroup ("types" "tc_method_env") ((mem "originMethodName" false))))
(DUse false (UseGroup ("types" "tc_state") ((mem "currentScopeStore" false) (mem "defaultReceiverOrdinal" false) (mem "renderEvidenceBinder" false))))
(DUse false (UseGroup ("types" "tc_mono") ((mem "monoUnboundIds" false) (mem "monoVecSameGiven" false) (mem "selectionArgKey" false) (mem "tyvarId" false))))
(DUse false (UseGroup ("types" "tc_scope") ((mem "methodAdmittedHere" false) (mem "methodIfaceHere" false) (mem "methodVisibleHere" false))))
(DUse false (UseGroup ("types" "tc_impl_env") ((mem "ieRowsAll" false))))
(DUse false (UseGroup ("types" "tc_occurrence") ((mem "siteCellOf" false))))
(DUse false (UseGroup ("types" "tc_env") ((mem "builtinClassOfMethod" false) (mem "builtinIfaceRef" false))))
(DUse false (UseGroup ("types" "tc_solve_givens") ((mem "lookupPredicateSlots" false))))
(DUse false (UseGroup ("frontend" "route") ((mem "instanceRoute" false) (mem "noteRoute" false) (mem "RouteMemo" false) (mem "routeAnswer" false) (mem "routeMemo" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "EvId" true) (mem "ImplSource" true) (mem "Loc" false) (mem "Require" true) (mem "Route" true) (mem "Ty" false) (mem "TyConOrigin" true) (mem "preludeQualified" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "findMap" false) (mem "get" false) (mem "indexed" false) (mem "reverse" false) (mem "sortBy" false) (mem "unique" false) (mem "uniqueBy" false) (mem "zip" false))))
(DUse false (UseAlias ("map") "IntMap"))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseGroup ("string") ((mem "join" false) (mem "stripPrefix" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false) (mem "OrdMap" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false) (mem "isNonEmptyL" false))))
(DUse false (UseGroup ("types" "dispatch_evidence") ((mem "DispatchSite" true) (mem "Evidence" true) (mem "GivenFacts" true) (mem "Goal" true) (mem "ImplFacts" true) (mem "ImplHead" true) (mem "InstanceFacts" true) (mem "InterfaceId" true) (mem "MethodBody" true) (mem "ModuleDispatches" true) (mem "NoEvidenceReason" true) (mem "Owner" true) (mem "Premise" true) (mem "SitePlace" true) (mem "SiteUse" true))))
(DUse false (UseGroup ("types" "evidence") ((mem "EvidenceBinderId" true) (mem "ScopeId" false))))
(DUse false (UseGroup ("types" "expr_loc") ((mem "isNoLoc" false))))
(DUse false (UseGroup ("types" "repr") ((mem "TypeNames" false) (mem "typeNamesOf" false) (mem "IfaceRef" true) (mem "Mono" true) (mem "normalize" false) (mem "ppGo" false) (mem "ppTyAtom" false))))
(DUse false (UseGroup ("types" "route_key") ((mem "ifaceWordOf" false))))
(DUse false (UseGroup ("types" "runtime_ops") ((mem "arithmeticTag" false))))
(DUse false (UseAlias ("types" "scopes") "Scopes"))
(DUse false (UseGroup ("types" "scopes") ((mem "DefaultBodyIdentity" true) (mem "ScopeOwner" true))))
(DUse false (UseGroup ("types" "solver_contract") ((mem "ClassPredicate" true))))
(DData Private "Recorder" () ((variant "Recorder" (ConNamed (field "rcModule" (TyCon "ModuleCtx")) (field "rcRows" (TyApp (TyCon "OrdMap") (TyCon "ImplRow"))) (field "rcGivens" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "GivenEntry")))) (field "rcInferred" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "rcSelections" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "SelectionNote")))) (field "rcDeclarations" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "DeclarationNote"))) (field "rcScopeGivens" (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "GivenEntry"))))))) ())
(DData Private "VarNames" () ((variant "VarNames" (ConPos (TyApp (TyCon "Ref") (TyCon "TypeNames")) (TyApp (TyCon "Ref") (TyCon "Int"))))) ())
(DData Private "Reader" () ((variant "Reader" (ConNamed (field "rdRecorder" (TyCon "Recorder")) (field "rdScope" (TyCon "ScopeId")) (field "rdNames" (TyCon "VarNames")) (field "rdShown" (TyApp (TyCon "RouteMemo") (TyApp (TyCon "List") (TyCon "Goal"))))))) ())
(DData Private "PosedGoal" () ((variant "PosedGoal" (ConPos (TyCon "IfaceRef") (TyApp (TyCon "List") (TyCon "Mono"))))) ())
(DData Private "SolvedUse" () ((variant "SolvedUse" (ConNamed (field "suUse" (TyCon "SiteUse")) (field "suPlace" (TyCon "SitePlace")) (field "suGoal" (TyApp (TyCon "Option") (TyCon "PosedGoal"))) (field "suRoute" (TyCon "Route")) (field "suBuiltin" (TyApp (TyCon "Option") (TyCon "String"))) (field "suMethod" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DTypeSig true "dispatchTrace" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "ModuleDispatches"))) (TyCon "TraceSink")))
(DFunDef false "dispatchTrace" ((PVar "record")) (EBlock (DoLet false false (PVar "declarations") (EApp (EVar "Ref") (EVar "IntMap.empty"))) (DoExpr (ERecordCreate "TraceSink" ((fa "tsAssumptionEnabled" (EVar "False")) (fa "tsAssumptionEntries" (EApp (EVar "Ref") (EListLit))) (fa "tsNumericPredicateEnabled" (EVar "False")) (fa "tsNumericPredicateEntries" (EApp (EVar "Ref") (EListLit))) (fa "tsMethodReturnEnabled" (EVar "False")) (fa "tsMethodReturnEntries" (EApp (EVar "Ref") (EListLit))) (fa "tsDispatch" (EApp (EVar "Some") (ERecordCreate "DispatchTrace" ((fa "dtRecorder" (EApp (EApp (EVar "dispatchRecorder") (EVar "record")) (EVar "declarations"))) (fa "dtSelections" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "dtDeclarations" (EVar "declarations")))))))))))
(DTypeSig false "dispatchRecorder" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "ModuleDispatches"))) (TyFun (TyApp (TyCon "Ref") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "DeclarationNote"))) (TyCon "DispatchRecorder"))))
(DFunDef false "dispatchRecorder" ((PVar "record") (PVar "declarations") (PVar "mctx") (PVar "selections") (PVar "goals")) (EBlock (DoLet false false (PVar "givens") (EApp (EVar "directGivens") (EVar "mctx"))) (DoLet false false (PVar "rc") (ERecordCreate "Recorder" ((fa "rcModule" (EVar "mctx")) (fa "rcRows" (EApp (EVar "rowsByWord") (EVar "mctx"))) (fa "rcGivens" (EApp (EApp (EVar "givensByName") (EVar "mctx")) (EVar "givens"))) (fa "rcInferred" (EApp (EApp (EVar "omFromNames") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "promotedRef") "value")) (EVar "omEmpty"))) (fa "rcSelections" (EApp (EVar "selectionsByGoal") (EVar "selections"))) (fa "rcDeclarations" (EUnOp "!" (EVar "declarations"))) (fa "rcScopeGivens" (EApp (EVar "givensByScope") (EVar "givens")))))) (DoLet false false (PVar "here") (ERecordCreate "ModuleDispatches" ((fa "mdModule" (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value")) (fa "mdSites" (EApp (EApp (EDictApp "flatMap") (EApp (EVar "sitesOf") (EVar "rc"))) (EApp (EVar "reverse") (EVar "goals"))))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "record")) (EBinOp "::" (EVar "here") (EFieldAccess (EVar "record") "value"))))))
(DTypeSig false "rowsByWord" (TyFun (TyCon "ModuleCtx") (TyApp (TyCon "OrdMap") (TyCon "ImplRow"))))
(DFunDef false "rowsByWord" ((PVar "mctx")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "row")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "rowRouteKey") (EVar "row"))) (EVar "row")) (EVar "acc")))) (EVar "omEmpty")) (EApp (EVar "reverse") (EApp (EVar "ieRowsAll") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "bodyImplEnvRef") "value")))))
(DTypeSig false "directGivens" (TyFun (TyCon "ModuleCtx") (TyApp (TyCon "List") (TyCon "GivenEntry"))))
(DFunDef false "directGivens" ((PVar "mctx")) (EBlock (DoLet false false (PVar "store") (EApp (EApp (EVar "currentScopeStore") (EFieldAccess (EVar "mctx") "mcGraph")) (ELit LUnit))) (DoLet false false (PVar "here") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "currentModuleRef") "value")) (DoLet false true (PVar "declaredHere") (ELam ((PVar "entry")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "entry") "geProvenance") (EVar "DirectGiven")) (EBinOp "==" (EFieldAccess (EApp (EApp (EVar "Scopes.scopeFrame") (EVar "store")) (EApp (EVar "Scopes.binderScope") (EFieldAccess (EVar "entry") "geBinder"))) "sfModuleId") (EVar "here"))))) (DoExpr (EApp (EApp (EMethodRef "filter") (EVar "declaredHere")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "g")) (EFieldAccess (EVar "g") "sgAll"))) (EApp (EVar "IntMap.values") (EFieldAccess (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcGraph") "graphRun") "gGiven") "value")))))))
(DTypeSig false "givensByName" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "GivenEntry")) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "GivenEntry"))))))
(DFunDef false "givensByName" ((PVar "mctx") (PVar "entries")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "entry")) (EBlock (DoLet false false (PVar "name") (EApp (EApp (EVar "renderEvidenceBinder") (EFieldAccess (EVar "mctx") "mcGraph")) (EFieldAccess (EVar "entry") "geBinder"))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EBinOp "::" (EVar "entry") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "acc"))))) (EVar "acc")))))) (EVar "omEmpty")) (EVar "entries")))
(DTypeSig false "givensByScope" (TyFun (TyApp (TyCon "List") (TyCon "GivenEntry")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "GivenEntry")))))
(DFunDef false "givensByScope" ((PVar "entries")) (EBlock (DoLet false true (PVar "scopeOf") (ELam ((PVar "entry")) (EApp (EVar "Scopes.scopeOrdinal") (EApp (EVar "Scopes.binderScope") (EFieldAccess (EVar "entry") "geBinder"))))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "entry")) (EBlock (DoLet false false (PVar "scope") (EApp (EVar "scopeOf") (EVar "entry"))) (DoExpr (EApp (EApp (EApp (EVar "IntMap.insert") (EVar "scope")) (EBinOp "::" (EVar "entry") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "IntMap.get") (EVar "scope")) (EVar "acc"))))) (EVar "acc")))))) (EVar "IntMap.empty")) (EApp (EApp (EVar "sortBy") (ELam ((PVar "a") (PVar "b")) (EApp (EApp (EMethodRef "compare") (EApp (EVar "binderPosition") (EFieldAccess (EVar "b") "geBinder"))) (EApp (EVar "binderPosition") (EFieldAccess (EVar "a") "geBinder"))))) (EVar "entries"))))))
(DTypeSig false "binderPosition" (TyFun (TyCon "EvidenceBinderId") (TyCon "Int")))
(DFunDef false "binderPosition" ((PCon "EvidenceBinderId" PWild (PVar "position"))) (EVar "position"))
(DTypeSig false "selectionsByGoal" (TyFun (TyApp (TyCon "List") (TyCon "SelectionNote")) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "SelectionNote")))))
(DFunDef false "selectionsByGoal" ((PVar "notes")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "note")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "goalKey") (EApp (EApp (EVar "PosedGoal") (EFieldAccess (EVar "note") "snIface")) (EFieldAccess (EVar "note") "snArgs")))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EBinOp "::" (EVar "note") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "key")) (EVar "acc"))))) (EVar "acc")))))) (EVar "omEmpty")) (EApp (EVar "reverse") (EVar "notes"))))
(DTypeSig false "goalKey" (TyFun (TyCon "PosedGoal") (TyCon "String")))
(DFunDef false "goalKey" ((PCon "PosedGoal" (PVar "iface") (PVar "args"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "ifaceWordOf") (EFieldAccess (EVar "iface") "irOrigin")) (EFieldAccess (EVar "iface") "irName")))) (ELit (LString "|"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ""))) (EApp (EApp (EMethodRef "map") (EVar "selectionArgKey")) (EVar "args"))))) (ELit (LString ""))))
(DTypeSig false "selectionFor" (TyFun (TyCon "Recorder") (TyFun (TyCon "PosedGoal") (TyApp (TyCon "Option") (TyCon "SelectionNote")))))
(DFunDef false "selectionFor" ((PVar "rc") (PAs "goal" (PCon "PosedGoal" PWild (PVar "args")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EApp (EVar "goalKey") (EVar "goal"))) (EFieldAccess (EVar "rc") "rcSelections"))) (ELam ((PVar "notes")) (EApp (EApp (EDictApp "find") (ELam ((PVar "note")) (EApp (EApp (EVar "monoVecSameGiven") (EFieldAccess (EVar "note") "snArgs")) (EVar "args")))) (EVar "notes")))))
(DTypeSig false "sitesOf" (TyFun (TyCon "Recorder") (TyFun (TyCon "Obligation") (TyApp (TyCon "List") (TyCon "DispatchSite")))))
(DFunDef false "sitesOf" ((PVar "rc") (PVar "o")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "siteOf") (EVar "rc")) (EVar "o"))) (EApp (EApp (EVar "solvedUses") (EFieldAccess (EVar "rc") "rcModule")) (EVar "o"))))
(DTypeSig false "siteOf" (TyFun (TyCon "Recorder") (TyFun (TyCon "Obligation") (TyFun (TyCon "SolvedUse") (TyCon "DispatchSite")))))
(DFunDef false "siteOf" ((PVar "rc") (PVar "o") (PVar "use")) (EBlock (DoLet false false (PCon "EvId" (PVar "mid") (PVar "node")) (EFieldAccess (EVar "o") "oNode")) (DoLet false false (PVar "chain") (EApp (EApp (EVar "Scopes.visibleChain") (EApp (EApp (EVar "currentScopeStore") (EFieldAccess (EFieldAccess (EVar "rc") "rcModule") "mcGraph")) (ELit LUnit))) (EFieldAccess (EVar "o") "oScope"))) (DoLet false false (PVar "notes") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "scope")) (EApp (EApp (EVar "IntMap.get") (EVar "scope")) (EFieldAccess (EVar "rc") "rcDeclarations")))) (EVar "chain"))) (DoLet false false (PVar "names") (EApp (EApp (EApp (EVar "declaredNames") (EVar "rc")) (EVar "chain")) (EVar "notes"))) (DoLet false false (PVar "rd") (ERecordCreate "Reader" ((fa "rdRecorder" (EVar "rc")) (fa "rdScope" (EFieldAccess (EVar "o") "oScope")) (fa "rdNames" (EVar "names")) (fa "rdShown" (EApp (EVar "routeMemo") (ELit LUnit)))))) (DoLet false false (PVar "goal") (EApp (EApp (EMethodRef "map") (EApp (EVar "renderGoal") (EVar "names"))) (EFieldAccess (EVar "use") "suGoal"))) (DoLet false false (PVar "evidence") (EApp (EApp (EVar "evidenceAt") (EVar "rd")) (EVar "use"))) (DoExpr (ERecordCreate "DispatchSite" ((fa "dsModule" (EVar "mid")) (fa "dsNode" (EVar "node")) (fa "dsPlace" (EApp (EApp (EApp (EVar "option") (EFieldAccess (EVar "use") "suPlace")) (ELam ((PVar "at")) (EApp (EApp (EApp (EVar "option") (EVar "Unplaced")) (EVar "AtToken")) (EVar "at")))) (EApp (EVar "derivedFrom") (EVar "notes")))) (fa "dsOwner" (EApp (EApp (EVar "ownerAt") (EVar "rc")) (EFieldAccess (EVar "o") "oScope"))) (fa "dsUse" (EFieldAccess (EVar "use") "suUse")) (fa "dsGoal" (EVar "goal")) (fa "dsEvidence" (EVar "evidence")) (fa "dsBody" (EApp (EApp (EMethodRef "andThen") (EFieldAccess (EVar "use") "suMethod")) (EApp (EApp (EVar "bodyIn") (EVar "rc")) (EVar "evidence")))))))))
(DTypeSig false "declaredNames" (TyFun (TyCon "Recorder") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "DeclarationNote")) (TyCon "VarNames")))))
(DFunDef false "declaredNames" ((PVar "rc") (PVar "chain") (PVar "notes")) (EBlock (DoLet false false (PVar "named") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "note")) (EApp (EApp (EMethodRef "filterMap") (EVar "variableName")) (EFieldAccess (EVar "note") "dnVars")))) (EVar "notes"))) (DoLet false false (PVar "names") (EApp (EApp (EVar "VarNames") (EApp (EVar "Ref") (EApp (EVar "typeNamesOf") (EApp (EApp (EVar "uniqueBy") (ELam ((PVar "a") (PVar "b")) (EBinOp "==" (EApp (EVar "snd") (EVar "a")) (EApp (EVar "snd") (EVar "b"))))) (EVar "named"))))) (EApp (EVar "Ref") (ELit (LInt 0))))) (DoLet false false (PVar "givens") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "scope")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "IntMap.get") (EVar "scope")) (EFieldAccess (EVar "rc") "rcScopeGivens"))))) (EVar "chain"))) (DoLet false false PWild (EApp (EApp (EMethodRef "map") (ELam ((PVar "entry")) (EApp (EApp (EVar "renderGoal") (EVar "names")) (EApp (EVar "givenGoal") (EFieldAccess (EVar "entry") "geSlot"))))) (EVar "givens"))) (DoExpr (EVar "names"))))
(DTypeSig false "variableName" (TyFun (TyTuple (TyCon "String") (TyCon "Mono")) (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "String")))))
(DFunDef false "variableName" ((PTuple (PVar "name") (PVar "var"))) (EMatch (EApp (EVar "normalize") (EVar "var")) (arm (PCon "TVar" (PVar "cell")) () (EApp (EVar "Some") (ETuple (EApp (EVar "tyvarId") (EVar "cell")) (EVar "name")))) (arm PWild () (EVar "None"))))
(DTypeSig false "derivedFrom" (TyFun (TyApp (TyCon "List") (TyCon "DeclarationNote")) (TyApp (TyCon "Option") (TyApp (TyCon "Option") (TyCon "Loc")))))
(DFunDef false "derivedFrom" () (EApp (EVar "findMap") (ELam ((PVar "note")) (EMatch (EFieldAccess (EVar "note") "dnImpl") (arm (PCon "Some" (PTuple PWild (PCon "DerivedImpl" (PVar "at")))) () (EApp (EVar "Some") (EVar "at"))) (arm (POr (PCon "Some" (PTuple PWild (PCon "WrittenImpl" PWild))) (PCon "None")) () (EVar "None"))))))
(DTypeSig false "bodyIn" (TyFun (TyCon "Recorder") (TyFun (TyCon "Evidence") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "MethodBody"))))))
(DFunDef false "bodyIn" ((PVar "rc") (PCon "FromInstance" (PVar "ins")) (PVar "method")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EFieldAccess (EFieldAccess (EVar "ins") "insImpl") "implId")) (EFieldAccess (EVar "rc") "rcRows"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PCon "ImplRow" PWild PWild PWild PWild PWild (PVar "supplied") PWild) () (EIf (EApp (EApp (EVar "contains") (EApp (EApp (EVar "originMethodName") (EFieldAccess (EVar "rc") "rcModule")) (EVar "method"))) (EVar "supplied")) (EApp (EVar "Some") (EVar "SuppliedBody")) (EApp (EVar "Some") (EVar "DefaultBody"))))))))
(DFunDef false "bodyIn" (PWild (POr (PCon "FromGiven" PWild PWild) (PCon "BuiltIn" PWild) (PCon "NoEvidence" PWild)) PWild) (EVar "None"))
(DTypeSig false "solvedUses" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Obligation") (TyApp (TyCon "List") (TyCon "SolvedUse")))))
(DFunDef false "solvedUses" ((PVar "mctx") (PVar "o")) (EMatch (EFieldAccess (EVar "o") "oPayload") (arm (PCon "GPSite" (PVar "name") (PVar "m") (PCon "SKArg" PWild (PVar "full") (PVar "omitted"))) () (EListLit (EApp (EApp (EApp (EVar "methodUse") (EVar "mctx")) (EVar "o")) (EApp (EApp (EApp (EApp (EApp (EVar "occurrenceGoal") (EVar "mctx")) (EVar "name")) (EVar "m")) (EVar "full")) (EVar "omitted"))))) (arm (PCon "GPSite" (PVar "name") (PVar "m") (PCon "SKReturn" PWild (PVar "full"))) () (EListLit (EApp (EApp (EApp (EVar "methodUse") (EVar "mctx")) (EVar "o")) (EApp (EApp (EApp (EApp (EApp (EVar "occurrenceGoal") (EVar "mctx")) (EVar "name")) (EVar "m")) (EVar "full")) (EListLit))))) (arm (PCon "GPSite" (PVar "name") (PVar "m") (PCon "SKExactReturn" PWild (PVar "request"))) () (EListLit (EApp (EApp (EApp (EVar "methodUse") (EVar "mctx")) (EVar "o")) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "exactReturnGoal") (EVar "mctx")) (EVar "name")) (EVar "m")) (EVar "request")))))) (arm (PCon "GPSite" (PVar "name") PWild (PCon "SKAdmittedReturn" (PVar "iface") PWild (PVar "full"))) () (EListLit (EApp (EApp (EApp (EVar "methodUse") (EVar "mctx")) (EVar "o")) (EApp (EApp (EApp (EApp (EVar "admittedGoal") (EVar "mctx")) (EVar "name")) (EFieldAccess (EVar "iface") "value")) (EVar "full"))))) (arm (PCon "GPSite" (PVar "name") PWild (PCon "SKNumReturn" (PVar "predicate") PWild)) () (EListLit (EApp (EApp (EApp (EApp (EApp (EApp (EVar "siteUse") (EVar "o")) (EApp (EApp (EApp (EVar "option") (EVar "Unplaced")) (EVar "AtToken")) (EFieldAccess (EVar "o") "oLoc"))) (EVar "LiteralUse")) (EApp (EVar "Some") (EVar "name"))) (EApp (EVar "Some") (EApp (EVar "predicateGoal") (EVar "predicate")))) (EVar "None")))) (arm (PCon "GPSite" (PVar "method") (PVar "m") (PAs "site" (PCon "SKPredicateOp" (PVar "predicate")))) () (EBlock (DoLet false false (PVar "builtin") (EApp (EApp (EApp (EApp (EVar "builtinOperandHead") (EApp (EVar "isBinopGoal") (EFieldAccess (EVar "o") "oKind"))) (EVar "site")) (EVar "method")) (EVar "m"))) (DoExpr (EListLit (EApp (EApp (EApp (EApp (EApp (EApp (EVar "siteUse") (EVar "o")) (EApp (EApp (EVar "operatorPlace") (EVar "mctx")) (EVar "o"))) (EApp (EVar "OperatorUse") (EVar "method"))) (EApp (EVar "Some") (EVar "method"))) (EApp (EVar "Some") (EApp (EVar "predicateGoal") (EVar "predicate")))) (EVar "builtin")))))) (arm (PCon "GPSite" (PVar "method") (PVar "m") (PAs "site" (PCon "SKOp"))) () (EBlock (DoLet false false (PVar "iface") (EApp (EApp (EMethodRef "map") (EApp (EVar "builtinIfaceRef") (EFieldAccess (EVar "mctx") "mcGraph"))) (EApp (EVar "builtinClassOfMethod") (EVar "method")))) (DoLet false false (PVar "builtin") (EApp (EApp (EApp (EApp (EVar "builtinOperandHead") (EApp (EVar "isBinopGoal") (EFieldAccess (EVar "o") "oKind"))) (EVar "site")) (EVar "method")) (EVar "m"))) (DoExpr (EListLit (EApp (EApp (EApp (EApp (EApp (EApp (EVar "siteUse") (EVar "o")) (EApp (EApp (EVar "operatorPlace") (EVar "mctx")) (EVar "o"))) (EApp (EVar "OperatorUse") (EVar "method"))) (EApp (EVar "Some") (EVar "method"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (EApp (EApp (EVar "PosedGoal") (EVar "i")) (EListLit (EVar "m"))))) (EVar "iface"))) (EVar "builtin")))))) (arm (PCon "GPArith" (PVar "m")) () (EListLit (EApp (EApp (EApp (EApp (EApp (EApp (EVar "siteUse") (EVar "o")) (EApp (EApp (EVar "operatorPlace") (EVar "mctx")) (EVar "o"))) (EVar "ArithmeticUse")) (EVar "None")) (EVar "None")) (EApp (EVar "arithmeticTag") (EVar "m"))))) (arm (PCon "GPDictApp" (PVar "app")) () (EApp (EApp (EApp (EApp (EVar "slotUses") (EApp (EApp (EVar "placeOfName") (EFieldAccess (EVar "app") "pdaCallee")) (EFieldAccess (EVar "app") "pdaAt"))) (EApp (EVar "CallConstraint") (EApp (EVar "writtenName") (EFieldAccess (EVar "app") "pdaCallee")))) (EApp (EApp (EApp (EVar "dictAppGoals") (EFieldAccess (EVar "app") "pdaMonos")) (EFieldAccess (EVar "app") "pdaIfaces")) (EFieldAccess (EVar "app") "pdaArgVecs"))) (EApp (EVar "solvedRoutes") (EFieldAccess (EVar "o") "oDest")))) (arm (PCon "GPRecDictApp" (PCon "RecDictApp" PWild (PVar "callee") PWild PWild PWild PWild)) () (EApp (EApp (EApp (EApp (EVar "slotUses") (EVar "Unplaced")) (EApp (EVar "CallConstraint") (EApp (EVar "writtenName") (EVar "callee")))) (EApp (EApp (EMethodRef "map") (EVar "slotGoal")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "lookupPredicateSlots") (EVar "callee")) (EFieldAccess (EFieldAccess (EFieldAccess (EVar "mctx") "mcCells") "funPredicateSlotsIdxRef") "value"))))) (EApp (EVar "solvedRoutes") (EFieldAccess (EVar "o") "oDest")))) (arm (PCon "GPMethodDict" (PVar "pmd")) () (EMatch (EFieldAccess (EVar "pmd") "pmdSlots") (arm (PList) () (EListLit)) (arm (PVar "slots") () (EBlock (DoLet false false (PVar "cell") (EApp (EApp (EVar "methodCellOf") (EFieldAccess (EVar "mctx") "mcGraph")) (EFieldAccess (EVar "o") "oNode"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "slotUses") (EApp (EApp (EVar "placeOfName") (EFieldAccess (EFieldAccess (EVar "cell") "ecName") "value")) (EFieldAccess (EFieldAccess (EVar "cell") "ecLoc") "value"))) (EApp (EVar "MethodConstraint") (EApp (EVar "writtenName") (EFieldAccess (EFieldAccess (EVar "cell") "ecName") "value")))) (EApp (EApp (EMethodRef "map") (EVar "slotGoal")) (EVar "slots"))) (EApp (EVar "solvedRoutes") (EFieldAccess (EVar "o") "oDest"))))))))))
(DTypeSig false "occurrenceGoal" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyFun (TyCon "Mono") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Mono"))) (TyApp (TyCon "Option") (TyCon "PosedGoal"))))))))
(DFunDef false "occurrenceGoal" ((PVar "mctx") (PVar "name") (PVar "m") (PVar "full") (PVar "omitted")) (EBlock (DoLet false false (PVar "args") (EApp (EApp (EApp (EApp (EApp (EVar "occurrenceVector") (EVar "mctx")) (EVar "name")) (EVar "m")) (EVar "full")) (EVar "omitted"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "iface")) (EApp (EApp (EVar "PosedGoal") (EVar "iface")) (EVar "args")))) (EApp (EApp (EVar "methodIfaceHere") (EVar "mctx")) (EVar "name"))))))
(DTypeSig false "isBinopGoal" (TyFun (TyCon "GoalKind") (TyCon "Bool")))
(DFunDef false "isBinopGoal" ((PCon "GKBinopSite")) (EVar "True"))
(DFunDef false "isBinopGoal" (PWild) (EVar "False"))
(DTypeSig false "methodUse" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Obligation") (TyFun (TyApp (TyCon "Option") (TyCon "PosedGoal")) (TyCon "SolvedUse")))))
(DFunDef false "methodUse" ((PVar "mctx") (PVar "o") (PVar "goal")) (EBlock (DoLet false false (PVar "cell") (EApp (EApp (EVar "methodCellOf") (EFieldAccess (EVar "mctx") "mcGraph")) (EFieldAccess (EVar "o") "oNode"))) (DoExpr (ERecordCreate "SolvedUse" ((fa "suUse" (EApp (EVar "MethodUse") (EApp (EVar "writtenName") (EFieldAccess (EFieldAccess (EVar "cell") "ecName") "value")))) (fa "suPlace" (EApp (EApp (EVar "placeOfName") (EFieldAccess (EFieldAccess (EVar "cell") "ecName") "value")) (EFieldAccess (EFieldAccess (EVar "cell") "ecLoc") "value"))) (fa "suGoal" (EVar "goal")) (fa "suRoute" (EMatch (EFieldAccess (EFieldAccess (EVar "cell") "ecTag") "value") (arm (PCon "RKey" PWild (PVar "word") (PVar "reqs") (PVar "sups")) () (EApp (EApp (EApp (EVar "instanceRoute") (EVar "word")) (EBinOp "++" (EVar "reqs") (EFieldAccess (EFieldAccess (EVar "cell") "ecImpl") "value"))) (EVar "sups"))) (arm (PVar "route") () (EVar "route")))) (fa "suBuiltin" (EVar "None")) (fa "suMethod" (EApp (EVar "Some") (EFieldAccess (EFieldAccess (EVar "cell") "ecName") "value"))))))))
(DTypeSig false "writtenName" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "writtenName" ((PVar "name")) (EApp (EApp (EVar "optionOr") (EVar "name")) (EApp (EApp (EVar "stripPrefix") (EApp (EVar "preludeQualified") (ELit (LString "")))) (EVar "name"))))
(DTypeSig false "placeOfName" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "SitePlace"))))
(DFunDef false "placeOfName" ((PVar "name") (PVar "at")) (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "stripPrefix") (EApp (EVar "preludeQualified") (ELit (LString "")))) (EVar "name"))) (EApp (EVar "InNotation") (EVar "at")) (EApp (EApp (EApp (EVar "option") (EVar "Unplaced")) (EVar "AtToken")) (EVar "at"))))
(DTypeSig false "operatorPlace" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "Obligation") (TyCon "SitePlace"))))
(DFunDef false "operatorPlace" ((PVar "mctx") (PVar "o")) (EMatch (EApp (EApp (EVar "siteCellOf") (EFieldAccess (EVar "mctx") "mcGraph")) (EFieldAccess (EVar "o") "oNode")) (arm (PCon "OpSite" PWild (PVar "at")) ((GBool (EApp (EVar "not") (EApp (EVar "isNoLoc") (EVar "at"))))) (EApp (EVar "AtToken") (EVar "at"))) (arm PWild () (EApp (EVar "InNotation") (EFieldAccess (EVar "o") "oLoc")))))
(DTypeSig false "siteUse" (TyFun (TyCon "Obligation") (TyFun (TyCon "SitePlace") (TyFun (TyCon "SiteUse") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyApp (TyCon "Option") (TyCon "PosedGoal")) (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "SolvedUse"))))))))
(DFunDef false "siteUse" ((PVar "o") (PVar "place") (PVar "use") (PVar "method") (PVar "goal") (PVar "builtin")) (ERecordCreate "SolvedUse" ((fa "suUse" (EVar "use")) (fa "suPlace" (EVar "place")) (fa "suGoal" (EVar "goal")) (fa "suRoute" (EMatch (EFieldAccess (EVar "o") "oDest") (arm (PCon "EvRoute" (PVar "r")) () (EFieldAccess (EVar "r") "value")) (arm (PCon "EvRoutes" PWild) () (EVar "RNone")))) (fa "suBuiltin" (EVar "builtin")) (fa "suMethod" (EVar "method")))))
(DTypeSig false "slotUses" (TyFun (TyCon "SitePlace") (TyFun (TyFun (TyCon "Int") (TyCon "SiteUse")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "PosedGoal"))) (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyApp (TyCon "List") (TyCon "SolvedUse")))))))
(DFunDef false "slotUses" ((PVar "place") (PVar "useAt") (PVar "goals") (PVar "routes")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "slot") (PTuple (PVar "goal") (PVar "route")))) (ERecordCreate "SolvedUse" ((fa "suUse" (EApp (EVar "useAt") (EVar "slot"))) (fa "suPlace" (EVar "place")) (fa "suGoal" (EVar "goal")) (fa "suRoute" (EVar "route")) (fa "suBuiltin" (EVar "None")) (fa "suMethod" (EVar "None")))))) (EApp (EVar "indexed") (EApp (EApp (EVar "zip") (EVar "goals")) (EVar "routes")))))
(DTypeSig false "solvedRoutes" (TyFun (TyCon "EvDest") (TyApp (TyCon "List") (TyCon "Route"))))
(DFunDef false "solvedRoutes" ((PCon "EvRoute" (PVar "r"))) (EListLit (EFieldAccess (EVar "r") "value")))
(DFunDef false "solvedRoutes" ((PCon "EvRoutes" (PVar "rs"))) (EFieldAccess (EVar "rs") "value"))
(DTypeSig false "predicateGoal" (TyFun (TyCon "ClassPredicate") (TyCon "PosedGoal")))
(DFunDef false "predicateGoal" ((PVar "predicate")) (EApp (EApp (EVar "PosedGoal") (EFieldAccess (EVar "predicate") "predicateInterface")) (EFieldAccess (EVar "predicate") "predicateArguments")))
(DTypeSig false "exactReturnGoal" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyFun (TyCon "MethodReturnRequest") (TyCon "PosedGoal"))))))
(DFunDef false "exactReturnGoal" ((PVar "mctx") (PVar "name") (PVar "m") (PVar "request")) (EMatch (EFieldAccess (EFieldAccess (EVar "request") "mrrResolution") "value") (arm (PCon "Some" (PVar "resolution")) () (EApp (EVar "predicateGoal") (EFieldAccess (EFieldAccess (EVar "resolution") "mrrWanted") "predicate"))) (arm (PCon "None") () (EApp (EApp (EVar "PosedGoal") (EFieldAccess (EVar "request") "mrrIface")) (EApp (EApp (EApp (EApp (EApp (EVar "occurrenceVector") (EVar "mctx")) (EVar "name")) (EVar "m")) (EFieldAccess (EVar "request") "mrrOccurrence")) (EListLit))))))
(DTypeSig false "admittedGoal" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Mono") (TyApp (TyCon "Option") (TyCon "PosedGoal")))))))
(DFunDef false "admittedGoal" ((PVar "mctx") (PVar "name") (PVar "word") (PVar "full")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EDictApp "find") (ELam ((PVar "i")) (EBinOp "==" (EApp (EApp (EVar "ifaceWordOf") (EFieldAccess (EVar "i") "irOrigin")) (EFieldAccess (EVar "i") "irName")) (EVar "word")))) (EApp (EApp (EVar "methodAdmittedHere") (EVar "mctx")) (EVar "name")))) (ELam ((PVar "iface")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "admittedDeclGoal") (EApp (EApp (EVar "methodVisibleHere") (EVar "mctx")) (EVar "name"))) (EVar "full")) (EVar "iface"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "declared") (PVar "args")) () (EApp (EVar "Some") (EApp (EApp (EVar "PosedGoal") (EVar "declared")) (EVar "args"))))))))))
(DTypeSig false "dictAppGoals" (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyApp (TyCon "List") (TyCon "IfaceRef")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Mono"))) (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "PosedGoal")))))))
(DFunDef false "dictAppGoals" ((PList) PWild PWild) (EListLit))
(DFunDef false "dictAppGoals" ((PCons PWild (PVar "ms")) (PList) (PVar "vecs")) (EBinOp "::" (EVar "None") (EApp (EApp (EApp (EVar "dictAppGoals") (EVar "ms")) (EListLit)) (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EVar "vecs")))))
(DFunDef false "dictAppGoals" ((PCons (PVar "m") (PVar "ms")) (PCons (PVar "iface") (PVar "ifaces")) (PVar "vecs")) (EBlock (DoLet false false (PVar "args") (EMatch (EVar "vecs") (arm (PCons (PVar "v") PWild) ((GBool (EApp (EVar "isNonEmptyL") (EVar "v")))) (EVar "v")) (arm PWild () (EListLit (EVar "m"))))) (DoExpr (EBinOp "::" (EApp (EApp (EVar "namedGoal") (EVar "iface")) (EVar "args")) (EApp (EApp (EApp (EVar "dictAppGoals") (EVar "ms")) (EVar "ifaces")) (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EVar "vecs")))))))
(DTypeSig false "namedGoal" (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "Option") (TyCon "PosedGoal")))))
(DFunDef false "namedGoal" ((PVar "iface") (PVar "args")) (EIf (EBinOp "==" (EFieldAccess (EVar "iface") "irName") (ELit (LString ""))) (EVar "None") (EApp (EVar "Some") (EApp (EApp (EVar "PosedGoal") (EVar "iface")) (EVar "args")))))
(DTypeSig false "slotGoal" (TyFun (TyCon "PredicateSlot") (TyApp (TyCon "Option") (TyCon "PosedGoal"))))
(DFunDef false "slotGoal" ((PVar "slot")) (EMatch (EApp (EVar "givenGoal") (EVar "slot")) (arm (PCon "PosedGoal" (PVar "iface") (PVar "args")) () (EApp (EApp (EVar "namedGoal") (EVar "iface")) (EVar "args")))))
(DTypeSig false "evidenceAt" (TyFun (TyCon "Reader") (TyFun (TyCon "SolvedUse") (TyCon "Evidence"))))
(DFunDef false "evidenceAt" ((PVar "rd") (PVar "use")) (EMatch (ETuple (EFieldAccess (EVar "use") "suRoute") (EFieldAccess (EVar "use") "suBuiltin") (EFieldAccess (EVar "use") "suGoal")) (arm (PTuple (PCon "RNone") (PCon "Some" (PVar "head")) PWild) () (EApp (EVar "BuiltIn") (EVar "head"))) (arm (PTuple (PCon "RNone") (PCon "None") (PCon "None")) () (EApp (EVar "NoEvidence") (EVar "UndecidedInterface"))) (arm (PTuple (PVar "route") PWild (PCon "None")) () (EApp (EApp (EVar "givenEvidence") (EVar "rd")) (EVar "route"))) (arm (PTuple (PVar "route") PWild (PCon "Some" (PVar "goal"))) () (EApp (EApp (EApp (EVar "routeEvidence") (EVar "rd")) (EVar "goal")) (EVar "route")))))
(DTypeSig false "routeEvidence" (TyFun (TyCon "Reader") (TyFun (TyCon "PosedGoal") (TyFun (TyCon "Route") (TyCon "Evidence")))))
(DFunDef false "routeEvidence" ((PVar "rd") (PVar "goal") (PCon "RNone")) (EApp (EVar "NoEvidence") (EApp (EApp (EVar "missingReason") (EVar "rd")) (EVar "goal"))))
(DFunDef false "routeEvidence" (PWild PWild (PCon "RScalar" (PVar "head"))) (EApp (EVar "BuiltIn") (EVar "head")))
(DFunDef false "routeEvidence" ((PVar "rd") PWild (PAs "route" (POr (PCon "RDict" PWild) (PCon "RDictFwd" PWild) (PCon "RProj" PWild PWild)))) (EApp (EApp (EVar "givenEvidence") (EVar "rd")) (EVar "route")))
(DFunDef false "routeEvidence" ((PVar "rd") (PVar "goal") (PAs "route" (PCon "RKey" PWild (PVar "word") (PVar "reqs") (PVar "sups")))) (EMatch (ETuple (EApp (EApp (EVar "omLookup") (EVar "word")) (EFieldAccess (EFieldAccess (EVar "rd") "rdRecorder") "rcRows")) (EApp (EApp (EVar "ambiguity") (EVar "rd")) (EVar "goal"))) (arm (PTuple PWild (PCon "Some" (PVar "candidates"))) () (EApp (EVar "NoEvidence") (EApp (EVar "AmbiguousInstances") (EVar "candidates")))) (arm (PTuple (PCon "None") (PCon "None")) () (EApp (EVar "NoEvidence") (EVar "Unexplained"))) (arm (PTuple (PCon "Some" (PVar "row")) (PCon "None")) () (EBlock (DoLet false false (PVar "shown") (EApp (EApp (EApp (EVar "shownBefore") (EVar "rd")) (EVar "goal")) (EVar "route"))) (DoExpr (EApp (EVar "FromInstance") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "instanceFacts") (EVar "rd")) (EVar "goal")) (EVar "row")) (EVar "shown")) (EVar "reqs")) (EVar "sups"))))))))
(DTypeSig false "shownBefore" (TyFun (TyCon "Reader") (TyFun (TyCon "PosedGoal") (TyFun (TyCon "Route") (TyCon "Bool")))))
(DFunDef false "shownBefore" ((PVar "rd") (PVar "goal") (PVar "route")) (EBlock (DoLet false false (PVar "shown") (EApp (EApp (EVar "renderGoal") (EFieldAccess (EVar "rd") "rdNames")) (EVar "goal"))) (DoLet false false (PVar "before") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "routeAnswer") (EFieldAccess (EVar "rd") "rdShown")) (EVar "route")))) (DoExpr (EIf (EApp (EApp (EDictApp "elem") (EVar "shown")) (EVar "before")) (EVar "True") (EBlock (DoExpr (EApp (EApp (EApp (EVar "noteRoute") (EFieldAccess (EVar "rd") "rdShown")) (EVar "route")) (EBinOp "::" (EVar "shown") (EVar "before")))) (DoExpr (EVar "False")))))))
(DTypeSig false "missingReason" (TyFun (TyCon "Reader") (TyFun (TyCon "PosedGoal") (TyCon "NoEvidenceReason"))))
(DFunDef false "missingReason" ((PVar "rd") (PVar "goal")) (EMatch (EApp (EApp (EVar "ambiguity") (EVar "rd")) (EVar "goal")) (arm (PCon "Some" (PVar "candidates")) () (EApp (EVar "AmbiguousInstances") (EVar "candidates"))) (arm (PCon "None") () (EMatch (EApp (EApp (EMethodRef "map") (ELam ((PVar "note")) (EFieldAccess (EVar "note") "snCandidates"))) (EApp (EApp (EVar "selectionFor") (EFieldAccess (EVar "rd") "rdRecorder")) (EVar "goal"))) (arm (PCon "Some" (PList)) () (EVar "NoInstance")) (arm (POr (PCon "Some" PWild) (PCon "None")) () (EVar "NoRoute"))))))
(DTypeSig false "ambiguity" (TyFun (TyCon "Reader") (TyFun (TyCon "PosedGoal") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "ImplFacts"))))))
(DFunDef false "ambiguity" ((PVar "rd") (PVar "goal")) (EMatch (EApp (EApp (EVar "selectionFor") (EFieldAccess (EVar "rd") "rdRecorder")) (EVar "goal")) (arm (PCon "Some" (PVar "note")) ((GBool (EBinOp "&&" (EApp (EVar "isNone") (EFieldAccess (EVar "note") "snChosen")) (EApp (EVar "isNonEmptyL") (EFieldAccess (EVar "note") "snCandidates"))))) (EApp (EVar "Some") (EApp (EApp (EMethodRef "map") (EVar "implFacts")) (EFieldAccess (EVar "note") "snCandidates")))) (arm PWild () (EVar "None"))))
(DTypeSig false "instanceFacts" (TyFun (TyCon "Reader") (TyFun (TyCon "PosedGoal") (TyFun (TyCon "ImplRow") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyCon "InstanceFacts"))))))))
(DFunDef false "instanceFacts" ((PVar "rd") (PAs "goal" (PCon "PosedGoal" PWild (PVar "args"))) (PVar "row") (PVar "shown") (PVar "reqs") (PVar "sups")) (EBlock (DoLet false false (PVar "mctx") (EFieldAccess (EFieldAccess (EVar "rd") "rdRecorder") "rcModule")) (DoLet false false (PCon "ImplRow" PWild PWild (PVar "iface") PWild PWild PWild PWild) (EVar "row")) (DoExpr (ERecordCreate "InstanceFacts" ((fa "insImpl" (EApp (EVar "implFacts") (EVar "row"))) (fa "insCandidates" (EApp (EApp (EApp (EVar "candidatesOf") (EVar "rd")) (EVar "goal")) (EVar "row"))) (fa "insShown" (EVar "shown")) (fa "insRequires" (EIf (EVar "shown") (EListLit) (EApp (EApp (EApp (EVar "premises") (EVar "rd")) (EApp (EApp (EApp (EVar "requiredGoals") (EVar "mctx")) (EVar "args")) (EVar "row"))) (EVar "reqs")))) (fa "insSupers" (EIf (EVar "shown") (EListLit) (EApp (EApp (EApp (EVar "premises") (EVar "rd")) (EApp (EApp (EApp (EVar "superGoals") (EVar "mctx")) (EVar "iface")) (EVar "args"))) (EVar "sups")))))))))
(DTypeSig false "candidatesOf" (TyFun (TyCon "Reader") (TyFun (TyCon "PosedGoal") (TyFun (TyCon "ImplRow") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "ImplFacts")))))))
(DFunDef false "candidatesOf" ((PVar "rd") (PVar "goal") (PVar "row")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "selectionFor") (EFieldAccess (EVar "rd") "rdRecorder")) (EVar "goal"))) (ELam ((PVar "note")) (EApp (EApp (EVar "$core.andThen") (EFieldAccess (EVar "note") "snChosen")) (ELam ((PVar "chosen")) (EIf (EBinOp "==" (EApp (EVar "rowRouteKey") (EVar "chosen")) (EApp (EVar "rowRouteKey") (EVar "row"))) (EApp (EVar "Some") (EApp (EApp (EMethodRef "map") (EVar "implFacts")) (EFieldAccess (EVar "note") "snCandidates"))) (EVar "None")))))))
(DTypeSig false "givenEvidence" (TyFun (TyCon "Reader") (TyFun (TyCon "Route") (TyCon "Evidence"))))
(DFunDef false "givenEvidence" ((PVar "rd") (PVar "route")) (EBlock (DoLet false false (PVar "found") (EApp (EApp (EVar "$core.andThen") (EApp (EVar "givenPath") (EVar "route"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "name") (PVar "path")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "givenAt") (EVar "rd")) (EVar "name"))) (ELam ((PVar "entry")) (ELet false (PVar "predicate") (EApp (EVar "givenGoal") (EFieldAccess (EVar "entry") "geSlot")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "superPath") (EFieldAccess (EFieldAccess (EVar "rd") "rdRecorder") "rcModule")) (EVar "predicate")) (EVar "path"))) (ELam ((PVar "supers")) (EApp (EVar "Some") (EApp (EApp (EVar "FromGiven") (EApp (EApp (EApp (EVar "givenFacts") (EVar "rd")) (EVar "entry")) (EVar "predicate"))) (EVar "supers"))))))))))))) (DoExpr (EApp (EApp (EVar "optionOr") (EApp (EVar "NoEvidence") (EVar "Unexplained"))) (EVar "found")))))
(DTypeSig false "givenPath" (TyFun (TyCon "Route") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "givenPath" ((POr (PCon "RDict" (PVar "name")) (PCon "RDictFwd" (PVar "name")))) (EApp (EVar "Some") (ETuple (EVar "name") (EListLit))))
(DFunDef false "givenPath" ((PCon "RProj" (PVar "base") (PVar "path"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "givenPath") (EVar "base"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "name") (PVar "inner")) () (EApp (EVar "Some") (ETuple (EVar "name") (EBinOp "++" (EVar "inner") (EVar "path")))))))))
(DFunDef false "givenPath" ((POr (PCon "RKey" PWild PWild PWild PWild) (PCon "RScalar" PWild) (PCon "RNone"))) (EVar "None"))
(DTypeSig false "givenAt" (TyFun (TyCon "Reader") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "GivenEntry")))))
(DFunDef false "givenAt" ((PVar "rd") (PVar "name")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EFieldAccess (EVar "rd") "rdRecorder") "rcGivens"))) (ELam ((PVar "entries")) (ELet false (PVar "store") (EApp (EApp (EVar "currentScopeStore") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "rd") "rdRecorder") "rcModule") "mcGraph")) (ELit LUnit)) (EApp (EApp (EVar "findMap") (ELam ((PVar "scope")) (EApp (EApp (EDictApp "find") (ELam ((PVar "entry")) (EApp (EApp (EVar "Scopes.visibleOnChain") (EListLit (EVar "scope"))) (EApp (EVar "Scopes.binderScope") (EFieldAccess (EVar "entry") "geBinder"))))) (EVar "entries")))) (EApp (EApp (EVar "Scopes.visibleChain") (EVar "store")) (EFieldAccess (EVar "rd") "rdScope")))))))
(DTypeSig false "givenGoal" (TyFun (TyCon "PredicateSlot") (TyCon "PosedGoal")))
(DFunDef false "givenGoal" ((PVar "slot")) (EMatch (EFieldAccess (EVar "slot") "psArgs") (arm (PCon "PSArgsKnown" (PVar "args")) () (EApp (EApp (EVar "PosedGoal") (EFieldAccess (EVar "slot") "psIface")) (EVar "args"))) (arm (PCon "PSArgsUnknown") () (EApp (EApp (EVar "PosedGoal") (EFieldAccess (EVar "slot") "psIface")) (EListLit)))))
(DTypeSig false "superPath" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "PosedGoal") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "InterfaceId")))))))
(DFunDef false "superPath" (PWild PWild (PList)) (EApp (EVar "Some") (EListLit)))
(DFunDef false "superPath" ((PVar "mctx") (PCon "PosedGoal" (PVar "iface") (PVar "args")) (PCons (PVar "step") (PVar "path"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "get") (EVar "step")) (EApp (EApp (EApp (EVar "superGoals") (EVar "mctx")) (EVar "iface")) (EVar "args")))) (ELam ((PVar "next")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "superPath") (EVar "mctx")) (EVar "next")) (EVar "path"))) (ELam ((PVar "rest")) (ELet false (PCon "PosedGoal" (PVar "superIface") PWild) (EVar "next") (EApp (EVar "Some") (EBinOp "::" (EApp (EVar "interfaceId") (EVar "superIface")) (EVar "rest")))))))))
(DTypeSig false "givenFacts" (TyFun (TyCon "Reader") (TyFun (TyCon "GivenEntry") (TyFun (TyCon "PosedGoal") (TyCon "GivenFacts")))))
(DFunDef false "givenFacts" ((PVar "rd") (PVar "entry") (PVar "predicate")) (EBlock (DoLet false false (PVar "rc") (EFieldAccess (EVar "rd") "rdRecorder")) (DoLet false false (PVar "owner") (EApp (EApp (EVar "ownerAt") (EVar "rc")) (EApp (EVar "Scopes.binderScope") (EFieldAccess (EVar "entry") "geBinder")))) (DoLet false false (PVar "position") (EApp (EVar "binderPosition") (EFieldAccess (EVar "entry") "geBinder"))) (DoExpr (ERecordCreate "GivenFacts" ((fa "givenOwner" (EVar "owner")) (fa "givenPredicate" (EApp (EApp (EVar "renderGoal") (EFieldAccess (EVar "rd") "rdNames")) (EVar "predicate"))) (fa "givenPosition" (EIf (EBinOp "==" (EVar "position") (EVar "defaultReceiverOrdinal")) (EVar "None") (EApp (EVar "Some") (EVar "position")))) (fa "givenDeclared" (EApp (EApp (EVar "declaredBy") (EVar "rc")) (EVar "owner"))))))))
(DTypeSig false "declaredBy" (TyFun (TyCon "Recorder") (TyFun (TyCon "Owner") (TyCon "Bool"))))
(DFunDef false "declaredBy" ((PVar "rc") (PCon "InBinding" (PVar "name"))) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EFieldAccess (EVar "rc") "rcInferred"))))
(DFunDef false "declaredBy" (PWild (PCon "InLocal" PWild)) (EVar "False"))
(DFunDef false "declaredBy" (PWild (POr (PCon "InImplMethod" PWild PWild) (PCon "InDefaultBody" PWild PWild) (PCon "InModule") (PCon "InProp" PWild) (PCon "InTest" PWild))) (EVar "True"))
(DTypeSig false "superGoals" (TyFun (TyCon "ModuleCtx") (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyApp (TyCon "List") (TyCon "PosedGoal"))))))
(DFunDef false "superGoals" ((PVar "mctx") (PVar "iface") (PVar "args")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "superIface") (PVar "superArgs"))) (EApp (EApp (EVar "PosedGoal") (EVar "superIface")) (EApp (EApp (EVar "optionOr") (EListLit)) (EVar "superArgs"))))) (EApp (EApp (EApp (EVar "directSuperGoals") (EFieldAccess (EVar "mctx") "mcGraph")) (EVar "iface")) (EVar "args"))))
(DTypeSig false "premises" (TyFun (TyCon "Reader") (TyFun (TyApp (TyCon "List") (TyCon "PosedGoal")) (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyApp (TyCon "List") (TyCon "Premise"))))))
(DFunDef false "premises" ((PVar "rd") (PVar "goals0") (PVar "routes0")) (ELetGroup ((lgb "go" (clause ((PList) PWild) (EListLit)) (clause ((PCons (PVar "goal") (PVar "goals")) (PList)) (EBinOp "::" (EApp (EApp (EVar "Premise") (EApp (EApp (EVar "renderGoal") (EFieldAccess (EVar "rd") "rdNames")) (EVar "goal"))) (EApp (EVar "NoEvidence") (EVar "NotCarried"))) (EApp (EApp (EVar "go") (EVar "goals")) (EListLit)))) (clause ((PCons (PVar "goal") (PVar "goals")) (PCons (PVar "route") (PVar "routes"))) (EBinOp "::" (EApp (EApp (EVar "Premise") (EApp (EApp (EVar "renderGoal") (EFieldAccess (EVar "rd") "rdNames")) (EVar "goal"))) (EApp (EApp (EApp (EVar "routeEvidence") (EVar "rd")) (EVar "goal")) (EVar "route"))) (EApp (EApp (EVar "go") (EVar "goals")) (EVar "routes")))))) (EApp (EApp (EVar "go") (EVar "goals0")) (EVar "routes0"))))
(DTypeSig false "requiredGoals" (TyFun (TyCon "ModuleCtx") (TyFun (TyApp (TyCon "List") (TyCon "Mono")) (TyFun (TyCon "ImplRow") (TyApp (TyCon "List") (TyCon "PosedGoal"))))))
(DFunDef false "requiredGoals" ((PVar "mctx") (PVar "args") (PAs "row" (PCon "ImplRow" PWild PWild PWild PWild (PVar "written") PWild PWild))) (EMatch (EApp (EApp (EApp (EVar "selectedRowReqMatch") (EVar "mctx")) (EVar "args")) (EVar "row")) (arm (PCon "Some" (PTuple (PVar "subst") (PVar "reqs"))) () (EApp (EApp (EMethodRef "map") (ELam ((PVar "req")) (EMatch (EApp (EApp (EApp (EVar "reqToObligation") (EVar "mctx")) (EVar "subst")) (EVar "req")) (arm (PTuple (PVar "iface") (PVar "reqArgs")) () (EApp (EApp (EVar "PosedGoal") (EVar "iface")) (EVar "reqArgs")))))) (EVar "reqs"))) (arm (PCon "None") () (EApp (EApp (EMethodRef "map") (ELam ((PVar "req")) (EApp (EApp (EVar "PosedGoal") (EApp (EVar "requireInterface") (EVar "req"))) (EListLit)))) (EVar "written")))))
(DTypeSig false "requireInterface" (TyFun (TyCon "Require") (TyCon "IfaceRef")))
(DFunDef false "requireInterface" ((PRec "Require" ((rf "requireHead" (PVar "name")) (rf "requireOrigin" (PVar "origin"))) true)) (ERecordCreate "IfaceRef" ((fa "irName" (EVar "name")) (fa "irOrigin" (EVar "origin")))))
(DTypeSig false "renderGoal" (TyFun (TyCon "VarNames") (TyFun (TyCon "PosedGoal") (TyCon "Goal"))))
(DFunDef false "renderGoal" ((PCon "VarNames" (PVar "seen") (PVar "count")) (PCon "PosedGoal" (PVar "iface") (PVar "args"))) (ERecordCreate "Goal" ((fa "goalInterface" (EApp (EVar "interfaceId") (EVar "iface"))) (fa "goalArgs" (EApp (EApp (EMethodRef "map") (EApp (EApp (EApp (EVar "ppGo") (EVar "seen")) (EDictApp "count")) (ELit (LInt 3)))) (EVar "args"))) (fa "goalOpen" (EApp (EApp (EDictApp "any") (ELam ((PVar "arg")) (EApp (EVar "isNonEmptyL") (EApp (EVar "monoUnboundIds") (EVar "arg"))))) (EVar "args"))) (fa "goalTypes" (EApp (EVar "unique") (EApp (EApp (EDictApp "flatMap") (EVar "declaredTypes")) (EVar "args")))))))
(DTypeSig false "declaredTypes" (TyFun (TyCon "Mono") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "declaredTypes" ((PVar "t")) (EMatch (EApp (EVar "normalize") (EVar "t")) (arm (PCon "TCon" (PVar "name") (PCon "OriginModule" (PVar "m"))) () (EListLit (ETuple (EVar "name") (EVar "m")))) (arm (POr (PCon "TApp" (PVar "a") (PVar "b")) (PCon "TFun" (PVar "a") PWild (PVar "b"))) () (EBinOp "++" (EApp (EVar "declaredTypes") (EVar "a")) (EApp (EVar "declaredTypes") (EVar "b")))) (arm (PCon "TQual" (PVar "a") PWild) () (EApp (EVar "declaredTypes") (EVar "a"))) (arm (POr (PCon "TCon" PWild PWild) (PCon "TVar" PWild) (PCon "TRigid" PWild) (PCon "TEff" PWild) (PCon "TAuth" PWild)) () (EListLit))))
(DTypeSig false "interfaceId" (TyFun (TyCon "IfaceRef") (TyCon "InterfaceId")))
(DFunDef false "interfaceId" ((PVar "iface")) (ERecordCreate "InterfaceId" ((fa "interfaceModule" (EMatch (EFieldAccess (EVar "iface") "irOrigin") (arm (PCon "OriginModule" (PVar "m")) () (EApp (EVar "Some") (EVar "m"))) (arm (POr (PCon "OriginBuiltin") (PCon "OriginUnresolved")) () (EVar "None")))) (fa "interfaceName" (EFieldAccess (EVar "iface") "irName")))))
(DTypeSig false "implFacts" (TyFun (TyCon "ImplRow") (TyCon "ImplFacts")))
(DFunDef false "implFacts" ((PAs "row" (PCon "ImplRow" PWild (PCon "InstRef" (PVar "mid") PWild PWild) (PVar "iface") (PVar "heads") (PVar "reqs") PWild (PVar "source")))) (ERecordCreate "ImplFacts" ((fa "implId" (EApp (EVar "rowRouteKey") (EVar "row"))) (fa "implModule" (EVar "mid")) (fa "implHead" (EApp (EApp (EVar "headOf") (EVar "iface")) (EVar "heads"))) (fa "implRequires" (EApp (EApp (EMethodRef "map") (EVar "requireText")) (EVar "reqs"))) (fa "implSource" (EVar "source")))))
(DTypeSig false "headOf" (TyFun (TyCon "IfaceRef") (TyFun (TyApp (TyCon "List") (TyCon "Ty")) (TyCon "String"))))
(DFunDef false "headOf" ((PVar "iface") (PVar "heads")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "iface") "irName"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString " "))) (EApp (EApp (EMethodRef "map") (EVar "ppTyAtom")) (EVar "heads"))))) (ELit (LString ""))))
(DTypeSig false "requireText" (TyFun (TyCon "Require") (TyCon "String")))
(DFunDef false "requireText" ((PRec "Require" ((rf "requireHead" (PVar "name")) (rf "requireArgs" (PVar "args"))) true)) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString " "))) (EApp (EApp (EMethodRef "map") (EVar "ppTyAtom")) (EVar "args"))))) (ELit (LString ""))))
(DTypeSig false "ownerAt" (TyFun (TyCon "Recorder") (TyFun (TyCon "ScopeId") (TyCon "Owner"))))
(DFunDef false "ownerAt" ((PVar "rc") (PVar "scope")) (EBlock (DoLet false false (PVar "frame") (EApp (EApp (EVar "Scopes.scopeFrame") (EApp (EApp (EVar "currentScopeStore") (EFieldAccess (EFieldAccess (EVar "rc") "rcModule") "mcGraph")) (ELit LUnit))) (EVar "scope"))) (DoExpr (EMatch (EFieldAccess (EVar "frame") "sfOwner") (arm (PCon "AnnotationOwner") () (EApp (EApp (EApp (EVar "option") (EVar "InModule")) (EApp (EVar "ownerAt") (EVar "rc"))) (EFieldAccess (EVar "frame") "sfParent"))) (arm (PCon "ModuleOwner") () (EVar "InModule")) (arm (PCon "BindingOwner" (PVar "name")) () (EApp (EVar "InBinding") (EVar "name"))) (arm (PCon "ImplMethodOwner" (PVar "iface") (PVar "name")) () (EApp (EApp (EVar "InImplMethod") (EApp (EApp (EApp (EVar "implHeadAt") (EVar "rc")) (EVar "scope")) (EVar "iface"))) (EVar "name"))) (arm (PCon "LocalBindingOwner" (PVar "name")) () (EApp (EVar "InLocal") (EApp (EVar "localSourceName") (EVar "name")))) (arm (PCon "DefaultBodyOwner" (PVar "owner")) () (EApp (EApp (EVar "InDefaultBody") (EApp (EVar "interfaceId") (EFieldAccess (EVar "owner") "dbiIface"))) (EFieldAccess (EVar "owner") "dbiMethod"))) (arm (PCon "PropOwner" (PVar "name")) () (EApp (EVar "InProp") (EVar "name"))) (arm (PCon "TestOwner" (PVar "name")) () (EApp (EVar "InTest") (EVar "name")))))))
(DTypeSig false "implHeadAt" (TyFun (TyCon "Recorder") (TyFun (TyCon "ScopeId") (TyFun (TyCon "IfaceRef") (TyCon "ImplHead")))))
(DFunDef false "implHeadAt" ((PVar "rc") (PVar "scope") (PVar "iface")) (EBlock (DoLet false false (PVar "written") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "IntMap.get") (EApp (EVar "Scopes.scopeOrdinal") (EVar "scope"))) (EFieldAccess (EVar "rc") "rcDeclarations"))) (ELam ((PVar "note")) (EFieldAccess (EVar "note") "dnImpl")))) (DoLet false false (PTuple (PVar "text") (PVar "source")) (EMatch (EVar "written") (arm (PCon "Some" (PTuple (PVar "heads") (PVar "source"))) () (ETuple (EApp (EApp (EVar "headOf") (EVar "iface")) (EVar "heads")) (EVar "source"))) (arm (PCon "None") () (ETuple (EFieldAccess (EVar "iface") "irName") (EApp (EVar "WrittenImpl") (EVar "None")))))) (DoExpr (ERecordCreate "ImplHead" ((fa "headInterface" (EApp (EVar "interfaceId") (EVar "iface"))) (fa "headText" (EVar "text")) (fa "headSource" (EVar "source")))))))
